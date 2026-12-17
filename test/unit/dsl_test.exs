defmodule AshClickhouse.DslTest do
  @moduledoc "Unit tests for AshClickhouse.DataLayer.Dsl configuration parsing."
  use ExUnit.Case, async: true

  alias AshClickhouse.DataLayer.Dsl

  defmodule ResourceWithFullConfig do
    use Ash.Resource,
      data_layer: AshClickhouse.DataLayer,
      domain: nil

    import AshClickhouse.DataLayer.Dsl.Macros

    clickhouse do
      table("full_table")
      repo(AshClickhouse.TestRepo)
      database("full_db")
      engine("ReplacingMergeTree()")
      order_by("created_at")
      partition_by("toYYYYMM(created_at)")
      primary_key([:id])
      settings("index_granularity = 8192")
      base_filter(status: "active")
      default_context(%{tenant: "org_1"})
      description("a full config")
      migrate(false)
      insert_opts(async_insert: 1, wait_for_async_insert: 1)
      mutations_sync(1)
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:status, :string)
    end
  end

  describe "config getters" do
    test "read every configured value back" do
      assert Dsl.table(ResourceWithFullConfig) == "full_table"
      assert Dsl.repo(ResourceWithFullConfig) == AshClickhouse.TestRepo
      assert Dsl.database(ResourceWithFullConfig) == "full_db"
      assert Dsl.engine(ResourceWithFullConfig) == "ReplacingMergeTree()"
      assert Dsl.order_by(ResourceWithFullConfig) == "created_at"
      assert Dsl.partition_by(ResourceWithFullConfig) == "toYYYYMM(created_at)"
      assert Dsl.primary_key(ResourceWithFullConfig) == [:id]
      assert Dsl.settings(ResourceWithFullConfig) == "index_granularity = 8192"
      assert Dsl.base_filter(ResourceWithFullConfig) == [status: "active"]
      assert Dsl.default_context(ResourceWithFullConfig) == %{tenant: "org_1"}
      assert Dsl.description(ResourceWithFullConfig) == "a full config"
      refute Dsl.migrate?(ResourceWithFullConfig)

      assert Dsl.insert_opts(ResourceWithFullConfig) == [
               async_insert: 1,
               wait_for_async_insert: 1
             ]

      assert Dsl.mutations_sync(ResourceWithFullConfig) == 1
    end

    test "defaults when nothing is configured" do
      defmodule MinimalResource do
        use Ash.Resource,
          data_layer: AshClickhouse.DataLayer,
          domain: nil

        import AshClickhouse.DataLayer.Dsl.Macros

        clickhouse do
          table("minimal")
          repo(AshClickhouse.TestRepo)
        end

        attributes do
          uuid_primary_key(:id)
        end
      end

      assert Dsl.engine(MinimalResource) == "MergeTree()"
      assert Dsl.migrate?(MinimalResource)
      assert Dsl.database(MinimalResource) == nil
      assert Dsl.order_by(MinimalResource) == nil
      assert Dsl.insert_opts(MinimalResource) == []
      assert Dsl.mutations_sync(MinimalResource) == nil
    end
  end

  defmodule ResourceWithIndexes do
    use Ash.Resource,
      data_layer: AshClickhouse.DataLayer,
      domain: nil

    import AshClickhouse.DataLayer.Dsl.Macros

    clickhouse do
      table("indexed_table")
      repo(AshClickhouse.TestRepo)
      order_by("id")

      index(name: :idx_user_id, expression: "user_id", type: "bloom_filter")
      index(name: :idx_created_at, expression: "created_at", type: "minmax", granularity: 4)
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:user_id, :string)
      attribute(:created_at, :utc_datetime)
    end
  end

  describe "index DSL" do
    test "indexes are accumulated and read back via Dsl.indexes/1" do
      indexes = Dsl.indexes(ResourceWithIndexes)
      assert length(indexes) == 2

      assert Enum.find(indexes, fn idx -> idx.name == :idx_user_id end) == %{
               name: :idx_user_id,
               expression: "user_id",
               type: "bloom_filter",
               granularity: 1
             }

      assert Enum.find(indexes, fn idx -> idx.name == :idx_created_at end) == %{
               name: :idx_created_at,
               expression: "created_at",
               type: "minmax",
               granularity: 4
             }
    end

    test "a resource without indexes returns an empty list" do
      assert Dsl.indexes(ResourceWithFullConfig) == []
    end
  end

  describe "top-level-only DSL walk" do
    test "a nested call shaped like a DSL key inside a value is not rewritten" do
      # `partition_by` receives an expression that itself contains a call named
      # `table` (a helper macro imported into the module). Because the DSL only
      # rewrites top-level statements, the inner `table(...)` must NOT be
      # misinterpreted as the `table` DSL setter.
      defmodule TableHelper do
        defmacro table(_), do: "ignored"
      end

      defmodule ResourceWithNestedHelper do
        use Ash.Resource,
          data_layer: AshClickhouse.DataLayer,
          domain: nil

        import AshClickhouse.DataLayer.Dsl.Macros
        import TableHelper

        clickhouse do
          repo(AshClickhouse.TestRepo)
          table("nested_table")
          partition_by(table(:something))
        end

        attributes do
          uuid_primary_key(:id)
        end
      end

      assert Dsl.table(ResourceWithNestedHelper) == "nested_table"
      # The inner `table(:something)` must NOT be rewritten into a table setter,
      # so `partition_by` keeps the helper's expanded value verbatim.
      assert Dsl.partition_by(ResourceWithNestedHelper) == "ignored"
    end
  end

  # ==========================================================================
  # 6. index DSL macro is robust to key order
  # ==========================================================================

  describe "index DSL macro key order" do
    test "compiles when keys are given in a different order" do
      defmodule ResourceIndexReordered do
        use Ash.Resource,
          data_layer: AshClickhouse.DataLayer,
          domain: nil

        import AshClickhouse.DataLayer.Dsl.Macros

        clickhouse do
          table("reordered_index_table")
          repo(AshClickhouse.TestRepo)
          order_by("id")

          index(expression: "user_id", type: "bloom_filter", name: :idx_user_id)
        end

        attributes do
          uuid_primary_key(:id)
          attribute(:user_id, :string)
        end
      end

      indexes = Dsl.indexes(ResourceIndexReordered)

      assert [
               %{name: :idx_user_id, expression: "user_id", type: "bloom_filter", granularity: 1}
             ] = indexes
    end

    test "raises a clear error when required index keys are missing" do
      assert_raise ArgumentError, ~r/requires at least/, fn ->
        defmodule ResourceIndexMissingKeys do
          use Ash.Resource,
            data_layer: AshClickhouse.DataLayer,
            domain: nil

          import AshClickhouse.DataLayer.Dsl.Macros

          clickhouse do
            table("missing_keys_table")
            repo(AshClickhouse.TestRepo)
            order_by("id")

            index(name: :idx_x, type: "minmax")
          end

          attributes do
            uuid_primary_key(:id)
          end
        end
      end
    end
  end

  # ==========================================================================
  # 6b. duplicate index name is rejected
  # ==========================================================================

  describe "duplicate index names" do
    test "raises when two indexes share a name" do
      assert_raise ArgumentError, ~r/Duplicate ClickHouse index name/, fn ->
        defmodule ResourceDuplicateIndex do
          use Ash.Resource,
            data_layer: AshClickhouse.DataLayer,
            domain: nil

          import AshClickhouse.DataLayer.Dsl.Macros

          clickhouse do
            table("dup_index_table")
            repo(AshClickhouse.TestRepo)
            order_by("id")

            index(name: :idx_same, expression: "a", type: "minmax")
            index(name: :idx_same, expression: "b", type: "minmax")
          end

          attributes do
            uuid_primary_key(:id)
            attribute(:a, :string)
            attribute(:b, :string)
          end
        end
      end
    end
  end

  # ==========================================================================
  # 12. DSL setters validate their argument types
  # ==========================================================================

  describe "DSL setter type validation" do
    test "primary_key rejects a bare atom instead of a list" do
      assert_raise FunctionClauseError, fn ->
        defmodule ResourceBadPrimaryKey do
          use Ash.Resource,
            data_layer: AshClickhouse.DataLayer,
            domain: nil

          import AshClickhouse.DataLayer.Dsl.Macros

          clickhouse do
            table("bad_pk_table")
            repo(AshClickhouse.TestRepo)
            primary_key(:id)
          end

          attributes do
            uuid_primary_key(:id)
          end
        end
      end
    end

    test "table rejects a non-binary value" do
      assert_raise FunctionClauseError, fn ->
        defmodule ResourceBadTable do
          use Ash.Resource,
            data_layer: AshClickhouse.DataLayer,
            domain: nil

          import AshClickhouse.DataLayer.Dsl.Macros

          clickhouse do
            repo(AshClickhouse.TestRepo)
            table(:not_a_string)
          end

          attributes do
            uuid_primary_key(:id)
          end
        end
      end
    end

    test "valid list/string values still compile" do
      defmodule ResourceGoodPrimaryKey do
        use Ash.Resource,
          data_layer: AshClickhouse.DataLayer,
          domain: nil

        import AshClickhouse.DataLayer.Dsl.Macros

        clickhouse do
          table("good_pk_table")
          repo(AshClickhouse.TestRepo)
          primary_key([:id, :tenant])
        end

        attributes do
          uuid_primary_key(:id)
          attribute(:tenant, :string)
        end
      end

      assert Dsl.primary_key(ResourceGoodPrimaryKey) == [:id, :tenant]
    end
  end

  # ==========================================================================
  # 17. Dsl.get_config/3 no longer rescues FunctionClauseError
  # ==========================================================================

  describe "Dsl.get_config/3" do
    test "returns default for a resource without the config function" do
      defmodule PlainModule do
      end

      # `Dsl.table/1` reads via the private `get_config/3`, which returns the
      # configured value or the default (nil) when `__ash_clickhouse__/1` is
      # not exported.
      assert Dsl.table(PlainModule) == nil
    end

    test "returns the configured value when present" do
      assert Dsl.table(AshClickhouse.TestResource) == "test_users"
    end
  end
end
