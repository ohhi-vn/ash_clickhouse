defmodule AshClickhouse.FallbackBehaviorTest do
  @moduledoc """
  Locks in the deliberate fallback decisions audited for the
  `improve-codebase-quality` change: every warn-and-continue path either
  raises by default (covered in the feature suites) or is a documented,
  logged opt-out exercised here.
  """
  use ExUnit.Case, async: false

  import Ash.Expr
  import ExUnit.CaptureLog

  alias AshClickhouse.DataLayer.Calculations
  alias AshClickhouse.DataLayer.Types
  alias AshClickhouse.Query
  alias AshClickhouse.Release

  # A repo whose `create_database/0` fails but whose queries succeed, used
  # to prove database creation in `Release.migrate/3` is best-effort.
  defmodule CreateDbFailRepo do
    def otp_app, do: :ash_clickhouse_no_such_app_fallback

    def create_database, do: {:error, :boom}

    def query(_statement, _params \\ []) do
      {:ok, %ClickHouse.Result{raw: "", meta: %{}, compressed: false, rows: [], columns: []}}
    end

    def insert_rows(_table, _rows, _opts \\ []), do: :ok
  end

  # No `calculate/2` — a manual calculation module that cannot run.
  defmodule NoCalc do
  end

  describe "in-memory calculations" do
    test "a failing calculation is skipped with a warning; others still apply" do
      query = %Query{
        context: %{
          calculations: [
            %{name: :bad, module: NoCalc, opts: []},
            %{name: :answer, expr: fn _record -> 42 end}
          ]
        }
      }

      log =
        capture_log(fn ->
          assert [%{calculations: calculations}] =
                   Calculations.apply_calculations([%{}], query, AshClickhouse.TestResource)

          assert calculations.answer == 42
          refute Map.has_key?(calculations, :bad)
        end)

      assert log =~ "skipping failed in-memory calculation :bad"
    end

    test "a value that fails its declared type cast is skipped, not passed through raw" do
      query = %Query{
        context: %{
          calculations: [
            %{name: :casted, expression: expr(2), type: Ash.Type.UUID, constraints: []}
          ]
        }
      }

      log =
        capture_log(fn ->
          assert [record] =
                   Calculations.apply_calculations([%{}], query, AshClickhouse.TestResource)

          refute Map.has_key?(Map.get(record, :calculations) || %{}, :casted)
        end)

      assert log =~ "skipping failed in-memory calculation :casted"
      assert log =~ "cast_failed"
    end

    test "returns records unchanged when the query has no calculations context" do
      records = [%{name: "alice"}]

      assert Calculations.apply_calculations(records, %{context: nil}, AshClickhouse.TestResource) ==
               records
    end

    test "a value with no declared type is kept as-is" do
      query = %Query{
        context: %{
          calculations: [%{name: :untyped, expression: expr(2), type: nil, constraints: nil}]
        }
      }

      assert [%{calculations: %{untyped: 2}}] =
               Calculations.apply_calculations([%{}], query, AshClickhouse.TestResource)
    end

    test "a value that casts successfully is stored" do
      query = %Query{
        context: %{
          calculations: [
            %{name: :casted, expression: expr(2), type: Ash.Type.Integer, constraints: []}
          ]
        }
      }

      assert [%{calculations: %{casted: 2}}] =
               Calculations.apply_calculations([%{}], query, AshClickhouse.TestResource)
    end

    test "an unsupported calculation shape is skipped with a warning" do
      query = %Query{context: %{calculations: [%{name: :weird}]}}

      log =
        capture_log(fn ->
          assert [record] =
                   Calculations.apply_calculations([%{}], query, AshClickhouse.TestResource)

          refute Map.has_key?(record, :calculations)
        end)

      assert log =~ "skipping failed in-memory calculation :weird"
      assert log =~ "unsupported_calculation"
    end
  end

  describe "type mapping" do
    test "an unknown Ash type falls back to String with a warning" do
      log =
        capture_log(fn ->
          assert Types.ash_type_to_clickhouse(:totally_unknown_type_xyz) == "String"
        end)

      assert log =~ "unknown Ash type"
    end
  end

  describe "Release.migrate/3" do
    test "continues past a failed create_database when queries succeed" do
      dir =
        Path.join(
          System.tmp_dir!(),
          "ash_clickhouse_fallback_#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)

      log =
        File.cd!(dir, fn ->
          capture_log(fn ->
            assert Release.migrate(CreateDbFailRepo, [CreateDbFailRepo]) == :ok
          end)
        end)

      assert log =~ "Failed to create database"
      assert log =~ "Migration complete"
    end
  end
end
