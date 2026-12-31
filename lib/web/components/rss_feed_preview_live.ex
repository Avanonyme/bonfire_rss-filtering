defmodule Bonfire.Rss.Web.RssFeedPreviewLive do
  @moduledoc """
  Renders a fetched feed sample with quick buttons that append editable filter rules to a rule builder.
  """
  use Bonfire.UI.Common.Web, :stateless_component

  prop(preview, :map, required: true)
  prop(rule_builder, :string, required: true)

  @doc "Renders the preview entries and quick rule buttons."
  def render(assigns), do: render_sface(assigns)
end
