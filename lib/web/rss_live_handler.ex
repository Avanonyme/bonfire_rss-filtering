defmodule Bonfire.Rss.LiveHandler do
  @moduledoc """
  Handles the `:rss` feed header's subscribe form (`Bonfire.Rss.Web.RssSubscribeButtonLive`): stages the pasted feed with `Bonfire.Rss.Import` and queues its entries for import, kept up to date as a subscription of the person signed in.

  The event is namespaced (`"Bonfire.Rss:subscribe"`), which is what lets it pass the guest guard of `Bonfire.UI.Common.LiveHandlers`, so the person signed in is required here.
  """
  use Bonfire.UI.Common.Web, :live_handler

  alias Bonfire.Common.Import
  alias Bonfire.Rss.Feeds
  alias Bonfire.Rss.Filter
  alias Bonfire.Rss.Import, as: RssImport
  alias Bonfire.Social.Import.Subscriptions

  def handle_event("subscribe", %{"link" => link} = params, socket) do
    with %{} = user <- current_user_required!(socket),
         link when is_binary(link) <- String.trim(link || ""),
         true <- link != "" || {:error, l("Please paste the address of a feed")},
         {:ok, circle_id} <- chosen_circle_id(user, params),
         {:ok, rules} <- filter_rules(params),
         settings <- existing_settings(user, link),
         {:ok, staged} <-
           Import.stage_archive(
             :rss,
             {:url, link},
             [to_circles: [circle_id]] ++ Filter.stage_options(rules)
           ),
         {:ok, _job} <-
           Import.queue_import(
             user,
             staged,
             [:items],
             ticked_keys(params, settings),
             preserved_fields(settings),
             []
           ) do
      Bonfire.UI.Common.OpenModalLive.close()

      {:noreply,
       assign_flash(
         socket,
         :info,
         l("Fetching that feed, its posts will appear here shortly")
       )}
    else
      {:error, message} when is_binary(message) ->
        {:noreply, assign_flash(socket, :error, message)}

      other ->
        warn(other, "Could not subscribe to an RSS feed")

        {:noreply, assign_flash(socket, :error, l("Could not subscribe to that feed"))}
    end
  end

  def handle_event("update_feed", %{"id" => id} = params, socket) do
    with %{} = user <- current_user_required!(socket),
         {:ok, circle_id} <- chosen_circle_id(user, params),
         {:ok, rules} <- filter_rules(params),
         {:ok, interval} <- chosen_interval(params),
         {:ok, _updated} <-
           Feeds.update(user, id, circle_id, rules, params["as_bot"] == "true", interval) do
      Bonfire.UI.Common.OpenModalLive.close()

      {:noreply, assign_flash(socket, :info, l("Feed updated"))}
    else
      {:error, message} when is_binary(message) ->
        {:noreply, assign_flash(socket, :error, message)}

      other ->
        warn(other, "Could not update an RSS feed")
        {:noreply, assign_flash(socket, :error, l("Could not update that feed"))}
    end
  end

  def handle_event("delete_feed", %{"id" => id}, socket) do
    with %{} = user <- current_user_required!(socket),
         :ok <- Feeds.stop(user, id) do
      Bonfire.UI.Common.OpenModalLive.close()
      {:noreply, assign_flash(socket, :info, l("Feed removed"))}
    else
      {:error, message} when is_binary(message) ->
        {:noreply, assign_flash(socket, :error, message)}

      other ->
        warn(other, "Could not remove an RSS feed")
        {:noreply, assign_flash(socket, :error, l("Could not remove that feed"))}
    end
  end

  # The circle travels in the staged import's options, so later syncs keep the same boundary.
  defp chosen_circle_id(user, %{"circle_id" => id}) when is_binary(id) and id != "" do
    if id in RssImport.owned_circle_ids(user),
      do: {:ok, id},
      else: {:error, l("Choose one of your circles for this feed")}
  end

  defp chosen_circle_id(_user, _params), do: {:error, l("Choose a circle for this feed")}

  defp filter_rules(params) do
    with {:ok, rules} <- submitted_rules(params),
         {:ok, parsed} <- Filter.parse(%{"rules" => rules}) do
      {:ok, parsed}
    else
      {:error, reason} -> {:error, filter_error(reason)}
    end
  end

  defp submitted_rules(params) do
    actions = List.wrap(params["filter_actions"] || [])
    fields = List.wrap(params["filter_fields"] || [])
    values = List.wrap(params["filter_values"] || [])

    if length(actions) == length(fields) and length(fields) == length(values) do
      rules =
        Enum.zip([actions, fields, values])
        |> Enum.map(fn {action, field, value} ->
          %{"action" => action, "field" => field, "value" => value}
        end)

      {:ok, rules}
    else
      {:error, :invalid_filter}
    end
  end

  defp filter_error(:filter_too_large),
    do: l("Each filter field can be at most 4,000 bytes")

  defp filter_error(:too_many_phrases),
    do: l("Each filter field can have at most 50 phrases")

  defp filter_error(:too_many_rules),
    do: l("You can add at most 25 filter rules")

  defp filter_error(:phrase_too_large),
    do: l("Each rule phrase can be at most 1,000 bytes")

  defp filter_error(_reason), do: l("Those filter rules are not valid")

  # Resubmitting the same link keeps its interval and bot authorship while replacing circle and rules.
  defp existing_settings(user, link) do
    case Subscriptions.get_by_link(user, link) do
      nil ->
        %{as_bot?: false, interval: nil}

      subscription ->
        source =
          subscription
          |> Subscriptions.sources()
          |> Enum.find(&(&1["source"] == "rss"))

        %{
          as_bot?: match?(%{"as_bot" => true}, (source && source["options"]) || %{}),
          interval: Subscriptions.data(subscription)["interval"]
        }
    end
  end

  defp preserved_fields(%{interval: interval}) when is_integer(interval) and interval > 0,
    do: %{"interval" => Integer.to_string(interval)}

  defp preserved_fields(_settings), do: %{}

  defp chosen_interval(%{"interval" => interval}) do
    case Integer.parse(to_string(interval)) do
      {value, ""} when value > 0 -> {:ok, value}
      _ -> {:error, l("Choose how often to fetch this feed")}
    end
  end

  defp chosen_interval(_params), do: {:ok, nil}

  # Subscriptions always sync the feed; only bot authorship is opt-in.
  defp ticked_keys(params, settings) do
    bot? = params["as_bot"] == "true" or settings.as_bot?
    ["keep_importing"] ++ if(bot?, do: ["as_bot"], else: [])
  end
end
