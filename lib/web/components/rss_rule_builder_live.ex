defmodule Bonfire.Rss.Web.RssRuleBuilderLive do
  @moduledoc """
  Alpine-backed filter rule generator used by the add and edit feed modals.
  """
  use Bonfire.UI.Common.Web, :stateless_component

  prop(id, :string, default: nil)
  prop(rules, :list, default: [])

  @doc "Renders the rule generator initialized with `rules`."
  def render(assigns) do
    assigns
    |> assign(rules_json: rules_json(assigns.rules))
    |> render_sface()
  end

  defp rules_json(rules) do
    rules
    |> Enum.map(fn rule ->
      %{
        "action" => rule_value(rule, :action, "skip"),
        "field" => rule_value(rule, :field, "any"),
        "value" => rule_value(rule, :value, "")
      }
    end)
    |> Jason.encode!()
  end

  defp rule_value(rule, key, default) do
    value = Map.get(rule, key) || Map.get(rule, Atom.to_string(key)) || default
    to_string(value)
  end
end
