defmodule Bonfire.Rss.Web.SubscribeTest do
  @moduledoc """
  Subscribing to a feed from the `:rss` feed's header (`Bonfire.Rss.Web.RssSubscribeButtonLive` and `Bonfire.Rss.LiveHandler`): the button opens a form, an address that is not a feed is refused with its reason, and a feed's address is staged, kept and imported (by the background import job).
  """
  use Bonfire.Rss.ConnCase, async: false

  import Ecto.Query

  import Bonfire.Posts.Fake, only: [fake_post!: 3]

  alias Bonfire.Boundaries.Circles
  alias Bonfire.Me.Auth.URIAuthToken
  alias Bonfire.Rss.Bot
  alias Bonfire.Rss.FeedExport
  alias Bonfire.Social.Import.Subscriptions

  @fixtures Path.expand("../fixtures", __DIR__)
  @rss_path Path.join(@fixtures, "feed_rss.xml")
  @link "https://feeds.example.local/rss.xml"

  @entry_urls [
    "https://blog.example.local/script-dependencies",
    "https://blog.example.local/email-dependencies",
    "https://blog.example.local/kept-by-guid"
  ]

  # Scope the selector to this modal because the feed header contains other modal buttons.
  @open_button "#rss-add-feed-modal button"
  @form "form[phx-submit='Bonfire.Rss:subscribe']"

  # Other addresses return 404 so tests cannot accidentally fetch unrelated content.
  defp serve(body, content_type) do
    Tesla.Mock.mock(fn
      %{url: @link} ->
        %Tesla.Env{status: 200, headers: [{"content-type", content_type}], body: body}

      _ ->
        %Tesla.Env{status: 404, body: ""}
    end)
  end

  defp submit(view, link, circle_id \\ nil, extra \\ %{}) do
    params =
      %{"link" => link}
      |> Map.merge(if circle_id, do: %{"circle_id" => circle_id}, else: %{})
      |> Map.merge(extra)

    view
    |> element(@open_button)
    |> render_click()

    view
    |> form(@form, params)
    |> render_submit()
  end

  defp submit_rules(view, link, circle_id, rules, extra \\ %{}) do
    params =
      %{
        "link" => link,
        "circle_id" => circle_id,
        "filter_actions" => Enum.map(rules, &elem(&1, 0)),
        "filter_fields" => Enum.map(rules, &elem(&1, 1)),
        "filter_values" => Enum.map(rules, &elem(&1, 2))
      }
      |> Map.merge(extra)

    render_submit(view, "Bonfire.Rss:subscribe", params)
  end

  # Feed content arrives asynchronously after mount, so assertions must wait for it.
  defp wait_for(view, text, tries \\ 50) do
    html = render(view)

    cond do
      String.contains?(html, text) ->
        html

      tries > 0 ->
        Process.sleep(100)
        wait_for(view, text, tries - 1)

      true ->
        flunk("the feed never listed #{inspect(text)}")
    end
  end

  setup do
    account = fake_account!()
    me = fake_user!(account)
    {:ok, circle} = Circles.create(me, %{named: %{name: "Feed readers"}})

    {:ok, me: me, circle: circle, account: account, conn: conn(user: me, account: account)}
  end

  test "the :rss feed's header offers the subscribe button beside the feed's info button", %{
    conn: conn
  } do
    {:ok, view, html} = live(conn, "/feed/rss")

    assert html =~ "External feeds"
    assert html =~ "Add an RSS feed"
    assert html =~ "About this feed"
    assert has_element?(view, "#rss-feed-menu_trigger")
    assert has_element?(view, "[data-role=rss_add_feed]")
    assert has_element?(view, "[data-role=rss_manage_feeds]")
    assert has_element?(view, "[data-role=rss_export_feeds]")
    assert has_element?(view, @open_button)
    assert html =~ ~s(iconify="ph:gear-six-duotone")
    assert html =~ ~s(iconify="ph:plus-circle-duotone")
    refute html =~ "⚙"
    refute html =~ "➕"
    refute html =~ "📤"
  end

  describe "exporting a circle's feed" do
    test "the export menu lists the person's circles with signed RSS and Atom links", %{
      conn: conn,
      circle: circle
    } do
      other = fake_user!()
      {:ok, foreign_circle} = Circles.create(other, %{named: %{name: "Foreign circle"}})

      {:ok, view, _html} = live(conn, "/feed/rss")
      view |> element("[data-role=rss_export_feeds]") |> render_click()
      html = render(view)

      assert html =~ "Export a circle"
      assert html =~ "Copy RSS URL"
      assert html =~ "Feed readers"
      assert has_element?(view, "[data-role=rss_export_circle][data-circle-id='#{circle.id}']")
      refute html =~ "Foreign circle"

      assert html =~ ~r{/rss/circles/#{circle.id}/feed\.rss\?token=}
      assert html =~ ~r{/rss/circles/#{circle.id}/feed\.atom\?token=}
      refute html =~ foreign_circle.id
      refute html =~ "rss_circle"
    end

    for format <- ["rss", "atom"] do
      test "the #{format} circle feed serves the circle's members' posts to a token, respecting boundaries",
           %{
             me: me,
             circle: circle
           } do
        member = fake_user!()
        other = fake_user!()
        {:ok, _} = Circles.add_to_circles(member, circle, skip_boundary_check: true)

        fake_post!(member, "public", %{
          post_content: %{name: "Member post", html_body: "A post from a circle member"}
        })

        fake_post!(other, "public", %{
          post_content: %{name: "Other post", html_body: "A post from someone outside the circle"}
        })

        fake_post!(member, "private", %{
          post_content: %{name: "Private post", html_body: "A private post the owner cannot read"}
        })

        [rss_path, atom_path] = FeedExport.feed_paths(circle.id, me)
        path = if unquote(format) == "rss", do: rss_path, else: atom_path

        conn = conn() |> get(path)
        assert conn.status == 200
        assert [content_type] = get_resp_header(conn, "content-type")
        assert content_type =~ "application/#{unquote(format)}+xml"

        body = response(conn, 200)
        assert body =~ "<title>Feed readers</title>"
        assert body =~ "A post from a circle member"
        assert body =~ "/rss/circles/#{circle.id}/feed.#{unquote(format)}"
        refute body =~ "A post from someone outside the circle"
        refute body =~ "A private post the owner cannot read"
      end
    end

    test "only the circle's owner can fetch it, whether by session or token", %{
      me: me,
      account: account,
      circle: circle
    } do
      other_account = fake_account!()
      other = fake_user!(other_account)
      path = "/rss/circles/#{circle.id}/feed.rss"

      assert_not_found(fn -> get(conn(), path) end)
      assert_not_found(fn -> get(conn(), path <> "?token=garbage") end)
      assert_not_found(fn -> get(conn(user: other, account: other_account), path) end)

      assert_not_found(fn ->
        get(
          conn(),
          path <> "?token=" <> URIAuthToken.sign(other, "rss_circle", circle.id)
        )
      end)

      assert conn(user: me, account: account) |> get(path) |> response(200) =~ "Feed readers"
    end

    test "a token is scoped to its circle and ends when subscription links are reset", %{
      me: me,
      circle: circle
    } do
      {:ok, other_circle} = Circles.create(me, %{named: %{name: "Another circle"}})
      [rss_path, _atom_path] = FeedExport.feed_paths(circle.id, me)

      token =
        URI.parse(rss_path) |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("token")

      other_path = "/rss/circles/#{other_circle.id}/feed.rss?token=#{token}"

      assert conn() |> get(rss_path) |> response(200) =~ "Feed readers"
      assert_not_found(fn -> get(conn(), other_path) end)

      assert {:ok, _} = URIAuthToken.rotate_all(me)
      assert_not_found(fn -> get(conn(), rss_path) end)

      assert conn() |> get(hd(FeedExport.feed_paths(circle.id, me))) |> response(200) =~
               "Feed readers"
    end
  end

  defp assert_not_found(fun) do
    assert error = assert_raise(Bonfire.Fail, fun)
    assert Plug.Exception.status(error) == 404
  end

  test "the bot option in the form publishes the feed's posts as the bot, not as the person", %{
    conn: conn,
    me: me,
    circle: circle
  } do
    serve(File.read!(@rss_path), "application/rss+xml")
    {:ok, view, _html} = live(conn, "/feed/rss")

    view |> element(@open_button) |> render_click()

    assert view
           |> form(@form, %{"link" => @link, "as_bot" => "true", "circle_id" => circle.id})
           |> render_submit() =~ "Fetching that feed"

    assert %{success: _, failure: 0} = Oban.drain_queue(queue: :import, with_recursion: true)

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

    assert bot = Bot.user()
    assert bot.id != me.id

    assert [peered] =
             Bonfire.Federate.ActivityPub.Peered.list_by_canonical_uris([
               "https://blog.example.local/script-dependencies"
             ])

    creator_id =
      Bonfire.Common.Repo.one(
        from(c in Bonfire.Data.Social.Created, where: c.id == ^peered.id, select: c.creator_id)
      )

    assert creator_id == bot.id
    assert Bonfire.Boundaries.can?(me, :read, peered.id)
  end

  test "a feed's address needs one of the person's own circles", %{conn: conn, me: me} do
    serve(File.read!(@rss_path), "application/rss+xml")
    {:ok, view, _html} = live(conn, "/feed/rss")

    assert submit(view, @link) =~ "Choose a circle"
    assert Subscriptions.list(me) == []

    other = fake_user!()
    {:ok, other_circle} = Circles.create(other, %{named: %{name: "Not mine"}})
    {:ok, view2, _html} = live(conn, "/feed/rss")

    # Bypass the select's own options to mimic a submitted foreign circle id.
    assert render_submit(view2, "Bonfire.Rss:subscribe", %{
             "link" => @link,
             "circle_id" => other_circle.id
           }) =~ "Choose one of your circles"

    assert Subscriptions.list(me) == []
  end

  test "filter rules from the generator are stored and applied", %{
    conn: conn,
    me: me,
    circle: circle
  } do
    serve(File.read!(@rss_path), "application/rss+xml")
    {:ok, view, _html} = live(conn, "/feed/rss")

    view |> element(@open_button) |> render_click()
    html = render(view)
    assert html =~ "Filter rules"
    assert html =~ "Add rule"
    assert html =~ "Category"

    assert submit_rules(view, @link, circle.id, [{"include", "category", "Science"}]) =~
             "Fetching that feed"

    assert %{success: _, failure: 0} = Oban.drain_queue(queue: :import, with_recursion: true)

    assert [%{canonical_uri: "https://blog.example.local/script-dependencies"}] =
             Bonfire.Federate.ActivityPub.Peered.list_by_canonical_uris(@entry_urls)

    assert [
             %{
               "stage_options" => %{
                 "filter" => %{
                   "rules" => [
                     %{"action" => "include", "field" => "category", "value" => "Science"}
                   ]
                 }
               }
             }
           ] = Subscriptions.sources(Subscriptions.get_by_link(me, @link))
  end

  test "oversized rule phrase is refused before staging", %{
    conn: conn,
    me: me,
    circle: circle
  } do
    serve(File.read!(@rss_path), "application/rss+xml")
    {:ok, view, _html} = live(conn, "/feed/rss")

    html =
      submit_rules(view, @link, circle.id, [
        {"skip", "title", String.duplicate("x", 1_001)}
      ])

    assert html =~ "at most 1,000 bytes"
    assert Subscriptions.list(me) == []
  end

  test "resubmitting a feed preserves its interval and bot setting", %{
    conn: conn,
    me: me,
    circle: circle
  } do
    serve(File.read!(@rss_path), "application/rss+xml")
    {:ok, view, _html} = live(conn, "/feed/rss")

    assert submit_rules(
             view,
             @link,
             circle.id,
             [{"include", "title", "Script"}],
             %{"as_bot" => "true"}
           ) =~ "Fetching that feed"

    assert %{success: _, failure: 0} = Oban.drain_queue(queue: :import, with_recursion: true)
    sub = Subscriptions.get_by_link(me, @link)
    assert {:ok, _} = Subscriptions.set_interval(sub, 60)

    {:ok, view2, _html} = live(conn, "/feed/rss")

    assert submit_rules(view2, @link, circle.id, [{"include", "title", "Email"}]) =~
             "Fetching that feed"

    assert %{success: _, failure: 0} = Oban.drain_queue(queue: :import, with_recursion: true)

    updated = Subscriptions.get_by_link(me, @link)
    assert Subscriptions.data(updated)["interval"] == 60

    assert [
             %{
               "options" => %{"as_bot" => true},
               "stage_options" => %{
                 "filter" => %{
                   "rules" => [
                     %{"action" => "include", "field" => "title", "value" => "Email"}
                   ]
                 }
               }
             }
           ] = Subscriptions.sources(updated)

    assert Bonfire.Federate.ActivityPub.Peered.list_by_canonical_uris(@entry_urls)
           |> Enum.map(& &1.canonical_uri)
           |> Enum.sort() ==
             [
               "https://blog.example.local/email-dependencies",
               "https://blog.example.local/script-dependencies"
             ]
  end

  test "an address that is not a feed is refused with its reason, and nothing is kept", %{
    conn: conn,
    me: me,
    circle: circle
  } do
    serve(File.read!(@rss_path), "application/rss+xml")
    {:ok, view, _html} = live(conn, "/feed/rss")

    html = submit(view, "https://pages.example.local/page", circle.id)

    assert html =~ "This feed could not be fetched"
    assert Subscriptions.list(me) == []
  end

  test "the manager lists imported feeds and edits or removes them", %{
    conn: conn,
    me: me,
    circle: circle
  } do
    serve(File.read!(@rss_path), "application/rss+xml")
    {:ok, view, _html} = live(conn, "/feed/rss")

    assert submit(view, @link, circle.id) =~ "Fetching that feed"
    assert %{success: _, failure: 0} = Oban.drain_queue(queue: :import, with_recursion: true)
    sub = Subscriptions.get_by_link(me, @link)

    {:ok, view2, _html} = live(conn, "/feed/rss")
    view2 |> element("[data-role=rss_manage_feeds]") |> render_click()
    html = render(view2)
    assert html =~ "Example"
    assert html =~ "3 items imported"
    refute html =~ "0 items imported"
    assert has_element?(view2, "[data-role=rss_feed] button[aria-label='Edit feed']")
    assert html =~ "Fetch authors"

    preview_button =
      view2
      |> element("button[phx-click='preview'][phx-value-id='#{sub.id}']")

    render_click(preview_button)
    preview_html = render(view2)
    assert preview_html =~ "Script Dependencies"
    assert preview_html =~ "Technology"
    assert preview_html =~ "+ Category: Technology"
    refute preview_html =~ "+ Category rule"
    assert preview_html =~ ~s(data-rule-builder="rss-edit-rules-#{sub.id}")

    sync_button = element(view2, "button[phx-click='sync'][phx-value-id='#{sub.id}']")
    assert render_click(sync_button) =~ "Sync queued"

    {:ok, other_circle} = Circles.create(me, %{named: %{name: "Other circle"}})

    assert render_submit(view2, "Bonfire.Rss:update_feed", %{
             "id" => sub.id,
             "circle_id" => other_circle.id,
             "as_bot" => "true",
             "interval" => "60",
             "filter_actions" => ["include"],
             "filter_fields" => ["category"],
             "filter_values" => ["Science"]
           }) =~ "Feed updated"

    updated = Subscriptions.get_by_link(me, @link)
    assert Subscriptions.data(updated)["interval"] == 60

    assert [
             %{
               "options" => %{"as_bot" => true},
               "stage_options" => %{
                 "to_circles" => [circle_id],
                 "filter" => %{
                   "rules" => [
                     %{"action" => "include", "field" => "category", "value" => "Science"}
                   ]
                 }
               }
             }
           ] = Subscriptions.sources(updated)

    assert circle_id == other_circle.id
    render_submit(view2, "Bonfire.Rss:delete_feed", %{"id" => sub.id})
    assert Subscriptions.get_by_link(me, @link) == nil
  end

  test "fetching authors from a preview also reads article categories", %{
    conn: conn,
    me: me,
    circle: circle
  } do
    article =
      ~s(<html><head><script type="application/ld+json">{"@type":"NewsArticle","author":{"@type":"Person","name":"Jane Doe"},"articleSection":"Société"}</script></head></html>)

    Tesla.Mock.mock(fn
      %{url: @link} ->
        %Tesla.Env{
          status: 200,
          headers: [{"content-type", "application/rss+xml"}],
          body: File.read!(@rss_path)
        }

      %{url: url} when url in @entry_urls ->
        %Tesla.Env{status: 200, headers: [{"content-type", "text/html"}], body: article}

      _ ->
        %Tesla.Env{status: 404, body: ""}
    end)

    {:ok, view, _html} = live(conn, "/feed/rss")
    assert submit(view, @link, circle.id) =~ "Fetching that feed"
    assert %{success: _, failure: 0} = Oban.drain_queue(queue: :import, with_recursion: true)
    sub = Subscriptions.get_by_link(me, @link)

    {:ok, view2, _html} = live(conn, "/feed/rss")
    view2 |> element("[data-role=rss_manage_feeds]") |> render_click()

    view2
    |> element("button[phx-click='preview'][phx-value-id='#{sub.id}']")
    |> render_click()

    preview_html = render(view2)
    refute preview_html =~ "Jane Doe"
    refute preview_html =~ "Société"

    fetch_html =
      view2
      |> element("button[phx-click='fetch_authors'][phx-value-id='#{sub.id}']")
      |> render_click()

    assert fetch_html =~ "Jane Doe"
    assert fetch_html =~ "Société"
    assert fetch_html =~ "+ Category: Société"
    refute fetch_html =~ ~s(data-field="category" data-value="")
  end

  test "a feed's address is kept as the person's subscription, and its entries show in the :rss feed",
       %{
         conn: conn,
         me: me,
         circle: circle
       } do
    serve(File.read!(@rss_path), "application/rss+xml")
    {:ok, view, _html} = live(conn, "/feed/rss")

    assert submit(view, @link, circle.id) =~ "Fetching that feed"

    assert %{success: _, failure: 0} = Oban.drain_queue(queue: :import, with_recursion: true)

    assert sub = Subscriptions.get_by_link(me, @link)
    assert Subscriptions.data(sub)["link"] == @link

    assert [%{"stage_options" => %{"to_circles" => [circle_id]}}] = Subscriptions.sources(sub)
    assert circle_id == circle.id

    {:ok, view2, _html} = live(conn, "/feed/rss")
    html = wait_for(view2, "Kept by its guid")
    assert html =~ "Kept by its guid"
  end
end
