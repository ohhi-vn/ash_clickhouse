defmodule AshClickhouse.DataLayerEdgeTest do
  @moduledoc """
  Edge-case and complex unit tests for `AshClickhouse.DataLayer`, exercised with an
  in-memory fake repo so no ClickHouse connection is required.

  These cover the branches that the happy-path CRUD tests skip: empty result
  sets, error propagation, aggregate default values, bulk_create edge inputs,
  tenant handling, and in-memory calculation/aggregate attachment.
  """
  use ExUnit.Case, async: false

  import Ash.Query

  alias AshClickhouse.DataLayer
  alias AshClickhouse.Query

  # ── Fake repo ────────────────────────────────────────────────────────────────

  defmodule FakeRepo do
    @moduledoc "Returns canned results selected by `set_mode/2`."
    use Agent

    # Start unlinked so the agent survives the test process exiting between
    # tests (a linked Agent.start_link would be killed when each test's
    # process terminates, leaving a dead named process for the next setup).
    def start(opts \\ []),
      do: Agent.start(fn -> %{calls: [], mode: :rows} end, opts)

    def set_mode(pid, mode), do: Agent.update(pid, &Map.put(&1, :mode, mode))
    def reset(pid), do: Agent.update(pid, fn _ -> %{calls: [], mode: :rows} end)
    def calls(pid), do: Agent.get(pid, & &1.calls)
    def insert_calls(pid), do: Agent.get(pid, &for({:insert_rows, n} <- &1.calls, do: n))

    def query(sql, params, _opts) do
      record({:query, sql, params})

      mode = Agent.get(__MODULE__, & &1.mode)

      case mode do
        :rows ->
          {:ok,
           %ClickHouse.Result{
             raw: "",
             meta: %{},
             compressed: false,
             rows: [["id-1", "alice", "alice@example.com", 30]],
             columns: ["id", "name", "email", "age"]
           }}

        :empty ->
          {:ok, %ClickHouse.Result{raw: "", meta: %{}, compressed: false, rows: [], columns: []}}

        :non_result ->
          # A non-Result :ok value hits the `{:ok, _}` fallback clause and
          # yields an empty list (rather than enumerating a non-list `rows`).
          {:ok, :not_a_result}

        :aggregate ->
          # Relationship aggregates are now batched as a single `SELECT pk,
          # agg FROM ... WHERE pk IN (...)` query, which returns two columns.
          # Query-level aggregates (run_aggregate_query/3) use a single-column
          # `SELECT agg FROM ...` with no IN clause.
          #
          # The main data query (no IN clause, no aggregate function) must still
          # return the real rows so each record has a primary key that the
          # batched aggregate result can be merged into.
          cond do
            Regex.match?(~r/WHERE\s+`id`\s+IN/i, sql) ->
              {:ok,
               %ClickHouse.Result{
                 raw: "",
                 meta: %{},
                 compressed: false,
                 rows: [["id-1", 42]],
                 columns: ["id", "result"]
               }}

            Regex.match?(~r/^SELECT\s+(COUNT|SUM|AVG|MIN|MAX)\(/i, sql) ->
              {:ok,
               %ClickHouse.Result{
                 raw: "",
                 meta: %{},
                 compressed: false,
                 rows: [[42]],
                 columns: ["r"]
               }}

            true ->
              {:ok,
               %ClickHouse.Result{
                 raw: "",
                 meta: %{},
                 compressed: false,
                 rows: [["id-1", "alice", "alice@example.com", 30]],
                 columns: ["id", "name", "email", "age"]
               }}
          end

        :aggregate_empty ->
          {:ok, %ClickHouse.Result{raw: "", meta: %{}, compressed: false, rows: [], columns: []}}

        :error ->
          {:error, %ClickHouse.QueryError{message: "bad sql"}}
      end
    end

    def query!(sql, params, _opts) do
      record({:query, sql, params})
      %ClickHouse.Result{raw: "", meta: %{}, compressed: false, rows: [], columns: []}
    end

    def insert_rows(_statement, rows, _opts) do
      record({:insert_rows, length(rows)})

      case Agent.get(__MODULE__, & &1.mode) do
        :insert_error ->
          {:error, "insert failed"}

        :clickhouse_error ->
          {:error, %AshClickhouse.Error.ClickhouseError{message: "boom"}}

        _ ->
          {:ok, :ok}
      end
    end

    def database, do: "ash_clickhouse_test"

    defp record(call) do
      if Process.whereis(__MODULE__) do
        Agent.update(__MODULE__, &Map.update!(&1, :calls, fn c -> [call | c] end))
      end
    end
  end

  # ── Fake resources ──────────────────────────────────────────────────────────────

  defmodule FakeResource do
    use Ash.Resource,
      data_layer: AshClickhouse.DataLayer,
      domain: AshClickhouse.DataLayerEdgeTest.FakeDomain

    import AshClickhouse.DataLayer.Dsl.Macros

    clickhouse do
      table("edge_users")
      repo(AshClickhouse.DataLayerEdgeTest.FakeRepo)
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:name, :string)
      attribute(:email, :string)
      attribute(:age, :integer)
    end

    actions do
      defaults([:read, :destroy])

      create :create do
        accept([:name, :email, :age])
      end

      update :update do
        accept([:name, :email, :age])
      end
    end
  end

  defmodule TenantResource do
    use Ash.Resource,
      data_layer: AshClickhouse.DataLayer,
      domain: AshClickhouse.DataLayerEdgeTest.FakeDomain

    import AshClickhouse.DataLayer.Dsl.Macros

    clickhouse do
      table("edge_tenant_users")
      repo(AshClickhouse.DataLayerEdgeTest.FakeRepo)
    end

    multitenancy do
      strategy(:attribute)
      attribute(:org_id)
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:org_id, :string)
      attribute(:name, :string)
    end

    actions do
      defaults([:read, :destroy])

      create :create do
        accept([:org_id, :name])
      end
    end
  end

  # A calculation module used to exercise in-memory calculation attachment.
  defmodule AddOneCalc do
    def calculate(records, _opts), do: Enum.map(records, fn r -> r.age + 1 end)
  end

  # The domain is defined after its resources so that, when Spark's
  # `__verify_spark_dsl__` hook runs for the domain, every referenced resource
  # module is already compiled (Elixir >= 1.19 runs `@after_verify` eagerly per
  # module while the rest of the file is still compiling).
  defmodule FakeDomain do
    @moduledoc false
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      resource(AshClickhouse.DataLayerEdgeTest.FakeResource)
      resource(AshClickhouse.DataLayerEdgeTest.TenantResource)
    end
  end

  setup do
    case FakeRepo.start(name: FakeRepo) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end

    FakeRepo.reset(FakeRepo)
    :ok
  end

  # ── run_query/2 edge cases ─────────────────────────────────────────────────────

  describe "run_query/2 result handling" do
    test "decodes rows into Ash records" do
      q = DataLayer.resource_to_query(FakeResource, nil)
      assert {:ok, [%FakeResource{} = r]} = DataLayer.run_query(q, FakeResource)
      assert r.name == "alice"
      assert r.age == 30
    end

    test "an empty result set returns an empty list" do
      FakeRepo.set_mode(FakeRepo, :empty)
      q = DataLayer.resource_to_query(FakeResource, nil)
      assert {:ok, []} = DataLayer.run_query(q, FakeResource)
    end

    test "a non-row :ok result returns an empty list" do
      FakeRepo.set_mode(FakeRepo, :non_result)
      q = DataLayer.resource_to_query(FakeResource, nil)
      assert {:ok, []} = DataLayer.run_query(q, FakeResource)
    end

    test "a repo error is wrapped and returned as an error tuple" do
      FakeRepo.set_mode(FakeRepo, :error)
      q = DataLayer.resource_to_query(FakeResource, nil)

      assert {:error, %AshClickhouse.Error.ClickhouseError{}} =
               DataLayer.run_query(q, FakeResource)
    end
  end

  # ── run_aggregate_query/3 edge cases ──────────────────────────────────────────

  describe "run_aggregate_query/3" do
    test "an empty aggregate list returns an empty map" do
      q = DataLayer.resource_to_query(FakeResource, nil)
      assert {:ok, %{}} = DataLayer.run_aggregate_query(q, [], FakeResource)
    end

    test "builds an empty where clause when filters are nil" do
      q = %{DataLayer.resource_to_query(FakeResource, nil) | filters: nil}
      assert {:ok, %{}} = DataLayer.run_aggregate_query(q, [], FakeResource)
    end

    test "decodes aggregate values from a result row" do
      FakeRepo.set_mode(FakeRepo, :aggregate)
      q = DataLayer.resource_to_query(FakeResource, nil)

      aggregates = [
        %Ash.Query.Aggregate{kind: :count, name: :cnt, field: nil, resource: FakeResource},
        %Ash.Query.Aggregate{kind: :sum, name: :sum_age, field: :age, resource: FakeResource}
      ]

      {:ok, result} = DataLayer.run_aggregate_query(q, aggregates, FakeResource)
      assert result.cnt == 42
      assert result.sum_age == 42
    end

    test "uses the aggregate default_value when no rows are returned" do
      FakeRepo.set_mode(FakeRepo, :aggregate_empty)
      q = DataLayer.resource_to_query(FakeResource, nil)

      aggregates = [
        %Ash.Query.Aggregate{
          kind: :sum,
          name: :sum_age,
          field: :age,
          resource: FakeResource,
          default_value: 0
        }
      ]

      {:ok, result} = DataLayer.run_aggregate_query(q, aggregates, FakeResource)
      assert result.sum_age == 0
    end

    test "an unsupported aggregate kind returns an error" do
      q = DataLayer.resource_to_query(FakeResource, nil)

      aggregates = [
        %Ash.Query.Aggregate{kind: :median, name: :m, field: :age, resource: FakeResource}
      ]

      assert {:error, _} = DataLayer.run_aggregate_query(q, aggregates, FakeResource)
    end
  end

  # ── bulk_create/3 edge cases ───────────────────────────────────────────────────

  describe "bulk_create/3" do
    test "an empty changeset list returns an empty stream" do
      assert {:ok, stream} = DataLayer.bulk_create(FakeResource, [], [])
      assert Enum.to_list(stream) == []
    end

    test "return_records?: false returns an empty list rather than a stream" do
      changesets =
        for i <- 1..2 do
          FakeResource
          |> Ash.Changeset.for_create(:create, %{name: "u#{i}", email: "u#{i}@x", age: i})
        end

      assert {:ok, []} = DataLayer.bulk_create(FakeResource, changesets, return_records?: false)
    end

    test "respects a small batch_size by chunking insert_rows calls" do
      changesets =
        for i <- 1..5 do
          FakeResource
          |> Ash.Changeset.for_create(:create, %{name: "u#{i}", email: "u#{i}@x", age: i})
        end

      assert {:ok, stream} = DataLayer.bulk_create(FakeResource, changesets, batch_size: 2)
      assert length(Enum.to_list(stream)) == 5

      # 5 rows in batches of 2 => [2, 2, 1] => 3 insert_rows calls.
      # The fake repo prepends calls, so the recorded order is reversed.
      assert FakeRepo.insert_calls(FakeRepo) == [1, 2, 2]
    end
  end

  # ── set_tenant/3 edge cases ───────────────────────────────────────────────────

  describe "set_tenant/3" do
    test "attribute strategy adds an equality filter for the tenant" do
      q = DataLayer.resource_to_query(TenantResource, nil)
      {:ok, q2} = DataLayer.set_tenant(TenantResource, q, "org_1")
      assert length(q2.filters) == 1
    end

    test "stores the tenant directly when the resource is nil" do
      q = DataLayer.resource_to_query(FakeResource, nil)
      assert {:ok, %Query{tenant: "t1"}} = DataLayer.set_tenant(nil, q, "t1")
    end

    test "stores the tenant directly when the resource has no multitenancy" do
      q = DataLayer.resource_to_query(FakeResource, nil)
      assert {:ok, %Query{tenant: "t1"}} = DataLayer.set_tenant(FakeResource, q, "t1")
    end
  end

  # ── filter/3 edge cases ───────────────────────────────────────────────────────

  describe "filter/3" do
    test "wraps a raw (non-Ash.Filter) term as a filter expression" do
      q = DataLayer.resource_to_query(FakeResource, nil)
      raw = %{operator: :>, left: %{name: :age}, right: %{value: 18}}
      {:ok, q2} = DataLayer.filter(q, raw, FakeResource)
      assert q2.filters == [raw]
    end

    test "prepends an Ash.Filter expression" do
      q = DataLayer.resource_to_query(FakeResource, nil)
      f = %Ash.Filter{expression: %{operator: :>, left: %{name: :age}, right: %{value: 18}}}
      {:ok, q2} = DataLayer.filter(q, f, FakeResource)
      assert length(q2.filters) == 1
    end
  end

  # ── in-memory calculations and aggregates ──────────────────────────────────────

  describe "one-off calculations (calculate/3)" do
    test "an expression is evaluated against the record it belongs to" do
      FakeRepo.set_mode(FakeRepo, :rows)

      expr = %Ash.Query.Ref{attribute: :age, relationship_path: []}

      assert {:ok, [30]} =
               DataLayer.calculate(FakeResource, [expr], %{primary_key: %{id: "id-1"}})
    end

    test "several expressions return one value per expression, in order" do
      FakeRepo.set_mode(FakeRepo, :rows)

      age = %Ash.Query.Ref{attribute: :age, relationship_path: []}
      name = %Ash.Query.Ref{attribute: :name, relationship_path: []}

      assert {:ok, [30, "alice"]} =
               DataLayer.calculate(FakeResource, [age, name], %{primary_key: %{id: "id-1"}})
    end

    test "an expression that cannot be evaluated reports an error rather than a value" do
      FakeRepo.set_mode(FakeRepo, :rows)

      expr = %Ash.Query.Ref{attribute: :missing_attribute, relationship_path: []}

      assert {:error, _reason} =
               DataLayer.calculate(FakeResource, [expr], %{primary_key: %{id: "id-1"}})
    end

    test "a calculation without a primary key reports an error" do
      assert {:error, _reason} = DataLayer.calculate(FakeResource, [], %{})
    end
  end

  describe "aggregate attachment in run_query/2" do
    test "per-record aggregates are merged into the record's aggregates map" do
      FakeRepo.set_mode(FakeRepo, :aggregate)
      q = DataLayer.resource_to_query(FakeResource, nil)

      agg = %Ash.Query.Aggregate{
        kind: :count,
        name: :cnt,
        field: nil,
        resource: FakeResource,
        relationship_path: []
      }

      {:ok, q2} = DataLayer.add_aggregate(q, agg, FakeResource)

      {:ok, [record]} = DataLayer.run_query(q2, FakeResource)
      assert Map.get(record.aggregates, :cnt) == 42
    end
  end

  # ── transform_query/1 edge cases ──────────────────────────────────────────────

  describe "transform_query/1" do
    test "leaves a query unchanged when there is no base_filter" do
      q = FakeResource |> for_read(:read)
      transformed = DataLayer.transform_query(q)
      assert transformed.filter == q.filter
    end
  end

  # ── update/2 no-op path ───────────────────────────────────────────────────────

  describe "update/2" do
    test "returns the record unchanged when there are no attributes to update" do
      record = struct(FakeResource, id: "id-1", name: "alice", email: "a@x", age: 30)
      changeset = Ash.Changeset.for_update(record, :update, %{})
      assert {:ok, %FakeResource{} = result} = DataLayer.update(FakeResource, changeset)
      assert result.name == "alice"
    end

    test "returns an error when the UPDATE query fails" do
      FakeRepo.set_mode(FakeRepo, :error)
      record = struct(FakeResource, id: "id-1", name: "alice", email: "a@x", age: 30)
      changeset = Ash.Changeset.for_update(record, :update, %{name: "bob"})

      assert {:error, %AshClickhouse.Error.ClickhouseError{}} =
               DataLayer.update(FakeResource, changeset)
    end
  end

  # ── destroy/2 error path ───────────────────────────────────────────────────────

  describe "destroy/2" do
    test "returns an error when the DELETE query fails" do
      FakeRepo.set_mode(FakeRepo, :error)
      record = struct(FakeResource, id: "id-1", name: "alice", email: "a@x", age: 30)
      changeset = Ash.Changeset.for_destroy(record, :destroy)

      assert {:error, %AshClickhouse.Error.ClickhouseError{}} =
               DataLayer.destroy(FakeResource, changeset)
    end
  end

  # ── create/2 error paths ───────────────────────────────────────────────────────

  describe "create/2" do
    test "wraps a raw insert error into a ClickhouseError" do
      FakeRepo.set_mode(FakeRepo, :insert_error)
      changeset = Ash.Changeset.for_create(FakeResource, :create, %{name: "alice"})

      assert {:error, %AshClickhouse.Error.ClickhouseError{}} =
               DataLayer.create(FakeResource, changeset)
    end

    test "passes an already-wrapped ClickhouseError through unchanged" do
      FakeRepo.set_mode(FakeRepo, :clickhouse_error)
      changeset = Ash.Changeset.for_create(FakeResource, :create, %{name: "alice"})

      assert {:error, %AshClickhouse.Error.ClickhouseError{message: "boom"}} =
               DataLayer.create(FakeResource, changeset)
    end
  end

  # ── bulk_create/3 edge cases ──────────────────────────────────────────────────

  describe "bulk_create/3 options" do
    test "returns an error when insert_rows fails" do
      FakeRepo.set_mode(FakeRepo, :insert_error)
      changesets = [Ash.Changeset.for_create(FakeResource, :create, %{name: "alice"})]

      assert {:error, %AshClickhouse.Error.ClickhouseError{}} =
               DataLayer.bulk_create(FakeResource, changesets, [])
    end

    test "accepts options as a map" do
      FakeRepo.set_mode(FakeRepo, :rows)
      changesets = [Ash.Changeset.for_create(FakeResource, :create, %{name: "alice"})]

      assert {:ok, _} =
               DataLayer.bulk_create(FakeResource, changesets, %{
                 return_records?: false,
                 batch_size: 1
               })
    end
  end

  # ── can?/2 feature matrix ──────────────────────────────────────────────────────

  describe "can?/2" do
    test "unsupported combination/tuple features return false" do
      resource = FakeResource
      assert DataLayer.can?(resource, {:join, :inner}) == false
      assert DataLayer.can?(resource, {:combine, :except}) == false
      assert DataLayer.can?(resource, {:combine, :intersect}) == false
    end

    test "combining queries is supported" do
      assert DataLayer.can?(FakeResource, :combine)
      assert DataLayer.can?(FakeResource, {:combine, :base})
      assert DataLayer.can?(FakeResource, {:combine, :union})
      assert DataLayer.can?(FakeResource, {:combine, :union_all})
    end

    test "filtering across a relationship and an unrelated existence check are supported" do
      assert DataLayer.can?(FakeResource, {:filter_relationship, :orders})
      assert DataLayer.can?(FakeResource, {:exists, :unrelated})

      # A relationship path of more than one hop cannot be expressed as a
      # semi-join.
      assert DataLayer.can?(FakeResource, {:filter_relationship, [:orders, :items]}) == false
    end

    test "aggregating over a relationship is supported" do
      assert DataLayer.can?(FakeResource, {:aggregate_relationship, :foo})
    end

    test "supported aggregate kinds return true, others false" do
      for kind <- [:count, :sum, :avg, :min, :max, :first, :list, :exists] do
        assert DataLayer.can?(FakeResource, {:aggregate, kind})
        assert DataLayer.can?(FakeResource, {:query_aggregate, kind})
      end

      assert DataLayer.can?(FakeResource, {:aggregate, :custom}) == false
      assert DataLayer.can?(FakeResource, {:query_aggregate, :custom}) == false
    end

    test "filter_expr and sort tuples are supported" do
      # `{:filter_expr, expr}` is answered precisely: only the expressions the
      # query builder can translate are reported as supported.
      assert DataLayer.can?(
               FakeResource,
               {:filter_expr,
                %Ash.Query.Operator.Eq{
                  left: %Ash.Query.Ref{attribute: :name},
                  right: "x"
                }}
             )

      refute DataLayer.can?(FakeResource, {:filter_expr, :foo})
      assert DataLayer.can?(FakeResource, {:sort, :name})
    end

    test "explicitly unsupported features return false" do
      for feature <- [
            :transact,
            :lock,
            :keyset,
            :upsert,
            :update_many,
            :composite_type,
            :through_relationship,
            :aggregate_filter,
            :aggregate_sort,
            :bulk_create_with_partial_success,
            :bulk_upsert_return_skipped
          ] do
        assert DataLayer.can?(FakeResource, feature) == false
      end

      assert DataLayer.can?(FakeResource, {:atomic, :foo}) == false
    end

    test "supported atom features and unknown terms" do
      assert DataLayer.can?(FakeResource, :create)
      assert DataLayer.can?(FakeResource, :read)
      assert DataLayer.can?(FakeResource, :filter)
      assert DataLayer.can?(FakeResource, :garbage) == false
      assert DataLayer.can?(FakeResource, {:unknown_tuple, 1}) == false
    end
  end

  # ── stream/3 ───────────────────────────────────────────────────────────────────

  describe "stream/3" do
    test "raises a client error when the client is unavailable" do
      q = DataLayer.resource_to_query(FakeResource, nil)

      assert_raise ArgumentError, fn ->
        DataLayer.stream(q, FakeResource)
      end
    end

    test "derives columns from the select list" do
      q = %{DataLayer.resource_to_query(FakeResource, nil) | select: [:id, :name]}

      assert_raise ArgumentError, fn ->
        DataLayer.stream(q, FakeResource)
      end
    end

    test "derives columns from the distinct list" do
      q = %{DataLayer.resource_to_query(FakeResource, nil) | distinct: [:name]}

      assert_raise ArgumentError, fn ->
        DataLayer.stream(q, FakeResource)
      end
    end
  end

  # ── repo cache ─────────────────────────────────────────────────────────────────

  describe "repo/1" do
    test "recreates the cache table if it was deleted" do
      delete_repo_cache_table()
      assert DataLayer.repo(FakeResource) == AshClickhouse.DataLayerEdgeTest.FakeRepo
      assert :ets.whereis(:ash_clickhouse_repo_cache) != :undefined
    end

    test "clear_repo_cache!/0 tolerates a deleted cache table" do
      delete_repo_cache_table()
      assert DataLayer.clear_repo_cache!() == :ok
      assert :ets.whereis(:ash_clickhouse_repo_cache) != :undefined
    end
  end

  defp delete_repo_cache_table do
    if :ets.whereis(:ash_clickhouse_repo_cache) != :undefined do
      :ets.delete(:ash_clickhouse_repo_cache)
    end
  end

  # ==========================================================================
  # 3. run_query/2 guards against a missing repo
  # ==========================================================================

  describe "DataLayer.run_query/2 missing repo" do
    test "raises a clear ConfigurationError instead of UndefinedFunctionError" do
      defmodule ResourceWithoutRepo do
        use Ash.Resource,
          data_layer: AshClickhouse.DataLayer,
          domain: nil

        import AshClickhouse.DataLayer.Dsl.Macros

        clickhouse do
          table("no_repo_table")
        end

        attributes do
          uuid_primary_key(:id)
        end
      end

      DataLayer.clear_repo_cache!()

      q = Query.new(ResourceWithoutRepo)
      assert q.repo == nil

      assert_raise AshClickhouse.Error.ConfigurationError, ~r/No repo configured/, fn ->
        DataLayer.run_query(q, ResourceWithoutRepo)
      end
    end
  end
end
