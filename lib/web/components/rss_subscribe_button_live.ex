defmodule Bonfire.Rss.Web.RssSubscribeButtonLive do
  @moduledoc """
  The header button that opens the form to subscribe to an RSS or Atom feed, shown beside the feed's info button by the `:rss` feed preset (`assigns: page_header_aside:`).
  """
  use Bonfire.UI.Common.Web, :stateless_component

  alias Bonfire.Boundaries.Circles

  prop(id, :string, default: nil)

  @doc "Renders the subscribe button and its form modal."
  def render(assigns) do
    assigns
    |> assign(label: l("Add an RSS feed"), circles: circles(assigns))
    |> render_sface()
  end

  # FeedsLive loads these through LoadCurrentUserCircles; the stateless component never queries.
  defp circles(%{__context__: %{my_circles: circles}}) when is_list(circles) do
    Enum.map(circles, &{&1.id, Circles.circle_name(&1) || l("Untitled circle")})
  end

  defp circles(_assigns), do: []
end
