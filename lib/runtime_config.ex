defmodule Bonfire.Rss.RuntimeConfig do
  @moduledoc """
  Connects feed imports to Bonfire's social feed and exposes environment-based controls for where and how imported HTML is published.
  """

  use Bonfire.Common.Localise

  @behaviour Bonfire.Common.ConfigModule
  def config_module, do: true

  @doc """
  Sets runtime configuration for the extension, and declares the `:rss` feed preset: the posts this extension imports (tagged `#rss`) in the feed, and in its header the button that subscribes to a feed (`Bonfire.Rss.Web.RssSubscribeButtonLive`).

  The preset is a plain map rather than a `%Bonfire.Social.FeedFilters{}` struct, so nothing in `bonfire_social` names this extension or runs this code: the feed loader casts and validates the map (see `docs/building/HOWTO_add_feed_preset.md`).
  """
  def config do
    import Config

    config :bonfire_rss,
      # Feed HTML is untrusted; only modes supported by `Bonfire.Common.Text.maybe_sane_html/2` are accepted.
      sanitise: sanitise(System.get_env("BONFIRE_RSS_SANITISE"))

    config :bonfire_social, Bonfire.Social.Feeds,
      feed_presets: [
        rss: %{
          name: l("External feeds"),
          built_in: true,
          description: l("Posts imported from external RSS and Atom feeds"),
          filters: %{
            # Must match `@hashtag` in `Bonfire.Rss.Import` so imported posts appear in this feed.
            tags: ["rss"],
            # Imported posts form an archive, not a timeline, so the default 30-day cutoff would hide older entries.
            time_limit: 0,
            exclude_activity_types: [:like, :vote, :follow, :request]
          },
          exclude_from_nav: false,
          icon: "ph:rss-duotone",
          assigns: [
            page: "rss",
            page_title: l("External feeds"),
            feedback_title: l("Nothing imported yet"),
            feedback_message: l("Add an RSS or Atom feed to see its posts here."),
            enable_marker: true,
            page_header_aside: [
              {Bonfire.Rss.Web.RssMyFeedsButtonLive, []},
              {Bonfire.Rss.Web.RssSubscribeButtonLive, []}
            ]
          ]
        }
      ]
  end

  defp sanitise("strict"), do: :strict
  defp sanitise("page"), do: :page
  defp sanitise("unsafe"), do: :unsafe
  defp sanitise(_), do: :imported
end
