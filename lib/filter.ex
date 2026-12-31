defmodule Bonfire.Rss.Filter do
  @moduledoc """
  Pure structured include/exclude rules for RSS entries.

  Rules are stored as JSON-safe maps in `stage_options[:filter]` under `"rules"` and applied in `Bonfire.Rss.Import.materialize/3` before item jobs are queued. Each rule picks an action (`skip` or `include`), a field (`any`, `title`, `text`, `author`, `link`, `category`), and a literal phrase matched case-insensitively within that field. Skip rules win.
  """

  @type action :: :skip | :include
  @type field :: :any | :title | :text | :author | :link | :category
  @type rule :: %{action: action(), field: field(), value: String.t()}
  @type t :: %{rules: [rule()]}

  @max_rules 25
  @max_value_bytes 1_000
  @max_legacy_bytes 4_000
  @max_legacy_phrases 50

  @doc """
  Parses structured `%{"rules" => [...]}` rules, `nil`, or the legacy include/exclude phrase map.

  Blank rule values are ignored; duplicates are removed case-insensitively keeping the first spelling.
  """
  @spec parse(term()) ::
          {:ok, t()}
          | {:error,
             :invalid_filter
             | :too_many_rules
             | :phrase_too_large
             | :filter_too_large
             | :too_many_phrases}
  def parse(nil), do: {:ok, %{rules: []}}

  def parse(%{"rules" => rules} = options) when map_size(options) == 1,
    do: parse_rules(rules)

  def parse(%{} = options) do
    if Map.keys(options) -- ["include", "exclude"] == [] do
      parse_legacy(options)
    else
      {:error, :invalid_filter}
    end
  end

  def parse(_), do: {:error, :invalid_filter}

  @doc "Converts parsed rules into the keyword added to `stage_options`; empty rules add nothing."
  @spec stage_options(t()) :: [] | [filter: map()]
  def stage_options(%{rules: []}), do: []

  def stage_options(%{rules: rules}) do
    [
      filter: %{
        "rules" =>
          Enum.map(rules, fn %{action: action, field: field, value: value} ->
            %{
              "action" => Atom.to_string(action),
              "field" => Atom.to_string(field),
              "value" => value
            }
          end)
      }
    ]
  end

  @doc """
  Decides whether an entry is imported, skipped by skip rules, or skipped because it did not match any include rule.
  """
  @spec decision(t(), map()) :: :import | {:skip, :excluded | :not_included}
  def decision(%{rules: []}, _entry), do: :import

  def decision(%{rules: rules}, entry) do
    fields = fields(entry)
    skip_rules = Enum.filter(rules, &(&1.action == :skip))
    include_rules = Enum.filter(rules, &(&1.action == :include))

    cond do
      Enum.any?(skip_rules, &matches_rule?(&1, fields)) ->
        {:skip, :excluded}

      include_rules != [] and not Enum.any?(include_rules, &matches_rule?(&1, fields)) ->
        {:skip, :not_included}

      true ->
        :import
    end
  end

  defp parse_rules(rules) when is_list(rules) do
    rules
    |> Enum.reduce_while({:ok, [], MapSet.new()}, fn rule, {:ok, kept, seen} ->
      case parse_rule(rule) do
        {:ok, nil} ->
          {:cont, {:ok, kept, seen}}

        {:ok, parsed} ->
          key = {parsed.action, parsed.field, String.downcase(parsed.value)}

          cond do
            MapSet.member?(seen, key) ->
              {:cont, {:ok, kept, seen}}

            length(kept) >= @max_rules ->
              {:halt, {:error, :too_many_rules}}

            true ->
              {:cont, {:ok, [parsed | kept], MapSet.put(seen, key)}}
          end

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, kept, _seen} -> {:ok, %{rules: Enum.reverse(kept)}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp parse_rules(_), do: {:error, :invalid_filter}

  defp parse_rule(%{} = rule) do
    if Map.keys(rule) -- ["action", "field", "value"] != [] do
      {:error, :invalid_filter}
    else
      with action when is_binary(action) <- rule["action"],
           field when is_binary(field) <- rule["field"],
           value when is_binary(value) <- rule["value"],
           {:ok, action} <- parse_action(action),
           {:ok, field} <- parse_field_name(field) do
        value = String.trim(value)

        cond do
          value == "" -> {:ok, nil}
          byte_size(value) > @max_value_bytes -> {:error, :phrase_too_large}
          true -> {:ok, %{action: action, field: field, value: value}}
        end
      else
        _ -> {:error, :invalid_filter}
      end
    end
  end

  defp parse_rule(_), do: {:error, :invalid_filter}

  defp parse_action("skip"), do: {:ok, :skip}
  defp parse_action("include"), do: {:ok, :include}
  defp parse_action(_), do: {:error, :invalid_filter}

  defp parse_field_name("any"), do: {:ok, :any}
  defp parse_field_name("title"), do: {:ok, :title}
  defp parse_field_name("text"), do: {:ok, :text}
  defp parse_field_name("author"), do: {:ok, :author}
  defp parse_field_name("link"), do: {:ok, :link}
  defp parse_field_name("category"), do: {:ok, :category}
  defp parse_field_name(_), do: {:error, :invalid_filter}

  # Legacy free-text rules from the first filtering pass; they normalize to "any" field rules.
  defp parse_legacy(options) do
    with {:ok, include} <- parse_legacy_field(options["include"]),
         {:ok, exclude} <- parse_legacy_field(options["exclude"]) do
      rules =
        Enum.map(include, &%{action: :include, field: :any, value: &1}) ++
          Enum.map(exclude, &%{action: :skip, field: :any, value: &1})

      {:ok, %{rules: rules}}
    end
  end

  defp parse_legacy_field(value) when is_binary(value) do
    if byte_size(value) > @max_legacy_bytes,
      do: {:error, :filter_too_large},
      else: value |> lines() |> normalize_legacy()
  end

  defp parse_legacy_field(value) when is_list(value) do
    if Enum.all?(value, &is_binary/1),
      do: normalize_legacy(value),
      else: {:error, :invalid_filter}
  end

  defp parse_legacy_field(nil), do: {:ok, []}
  defp parse_legacy_field(_), do: {:error, :invalid_filter}

  defp lines(text), do: String.split(text, ~r/\r\n|\r|\n/)

  defp normalize_legacy(lines) do
    phrases = lines |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

    if length(phrases) > @max_legacy_phrases do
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
    %{
      title: plain(entry[:title]),
      author: plain(entry[:author]),
      link: plain(entry[:url]),
      text: [markup_text(entry[:summary]), markup_text(entry[:html])],
      category: categories(entry[:categories])
    }
  end

  defp matches_rule?(%{field: :any, value: value}, fields) do
    fields
    |> Map.values()
    |> List.flatten()
    |> Enum.any?(&String.contains?(&1, String.downcase(value)))
  end

  defp matches_rule?(%{field: field, value: value}, fields) do
    fields
    |> Map.get(field, [])
    |> List.wrap()
    |> Enum.any?(&String.contains?(&1, String.downcase(value)))
  end

  defp categories(values) when is_list(values) do
    values
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&plain/1)
  end

  defp categories(_), do: []

  defp plain(value) when is_binary(value), do: String.downcase(value)
  defp plain(_), do: ""

  defp markup_text(value) when is_binary(value) do
    with {:ok, doc} <- Floki.parse_document(value) do
      doc |> Floki.text() |> String.downcase()
    else
      _ -> ""
    end
  end

  defp markup_text(_), do: ""
end
