defmodule Bonfire.Rss.ImportTest do
  @moduledoc """
  The RSS and Atom import source (`Bonfire.Rss.Import`): what it reads from a feed, what it refuses, and importing a feed kept from its link as the person's subscription.
  """
  use Bonfire.Rss.DataCase, async: false

  import Bonfire.UI.Common.Testing.Helpers

  alias Bonfire.Boundaries
  alias Bonfire.Boundaries.Circles
  alias Bonfire.Common.Import
  alias Bonfire.Common.Repo
  alias Bonfire.Data.Identity.Named
  alias Bonfire.Data.Social.Created
  alias Bonfire.Data.Social.PostContent
  alias Bonfire.Federate.ActivityPub.Peered
  alias Bonfire.Rss.Bot
  alias Bonfire.Rss.Feeds
  alias Bonfire.Rss.Import, as: RssImport
  alias Bonfire.Social.Import.Subscriptions
  alias Bonfire.Tag.Tagged

  @fixtures Path.expand("../fixtures", __DIR__)
  @rss_path Path.join(@fixtures, "feed_rss.xml")
  @atom_path Path.join(@fixtures, "feed_atom.xml")
  @page_path Path.join(@fixtures, "page.html")

  @link "https://feeds.example.local/rss.xml"

  @entry_urls [
    "https://blog.example.local/script-dependencies",
    "https://blog.example.local/email-dependencies",
    "https://blog.example.local/kept-by-guid"
  ]

  # Other addresses return 404 so tests cannot accidentally fetch unrelated content.
  defp serve(body, content_type) do
    Tesla.Mock.mock(fn
      %{url: @link} ->
        %Tesla.Env{status: 200, headers: [{"content-type", content_type}], body: body}

      _ ->
        %Tesla.Env{status: 404, body: ""}
    end)
  end

  defp staged!(path, stage_options \\ %{}) do
    assert {:ok, staged} = RssImport.stage(path)
    on_exit(fn -> File.rm_rf(staged.dir) end)
    if stage_options == %{}, do: staged, else: Map.put(staged, :stage_options, stage_options)
  end

  defp circle!(user) do
    assert {:ok, circle} = Circles.create(user, %{named: %{name: "Feed readers"}})
    circle
  end

  defp read_term(dir, name) do
    dir |> Path.join(name) |> File.read!() |> :erlang.binary_to_term([:safe])
  end

  defp index(staged), do: read_term(staged.dir, "items_index.term")
  defp item(staged, n), do: read_term(staged.dir, "items/#{n}.term")

  defp count_tagged_rss do
    Repo.one(
      from(t in Tagged,
        join: n in Named,
        on: n.id == t.tag_id,
        where: n.name == "rss",
        select: count(t.id)
      )
    )
  end

  describe "staging a feed file" do
    test "an RSS feed is staged as one item per entry, under the channel's title" do
      staged = staged!(@rss_path)

      assert staged.source == RssImport
      assert staged.name == "Example & Co feed"
      assert [%{key: :items, count: 3, importable?: true}] = staged.items

      assert [%{reason: reason}] = staged.summary
      assert reason =~ "skipped"

      assert [%{n: 1, url: url1}, %{n: 2, url: url2}, %{n: 3, url: url3}] = index(staged)
      assert [url1, url2, url3] == @entry_urls
    end

    test "an entry's title and author are read as plain text, its body as markup, and its date as a date" do
      entry = item(staged!(@rss_path), 1)

      # Floki's CDATA handling must not cause entities to be decoded twice.
      assert entry.title == "Script Dependencies & Third Parties"
      assert entry.author == "Jo Writer"

      # Preserve markup until the sanitiser runs during publication.
      assert entry.summary =~ "<p>"
      assert entry.summary =~ "Some summary text"
      assert entry.html =~ ~s(<a href="https://blog.example.local/one">a link in it</a>)
      assert entry.published_at == ~U[2024-01-16 09:30:00Z]
      assert entry.categories == ["Technology", "Science"]
    end

    test "an entry's date is read in the zone it names, and falls back to no date" do
      staged = staged!(@rss_path)

      # 12:00 EST is 17:00 UTC
      assert item(staged, 2).published_at == ~U[2024-01-17 17:00:00Z]
      assert item(staged, 3).published_at == nil
    end

    test "an entry without a link keeps its guid when that is a link, and its description as its body" do
      staged = staged!(@rss_path)

      entry = item(staged, 2)
      assert entry.title == "Email Dependencies & Alerts"
      assert entry.html == entry.summary

      assert item(staged, 3).url == "https://blog.example.local/kept-by-guid"
    end

    test "an Atom feed's entries are read from their alternate link, author name and ISO 8601 date" do
      staged = staged!(@atom_path)

      assert staged.name == "Example Atom feed"
      assert [%{key: :items, count: 2, importable?: true}] = staged.items

      entry = item(staged, 1)
      # the alternate link, not the feed's self link
      assert entry.url == "https://blog.example.local/atom-one"
      assert entry.title == "Atom entry & link"
      assert entry.author == "Ann Atom"
      # 10:00+01:00 is 09:00 UTC
      assert entry.published_at == ~U[2024-02-01 09:00:00Z]
      assert entry.categories == ["tech", "Technology"]
      assert entry.html =~ "The body of the atom entry."

      later = item(staged, 2)
      assert later.url == "https://blog.example.local/atom-two"
      assert later.title == "Second atom entry"
      assert later.published_at == ~U[2024-02-02 12:00:00Z]
      # no content, so the summary is the body
      assert later.html == later.summary
    end

    test "a document that is not a feed is refused" do
      assert {:error, message} = RssImport.stage(@page_path)
      assert message =~ "not an RSS or Atom feed"
    end

    test "a link that is not an http(s) address is refused" do
      assert {:error, message} = RssImport.stage_link("not a link")
      assert message =~ "not a link to an RSS or Atom feed"
    end

    test "preview fetches recent titles and categories without staging a feed" do
      serve(File.read!(@rss_path), "application/rss+xml")

      assert {:ok, %{title: "Example & Co feed", entries: entries}} = RssImport.preview(@link)
      assert length(entries) == 3

      assert Enum.map(entries, & &1.title) == [
               "Script Dependencies & Third Parties",
               "Email Dependencies & Alerts",
               "Kept by its guid"
             ]

      assert hd(entries).categories == ["Technology", "Science"]
      assert hd(entries).url == "https://blog.example.local/script-dependencies"

      assert {:error, message} = RssImport.preview("not a link")
      assert message =~ "not a link to an RSS or Atom feed"
    end

    test "preview can fetch missing authors and categories from article page metadata" do
      json_article =
        ~s(<html><head><script type="application/ld+json">{"@type":"NewsArticle","author":[{"@type":"Person","name":"Jane Doe"}]}</script></head><body></body></html>)

      meta_article =
        ~s(<html><head><meta name="author" content="John Smith"><meta property="article:section" content="Société"></head><body></body></html>)

      Tesla.Mock.mock(fn
        %{url: @link} ->
          %Tesla.Env{
            status: 200,
            headers: [{"content-type", "application/rss+xml"}],
            body: File.read!(@rss_path)
          }

        %{url: "https://blog.example.local/email-dependencies"} ->
          %Tesla.Env{status: 200, headers: [{"content-type", "text/html"}], body: json_article}

        %{url: "https://blog.example.local/kept-by-guid"} ->
          %Tesla.Env{status: 200, headers: [{"content-type", "text/html"}], body: meta_article}

        _ ->
          %Tesla.Env{status: 404, body: ""}
      end)

      assert {:ok, preview} = RssImport.preview(@link)
      enriched = RssImport.add_details(preview)

      second =
        Enum.find(enriched.entries, &(&1.url == "https://blog.example.local/email-dependencies"))

      assert second.author == "Jane Doe"
      assert second.categories == ["Email"]

      third = Enum.find(enriched.entries, &(&1.url == "https://blog.example.local/kept-by-guid"))
      assert third.author == "John Smith"
      assert third.categories == ["Société"]

      assert Enum.find(
               enriched.entries,
               &(&1.url == "https://blog.example.local/script-dependencies")
             ).author ==
               "Jo Writer"
    end

    test "preview suggests a missing category from the nearest titled entry" do
      enriched =
        RssImport.add_details(%{
          entries: [
            %{
              title: "Elixir concurrency guide",
              url: nil,
              author: nil,
              categories: ["Technology"]
            },
            %{title: "Elixir concurrency tips", url: nil, author: nil, categories: []}
          ]
        })

      assert Enum.at(enriched.entries, 1).categories == ["Technology"]
    end

    test "staging a link requires a circle" do
      assert {:error, message} = RssImport.stage_link(@link)
      assert message =~ "circle"
    end
  end

  describe "claiming a pasted link" do
    test "an answer that is itself a feed claims its link outright" do
      assert RssImport.detect_link(@link, content_type: "application/rss+xml") == [{100, @link}]
      assert RssImport.detect_link(@link, content_type: "application/atom+xml") == [{100, @link}]
    end

    test "a page offers the feeds it declares, and nothing else" do
      other = "https://blog.example.local/atom.xml"

      unfurled = %{
        content_type: "text/html",
        feeds: [
          %{type: "application/rss+xml", href: @link},
          %{type: "application/atom+xml", href: other},
          %{type: "text/html", href: "https://blog.example.local/"}
        ]
      }

      assert RssImport.detect_link("https://blog.example.local/", unfurled) == [
               {90, @link},
               {90, other}
             ]
    end

    test "a page with no feeds claims nothing" do
      assert RssImport.detect_link("https://blog.example.local/", content_type: "text/html") ==
               []
    end
  end

  describe "materializing a staged feed" do
    test "one job is made per entry, named by the entry's link" do
      me = fake_user!()
      circle = circle!(me)
      staged = staged!(@rss_path, %{to_circles: [circle.id]})

      assert {:ok, %{jobs: jobs, skipped: []}} =
               RssImport.materialize(staged, [:items], current_user: me)

      assert Enum.all?(jobs, &(&1.op == "rss_post_import"))
      assert Enum.all?(jobs, &(&1.key == :items))
      assert Enum.map(jobs, & &1.identifiers) == Enum.map(@entry_urls, &[&1])
      assert Enum.map(jobs, & &1.args["n"]) == [1, 2, 3]
      assert Enum.all?(jobs, &(&1.args["dir"] == staged.dir))
      assert Enum.all?(jobs, &(&1.args["to_circles"] == [circle.id]))
      refute Enum.any?(jobs, &Map.has_key?(&1.args, "as_bot"))
    end

    test "include and exclude rules skip entries before jobs and report counts" do
      me = fake_user!()
      circle = circle!(me)

      staged =
        staged!(@rss_path, %{
          to_circles: [circle.id],
          filter: %{
            "rules" => [
              %{"action" => "include", "field" => "any", "value" => "dependencies"},
              %{"action" => "skip", "field" => "any", "value" => "email"}
            ]
          }
        })

      assert {:ok, %{jobs: jobs, skipped: skipped}} =
               RssImport.materialize(staged, [:items], current_user: me)

      assert Enum.map(jobs, & &1.identifiers) == [
               ["https://blog.example.local/script-dependencies"]
             ]

      assert Enum.any?(skipped, &(&1.reason =~ "1 entry skipped by exclude rules"))
      assert Enum.any?(skipped, &(&1.reason =~ "1 entry did not match include rules"))
    end

    test "category rules match parsed entry categories" do
      me = fake_user!()
      circle = circle!(me)

      staged =
        staged!(@rss_path, %{
          to_circles: [circle.id],
          filter: %{
            "rules" => [%{"action" => "include", "field" => "category", "value" => "email"}]
          }
        })

      assert {:ok, %{jobs: jobs}} = RssImport.materialize(staged, [:items], current_user: me)

      assert Enum.map(jobs, & &1.identifiers) == [
               ["https://blog.example.local/email-dependencies"]
             ]
    end

    test "without a filter, materializing uses the index without reading item files" do
      me = fake_user!()
      circle = circle!(me)
      staged = staged!(@rss_path, %{to_circles: [circle.id]})
      File.rm_rf!(Path.join(staged.dir, "items"))

      assert {:ok, %{jobs: jobs}} = RssImport.materialize(staged, [:items], current_user: me)
      assert length(jobs) == 3
    end

    test "string-keyed stage options carry the circle and filter" do
      me = fake_user!()
      circle = circle!(me)

      staged =
        staged!(@rss_path)
        |> Map.put("stage_options", %{
          "to_circles" => [circle.id],
          "filter" => %{
            "rules" => [%{"action" => "include", "field" => "title", "value" => "email"}]
          }
        })

      assert {:ok, %{jobs: jobs}} = RssImport.materialize(staged, [:items], current_user: me)

      assert Enum.map(jobs, & &1.identifiers) == [
               ["https://blog.example.local/email-dependencies"]
             ]
    end

    test "invalid filter rules are refused" do
      me = fake_user!()
      circle = circle!(me)

      staged =
        staged!(@rss_path, %{
          to_circles: [circle.id],
          filter: %{"rules" => [%{"action" => "include", "field" => "body", "value" => "x"}]}
        })

      assert {:error, :invalid_filter} = RssImport.materialize(staged, [:items], current_user: me)
    end

    test "a feed without one of the importer's circles is refused" do
      me = fake_user!()
      other = fake_user!()
      my_circle = circle!(me)
      other_circle = circle!(other)

      assert {:error, message} =
               RssImport.materialize(staged!(@rss_path), [:items], current_user: me)

      assert message =~ "circle"

      staged_foreign = staged!(@rss_path, %{to_circles: [other_circle.id]})

      assert {:error, message} =
               RssImport.materialize(staged_foreign, [:items], current_user: me)

      assert message =~ "circle"

      staged_mixed = staged!(@rss_path, %{to_circles: [my_circle.id, other_circle.id]})

      assert {:error, message} = RssImport.materialize(staged_mixed, [:items], current_user: me)
      assert message =~ "circle"

      staged_owned = staged!(@rss_path, %{to_circles: [my_circle.id]})
      assert {:error, message} = RssImport.materialize(staged_owned, [:items], [])
      assert message =~ "circle"
    end

    test "the item offers to publish as a bot, and ticking it makes each job say so" do
      me = fake_user!()
      circle = circle!(me)
      staged = staged!(@rss_path, %{to_circles: [circle.id]})

      assert [%{options: [%{key: :as_bot, default: false}]}] = staged.items

      assert {:ok, %{jobs: jobs}} =
               RssImport.materialize(staged, [:items], as_bot: true, current_user: me)

      assert Enum.all?(jobs, &(&1.args["as_bot"] == true))
      assert Enum.all?(jobs, &(&1.args["to_circles"] == [circle.id]))
    end
  end

  describe "importing a feed kept from its link" do
    test "its entries are published as #rss posts to the chosen circle, and the link is kept as the person's subscription" do
      serve(File.read!(@rss_path), "application/rss+xml")
      me = fake_user!()
      reader = fake_user!()
      outsider = fake_user!()
      circle = circle!(me)
      {:ok, _} = Circles.add_to_circles(reader, circle, skip_boundary_check: true)

      assert {:ok, staged} = Import.stage_link_or_detect(@link, :rss, to_circles: [circle.id])
      on_exit(fn -> File.rm_rf(staged.dir) end)

      assert {:ok, _job} = Import.queue_import(me, staged, [:items], ["keep_importing"])
      assert %{success: _, failure: 0} = Oban.drain_queue(queue: :import, with_recursion: true)

      # The default 1440-minute interval makes kept subscriptions refresh daily.
      assert sub = Subscriptions.get_by_link(me, @link)
      data = Subscriptions.data(sub)
      assert data["link"] == @link
      assert data["source"] == "rss"
      assert data["keys"] == ["items"]
      assert data["interval"] == 1440

      assert [%{"stage_options" => %{"to_circles" => [circle_id]}}] = Subscriptions.sources(sub)
      assert circle_id == circle.id
      assert is_binary(data["last_fetched"])
      assert Subscriptions.imported_count(sub) == 3
      assert [%{count: 3, link: @link, circle_id: circle_id}] = Feeds.list(me)

      # Canonical URLs preserve each entry's provenance and prevent duplicate imports.
      posts = Peered.list_by_canonical_uris(@entry_urls)
      assert Enum.map(posts, & &1.canonical_uri) |> Enum.sort() == Enum.sort(@entry_urls)

      # The circle recipient can read the posts; everyone else cannot.
      assert Enum.all?(posts, &Boundaries.can?(reader, :read, &1.id))
      refute Enum.any?(posts, &Boundaries.can?(outsider, :read, &1.id))
      refute Boundaries.can?(:guest, :read, hd(posts).id)

      first =
        Enum.find(posts, &(&1.canonical_uri == "https://blog.example.local/script-dependencies"))

      content = Repo.get!(PostContent, first.id)
      # Sanitising escapes stored titles, so verify both stored HTML and the text readers see.
      assert content.name == "Script Dependencies &amp; Third Parties"
      assert HtmlEntities.decode(content.name) == "Script Dependencies & Third Parties"
      assert content.html_body =~ "The body of the first post"
      assert content.html_body =~ ~s(href="https://blog.example.local/script-dependencies")
      assert content.html_body =~ "Read the full article"
      # `#rss` is what makes the post show in the `:rss` feed
      assert content.html_body =~ "#rss"
      assert count_tagged_rss() == 3

      # an ordinary post of the same author is not in the `:rss` feed
      assert {:ok, _} =
               Bonfire.Posts.publish(
                 current_user: me,
                 post_attrs: %{post_content: %{html_body: "<p>Not imported</p>"}},
                 boundary: "public"
               )

      %{edges: edges} =
        Bonfire.Social.FeedLoader.feed(:rss, current_user: me, paginate: [limit: 10])

      assert length(edges) == 3

      # staging the same feed again leaves out what came in the first time
      assert {:ok, staged_again} =
               Import.stage_link_or_detect(@link, :rss, to_circles: [circle.id])

      on_exit(fn -> File.rm_rf(staged_again.dir) end)

      assert {:ok, %{jobs: [], skipped: [%{reason: reason}]}} =
               RssImport.materialize(staged_again, [:items], current_user: me)

      assert reason =~ "3"
    end

    test "with the :as_bot option ticked, its entries are published by the RSS bot to the chosen circle, and the choice is kept" do
      serve(File.read!(@rss_path), "application/rss+xml")
      me = fake_user!()
      reader = fake_user!()
      outsider = fake_user!()
      circle = circle!(me)
      {:ok, _} = Circles.add_to_circles(reader, circle, skip_boundary_check: true)

      assert {:ok, staged} = Import.stage_link_or_detect(@link, :rss, to_circles: [circle.id])
      on_exit(fn -> File.rm_rf(staged.dir) end)

      assert {:ok, _job} = Import.queue_import(me, staged, [:items], ["keep_importing", "as_bot"])
      assert %{success: _, failure: 0} = Oban.drain_queue(queue: :import, with_recursion: true)

      assert bot = Bot.user()
      assert bot.id != me.id

      # Persisting authorship and the circle keeps later syncs consistent with the initial import.
      sub = Subscriptions.get_by_link(me, @link)

      assert [
               %{
                 "source" => "rss",
                 "options" => %{"as_bot" => true},
                 "stage_options" => %{"to_circles" => [circle_id]}
               }
             ] = Subscriptions.sources(sub)

      assert circle_id == circle.id
      assert is_binary(Subscriptions.data(sub)["last_fetched"])
      assert [%{count: 3, as_bot?: true, circle_id: circle_id}] = Feeds.list(me)

      posts = Peered.list_by_canonical_uris(@entry_urls)
      assert length(posts) == 3

      authors =
        Enum.map(posts, fn post ->
          Repo.one(from(c in Created, where: c.id == ^post.id, select: c.creator_id))
        end)

      assert Enum.uniq(authors) == [bot.id]

      # The bot is the author, so the subscriber also receives an explicit grant.
      assert Enum.all?(posts, &Boundaries.can?(me, :read, &1.id))
      assert Enum.all?(posts, &Boundaries.can?(reader, :read, &1.id))
      refute Enum.any?(posts, &Boundaries.can?(outsider, :read, &1.id))
      assert count_tagged_rss() == 3
    end

    test "a later sync still publishes to the saved circle" do
      serve(File.read!(@rss_path), "application/rss+xml")
      me = fake_user!()
      reader = fake_user!()
      outsider = fake_user!()
      circle = circle!(me)
      {:ok, _} = Circles.add_to_circles(reader, circle, skip_boundary_check: true)

      assert {:ok, staged} = Import.stage_link_or_detect(@link, :rss, to_circles: [circle.id])
      on_exit(fn -> File.rm_rf(staged.dir) end)

      assert {:ok, _job} = Import.queue_import(me, staged, [:items], ["keep_importing"])
      assert %{success: _, failure: 0} = Oban.drain_queue(queue: :import, with_recursion: true)
      assert sub = Subscriptions.get_by_link(me, @link)

      new_item = """
      <item>
        <title>After a sync</title>
        <link>https://blog.example.local/after-sync</link>
        <guid isPermaLink="true">https://blog.example.local/after-sync</guid>
        <description><![CDATA[<p>New after sync</p>]]></description>
        <pubDate>Thu, 18 Jan 2024 09:30:00 +0000</pubDate>
      </item>
      """

      feed = String.replace(File.read!(@rss_path), "</channel>", new_item <> "\n  </channel>")
      serve(feed, "application/rss+xml")

      assert {:ok, synced} = Subscriptions.sync(sub)
      on_exit(fn -> File.rm_rf(synced.dir) end)
      assert %{success: _, failure: 0} = Oban.drain_queue(queue: :import, with_recursion: true)

      assert [post] = Peered.list_by_canonical_uris(["https://blog.example.local/after-sync"])
      assert Boundaries.can?(reader, :read, post.id)
      refute Boundaries.can?(outsider, :read, post.id)
    end

    test "a subscription saved without a circle fails at sync and imports nothing" do
      serve(File.read!(@rss_path), "application/rss+xml")
      me = fake_user!()

      assert {:ok, sub} =
               Subscriptions.subscribe(me, %{
                 link: @link,
                 source: :rss,
                 keys: [:items],
                 options: %{as_bot: false}
               })

      assert {:error, message} = Subscriptions.sync(sub)
      assert message =~ "circle"
      assert Peered.list_by_canonical_uris(@entry_urls) == []
    end

    test "filtering rules persist and are reused on resubmission" do
      serve(File.read!(@rss_path), "application/rss+xml")
      me = fake_user!()
      circle = circle!(me)

      assert {:ok, staged} =
               Import.stage_link_or_detect(@link, :rss,
                 to_circles: [circle.id],
                 filter: %{
                   "rules" => [%{"action" => "include", "field" => "title", "value" => "Script"}]
                 }
               )

      on_exit(fn -> File.rm_rf(staged.dir) end)
      assert {:ok, _job} = Import.queue_import(me, staged, [:items], ["keep_importing"])
      assert %{success: _, failure: 0} = Oban.drain_queue(queue: :import, with_recursion: true)

      assert [%{canonical_uri: "https://blog.example.local/script-dependencies"}] =
               Peered.list_by_canonical_uris(@entry_urls)

      sub = Subscriptions.get_by_link(me, @link)

      assert [
               %{
                 "stage_options" => %{
                   "filter" => %{
                     "rules" => [
                       %{"action" => "include", "field" => "title", "value" => "Script"}
                     ]
                   }
                 }
               }
             ] = Subscriptions.sources(sub)

      assert {:ok, restaged} =
               Import.stage_link_or_detect(@link, :rss,
                 to_circles: [circle.id],
                 filter: %{
                   "rules" => [%{"action" => "include", "field" => "title", "value" => "Email"}]
                 }
               )

      on_exit(fn -> File.rm_rf(restaged.dir) end)
      assert {:ok, _job} = Import.queue_import(me, restaged, [:items], ["keep_importing"])
      assert %{success: _, failure: 0} = Oban.drain_queue(queue: :import, with_recursion: true)

      assert Peered.list_by_canonical_uris(@entry_urls)
             |> Enum.map(& &1.canonical_uri)
             |> Enum.sort() ==
               [
                 "https://blog.example.local/email-dependencies",
                 "https://blog.example.local/script-dependencies"
               ]

      assert [
               %{
                 "stage_options" => %{
                   "filter" => %{
                     "rules" => [
                       %{"action" => "include", "field" => "title", "value" => "Email"}
                     ]
                   }
                 }
               }
             ] = Subscriptions.sources(Subscriptions.get_by_link(me, @link))
    end

    test "a filter matching no entries creates no posts but keeps the subscription" do
      serve(File.read!(@rss_path), "application/rss+xml")
      me = fake_user!()
      circle = circle!(me)

      assert {:ok, staged} =
               Import.stage_link_or_detect(@link, :rss,
                 to_circles: [circle.id],
                 filter: %{
                   "rules" => [
                     %{"action" => "include", "field" => "any", "value" => "nothing matches this"}
                   ]
                 }
               )

      on_exit(fn -> File.rm_rf(staged.dir) end)
      assert {:ok, _job} = Import.queue_import(me, staged, [:items], ["keep_importing"])
      assert %{success: _, failure: 0} = Oban.drain_queue(queue: :import, with_recursion: true)
      assert Peered.list_by_canonical_uris(@entry_urls) == []

      assert [
               %{
                 "stage_options" => %{
                   "filter" => %{
                     "rules" => [
                       %{
                         "action" => "include",
                         "field" => "any",
                         "value" => "nothing matches this"
                       }
                     ]
                   }
                 }
               }
             ] = Subscriptions.sources(Subscriptions.get_by_link(me, @link))
    end

    test "invalid persisted filter rules fail closed on sync" do
      serve(File.read!(@rss_path), "application/rss+xml")
      me = fake_user!()
      circle = circle!(me)

      assert {:ok, sub} =
               Subscriptions.subscribe(me, %{
                 link: @link,
                 source: :rss,
                 keys: [:items],
                 options: %{as_bot: false},
                 stage_options: %{
                   "to_circles" => [circle.id],
                   "filter" => %{
                     "rules" => [%{"action" => "include", "field" => "body", "value" => "x"}]
                   }
                 }
               })

      assert {:ok, synced} = Subscriptions.sync(sub)
      on_exit(fn -> File.rm_rf(synced.dir) end)
      assert Peered.list_by_canonical_uris(@entry_urls) == []
      assert Subscriptions.get_by_link(me, @link)
    end
  end
end
