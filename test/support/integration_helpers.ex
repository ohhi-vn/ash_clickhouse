defmodule AshClickhouse.Test.IntegrationHelpers do
  @moduledoc false

  # `TestRepo` is required after this file by `test_helper.exs`'s wildcard
  # load, so silence the forward-reference warnings for its remote calls.
  @compile {:no_warn_undefined, AshClickhouse.TestRepo}

  import ExUnit.Callbacks, only: [start_supervised: 1]

  alias AshClickhouse.TestRepo
  alias AshClickhouse.TestResource

  @test_database "ash_clickhouse_test"

  def start_repo_and_create_database(url) do
    {:ok, _} = start_supervised(TestRepo.child_spec([]))
    {:ok, _} = TestRepo.query("CREATE DATABASE IF NOT EXISTS #{@test_database}", [])
    {:ok, _} = TestRepo.query("DROP TABLE IF EXISTS #{@test_database}.test_users", [])
    {:ok, _} = TestRepo.query(AshClickhouse.Migration.create_table_cql(TestResource), [])
    url
  end

  # Inserts rows directly via SQL (bypasses the data layer's INSERT path, which
  # is currently incompatible with the clickhouse 0.32 client).
  def insert_raw!(rows) when is_list(rows) do
    columns = [:id, :name, :email, :age]

    values =
      Enum.map(rows, fn row ->
        row
        |> Tuple.to_list()
        |> Enum.map_join(", ", &quote_value/1)
        |> then(&"(#{&1})")
      end)

    sql =
      "INSERT INTO #{@test_database}.test_users (#{Enum.join(columns, ", ")}) VALUES " <>
        Enum.join(values, ", ")

    TestRepo.query!(sql, [])
  end

  defp quote_value(value) when is_binary(value), do: "'#{value}'"
  defp quote_value(value) when is_integer(value), do: to_string(value)
  defp quote_value(nil), do: "NULL"
end
