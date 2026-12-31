defmodule Bonfire.Rss.Feeds do
  @moduledoc """
  Queries and updates the signed-in person's RSS subscriptions for the feed manager.
  """
  use Bonfire.Common.Localise
  use Bonfire.Common.Repo

  alias Bonfire.Data.Identity.ExtraInfo
  alias Bonfire.Rss.Filter
  alias Bonfire.Social.Import.Subscriptions

  @doc "The person's RSS subscriptions, with parsed source options for the manager."
  def list(user) do
    user
    |> Subscriptions.list()
    |> Enum.map(&feed/1)
    |> Enum.reject(&is_nil/1)
  end

  @doc "The person's subscription with this id, or nil."
  def get(user, id) when is_binary(id) do
    user
    |> Subscriptions.list()
    |> Enum.find(&(&1.id == id))
  end

  def get(_, _), do: nil

  @doc "The manager-facing view of one subscription."
  def feed(subscription) do
    data = Subscriptions.data(subscription)
    source = rss_source(subscription)

    if source do
      stage = source["stage_options"] || %{}
      options = source["options"] || %{}

      %{
        id: subscription.id,
        link: data["link"],
        name: data["name"],
        interval: data["interval"] || 1440,
        last_fetched: data["last_fetched"],
        circle_id: List.first(List.wrap(stage["to_circles"])),
        rules: form_rules(stage["filter"]),
        as_bot?: Map.get(options, "as_bot") == true,
        count: count_imported(subscription)
      }
    end
  end

  @doc "How many posts this subscription imported, including posts authored by the RSS bot."
  def count_imported(subscription) do
    links = subscription_links(subscription)
    owner_id = subscription_owner_id(subscription)

    if links == [] or is_nil(owner_id) do
      0
    else
      from(x in ExtraInfo,
        join: c in Bonfire.Data.Social.Created,
        on: c.id == x.id,
        where:
          fragment("?->>'imported_from'", x.info) in type(^links, {:array, :string}) and
            (fragment("?->>'imported_for'", x.info) == ^owner_id or
               (fragment("(?->>'imported_for') IS NULL", x.info) and
                  c.creator_id == ^owner_id))
      )
      |> repo().aggregate(:count)
    end
  end

  @doc "Records which feed an imported post came from, so subscriptions can count it and the core kept list can show it."
  def save_imported_from(post, feed_link, owner) do
    with post_id when is_binary(post_id) <- object_id(post),
         feed when is_binary(feed) and feed != "" <- feed_link do
      info = %{"imported_from" => feed}

      info =
        case object_id(owner) do
          nil -> info
          owner_id -> Map.put(info, "imported_for", owner_id)
        end

      extra = repo().get(ExtraInfo, post_id)

      result =
        if extra do
          existing = extra.info || %{}
          extra |> ExtraInfo.changeset(%{info: Map.merge(existing, info)}) |> repo().update()
        else
          %ExtraInfo{id: post_id} |> ExtraInfo.changeset(%{info: info}) |> repo().insert()
        end

      case result do
        {:ok, _} ->
          :ok

        other ->
          warn(other, "Could not record the source feed on an imported post")
          :ok
      end
    else
      _ -> :ok
    end
  end

  @doc "Records when the feed was fetched, for subscriptions whose initial import has no last_fetched yet."
  def touch_last_fetched(%{id: _} = user, feed_link)
      when is_binary(feed_link) and feed_link != "" do
    case Subscriptions.get_by_link(user, feed_link) do
      nil ->
        :ok

      subscription ->
        info =
          subscription
          |> Subscriptions.data()
          |> Map.put("last_fetched", DateTime.to_iso8601(DateTime.utc_now()))

        case subscription.extra_info |> ExtraInfo.changeset(%{info: info}) |> repo().update() do
          {:ok, _} ->
            :ok

          other ->
            warn(other, "Could not record last fetch time for an RSS feed")
            :ok
        end
    end
  end

  def touch_last_fetched(_, _), do: :ok

  @doc "Updates a person's RSS subscription circle, rules, bot setting and interval."
  def update(user, id, circle_id, rules, as_bot?, interval) do
    with %{} = subscription <- get(user, id) || error(l("Feed not found")),
         %{} = source <- rss_source(subscription) || error(l("RSS feed not found")),
         data <- Subscriptions.data(subscription),
         link when is_binary(link) <- data["link"] || error(l("Feed not found")) do
      options = Map.put(source["options"] || %{}, "as_bot", as_bot?)
      stage_options = Map.new([to_circles: [circle_id]] ++ Filter.stage_options(rules))
      interval = interval || data["interval"]

      attrs = %{
        link: link,
        source: "rss",
        source_link: source["link"],
        keys: source["keys"],
        options: options,
        stage_options: stage_options,
        interval: interval,
        name: data["name"],
        etag: source["etag"],
        last_modified: source["last_modified"],
        scope: if(data["scope"] == "instance_wide", do: :instance_wide)
      }

      with {:ok, updated} <- Subscriptions.subscribe(user, attrs) do
        if is_integer(interval) and interval > 0 and interval != data["interval"],
          do: Subscriptions.set_interval(updated, interval),
          else: {:ok, updated}
      end
    end
  end

  @doc "Fetches recent entries for an existing subscription without staging anything."
  def preview(subscription) do
    case Subscriptions.data(subscription)["link"] do
      link when is_binary(link) and link != "" -> Bonfire.Rss.Import.preview(link)
      _ -> error(l("Feed not found"))
    end
  end

  @doc "Queues one immediately scheduled fetch for a person's RSS subscription."
  def sync_now(user, id) do
    with %{} = subscription <- get(user, id) || error(l("Feed not found")),
         {:ok, _} <- Subscriptions.sync_now(subscription) do
      :ok
    end
  end

  @doc "Stops syncing a person's RSS subscription; already imported posts stay."
  def stop(user, id) do
    with %{} = subscription <- get(user, id) || error(l("Feed not found")) do
      Subscriptions.stop(subscription)
      :ok
    end
  end

  defp rss_source(subscription) do
    Enum.find(Subscriptions.sources(subscription), &(&1["source"] == "rss"))
  end

  defp form_rules(filter) do
    case Filter.parse(filter) do
      {:ok, %{rules: rules}} ->
        Enum.map(rules, fn %{action: action, field: field, value: value} ->
          %{
            "action" => Atom.to_string(action),
            "field" => Atom.to_string(field),
            "value" => value
          }
        end)

      _ ->
        []
    end
  end

  defp subscription_links(subscription) do
    data = Subscriptions.data(subscription)

    [data["link"] | Enum.map(Subscriptions.sources(subscription), & &1["link"])]
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end

  defp subscription_owner_id(%{created: %{creator_id: creator_id}}) when is_binary(creator_id),
    do: creator_id

  defp subscription_owner_id(_), do: nil

  defp object_id(%{id: id}) when is_binary(id), do: id
  defp object_id(id) when is_binary(id), do: id
  defp object_id(_), do: nil
end
