defmodule Bonfire.Rss.Web.RssSubscribeButtonLive do
  @moduledoc """
  The RSS header menu: adds a feed or opens the manager for the person's RSS feeds.
  """
  use Bonfire.UI.Common.Web, :stateless_component

  alias Bonfire.Boundaries.Circles
  alias Bonfire.Rss.FeedExport
  alias Bonfire.Rss.Feeds

  prop(id, :string, default: nil)

  @intervals [15, 60, 360, 720, 1440, 10080]

  @doc "Renders the RSS menu with add/manage modals."
  def render(assigns) do
    circles = circles(assigns)
    user = current_user(assigns)

    assigns
    |> assign(
      label: l("RSS feeds"),
      circles: circles,
      feeds: feeds(assigns),
      export_feeds: export_feeds(circles, user),
      signed_in?: match?(%{id: _}, user)
    )
    |> render_sface()
  end

  @doc "The choices of how often a feed is fetched, as `{minutes, label}`."
  def interval_options(current) do
    options = Enum.map(@intervals, fn minutes -> {minutes, interval_label(minutes)} end)

    if current in @intervals or not is_integer(current),
      do: options,
      else: [{current, l("%{count} minutes", count: current)} | options]
  end

  @doc "The manager row status: fetch time (or imported fallback) and imported count."
  def feed_status(%{last_fetched: iso} = feed) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, at, _} -> l("Last fetched %{time}", time: Calendar.strftime(at, "%Y-%m-%d %H:%M UTC"))
      _ -> fetch_fallback(feed)
    end
    |> Kernel.<>(" · " <> count_text(feed.count))
  end

  def feed_status(feed), do: fetch_fallback(feed) <> " · " <> count_text(feed.count)

  defp fetch_fallback(%{count: count}) when is_integer(count) and count > 0,
    do: l("Imported; waiting for next sync")

  defp fetch_fallback(_feed), do: l("Not fetched yet")

  defp count_text(count) when is_integer(count) and count > 0,
    do: lp("%{count} item imported", "%{count} items imported", count, count: count)

  defp count_text(_), do: l("0 items imported")

  defp interval_label(15), do: l("15 minutes")
  defp interval_label(60), do: l("1 hour")
  defp interval_label(360), do: l("6 hours")
  defp interval_label(720), do: l("12 hours")
  defp interval_label(1440), do: l("Daily")
  defp interval_label(10080), do: l("Weekly")
  defp interval_label(minutes), do: l("%{count} minutes", count: minutes)

  defp circles(%{__context__: %{my_circles: circles}}) when is_list(circles) do
    Enum.map(circles, &{&1.id, Circles.circle_name(&1) || l("Untitled circle")})
  end

  defp circles(_assigns), do: []

  defp feeds(assigns) do
    case current_user(assigns) do
      %{id: _} = user -> Feeds.list(user)
      _ -> []
    end
  end

  defp export_feeds(circles, %{id: _} = user) do
    Enum.map(circles, fn {circle_id, name} ->
      [rss, atom] = FeedExport.feed_paths(circle_id, user)
      %{id: circle_id, name: name, rss: rss, atom: atom}
    end)
  end

  defp export_feeds(_circles, _user), do: []
end
