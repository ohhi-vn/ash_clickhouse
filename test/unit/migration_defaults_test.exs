defmodule AshClickhouse.MigrationDefaultsTest do
  @moduledoc "Unit tests for Migration default literals, database-qualified DDL, and index mismatch warnings."
  use ExUnit.Case, async: true

  alias AshClickhouse.Error
  alias AshClickhouse.Migration

  defmodule DefaultsResource do
    use Ash.Resource,
      data_layer: AshClickhouse.DataLayer,
      domain: nil

    import AshClickhouse.DataLayer.Dsl.Macros

    clickhouse do
      table("defaults_table")
      repo(AshClickhouse.TestRepo)
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:external_id, :uuid, default: "123e4567-e89b-12d3-a456-426614174000")
      attribute(:ratio, :float, default: 1.5, allow_nil?: false)
      attribute(:day, :date, default: ~D[2024-01-02], allow_nil?: false)
      attribute(:created_at, :utc_datetime, default: ~U[2024-01-02 03:04:05Z], allow_nil?: false)
      attribute(:count, :integer, default: 42, allow_nil?: false)
    end
  end

  describe "default literal generation" do
    test "renders UUID, float, Date, DateTime, and integer defaults" do
      sql = Migration.create_table_cql(DefaultsResource)

      assert String.contains?(sql, "DEFAULT '123e4567-e89b-12d3-a456-426614174000'")
      assert String.contains?(sql, "DEFAULT 1.5")
      assert String.contains?(sql, "DEFAULT '2024-01-02'")
      assert String.contains?(sql, "DEFAULT '2024-01-02 03:04:05Z'")
      assert String.contains?(sql, "DEFAULT 42")
    end
  end

  describe "database-qualified ALTER statements" do
    defmodule DbIndexResource do
      use Ash.Resource,
        data_layer: AshClickhouse.DataLayer,
        domain: nil

      import AshClickhouse.DataLayer.Dsl.Macros

      clickhouse do
        table("db_table")
        repo(AshClickhouse.TestRepo)
        database("custom_db")
        order_by("id")

        index(name: :idx_a, expression: "a", type: "minmax")
      end

      attributes do
        uuid_primary_key(:id)
        attribute(:a, :string)
      end
    end

    defmodule ExistingColumnsRepo do
      def query(_statement, _params) do
        {:ok,
         %ClickHouse.Result{
           raw: "",
           meta: %{},
           compressed: false,
           rows: [["id"]],
           columns: ["name"]
         }}
      end

      def database, do: "custom_db"
    end

    defmodule NoIndexRepo do
      def query(_statement, _params) do
        {:ok,
         %ClickHouse.Result{raw: "", meta: %{}, compressed: false, rows: [], columns: ["name"]}}
      end

      def database, do: "custom_db"
    end

    defmodule FailingRepo do
      def query(_statement, _params), do: {:error, :boom}
      def database, do: "custom_db"
    end

    defmodule RaisingRepo do
      def query(_statement, _params), do: raise("connection lost")
      def database, do: "custom_db"
    end

    test "alter_table_cql/2 qualifies the table with the configured database" do
      [statement] = Migration.alter_table_cql(DbIndexResource, ExistingColumnsRepo)
      assert String.starts_with?(statement, "ALTER TABLE `custom_db`.`db_table`")
    end

    test "alter_indexes_cql/2 qualifies the table with the configured database" do
      {statements, warnings} = Migration.alter_indexes_cql(DbIndexResource, NoIndexRepo)
      assert warnings == []
      assert Enum.any?(statements, &String.starts_with?(&1, "ALTER TABLE `custom_db`.`db_table`"))
    end

    test "alter_indexes_cql/2 degrades to an empty index map on query error" do
      {statements, warnings} = Migration.alter_indexes_cql(DbIndexResource, FailingRepo)
      assert warnings == []
      assert length(statements) == 1
    end

    test "alter_indexes_cql/2 degrades to an empty index map when the lookup raises" do
      {statements, warnings} = Migration.alter_indexes_cql(DbIndexResource, RaisingRepo)
      assert warnings == []
      assert length(statements) == 1
    end
  end

  describe "index mismatch warnings" do
    defmodule MismatchIndexResource do
      use Ash.Resource,
        data_layer: AshClickhouse.DataLayer,
        domain: nil

      import AshClickhouse.DataLayer.Dsl.Macros

      clickhouse do
        table("mismatch_table")
        repo(AshClickhouse.TestRepo)
        order_by("id")

        index(name: :idx_a, expression: "a", type: "minmax")
      end

      attributes do
        uuid_primary_key(:id)
        attribute(:a, :string)
      end
    end

    defmodule BothMismatchRepo do
      def query(_statement, _params) do
        {:ok,
         %ClickHouse.Result{
           raw: "",
           meta: %{},
           compressed: false,
           rows: [["idx_a", "set", "completely_different"]],
           columns: ["name", "type", "expr"]
         }}
      end

      def database, do: "custom_db"
    end

    defmodule ExprOnlyMismatchRepo do
      def query(_statement, _params) do
        {:ok,
         %ClickHouse.Result{
           raw: "",
           meta: %{},
           compressed: false,
           rows: [["idx_a", "minmax", nil]],
           columns: ["name", "type", "expr"]
         }}
      end

      def database, do: "custom_db"
    end

    test "warns when both type and expression differ" do
      {statements, [warning]} =
        Migration.alter_indexes_cql(MismatchIndexResource, BothMismatchRepo)

      assert statements == []
      assert warning =~ "BOTH type and expression"
      assert warning =~ "DROP INDEX"
    end

    test "warns when only the expression differs (including nil stored expr)" do
      {statements, [warning]} =
        Migration.alter_indexes_cql(MismatchIndexResource, ExprOnlyMismatchRepo)

      assert statements == []
      assert warning =~ "has expression"
      assert warning =~ "DROP INDEX"
    end
  end

  # ── Migration ───────────────────────────────────────────────────────────────

  describe "Migration defaults" do
    # The Date/DateTime/numeric-string/boolean default clauses in
    # `inspect_numeric_default/2` only trigger when the resolved column type is
    # NOT one of the quoted types (String/UUID/DateTime64/Date). Decimal columns
    # resolve to `Decimal(precision, scale)` when constraints are given, so they
    # route through the numeric path while carrying Date/DateTime values.
    defmodule DateDefaultResource do
      use Ash.Resource, data_layer: AshClickhouse.DataLayer, domain: nil

      import AshClickhouse.DataLayer.Dsl.Macros

      clickhouse do
        table("date_defaults")
        repo(AshClickhouse.TestRepo)
      end

      attributes do
        uuid_primary_key(:id)

        attribute(:count, :decimal,
          allow_nil?: false,
          constraints: [precision: 38, scale: 10],
          default: Decimal.new("2024.0102")
        )

        attribute(:ratio, :decimal,
          allow_nil?: false,
          constraints: [precision: 38, scale: 10],
          default: Decimal.new("1.5")
        )

        attribute(:numeric_string, :integer, allow_nil?: false, default: "42")
        attribute(:flag, :boolean, allow_nil?: false, default: true)
      end
    end

    test "Decimal/numeric-string/boolean defaults render as bare numeric literals" do
      sql = Migration.create_table_cql(DateDefaultResource)
      assert String.contains?(sql, "`count` Decimal(38, 10) DEFAULT 2024.0102")
      assert String.contains?(sql, "`ratio` Decimal(38, 10) DEFAULT 1.5")
      assert String.contains?(sql, "`numeric_string` Int64 DEFAULT 42")
      assert String.contains?(sql, "`flag` UInt8 DEFAULT 1")
    end

    test "Date and DateTime defaults on a Decimal column are quoted ISO8601 literals" do
      # Ash casts attribute defaults, so Date/DateTime values on a :decimal
      # attribute cannot be declared via the DSL. Exercise the code path through
      # the test hook instead. A resource attribute here would look like:
      #
      #   %{
      #     name: :day,
      #     type: Ash.Type.Decimal,
      #     constraints: [precision: 38, scale: 10],
      #     allow_nil?: false,
      #     default: ~D[2024-01-02]
      #   }

      assert Migration.inspect_default_for_test(~D[2024-01-02], "Decimal(38, 10)") ==
               "'2024-01-02'"

      assert Migration.inspect_default_for_test(~U[2024-01-02 03:04:05Z], "Decimal(38, 10)") ==
               "'2024-01-02T03:04:05Z'"

      assert Migration.inspect_default_for_test(Decimal.new("1.5"), "Decimal(38, 10)") == "1.5"
      assert Migration.inspect_default_for_test(7, "Int64") == "7"
      assert Migration.inspect_default_for_test(1.5, "Float64") == "1.5"
      assert Migration.inspect_default_for_test(true, "UInt8") == "1"
      assert Migration.inspect_default_for_test(false, "UInt8") == "0"
      assert Migration.inspect_default_for_test("3.14", "Float64") == "3.14"
    end

    test "a non-numeric string default for a numeric column raises" do
      assert_raise Error.ConfigurationError, ~r/Non-numeric default/, fn ->
        Migration.inspect_default_for_test("not-a-number", "Int64")
      end
    end

    test "an unsupported default term for a numeric column raises" do
      assert_raise Error.ConfigurationError, ~r/Unsupported default/, fn ->
        Migration.inspect_default_for_test({:tuple, 1}, "Int64")
      end
    end
  end

  # ==========================================================================
  # 8. migration defaults support booleans, dates, datetimes, decimals
  # ==========================================================================

  describe "migration defaults for non-numeric literals" do
    test "boolean default for UInt8" do
      defmodule ResourceBoolDefault do
        use Ash.Resource,
          data_layer: AshClickhouse.DataLayer,
          domain: nil

        import AshClickhouse.DataLayer.Dsl.Macros

        clickhouse do
          table("bool_default_table")
          repo(AshClickhouse.TestRepo)
        end

        attributes do
          uuid_primary_key(:id)
          attribute(:active, :boolean, default: true, allow_nil?: false)
        end
      end

      sql = Migration.create_table_cql(ResourceBoolDefault)
      assert String.contains?(sql, "`active` UInt8 DEFAULT 1")
    end

    test "date default is emitted as a quoted ISO date" do
      defmodule ResourceDateDefault do
        use Ash.Resource,
          data_layer: AshClickhouse.DataLayer,
          domain: nil

        import AshClickhouse.DataLayer.Dsl.Macros

        clickhouse do
          table("date_default_table")
          repo(AshClickhouse.TestRepo)
        end

        attributes do
          uuid_primary_key(:id)
          attribute(:born_on, :date, default: ~D[2000-01-01], allow_nil?: false)
        end
      end

      sql = Migration.create_table_cql(ResourceDateDefault)
      assert String.contains?(sql, "`born_on` Date DEFAULT '2000-01-01'")
    end

    test "datetime default is emitted as a quoted ISO datetime" do
      defmodule ResourceDateTimeDefault do
        use Ash.Resource,
          data_layer: AshClickhouse.DataLayer,
          domain: nil

        import AshClickhouse.DataLayer.Dsl.Macros

        clickhouse do
          table("datetime_default_table")
          repo(AshClickhouse.TestRepo)
        end

        attributes do
          uuid_primary_key(:id)
          attribute(:created, :utc_datetime, default: ~U[2020-05-05 10:00:00Z], allow_nil?: false)
        end
      end

      sql = Migration.create_table_cql(ResourceDateTimeDefault)
      assert String.contains?(sql, "`created` DateTime64(6) DEFAULT '2020-05-05 10:00:00Z'")
    end

    test "decimal default is emitted as a bare literal" do
      defmodule ResourceDecimalDefault do
        use Ash.Resource,
          data_layer: AshClickhouse.DataLayer,
          domain: nil

        import AshClickhouse.DataLayer.Dsl.Macros

        clickhouse do
          table("decimal_default_table")
          repo(AshClickhouse.TestRepo)
        end

        attributes do
          uuid_primary_key(:id)

          attribute(:score, :decimal,
            default: Decimal.new("3.5"),
            allow_nil?: false,
            constraints: [precision: 38, scale: 10]
          )
        end
      end

      sql = Migration.create_table_cql(ResourceDecimalDefault)
      assert String.contains?(sql, "`score` Decimal(38, 10) DEFAULT 3.5")
    end

    test "an unsupported default type raises a clear error (not 'Non-numeric')" do
      defmodule ResourceBadDefault do
        use Ash.Resource,
          data_layer: AshClickhouse.DataLayer,
          domain: nil

        import AshClickhouse.DataLayer.Dsl.Macros

        clickhouse do
          table("bad_default_table")
          repo(AshClickhouse.TestRepo)
        end

        attributes do
          uuid_primary_key(:id)
          attribute(:weird, :map, default: %{a: 1}, allow_nil?: false)
        end
      end

      assert_raise AshClickhouse.Error.ConfigurationError,
                   ~r/Unsupported default/,
                   fn -> Migration.create_table_cql(ResourceBadDefault) end
    end
  end
end
