defmodule Bonfire.Rss.Web.Routes do
  @moduledoc """
  Routes for exporting a circle's feed, discovered by `Bonfire.UI.Common.RoutesModule`.
  """
  @behaviour Bonfire.UI.Common.RoutesModule

  defmacro __using__(_) do
    quote do
      # a circle feed is fetched by feed readers without a cookie: the token names its circle (`circle_id`) and must be signed for that circle
      pipeline :load_current_user_or_rss_circle_token do
        plug(Bonfire.UI.Me.Plugs.LoadCurrentUserFromURIAuthToken,
          feed: Bonfire.Rss.FeedExport.token_name(),
          scope_param: "circle_id"
        )

        plug(Bonfire.UI.Common.CacheControlPlug)
      end

      scope "/rss", Bonfire.Rss.Web do
        pipe_through([:browser_guest, :load_current_user_or_rss_circle_token])

        get("/circles/:circle_id/feed.:format", ExportFeedController, :feed)
      end
    end
  end
end
