defmodule Bonfire.Rss.Web.ExportFeedController do
  @moduledoc """
  Serves a signed-in person's circle feed as RSS or Atom, using the same `FeedLoader` filters as the circle's page and the person's boundaries. Only the circle's owner may export it.
  """
  use Bonfire.UI.Common.Web, :controller

  alias Bonfire.Boundaries.Circles
  alias Bonfire.Rss.FeedExport
  alias Bonfire.Rss.Web.ExportFeedView
  alias Bonfire.Social.FeedLoader

  def feed(conn, %{"circle_id" => circle_id, "format" => format}) do
    format = normalize_format(format)

    with %{id: _} = user <- current_user(conn),
         %{} = circle <- FeedExport.owned_circle(user, circle_id),
         %{edges: activities, page_info: page_info} <-
           FeedLoader.feed(
             %{feed_name: :custom, subject_circles: [circle_id]},
             current_user: user,
             limit: 20,
             preload_context: :all
           ) do
      # the atom/rss entry templates call `URIs.canonical_url/1` on the object and author, which needs
      # :peered (locality) and :shared_user (org vs person actor URL) — batch-preload here
      author_assocs = [:shared_user, character: [:peered]]

      activities =
        repo().maybe_preload(
          activities,
          [
            activity: [
              subject: author_assocs,
              object: [:peered, created: [creator: author_assocs]]
            ]
          ],
          prune: true
        )

      name = Circles.circle_name(circle) || l("Untitled circle")

      conn
      |> put_resp_content_type("application/#{format}+xml")
      |> put_view(ExportFeedView)
      |> render("feed_view." <> format, %{
        activities: activities,
        page_info: page_info,
        name: name,
        description: l("Posts from the %{circle} circle", circle: name),
        self_path: FeedExport.feed_path(format, circle_id, user),
        format: format
      })
    else
      e ->
        debug(e, "no such circle feed, or not permitted")
        raise Bonfire.Fail, :not_found
    end
  end

  defp normalize_format(format) when format in ["rss", :rss], do: "rss"
  defp normalize_format(format) when format in ["atom", :atom], do: "atom"
  defp normalize_format(_), do: "atom"
end
