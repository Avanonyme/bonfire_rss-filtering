defmodule Bonfire.Rss.Web.RssFeedPreviewButtonLive do
  @moduledoc """
  Stateful preview/sync controls shown inside a feed modal. Handles its own events so preview titles and sync status update inside the already-open modal.
  """
  use Bonfire.UI.Common.Web, :stateful_component

  alias Bonfire.Rss.Feeds

  prop(feed_id, :string, default: nil)
  prop(rule_builder, :string, required: true)

  data preview, :any, default: nil
  data sync_status, :any, default: nil

  @impl true
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:preview, fn -> nil end)
     |> assign_new(:sync_status, fn -> nil end)}
  end

  @doc "Renders preview/sync controls and fetched entries."
  def render(assigns), do: render_sface(assigns)

  @impl true
  def handle_event("preview", %{"id" => id}, socket) when is_binary(id) do
    with %{id: _} = user <- current_user(socket),
         %{} = subscription <- Feeds.get(user, id) do
      {:noreply, assign(socket, :preview, preview_state(Feeds.preview(subscription)))}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("fetch_authors", %{"id" => id}, socket) when is_binary(id) do
    with %{id: _} = user <- current_user(socket),
         %{} = subscription <- Feeds.get(user, id) do
      preview =
        socket.assigns.preview
        |> ensure_preview(fn -> Feeds.preview(subscription) end)
        |> enrich_details()

      {:noreply, assign(socket, :preview, preview)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("fetch_authors", params, socket) do
    link = params |> Map.get("link", "") |> to_string() |> String.trim()

    preview =
      with %{id: _} <- current_user(socket),
           {:ok, base} <- ensure_link_preview(socket.assigns.preview, link) do
        preview_state({:ok, Bonfire.Rss.Import.add_details(base)})
      else
        {:error, message} -> preview_state({:error, message})
        _ -> preview_state({:error, l("Could not fetch that feed")})
      end

    {:noreply, assign(socket, :preview, preview)}
  end

  def handle_event("preview", params, socket) do
    link = params |> Map.get("link", "") |> to_string() |> String.trim()

    preview =
      with %{id: _} <- current_user(socket),
           true <- link != "" || {:error, l("Paste the feed address first.")},
           {:ok, result} <- Bonfire.Rss.Import.preview(link) do
        preview_state({:ok, result})
      else
        {:error, message} -> preview_state({:error, message})
        _ -> preview_state({:error, l("Could not fetch that feed")})
      end

    {:noreply, assign(socket, :preview, preview)}
  end

  def handle_event("sync", %{"id" => id}, socket) when is_binary(id) do
    status =
      with %{id: _} = user <- current_user(socket),
           :ok <- Feeds.sync_now(user, id) do
        :ok
      else
        {:error, message} -> {:error, message}
        _ -> {:error, l("Could not queue a sync")}
      end

    {:noreply, assign(socket, :sync_status, status)}
  end

  def handle_event("sync", _params, socket), do: {:noreply, socket}

  @doc "Text shown after pressing Sync now."
  def sync_status_text(:ok), do: l("Sync queued")
  def sync_status_text({:error, message}) when is_binary(message), do: message
  def sync_status_text(_), do: l("Could not queue a sync")

  def sync_status_class(:ok), do: "text-xs text-success"
  def sync_status_class(_), do: "text-xs text-error"

  defp preview_state({:ok, preview}) do
    %{title: preview[:title], entries: preview[:entries] || [], error: nil}
  end

  defp preview_state({:error, message}) when is_binary(message) do
    %{title: nil, entries: [], error: message}
  end

  defp preview_state(_), do: %{title: nil, entries: [], error: l("Could not fetch that feed")}

  defp ensure_preview(%{error: nil, entries: [_ | _]} = preview, _fetch), do: preview

  defp ensure_preview(_preview, fetch), do: preview_state(fetch.())

  defp ensure_link_preview(%{error: nil, entries: [_ | _]} = preview, _link), do: {:ok, preview}

  defp ensure_link_preview(_preview, link) do
    with true <- link != "" || {:error, l("Paste the feed address first.")},
         {:ok, result} <- Bonfire.Rss.Import.preview(link) do
      {:ok, preview_state({:ok, result})}
    end
  end

  defp enrich_details(%{entries: entries} = preview) when is_list(entries),
    do: Bonfire.Rss.Import.add_details(preview)

  defp enrich_details(preview), do: preview
end
