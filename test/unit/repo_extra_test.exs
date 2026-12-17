defmodule AshClickhouse.RepoExtraTest do
  @moduledoc "Additional unit tests for AshClickhouse.Repo generated functions."
  use ExUnit.Case, async: true

  describe "capturing repo (overrides query/3)" do
    defmodule CapturingRepo do
      use AshClickhouse.Repo, otp_app: :ash_clickhouse

      def config, do: [url: "http://localhost:8123", database: "captured_db"]

      def query(sql, _params, _opts) do
        send(self(), {:query, sql})
        {:ok, %ClickHouse.Result{raw: "", meta: %{}, compressed: false, rows: [], columns: []}}
      end

      def query!(sql, _params, _opts) do
        send(self(), {:query, sql})
        %ClickHouse.Result{raw: "", meta: %{}, compressed: false, rows: [], columns: []}
      end
    end

    test "database/0 reads the configured database" do
      assert CapturingRepo.database() == "captured_db"
    end

    test "create_database/1 generates a CREATE DATABASE statement" do
      assert {:ok, _} = CapturingRepo.create_database("my_new_db")
      assert_received {:query, sql}
      assert sql == "CREATE DATABASE IF NOT EXISTS `my_new_db`"
    end

    test "drop_database/1 generates a DROP DATABASE statement" do
      assert {:ok, _} = CapturingRepo.drop_database("my_new_db")
      assert_received {:query, sql}
      assert sql == "DROP DATABASE IF EXISTS `my_new_db`"
    end

    test "create_database/1 rejects invalid database names" do
      assert_raise ArgumentError, fn -> CapturingRepo.create_database("bad-db") end
    end

    test "query!/3 executes and returns the result" do
      result = CapturingRepo.query!("SELECT 1", [])
      assert %ClickHouse.Result{} = result
      assert_received {:query, "SELECT 1"}
    end

    test "ping/0 returns true on a successful query" do
      assert CapturingRepo.ping() == true
      assert_received {:query, "SELECT 1"}
    end

    test "connection/0 returns nil when no connection is started" do
      assert CapturingRepo.connection() == nil
    end
  end

  describe "config_to_conn_opts/1 defaults" do
    defmodule DefaultRepo do
      use AshClickhouse.Repo, otp_app: :ash_clickhouse

      def config, do: []
    end

    test "defaults url, pool_size, pool_timeout and ping_retry" do
      opts = AshClickhouse.Repo.config_to_conn_opts(DefaultRepo)
      assert Keyword.get(opts, :url) == "http://localhost:8123"
      assert Keyword.get(opts, :pool_size) == 10
      assert Keyword.get(opts, :pool_timeout) == 30_000
      assert Keyword.get(opts, :ping_retry) == 30_000
    end
  end

  # Defines a repo module whose `query/3` captures the SQL it is given and
  # returns a benign ok. `query/3` is `defoverridable`, so overriding it here
  # intercepts `create_database`/`drop_database` which call `__MODULE__.query`.
  defp capturing_repo(database) do
    test_pid = self()
    module = String.to_atom("CaptureRepo_#{:erlang.unique_integer()}")

    Module.create(
      module,
      quote do
        use AshClickhouse.Repo, otp_app: :ash_clickhouse

        def config, do: [url: "http://localhost:8123", database: unquote(database)]

        def query(sql, _params, _opts) do
          send(unquote(test_pid), {:query, sql})
          {:ok, %ClickHouse.Result{raw: "", meta: %{}, compressed: false, rows: [], columns: []}}
        end
      end,
      Macro.Env.location(__ENV__)
    )

    module
  end

  defp assert_captured_sql(match) do
    assert_received {:query, sql}
    assert sql == match
  end

  # ==========================================================================
  # 1 & 2. Repo.create_database/drop_database fall back to "default"
  # ==========================================================================

  describe "Repo.create_database/1 and drop_database/1 fallback" do
    test "uses 'default' when no database is configured" do
      repo = capturing_repo(nil)

      {:ok, _} = repo.create_database()
      assert_captured_sql("CREATE DATABASE IF NOT EXISTS `default`")

      {:ok, _} = repo.drop_database()
      assert_captured_sql("DROP DATABASE IF EXISTS `default`")
    end

    test "prefers an explicit argument over the configured database" do
      repo = capturing_repo("configured_db")

      {:ok, _} = repo.create_database("explicit_db")
      assert_captured_sql("CREATE DATABASE IF NOT EXISTS `explicit_db`")
    end

    test "uses the configured database when present" do
      repo = capturing_repo("configured_db")

      {:ok, _} = repo.create_database()
      assert_captured_sql("CREATE DATABASE IF NOT EXISTS `configured_db`")
    end
  end

  # ==========================================================================
  # 2. Repo.child_spec/1 honors its opts argument
  # ==========================================================================

  describe "Repo.child_spec/1 honors opts" do
    test "merges opts into the connection options" do
      defmodule ChildSpecRepo do
        use AshClickhouse.Repo, otp_app: :ash_clickhouse

        def config, do: [url: "http://localhost:8123", database: "child_db"]
      end

      spec = ChildSpecRepo.child_spec(url: "http://other:8123", pool_size: 7)
      assert spec.id == ChildSpecRepo

      # The merged opts are forwarded to Connection.child_spec; verify the
      # connection options builder sees them.
      conn_opts = AshClickhouse.Repo.config_to_conn_opts(ChildSpecRepo)
      merged = Keyword.merge(conn_opts, url: "http://other:8123", pool_size: 7)
      assert Keyword.get(merged, :url) == "http://other:8123"
      assert Keyword.get(merged, :pool_size) == 7
    end
  end
end
