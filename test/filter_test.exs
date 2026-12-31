defmodule Bonfire.Rss.FilterTest do
  use ExUnit.Case, async: true

  alias Bonfire.Rss.Filter

  describe "parse/1" do
    test "treats missing or blank input as empty rules" do
      assert Filter.parse(nil) == {:ok, %{include: [], exclude: []}}
      assert Filter.parse(%{}) == {:ok, %{include: [], exclude: []}}

      assert Filter.parse(%{"include" => nil, "exclude" => nil}) ==
               {:ok, %{include: [], exclude: []}}

      assert Filter.parse(%{"include" => "\r\n  \n", "exclude" => "   "}) ==
               {:ok, %{include: [], exclude: []}}
    end

    test "splits lines, trims blanks, and dedupes case-insensitively keeping the first spelling" do
      assert {:ok, %{include: ["Elixir", "Erlang"], exclude: ["Weekly News"]}} =
               Filter.parse(%{
                 "include" => "  Elixir \r\n\r\n elixir \n Erlang ",
                 "exclude" => "Weekly News\nweekly news"
               })
    end

    test "accepts persisted lists of phrases" do
      assert Filter.parse(%{"include" => [" Elixir ", "", "elixir", "Erlang"]}) ==
               {:ok, %{include: ["Elixir", "Erlang"], exclude: []}}
    end

    test "rejects malformed rules" do
      assert Filter.parse([]) == {:error, :invalid_filter}
      assert Filter.parse("text") == {:error, :invalid_filter}
      assert Filter.parse(%{include: ["x"]}) == {:error, :invalid_filter}
      assert Filter.parse(%{"include" => 123}) == {:error, :invalid_filter}
      assert Filter.parse(%{"include" => ["ok", :bad]}) == {:error, :invalid_filter}
      assert Filter.parse(%{"include" => "x", "other" => "y"}) == {:error, :invalid_filter}
    end

    test "enforces the byte and phrase caps" do
      assert {:ok, _} = Filter.parse(%{"include" => String.duplicate("a", 4_000)})

      assert Filter.parse(%{"include" => String.duplicate("a", 4_001)}) ==
               {:error, :filter_too_large}

      fifty = Enum.map_join(1..50, "\n", &"phrase #{&1}")
      assert {:ok, %{include: [_ | _]}} = Filter.parse(%{"include" => fifty})

      fifty_one = Enum.map_join(1..51, "\n", &"phrase #{&1}")

      assert Filter.parse(%{"include" => fifty_one}) == {:error, :too_many_phrases}

      assert Filter.parse(%{"include" => Enum.map(1..51, &"phrase #{&1}")}) ==
               {:error, :too_many_phrases}

      long_phrase = String.duplicate("x", 250)
      assert {:ok, %{include: [^long_phrase]}} = Filter.parse(%{"include" => long_phrase})
    end
  end

  describe "stage_options/1" do
    test "stores only non-empty rules with JSON-safe string keys" do
      empty = %{include: [], exclude: []}
      assert Filter.stage_options(empty) == []

      rules = %{include: ["Elixir"], exclude: ["Weekly"]}

      assert Filter.stage_options(rules) == [
               filter: %{"include" => ["Elixir"], "exclude" => ["Weekly"]}
             ]
    end
  end

  describe "decision/2" do
    test "imports everything when no rules are set" do
      assert Filter.decision(%{include: [], exclude: []}, %{title: "Anything"}) == :import
    end

    test "matches include phrases on any field, ignoring case" do
      rules = %{include: ["elixir", "erlang"], exclude: []}

      for entry <- [
            %{title: "Elixir Weekly"},
            %{author: "ERLANG fan"},
            %{url: "https://example.com/elixir"},
            %{summary: "<p>Learn Elixir</p>"},
            %{html: "<p>Erlang &amp; friends</p>"}
          ] do
        assert Filter.decision(rules, entry) == :import
      end

      assert Filter.decision(rules, %{title: "News"}) == {:skip, :not_included}
    end

    test "exclude wins over include" do
      rules = %{include: ["elixir"], exclude: ["weekly"]}

      assert Filter.decision(rules, %{title: "Elixir Weekly"}) == {:skip, :excluded}
      assert Filter.decision(rules, %{title: "Elixir News"}) == :import

      assert Filter.decision(%{include: [], exclude: ["weekly"]}, %{title: "Weekly"}) ==
               {:skip, :excluded}
    end

    test "strips markup from summary and html, decoding entities once" do
      assert Filter.decision(%{include: ["fish & chips"], exclude: []}, %{
               summary: "<p>Fish &amp; Chips</p>"
             }) ==
               :import

      html = "<p>AT&amp;amp;T</p>"

      assert Filter.decision(%{include: ["at&t"], exclude: []}, %{html: html}) ==
               {:skip, :not_included}

      assert Filter.decision(%{include: ["at&amp;t"], exclude: []}, %{html: html}) == :import

      assert Filter.decision(%{include: ["<p>"], exclude: []}, %{html: "<p>Fish</p>"}) ==
               {:skip, :not_included}
    end

    test "does not strip or decode title, author, or url" do
      assert Filter.decision(%{include: ["at&t"], exclude: []}, %{title: "AT&amp;T"}) ==
               {:skip, :not_included}

      assert Filter.decision(%{include: ["at&amp;t"], exclude: []}, %{title: "AT&amp;T"}) ==
               :import

      assert Filter.decision(%{include: ["example.com/path"], exclude: []}, %{
               url: "https://Example.com/Path?x=1"
             }) ==
               :import
    end

    test "a phrase cannot span two fields" do
      assert Filter.decision(%{include: ["alpha beta"], exclude: []}, %{
               title: "alpha",
               summary: "<p>beta</p>"
             }) ==
               {:skip, :not_included}
    end

    test "nil fields are empty" do
      assert Filter.decision(%{include: ["x"], exclude: []}, %{
               title: nil,
               summary: nil,
               html: nil,
               author: nil,
               url: nil
             }) ==
               {:skip, :not_included}
    end
  end
end
