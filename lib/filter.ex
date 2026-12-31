defmodule Bonfire.Rss.Filter do
  @moduledoc """
  Pure include/exclude phrase rules for RSS entries.

  Rules are stored as JSON-safe maps in `stage_options[:filter]` and applied in `Bonfire.Rss.Import.materialize/3` before any item job is queued. Matching is case-insensitive literal substring over each field separately; exclude rules win over include rules.
  """

  @type t :: %{include: [String.t()], exclude: [String.t()]}

  @max_bytes 4_000
  @max_phrases 50

  @doc """
  Parses rules from `nil` or a map with string keys `"include"` and `"exclude"`, whose values are newline-delimited form text or already-normalized lists of phrases.

  Lines are trimmed, blanks removed, and duplicates removed case-insensitively while preserving the first spelling.
  """
  @spec parse(term()) ::
          {:ok, t()} | {:error, :invalid_filter | :filter_too_large | :too_many_phrases}
  def parse(nil), do: {:ok, %{include: [], exclude: []}}

  def parse(%{} = options) do
    if Map.keys(options) -- ["include", "exclude"] != [] do
      {:error, :invalid_filter}
    else
      with {:ok, include} <- parse_field(options["include"]),
           {:ok, exclude} <- parse_field(options["exclude"]) do
        {:ok, %{include: include, exclude: exclude}}
      end
    end
  end

  def parse(_), do: {:error, :invalid_filter}

  @doc """
  Converts parsed rules into the keyword added to `stage_options`: empty rules add nothing, non-empty rules use JSON-safe string keys.
  """
  @spec stage_options(t()) :: [] | [filter: map()]
  def stage_options(%{include: include, exclude: exclude}) do
    if include == [] and exclude == [] do
      []
    else
      [filter: %{"include" => include, "exclude" => exclude}]
    end
  end

  @doc """
  Decides whether an entry is imported, skipped by exclude rules, or skipped because it did not match include rules.
  """
  @spec decision(t(), map()) :: :import | {:skip, :excluded | :not_included}
  def decision(%{include: [], exclude: []}, _entry), do: :import

  def decision(%{include: include, exclude: exclude}, entry) do
    fields = fields(entry)

    cond do
      matches?(exclude, fields) -> {:skip, :excluded}
      include != [] and not matches?(include, fields) -> {:skip, :not_included}
      true -> :import
    end
  end

  defp parse_field(value) when is_binary(value) do
    if byte_size(value) > @max_bytes,
      do: {:error, :filter_too_large},
      else: value |> lines() |> normalize()
  end

  defp parse_field(value) when is_list(value) do
    if Enum.all?(value, &is_binary/1),
      do: normalize(value),
      else: {:error, :invalid_filter}
  end

  defp parse_field(nil), do: {:ok, []}
  defp parse_field(_value), do: {:error, :invalid_filter}

  defp lines(text), do: String.split(text, ~r/\r\n|\r|\n/)

  defp normalize(lines) do
    phrases = lines |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

    if length(phrases) > @max_phrases do
      {:error, :too_many_phrases}
    else
      {:ok, dedupe(phrases)}
    end
  end

  defp dedupe(phrases) do
    {kept, _seen} =
      Enum.reduce(phrases, {[], MapSet.new()}, fn phrase, {kept, seen} ->
        key = String.downcase(phrase)

        if MapSet.member?(seen, key),
          do: {kept, seen},
          else: {[phrase | kept], MapSet.put(seen, key)}
      end)

    Enum.reverse(kept)
  end

  defp fields(entry) do
    [
      plain(entry[:title]),
      plain(entry[:author]),
      plain(entry[:url]),
      markup_text(entry[:summary]),
      markup_text(entry[:html])
    ]
  end

  defp plain(value) when is_binary(value), do: String.downcase(value)
  defp plain(_value), do: ""

  defp markup_text(value) when is_binary(value) do
    with {:ok, doc} <- Floki.parse_document(value) do
      doc |> Floki.text() |> String.downcase()
    else
      _ -> ""
    end
  end

  defp markup_text(_value), do: ""

  defp matches?(phrases, fields) do
    Enum.any?(phrases, fn phrase ->
      downcased = String.downcase(phrase)
      Enum.any?(fields, &String.contains?(&1, downcased))
    end)
  end
end
