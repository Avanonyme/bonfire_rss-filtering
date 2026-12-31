defmodule Bonfire.Rss.FilterTest do
  use ExUnit.Case, async: true

  alias Bonfire.Rss.Filter

  defp rule(action, field, value) do
    %{"action" => action, "field" => field, "value" => value}
  end

  describe "parse/1" do
    test "treats missing or empty input as empty rules" do
      assert Filter.parse(nil) == {:ok, %{rules: []}}
      assert Filter.parse(%{}) == {:ok, %{rules: []}}
      assert Filter.parse(%{"rules" => []}) == {:ok, %{rules: []}}
      assert Filter.parse(%{"rules" => [rule("skip", "any", "  ")]}) == {:ok, %{rules: []}}
    end

    test "parses structured rules and ignores blank ones" do
      assert Filter.parse(%{
               "rules" => [
                 rule("skip", "title", " sponsored "),
                 rule("include", "category", "Tech"),
                 rule("skip", "text", ""),
                 rule("skip", "title", "SPONSORED")
               ]
             }) ==
               {:ok,
                %{
                  rules: [
                    %{action: :skip, field: :title, value: "sponsored"},
                    %{action: :include, field: :category, value: "Tech"}
                  ]
                }}
    end

    test "accepts the legacy include/exclude phrase map" do
      assert Filter.parse(%{"include" => "Elixir\nErlang", "exclude" => ["Weekly"]}) ==
               {:ok,
                %{
                  rules: [
                    %{action: :include, field: :any, value: "Elixir"},
                    %{action: :include, field: :any, value: "Erlang"},
                    %{action: :skip, field: :any, value: "Weekly"}
                  ]
                }}
    end

    test "rejects malformed structured rules" do
      assert Filter.parse([]) == {:error, :invalid_filter}
      assert Filter.parse("text") == {:error, :invalid_filter}
      assert Filter.parse(%{"rules" => "nope"}) == {:error, :invalid_filter}
      assert Filter.parse(%{"rules" => [rule("hide", "title", "x")]}) == {:error, :invalid_filter}
      assert Filter.parse(%{"rules" => [rule("skip", "body", "x")]}) == {:error, :invalid_filter}
      assert Filter.parse(%{"rules" => [rule("skip", "title", 1)]}) == {:error, :invalid_filter}
      assert Filter.parse(%{"rules" => [%{action: "skip"}]}) == {:error, :invalid_filter}

      assert Filter.parse(%{"rules" => [rule("skip", "title", "x")], "extra" => 1}) ==
               {:error, :invalid_filter}
    end

    test "enforces the rule and phrase caps" do
      rules = Enum.map(1..25, &rule("skip", "any", "phrase #{&1}"))
      assert {:ok, %{rules: kept}} = Filter.parse(%{"rules" => rules})
      assert length(kept) == 25

      too_many = Enum.map(1..26, &rule("skip", "any", "phrase #{&1}"))
      assert Filter.parse(%{"rules" => too_many}) == {:error, :too_many_rules}

      assert {:ok, _} =
               Filter.parse(%{"rules" => [rule("skip", "any", String.duplicate("x", 1_000))]})

      assert Filter.parse(%{"rules" => [rule("skip", "any", String.duplicate("x", 1_001))]}) ==
               {:error, :phrase_too_large}
    end

    test "keeps legacy limits and rejects malformed rules" do
      assert Filter.parse(%{include: ["x"]}) == {:error, :invalid_filter}
      assert Filter.parse(%{"include" => 123}) == {:error, :invalid_filter}

      assert Filter.parse(%{"include" => String.duplicate("a", 4_001)}) ==
               {:error, :filter_too_large}

      assert Filter.parse(%{"include" => Enum.map_join(1..51, "\n", &"phrase #{&1}")}) ==
               {:error, :too_many_phrases}
    end
  end

  describe "stage_options/1" do
    test "stores non-empty rules with JSON-safe keys and omits empty rules" do
      assert Filter.stage_options(%{rules: []}) == []

      assert Filter.stage_options(%{
               rules: [%{action: :skip, field: :title, value: "Sponsored"}]
             }) ==
               [filter: %{"rules" => [rule("skip", "title", "Sponsored")]}]
    end
  end

  describe "decision/2" do
    test "imports everything when no rules are set" do
      assert Filter.decision(%{rules: []}, %{title: "Anything"}) == :import
    end

    test "skip wins over include, and include rules are ORed" do
      rules = %{
        rules: [
          %{action: :include, field: :any, value: "elixir"},
          %{action: :include, field: :title, value: "erlang"},
          %{action: :skip, field: :title, value: "weekly"}
        ]
      }

      assert Filter.decision(rules, %{title: "Elixir Weekly"}) == {:skip, :excluded}
      assert Filter.decision(rules, %{title: "Elixir News"}) == :import
      assert Filter.decision(rules, %{title: "Erlang News"}) == :import
      assert Filter.decision(rules, %{title: "Python News"}) == {:skip, :not_included}
    end

    test "matches each field separately, ignoring case" do
      assert Filter.decision(
               %{rules: [%{action: :include, field: :title, value: "elixir"}]},
               %{title: "Elixir Weekly"}
             ) == :import

      assert Filter.decision(
               %{rules: [%{action: :include, field: :author, value: "jo writer"}]},
               %{author: "Jo Writer"}
             ) == :import

      assert Filter.decision(
               %{rules: [%{action: :include, field: :link, value: "example.com/path"}]},
               %{url: "https://Example.com/Path?x=1"}
             ) == :import

      assert Filter.decision(
               %{rules: [%{action: :include, field: :category, value: "tech"}]},
               %{categories: ["Technology", "Science"]}
             ) == :import

      assert Filter.decision(
               %{rules: [%{action: :include, field: :category, value: "email"}]},
               %{categories: ["Technology"]}
             ) == {:skip, :not_included}

      assert Filter.decision(
               %{rules: [%{action: :include, field: :category, value: "science"}]},
               %{categories: nil}
             ) == {:skip, :not_included}
    end

    test "any field includes categories and stripped text" do
      rules = %{rules: [%{action: :include, field: :any, value: "science"}]}
      assert Filter.decision(rules, %{categories: ["Science"]}) == :import

      rules = %{rules: [%{action: :include, field: :text, value: "fish & chips"}]}
      assert Filter.decision(rules, %{summary: "<p>Fish &amp; Chips</p>"}) == :import
    end

    test "strips markup from text, decoding entities once" do
      rules = %{rules: [%{action: :include, field: :text, value: "at&t"}]}
      html = "<p>AT&amp;amp;T</p>"
      assert Filter.decision(rules, %{html: html}) == {:skip, :not_included}

      rules = %{rules: [%{action: :include, field: :text, value: "at&amp;t"}]}
      assert Filter.decision(rules, %{html: html}) == :import

      rules = %{rules: [%{action: :include, field: :text, value: "<p>"}]}
      assert Filter.decision(rules, %{html: "<p>Fish</p>"}) == {:skip, :not_included}
    end

    test "does not strip or decode title, author, category, or link" do
      assert Filter.decision(
               %{rules: [%{action: :include, field: :title, value: "at&t"}]},
               %{title: "AT&amp;T"}
             ) == {:skip, :not_included}

      assert Filter.decision(
               %{rules: [%{action: :include, field: :title, value: "at&amp;t"}]},
               %{title: "AT&amp;T"}
             ) == :import
    end

    test "a phrase cannot span two fields or two categories" do
      assert Filter.decision(
               %{rules: [%{action: :include, field: :any, value: "alpha beta"}]},
               %{title: "alpha", summary: "<p>beta</p>"}
             ) == {:skip, :not_included}

      assert Filter.decision(
               %{rules: [%{action: :include, field: :category, value: "tech news"}]},
               %{categories: ["Tech", "News"]}
             ) == {:skip, :not_included}
    end

    test "legacy rules evaluate as any-field rules" do
      {:ok, rules} = Filter.parse(%{"include" => "Elixir", "exclude" => "Weekly"})
      assert Filter.decision(rules, %{title: "Elixir News"}) == :import
      assert Filter.decision(rules, %{title: "Elixir Weekly"}) == {:skip, :excluded}
      assert Filter.decision(rules, %{title: "Python"}) == {:skip, :not_included}
    end
  end
end
