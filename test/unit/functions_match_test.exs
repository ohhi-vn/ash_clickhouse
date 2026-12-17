defmodule AshClickhouse.FunctionsMatchTest do
  @moduledoc """
  Unit tests for the published `match/2` filter function, including its
  in-memory `evaluate/1` fallback clauses.
  """
  use ExUnit.Case, async: true

  alias AshClickhouse.Functions.Match

  test "declares its argument and return types" do
    assert Match.args() == [[:string, :string]]
    assert Match.returns() == [:boolean]
  end

  test "evaluates a valid regex to a known boolean result" do
    assert Match.evaluate(%{arguments: ["John", "^Jo"]}) == {:known, true}
    assert Match.evaluate(%{arguments: ["John", "^Ma"]}) == {:known, false}
  end

  test "returns :unknown for an invalid regex" do
    assert Match.evaluate(%{arguments: ["John", "["]}) == :unknown
  end

  test "returns :unknown for non-string arguments" do
    assert Match.evaluate(%{arguments: [123, "^1"]}) == :unknown
    assert Match.evaluate(%{arguments: ["John", nil]}) == :unknown
    assert Match.evaluate(%{arguments: []}) == :unknown
  end
end
