defmodule Bonfire.Rss.Web.ExportFeedView do
  @moduledoc """
  Renders the RSS and Atom wrappers for an exported circle feed, delegating each entry to the core feed entry templates.
  """
  use Bonfire.UI.Common.Web, {:view, root: "lib/web/templates", namespace: Bonfire.Rss.Web}

  # Applied through `apply/3`: core's UI extension is not a dependency of this one, so a direct call warns when this extension compiles on its own.
  def prepare_activity(activity, opts) do
    apply(Bonfire.UI.Social.FeedView, :prepare_activity, [activity, opts])
  end

  def most_recent_update(activities) do
    apply(Bonfire.UI.Social.FeedView, :most_recent_update, [activities])
  end
end
