defmodule Bonfire.Rss.Import do
  @moduledoc """
  Integrates RSS and Atom feeds with Bonfire's importer, publishing their entries as posts tagged `#rss` so the `:rss` feed preset can list them.

  Entries are staged in separate files (`items/<n>.term`) with an index (`items_index.term`), so materialization and import jobs read only the entries they need.

  Limitations: the feed is read whole into memory; an entry already imported (found by its link) is not imported again, nor updated when the feed changes it; RSS `pubDate` (RFC 822) and Atom `published`/`updated` (ISO 8601) are the only date formats read; a feed that answers a web page's content type is still read as a feed if it parses as one.
  """
  @behaviour Bonfire.Common.ImportModule

  use Bonfire.Common.Localise
  use Bonfire.Common.Repo
  import Bonfire.Common.Utils, only: [maybe_apply: 4]

  alias Bonfire.Common.Config
  alias Bonfire.Common.Import
  alias Bonfire.Rss.Bot
  alias Bonfire.Rss.Feeds
  alias Bonfire.Rss.Filter

  @op "rss_post_import"
  @hashtag "rss"
  @feed_types ["application/rss+xml", "application/atom+xml"]
  # Keeps the persisted option atom loaded before sync resolves stage options.
  @filter_key :filter
  @stop_words ~w(the and for with from that this les des une dans pour sur aux est avec qui que pas par plus mais ses son leur leurs nos vos notre votre)

  @months %{
    "jan" => 1,
    "feb" => 2,
    "mar" => 3,
    "apr" => 4,
    "may" => 5,
    "jun" => 6,
    "jul" => 7,
    "aug" => 8,
    "sep" => 9,
    "oct" => 10,
    "nov" => 11,
    "dec" => 12
  }

  @zones %{
    "ut" => "+00:00",
    "gmt" => "+00:00",
    "est" => "-05:00",
    "edt" => "-04:00",
    "cst" => "-06:00",
    "cdt" => "-05:00",
    "mst" => "-07:00",
    "mdt" => "-06:00",
    "pst" => "-08:00",
    "pdt" => "-07:00"
  }

  @impl true
  def import_source, do: :rss

  @impl true
  def import_source_label, do: l("RSS or Atom feed")

  @impl true
  def import_ops, do: [@op]

  @impl true
  def import_op_label(@op), do: l("Feed item")
  def import_op_label(_), do: nil

  @impl true
  def import_op_phrase(@op), do: l("Importing feed item")
  def import_op_phrase(_), do: nil

  @doc """
  Claims a link whose answer is a feed (`application/rss+xml` or `application/atom+xml`, score 100), and a page that links feeds (`<link rel="alternate" type="application/rss+xml">`, 90 each).

  Limitations: a feed served as `text/xml` or `application/xml` is not claimed here (paste it with the type picked instead); only the feeds the page declares in its `<link rel="alternate">` tags are offered.
  """
  @impl true
  def detect_link(link, unfurled) do
    direct_links = if unfurled[:content_type] in @feed_types, do: [{100, link}], else: []

    declared_links =
      for %{type: type, href: href} <- List.wrap(unfurled[:feeds]),
          type in @feed_types,
          is_binary(href),
          href != "",
          do: {90, href}

    Enum.uniq_by(direct_links ++ declared_links, &elem(&1, 1))
  end

  @doc """
  Fetches the feed at `link` and stages it as one item `:items`, one job per entry. Requires a non-empty `to_circles:` option.

  Limitations: the feed is fetched here, so a slow feed holds up the caller for as long as it takes.
  """
  @impl true
  def stage_link(link, opts \\ []) when is_binary(link) do
    with {:ok, url} <- feed_url(link),
         :ok <- require_circles(opts),
         {:ok, body} <- fetch(url) do
      stage_body(body)
    end
  end

  # Stage options are replayed on sync, so requiring a circle here catches generic-picker and legacy-subscription requests before fetching.
  defp require_circles(opts) do
    case List.wrap(opts[:to_circles]) do
      [_ | _] = circle_ids ->
        if Enum.all?(circle_ids, &(is_binary(&1) and &1 != "")),
          do: :ok,
          else: circle_error()

      _ ->
        circle_error()
    end
  end

  @doc """
  Fetches a feed link and returns its title and up to 20 recent entries without staging or importing anything.
  """
  def preview(link) when is_binary(link) do
    with {:ok, url} <- feed_url(link),
         {:ok, body} <- fetch(url),
         {:ok, feed} <- parse(body) do
      entries =
        feed.entries
        |> Enum.filter(&importable?/1)
        |> Enum.take(20)
        |> Enum.map(fn entry ->
          %{
            title: entry[:title],
            url: entry[:url],
            author: entry[:author],
            categories: entry[:categories] || [],
            published_at: entry[:published_at]
          }
        end)
        |> infer_missing_categories()

      {:ok, %{title: feed[:title], entries: entries}}
    end
  end

  @doc """
  Fetches article pages for preview entries missing an author or category and extracts both from page metadata; entries still without a category borrow the nearest neighbor's category.
  """
  def add_details(%{entries: entries} = preview) when is_list(entries) do
    enriched =
      entries
      |> Task.async_stream(&details_for_preview_entry/1,
        max_concurrency: 4,
        timeout: 10_000,
        on_timeout: :kill_task
      )
      |> Enum.zip(entries)
      |> Enum.map(fn
        {{:ok, %{} = entry}, _original} -> entry
        {_, original} -> original
      end)
      |> infer_missing_categories()

    Map.put(preview, :entries, enriched)
  end

  defp details_for_preview_entry(%{url: url} = entry) when is_binary(url) and url != "" do
    missing_author? = not present_text?(entry[:author])
    missing_categories? = not present_categories?(entry[:categories])

    if missing_author? or missing_categories? do
      case article_details(url) do
        nil ->
          entry

        details ->
          entry
          |> put_missing_author(details.author, missing_author?)
          |> put_missing_categories(details.categories, missing_categories?)
      end
    else
      entry
    end
  end

  defp details_for_preview_entry(entry), do: entry

  defp put_missing_author(entry, author, true) when is_binary(author) and author != "",
    do: Map.put(entry, :author, author)

  defp put_missing_author(entry, _author, _missing?), do: entry

  defp put_missing_categories(entry, [_ | _] = categories, true),
    do: Map.put(entry, :categories, categories)

  defp put_missing_categories(entry, _categories, _missing?), do: entry

  defp article_details(url) do
    with {:ok, %{status: 200, body: body}} when is_binary(body) <-
           Bonfire.Common.HTTP.get(
             url,
             [{"accept", "text/html"}, {"user-agent", "Bonfire"}],
             follow_redirects: 5,
             max_body_bytes: 2_000_000,
             adapter: [recv_timeout: 5_000, connect_timeout: 3_000]
           ),
         {:ok, doc} <- Floki.parse_document(body) do
      json = json_ld_data(doc)

      %{
        author: author_from_json(json) || meta_author(doc),
        categories: article_categories(doc, json)
      }
    else
      _ -> nil
    end
  end

  defp json_ld_data(doc) do
    doc
    |> Floki.find("script[type='application/ld+json']")
    |> Enum.flat_map(fn script ->
      with text when is_binary(text) <- Floki.text(script, js: true),
           {:ok, data} <- Jason.decode(text) do
        List.wrap(data)
      else
        _ -> []
      end
    end)
  end

  defp author_from_json(data) when is_list(data), do: Enum.find_value(data, &author_from_json/1)

  defp author_from_json(%{"@graph" => graph}) when is_list(graph),
    do: Enum.find_value(graph, &author_from_json/1)

  defp author_from_json(%{"author" => author} = data) do
    if article_json?(data), do: author_name(author)
  end

  defp author_from_json(_), do: nil

  defp article_json?(%{"@type" => type}) do
    type in ["NewsArticle", "Article", "Reportage", "BlogPosting", "WebPage"] or
      (is_list(type) and Enum.any?(type, &(&1 in ["NewsArticle", "Article", "BlogPosting"])))
  end

  defp article_json?(%{"headline" => headline}) when is_binary(headline), do: true
  defp article_json?(_), do: false

  defp author_name(author) when is_binary(author), do: non_empty_author(author)
  defp author_name(%{"name" => name}) when is_binary(name), do: non_empty_author(name)
  defp author_name(list) when is_list(list), do: Enum.find_value(list, &author_name/1)
  defp author_name(_), do: nil

  defp non_empty_author(author) do
    case String.trim(author) do
      "" -> nil
      value -> if URI.parse(value).scheme in ["http", "https"], do: nil, else: value
    end
  end

  defp article_categories(doc, json) do
    case category_from_json(json) do
      nil -> meta_section_categories(doc)
      categories -> categories
    end
  end

  defp category_from_json(data) when is_list(data),
    do: Enum.find_value(data, &category_from_json/1)

  defp category_from_json(%{"@graph" => graph}) when is_list(graph),
    do: Enum.find_value(graph, &category_from_json/1)

  defp category_from_json(%{"articleSection" => section} = data) do
    if article_json?(data), do: present_section_names(section)
  end

  defp category_from_json(_), do: nil

  defp present_section_names(section) do
    case section_names(section) do
      [] -> nil
      names -> names
    end
  end

  defp section_names(section) when is_binary(section) do
    case section |> String.trim() |> non_empty() do
      nil -> []
      name -> [name]
    end
  end

  defp section_names(section) when is_list(section), do: Enum.flat_map(section, &section_names/1)
  defp section_names(%{"name" => name}), do: section_names(name)
  defp section_names(_), do: []

  defp meta_section_categories(doc) do
    doc
    |> Floki.find("meta")
    |> Enum.flat_map(fn tag ->
      names =
        Floki.attribute(tag, "name") ++
          Floki.attribute(tag, "property") ++ Floki.attribute(tag, "itemprop")

      if Enum.any?(names, &(&1 in ["article:section", "rc.section", "section"])),
        do: tag |> Floki.attribute("content") |> List.first() |> section_names(),
        else: []
    end)
    |> Enum.uniq_by(&String.downcase/1)
  end

  defp meta_author(doc) do
    doc
    |> Floki.find("meta")
    |> Enum.find_value(fn tag ->
      names =
        Floki.attribute(tag, "name") ++
          Floki.attribute(tag, "property") ++ Floki.attribute(tag, "itemprop")

      if Enum.any?(names, &(&1 in ["author", "article:author", "og:article:author"])),
        do: tag |> Floki.attribute("content") |> List.first() |> author_name()
    end)
  end

  defp infer_missing_categories(entries) do
    known = Enum.filter(entries, &present_categories?(&1[:categories]))

    if known == [] do
      entries
    else
      Enum.map(entries, &infer_category(&1, known))
    end
  end

  defp infer_category(entry, known) do
    if present_categories?(entry[:categories]) do
      entry
    else
      case nearest_category(entry, known) do
        nil -> entry
        category -> Map.put(entry, :categories, [category])
      end
    end
  end

  defp nearest_category(entry, known) do
    tokens = title_tokens(entry[:title])

    if MapSet.size(tokens) == 0 do
      nil
    else
      known
      |> Enum.map(fn candidate ->
        {similarity(tokens, title_tokens(candidate[:title])), candidate}
      end)
      |> Enum.max_by(&elem(&1, 0), fn -> nil end)
      |> case do
        {score, %{categories: [category | _]}} when score > 0 -> category
        _ -> nil
      end
    end
  end

  defp title_tokens(title) when is_binary(title) do
    title
    |> String.downcase()
    |> then(&Regex.scan(~r/[\p{L}\p{N}]+/u, &1, capture: :first))
    |> List.flatten()
    |> Enum.reject(&(String.length(&1) < 3 or &1 in @stop_words))
    |> MapSet.new()
  end

  defp title_tokens(_), do: MapSet.new()

  defp similarity(left, right) do
    union = MapSet.union(left, right) |> MapSet.size()

    if union == 0,
      do: 0.0,
      else: MapSet.intersection(left, right) |> MapSet.size() |> Kernel./(union)
  end

  defp present_text?(value) when is_binary(value), do: String.trim(value) != ""
  defp present_text?(_), do: false
  defp present_categories?(value) when is_list(value) and value != [], do: true
  defp present_categories?(_), do: false

  @doc """
  Parses the feed file at `path` and stages it as `stage_link/2` does.
  """
  @impl true
  def stage(path) when is_binary(path) do
    with {:ok, body} <- File.read(path), do: stage_body(body)
  end

  @doc """
  One job per staged entry, for the importer: `identifiers` are the entry's link, and each job's `n` says which staged entry it imports. `as_bot: true` in `opts` (the item's `:as_bot` option) makes each job's args carry `"as_bot" => true`, so its post is published by `Bonfire.Rss.Bot` instead of the importer. The circle chosen when the feed was staged (in `stage_options`) is checked against `opts[:current_user]` and carried in each job's `"to_circles"`; without one, materializing returns an error.

  Entries whose link was already imported are left out, and said so in `skipped`. Include/exclude rules in `stage_options[:filter]` are applied to the remaining entries before jobs are queued; invalid rules return an error.
  """
  @impl true
  def materialize(%{dir: dir} = staged, keys, opts) do
    if :items in keys do
      with {:ok, circle_ids} <- circles(staged, opts[:current_user]),
           {:ok, rules} <- filter_rules(staged) do
        index = read_index(dir)
        imported_urls = already_imported(index)
        {imported, entries} = Enum.split_with(index, &MapSet.member?(imported_urls, &1[:url]))
        as_bot? = opts[:as_bot] == true

        feed = staged[:link] || staged["link"]

        {jobs, excluded, not_included} =
          materialized_entries(dir, entries, rules, as_bot?, circle_ids, feed)

        jobs = touch_first_job(jobs)
        skipped = already_lines(length(imported)) ++ filter_skip_lines(excluded, not_included)

        {:ok, %{jobs: jobs, skipped: skipped}}
      end
    else
      {:ok, %{jobs: []}}
    end
  end

  @doc """
  Publishes one staged entry as a post of the importer (`opts[:current_user]`) — or of `Bonfire.Rss.Bot` when the job's args carry `"as_bot" => true` (the item's `:as_bot` option) — with `Bonfire.Posts.publish_imported/3`: backdated to the entry's date, its link kept as where it came from and linked at the end of the body, and `#rss` ending its body so the post is tagged `#rss`.

  Options (from the extension's config): `:sanitise` (see `Bonfire.Common.Text.maybe_sane_html/2`, here `:imported` unless configured).
  """
  @impl true
  def perform_import(@op, identifier, opts) do
    args = opts[:args] || %{}
    dir = args["dir"]

    with true <- Import.staged_dir?(dir) || {:error, :not_a_staged_dir},
         n when is_integer(n) <- args["n"] || {:error, :no_item},
         {:ok, circle_ids} <- circles_from_args(args),
         {:ok, binary} <- File.read(item_path(dir, n)),
         {:ok, author} <- author_for(args, opts) do
      entry = :erlang.binary_to_term(binary, [:safe])

      Bonfire.Posts.publish_imported(
        author,
        %{
          name: entry[:title],
          summary: entry[:summary],
          html_body: post_body(entry[:html], entry[:url]),
          published_at: entry[:published_at],
          canonical_url: entry[:url],
          uploaded_media: []
        },
        publish_opts(args, circle_ids, opts[:current_user])
      )
      |> case do
        {:ok, post} ->
          Feeds.save_imported_from(post, args["feed"], opts[:current_user])

          if args["touch_subscription"] == true,
            do: Feeds.touch_last_fetched(opts[:current_user], args["feed"])

          {:ok, post}

        other ->
          Import.handle_error(@op, identifier, other)
      end
    else
      {:error, _} = e -> e
      other -> error(other, "Could not import this feed item")
    end
  end

  defp author_for(%{"as_bot" => true}, _opts) do
    case Bot.user() do
      nil -> error(:no_bot, l("Could not publish as the bot"))
      bot -> {:ok, bot}
    end
  end

  defp author_for(_args, opts), do: {:ok, opts[:current_user]}

  defp job_args(dir, n, as_bot?, circle_ids, feed) do
    %{"dir" => dir, "n" => n, "to_circles" => circle_ids}
    |> maybe_put_arg("as_bot", as_bot? == true, true)
    |> maybe_put_arg("feed", is_binary(feed) and feed != "", feed)
  end

  defp maybe_put_arg(args, _key, false, _value), do: args
  defp maybe_put_arg(args, key, true, value), do: Map.put(args, key, value)

  defp circles(staged, %{id: _} = user) do
    circle_ids =
      staged
      |> import_options()
      |> stage_circles()

    owned = owned_circle_ids(user)

    if circle_ids != [] and Enum.all?(circle_ids, &(&1 in owned)),
      do: {:ok, circle_ids},
      else: circle_error()
  end

  defp circles(_staged, _user), do: circle_error()

  defp stage_circles(options) when is_map(options) do
    (options[:to_circles] || options["to_circles"])
    |> List.wrap()
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
  end

  defp stage_circles(_options), do: []

  @doc "The IDs of `user`'s own custom circles, which an RSS import may be addressed to."
  def owned_circle_ids(user) do
    user
    |> Bonfire.Boundaries.Circles.list_my_for_sidebar(exclude_built_ins: true)
    |> Enum.map(& &1.id)
  end

  defp circles_from_args(%{"to_circles" => ids}) when is_list(ids) do
    case ids |> Enum.filter(&(is_binary(&1) and &1 != "")) |> Enum.uniq() do
      [] -> circle_error()
      circle_ids -> {:ok, circle_ids}
    end
  end

  defp circles_from_args(_args), do: circle_error()

  defp circle_error, do: error(l("Choose one of your circles for this feed"))

  defp import_options(staged), do: staged[:stage_options] || staged["stage_options"] || %{}

  defp filter_rules(staged) do
    options = import_options(staged)
    Filter.parse(options[@filter_key] || options["filter"])
  end

  defp materialized_entries(dir, entries, %{rules: []}, as_bot?, circle_ids, feed) do
    {Enum.map(entries, &entry_job(dir, &1, as_bot?, circle_ids, feed)), 0, 0}
  end

  defp materialized_entries(dir, entries, rules, as_bot?, circle_ids, feed) do
    {jobs, excluded, not_included} =
      Enum.reduce(entries, {[], 0, 0}, fn entry, {jobs, excluded, not_included} ->
        case Filter.decision(rules, read_item(dir, entry.n)) do
          :import ->
            {[entry_job(dir, entry, as_bot?, circle_ids, feed) | jobs], excluded, not_included}

          {:skip, :excluded} ->
            {jobs, excluded + 1, not_included}

          {:skip, :not_included} ->
            {jobs, excluded, not_included + 1}
        end
      end)

    {Enum.reverse(jobs), excluded, not_included}
  end

  defp entry_job(dir, entry, as_bot?, circle_ids, feed) do
    %{
      key: :items,
      op: @op,
      identifiers: [entry[:url] || entry[:title] || "item #{entry.n}"],
      args: job_args(dir, entry.n, as_bot?, circle_ids, feed)
    }
  end

  defp touch_first_job([%{args: %{"feed" => feed} = args} = job | rest])
       when is_binary(feed) and feed != "" do
    [%{job | args: Map.put(args, "touch_subscription", true)} | rest]
  end

  defp touch_first_job(jobs), do: jobs

  defp read_item(dir, n) do
    case File.read(item_path(dir, n)) do
      {:ok, binary} -> :erlang.binary_to_term(binary, [:safe])
      _ -> %{}
    end
  end

  defp filter_skip_lines(excluded, not_included) do
    [excluded_line(excluded), not_included_line(not_included)]
    |> Enum.reject(&is_nil/1)
  end

  defp excluded_line(0), do: nil

  defp excluded_line(count) do
    %{
      key: l("Feed items"),
      reason:
        lp(
          "%{count} entry skipped by exclude rules",
          "%{count} entries skipped by exclude rules",
          count,
          count: count
        )
    }
  end

  defp not_included_line(0), do: nil

  defp not_included_line(count) do
    %{
      key: l("Feed items"),
      reason:
        lp(
          "%{count} entry did not match include rules",
          "%{count} entries did not match include rules",
          count,
          count: count
        )
    }
  end

  defp stage_body(body) do
    with {:ok, feed} <- parse(body),
         {:ok, dir} <- Import.make_staging_dir(),
         :ok <- File.mkdir_p(Path.join(dir, "items")) do
      {index, skipped} = stage_entries(feed.entries, dir)
      File.write!(index_path(dir), :erlang.term_to_binary(index))
      Import.enqueue_archive_cleanup(dir)

      {:ok,
       %{
         source: __MODULE__,
         dir: dir,
         items: [
           %{
             key: :items,
             label: l("Feed items"),
             count: length(index),
             importable?: index != [],
             reason: if(index == [], do: l("Nothing to import in it")),
             options: item_options(index)
           }
         ],
         summary: skipped_lines(skipped)
       }
       |> put_name(feed[:title])}
    end
  end

  defp stage_entries(entries, dir) do
    {index, skipped} =
      Enum.reduce(entries, {[], 0}, fn entry, {index, skipped} ->
        if importable?(entry) do
          n = length(index) + 1
          File.write!(item_path(dir, n), :erlang.term_to_binary(Map.put(entry, :n, n)))

          index_entry = entry |> Map.take([:url, :title]) |> Map.put(:n, n)

          {[index_entry | index], skipped}
        else
          {index, skipped + 1}
        end
      end)

    {Enum.reverse(index), skipped}
  end

  defp item_options([]), do: []

  defp item_options(_index),
    do: [%{key: :as_bot, label: l("Publish as a bot instead of you"), default: false}]

  defp put_name(staged, name) when is_binary(name) do
    case String.trim(name) do
      "" -> staged
      name -> Map.put(staged, :name, name)
    end
  end

  defp put_name(staged, _), do: staged

  defp importable?(entry),
    do:
      entry[:url] not in [nil, ""] or entry[:title] not in [nil, ""] or
        entry[:html] not in [nil, ""]

  defp feed_url(link) do
    case URI.parse(String.trim(link)) do
      %URI{scheme: scheme, host: host} = uri
      when scheme in ["http", "https"] and is_binary(host) ->
        {:ok, URI.to_string(uri)}

      _ ->
        error(:not_a_link, l("This is not a link to an RSS or Atom feed"))
    end
  end

  defp fetch(url) do
    with {:ok, %{status: 200, body: body}} when is_binary(body) <-
           Bonfire.Common.HTTP.get(url, [{"accept", accept_header()}, {"user-agent", "Bonfire"}],
             follow_redirects: 5
           ) do
      {:ok, body}
    else
      {:ok, %{status: status}} -> error(status, l("This feed could not be fetched"))
      {:error, reason} when is_binary(reason) -> error(reason)
      {:error, reason} -> error(reason, l("This feed could not be fetched"))
    end
  end

  defp accept_header,
    do: Enum.join(@feed_types, ", ") <> ", application/xml;q=0.9, text/xml;q=0.8, */*;q=0.5"

  defp parse(body) when is_binary(body) do
    doc = Floki.parse_document!(body)

    cond do
      Floki.find(doc, "item") != [] ->
        {:ok, %{title: title(doc), entries: entries(doc, "item")}}

      Floki.find(doc, "entry") != [] ->
        {:ok, %{title: title(doc), entries: entries(doc, "entry")}}

      feed_document?(doc) ->
        {:ok, %{title: title(doc), entries: []}}

      true ->
        error(:not_a_feed, l("This is not an RSS or Atom feed"))
    end
  rescue
    e -> error(e, l("This is not an RSS or Atom feed"))
  end

  defp feed_document?(doc) do
    doc
    |> List.wrap()
    |> Enum.any?(fn
      {tag, _attrs, _children} when is_binary(tag) -> tag in ["rss", "feed", "rdf:rdf"]
      _ -> false
    end)
  end

  defp title(doc) when is_list(doc) do
    plain_text(doc, ["channel > title", "feed > title"])
  end

  defp entries(doc, selector),
    do: doc |> Floki.find(selector) |> Enum.map(&entry(&1, selector))

  defp entry(node, "item") do
    %{
      title: plain_text(node, ["title"]),
      url: entry_url(first_text(node, ["link"]), first_text(node, ["guid"])),
      html: first_text(node, ["content|encoded", "description"]),
      summary: first_text(node, ["description"]),
      published_at: published_at(node, ["pubdate", "published", "updated"]),
      author: plain_text(node, ["dc|creator", "author"]),
      categories: categories(node)
    }
  end

  defp entry(node, "entry") do
    %{
      title: plain_text(node, ["title"]),
      url: atom_url(node),
      html: first_text(node, ["content", "summary"]),
      summary: first_text(node, ["summary"]),
      published_at: published_at(node, ["published", "updated"]),
      author: plain_text(node, ["author > name", "author"]),
      categories: categories(node)
    }
  end

  defp categories(node) do
    node
    |> Floki.find("category")
    |> Enum.flat_map(&category_values/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq_by(&String.downcase/1)
  end

  defp category_values(node) do
    attr_values =
      for attr <- ["term", "label"],
          value = node |> Floki.attribute(attr) |> List.first(),
          is_binary(value) and value != "",
          do: value

    text =
      case node |> Floki.text() do
        "" -> nil
        text -> text |> unmarshal_cdata() |> String.trim() |> non_empty()
      end

    case {attr_values, text} do
      {[], nil} -> []
      {[], text} -> [text]
      {values, nil} -> values
      {values, text} -> values ++ [text]
    end
  end

  # A non-URL GUID identifies an entry but cannot locate its source page.
  defp entry_url(link, _guid) when is_binary(link) and link != "", do: link

  defp entry_url(_link, guid) when is_binary(guid) do
    if String.starts_with?(guid, ["http://", "https://"]), do: guid
  end

  defp entry_url(_link, _guid), do: nil

  # Atom defines an omitted `rel` as `alternate`; other relations may not lead to the entry.
  defp atom_url(node) do
    node
    |> Floki.find("link")
    |> Enum.find_value(fn link ->
      href = link |> Floki.attribute("href") |> List.first()
      rel = link |> Floki.attribute("rel") |> List.first()

      if is_binary(href) and href != "" and rel in [nil, "", "alternate"], do: href
    end)
  end

  # Decode plain-text fields here because publishing escapes them again, which would turn `&amp;` into `&amp;amp;`.
  defp plain_text(node, selectors) do
    case first_text(node, selectors) do
      nil -> nil
      text -> HtmlEntities.decode(text)
    end
  end

  defp first_text(node, selectors) do
    Enum.find_value(selectors, fn selector ->
      case node |> Floki.find(selector) |> Floki.text() do
        "" -> nil
        text -> text |> unmarshal_cdata() |> String.trim() |> non_empty()
      end
    end)
  end

  # Floki preserves CDATA markers around plain text but not markup; strip them so titles are not published with markers.
  defp unmarshal_cdata(text) do
    text
    |> String.replace_prefix("<![CDATA[", "")
    |> String.replace_suffix("]]>", "")
  end

  defp non_empty(""), do: nil
  defp non_empty(text), do: text

  defp published_at(node, selectors) do
    node
    |> first_text(selectors)
    |> parse_date()
  end

  defp parse_date(nil), do: nil

  defp parse_date(text) when is_binary(text) do
    case String.trim(text) do
      "" -> nil
      text -> if text =~ ~r/^\d{4}-\d{2}-\d{2}/, do: iso_date(text), else: rfc822_date(text)
    end
  end

  defp parse_date(_), do: nil

  defp iso_date(text), do: Bonfire.Common.DatesTimes.to_date_time(text)

  # RFC 822 permits named zones and optional seconds, so normalize it before using the ISO 8601 date parser.
  defp rfc822_date(text) do
    with [_, day, month, year, hour, minute, second, zone] <-
           Regex.run(
             ~r/^(?:\w{3},\s*)?(\d{1,2})\s+(\w{3})\s+(\d{4})\s+(\d{1,2}):(\d{2})(?::(\d{2}))?\s+([+-]\d{4}|[A-Za-z]{1,5})?/,
             text
           ),
         month when is_integer(month) <- @months[String.downcase(month)],
         iso =
           "#{year}-#{pad(month)}-#{pad(String.to_integer(day))}T#{pad(String.to_integer(hour))}:#{minute}:#{or_default(second, "00")}#{iso_offset(zone)}" do
      iso_date(iso)
    else
      _ -> nil
    end
  end

  defp or_default(value, _default) when is_binary(value) and value != "", do: value
  defp or_default(_value, default), do: default

  defp iso_offset(zone) do
    case zone do
      <<sign::binary-size(1), _::binary>> = offset
      when sign in ["+", "-"] and byte_size(offset) == 5 ->
        String.slice(offset, 0, 3) <> ":" <> String.slice(offset, 3, 2)

      zone when is_binary(zone) ->
        @zones[String.downcase(zone)] || "Z"

      _ ->
        "Z"
    end
  end

  defp pad(n) when is_integer(n) and n < 10, do: "0#{n}"
  defp pad(n), do: to_string(n)

  defp read_index(dir) do
    case File.read(index_path(dir)) do
      {:ok, binary} -> :erlang.binary_to_term(binary, [:safe])
      _ -> []
    end
  end

  defp index_path(dir), do: Path.join(dir, "items_index.term")
  defp item_path(dir, n) when is_integer(n), do: Path.join([dir, "items", "#{n}.term"])

  # `publish_imported/3` stores entry links as canonical URIs, so matching them prevents duplicate imports.
  defp already_imported(index) do
    urls = for %{url: url} <- index, is_binary(url), do: url

    case maybe_apply(Bonfire.Federate.ActivityPub.Peered, :list_by_canonical_uris, [urls],
           fallback_return: []
         ) do
      list when is_list(list) -> MapSet.new(list, & &1.canonical_uri)
      _ -> MapSet.new()
    end
  end

  defp already_lines(0), do: []

  defp already_lines(count),
    do: [
      %{
        key: l("Feed items"),
        reason: lp("%{count} already imported", "%{count} already imported", count, count: count)
      }
    ]

  defp skipped_lines(0), do: []

  defp skipped_lines(count),
    do: [
      %{
        key: l("Feed items"),
        reason:
          lp("%{count} skipped, nothing to import", "%{count} skipped, nothing to import", count,
            count: count
          )
      }
    ]

  defp post_body(html, url) do
    [html, source_link(url), "<p>" <> "#" <> @hashtag <> "</p>"]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.join("\n")
  end

  defp source_link(url) when is_binary(url) and url != "",
    do:
      ~s(<p><a href=") <>
        HtmlEntities.encode(url) <>
        ~s(" target="_blank" rel="noopener noreferrer">) <>
        l("Read the full article") <> "</a></p>"

  defp source_link(_), do: nil

  defp publish_opts(args, circle_ids, user) do
    [
      sanitise: sanitise(),
      boundary: "private",
      to_circles: recipients(args, circle_ids, user)
    ]
  end

  # Imports are circle-only; when the bot is the author, the subscriber needs an explicit grant to see them.
  defp recipients(%{"as_bot" => true}, circle_ids, %{id: owner_id}) when is_binary(owner_id) do
    Enum.uniq([{owner_id, "participate"} | circle_recipients(circle_ids)])
  end

  defp recipients(_args, circle_ids, _user), do: circle_recipients(circle_ids)

  defp circle_recipients(circle_ids), do: Enum.map(circle_ids, &{&1, "participate"})

  defp sanitise do
    case Config.get([:bonfire_rss, :sanitise], :imported) do
      kind when kind in [:imported, :page, :unsafe, :strict] -> kind
      _ -> :imported
    end
  end
end
