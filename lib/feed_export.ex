defmodule Bonfire.Rss.FeedExport do
  @moduledoc """
  Exports a signed-in person's circle as an RSS or Atom feed: the URL carries a signed `?token=` so a feed reader can fetch the feed without a session cookie, and the controller serves it with `FeedLoader` and the person's boundaries.
  """
  alias Bonfire.Boundaries.Circles
  alias Bonfire.Me.Auth.URIAuthToken

  @token_name "rss_circle"
  @formats ["rss", "atom"]

  @doc "The token name used by this export, for `Bonfire.Me.Auth.URIAuthToken.rotate/2`."
  def token_name, do: @token_name

  @doc "The feed's formats, in the order `feed_paths/2` returns their paths."
  def formats, do: @formats

  @doc "The paths of a circle's RSS and Atom feeds, carrying the same signed token for `user` (none for a guest)."
  def feed_paths(circle_id, user) when is_binary(circle_id) do
    query = token_query(circle_id, user)

    Enum.map(@formats, &"/rss/circles/#{circle_id}/feed.#{&1}#{query}")
  end

  @doc "One format's path for a circle's feed, signed for `user` when signed in."
  def feed_path(format, circle_id, user) when is_binary(circle_id) do
    "/rss/circles/#{circle_id}/feed.#{format}#{token_query(circle_id, user)}"
  end

  @doc "The signed-in person's own circle with this id, or nil when it is missing or belongs to someone else."
  def owned_circle(user, circle_id) when is_binary(circle_id) do
    user
    |> Circles.list_my_for_sidebar(exclude_built_ins: true)
    |> Enum.find(&(&1.id == circle_id))
  end

  def owned_circle(_user, _circle_id), do: nil

  defp token_query(circle_id, %{id: _} = user) do
    token = URIAuthToken.sign(user, @token_name, circle_id)
    "?" <> URI.encode_query(token: token)
  end

  defp token_query(_circle_id, _user), do: ""
end
