defmodule AshClickhouse.DataLayerTest do
  @moduledoc "Unit tests for AshClickhouse.DataLayer feature support and helpers."
  use ExUnit.Case, async: true

  alias AshClickhouse.DataLayer

  describe "feature support (can?/2)" do
    test "supports core CRUD and query features" do
      assert DataLayer.can?(nil, :create)
      assert DataLayer.can?(nil, :read)
      assert DataLayer.can?(nil, :update)
      assert DataLayer.can?(nil, :destroy)
      assert DataLayer.can?(nil, :filter)
      assert DataLayer.can?(nil, :offset)
      assert DataLayer.can?(nil, :limit)
      assert DataLayer.can?(nil, :sort)
      assert DataLayer.can?(nil, :distinct)
      assert DataLayer.can?(nil, :bulk_create)
    end

    test "supports streaming reads" do
      assert DataLayer.can?(nil, :stream)
    end

    test "does not support unsupported features" do
      refute DataLayer.can?(nil, :transact)
      refute DataLayer.can?(nil, :lock)
      refute DataLayer.can?(nil, :keyset)
      refute DataLayer.can?(nil, :upsert)
      refute DataLayer.can?(nil, :join)
    end

    test "supports combination queries" do
      assert DataLayer.can?(nil, :combine)
      assert DataLayer.can?(nil, {:combine, :base})
      assert DataLayer.can?(nil, {:combine, :union})
      assert DataLayer.can?(nil, {:combine, :union_all})
      refute DataLayer.can?(nil, {:combine, :except})
      refute DataLayer.can?(nil, {:combine, :intersect})
    end
  end

  describe "qualified_table/1" do
    test "builds a qualified, backtick-quoted table name for a resource" do
      assert DataLayer.qualified_table(AshClickhouse.TestResource) ==
               "`ash_clickhouse_test`.`test_users`"
    end
  end

  describe "source/1" do
    test "resolves the table name from the DSL" do
      assert DataLayer.source(AshClickhouse.TestResource) == "test_users"
    end
  end

  # ==========================================================================
  # 9. can?/2 single source of truth via @supported_features
  # ==========================================================================

  describe "can?/2 supported features" do
    test "every feature in @supported_features resolves to true" do
      for feature <- DataLayer.supported_features() do
        assert DataLayer.can?(nil, feature), "expected #{inspect(feature)} to be supported"
      end
    end

    test "explicitly-unsupported features resolve to false" do
      for feature <- [
            :transact,
            :lock,
            :keyset,
            :upsert,
            {:atomic, :something},
            :aggregate_filter,
            :aggregate_sort,
            :update_many,
            :composite_type,
            :through_relationship,
            :bulk_create_with_partial_success,
            :bulk_upsert_return_skipped
          ] do
        refute DataLayer.can?(nil, feature), "expected #{inspect(feature)} to be unsupported"
      end
    end

    test ":offset and :calculate resolve via the MapSet fallback" do
      assert DataLayer.can?(nil, :offset)
      assert DataLayer.can?(nil, :calculate)
      assert DataLayer.can?(nil, :action_select)
    end
  end

  # ==========================================================================
  # 10. qualified_table/1 backtick-quotes the table name
  # ==========================================================================

  describe "qualified_table/1 backtick quoting" do
    test "quotes both database and table" do
      defmodule ResourceReservedWordTable do
        use Ash.Resource,
          data_layer: AshClickhouse.DataLayer,
          domain: nil

        import AshClickhouse.DataLayer.Dsl.Macros

        clickhouse do
          table("order")
          repo(AshClickhouse.TestRepo)
          database("select")
        end

        attributes do
          uuid_primary_key(:id)
        end
      end

      assert DataLayer.qualified_table(ResourceReservedWordTable) == "`select`.`order`"
    end
  end
end
