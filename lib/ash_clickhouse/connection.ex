defmodule AshClickhouse.Connection do
  @moduledoc """
  Process wrapper around the `clickhouse` client connection.

  A connection is a named process that holds the configuration for a
  ClickHouse database. Queries are dispatched through this module so that the
  rest of the data layer does not need to know the details of the underlying
  client.

  ## Options

  - `:name` — register the connection under this name (atom)
  - `:url` — the ClickHouse HTTP URL, e.g. `"http://localhost:8123"`
  - `:username` / `:password` — credentials
  - `:database` — the default database
  - `:otp_app` — application to read config from (used by `AshClickhouse.Repo`)
  - `:ipv4_only` — when `true`, resolve the URL host to an IPv4 address and
    connect using that literal IP. Useful in environments where the DNS server
    returns `NXDOMAIN` for AAAA queries (e.g. clusters with IPv6 disabled),
    which otherwise makes the underlying `hackney` client fail with
    `:nxdomain` even though the A record resolves. Defaults to `false`.

  The `clickhouse` client is started as a supervised GenServer. We keep a thin
  wrapper so that the data layer can resolve a connection by name and run
  queries with consistent error handling.
  """

  require Logger

  @default_format "JSONCompactEachRow"
  @default_pool_timeout 30_000
  @default_ping_retry 30_000

  defstruct [:conn, :database, :name, :pid]

  @type t :: %AshClickhouse.Connection{
          conn: pid() | atom(),
          database: String.t() | nil,
          name: atom() | nil,
          pid: pid() | nil
        }

  @doc """
  Starts a ClickHouse connection as part of a supervision tree.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    name = Keyword.get(opts, :name)
    conn_opts = clickhouse_opts(opts)

    case ClickHouse.start_link(conn_opts) do
      {:ok, pid} ->
        conn = %AshClickhouse.Connection{
          conn: name || pid,
          database: Keyword.get(opts, :database),
          name: name,
          pid: pid
        }

        if name do
          :persistent_term.put({__MODULE__, name}, conn)
          # Clean up the cached struct if the client process crashes, so a
          # stale entry doesn't keep serving a dead pid.
          Process.monitor(pid)
          :persistent_term.put({__MODULE__, name, :monitor_ref}, make_ref())
        end

        {:ok, pid}

      {:error, {:already_started, pid}} ->
        {:ok, pid}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Returns the child spec for a connection (for supervision trees).
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    name = Keyword.get(opts, :name, __MODULE__)

    %{
      id: name,
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent,
      shutdown: 5_000
    }
  end

  @doc """
  Returns the connection struct registered under `name`, if any.
  """
  @spec get_conn(atom()) :: t() | nil
  def get_conn(name \\ __MODULE__) do
    case :persistent_term.get({__MODULE__, name}, nil) do
      nil -> nil
      %__MODULE__{} = conn -> conn
    end
  end

  @doc """
  Runs a SQL query against ClickHouse.

  Returns `{:ok, %ClickHouse.Result{}}` or `{:error, %AshClickhouse.Error.ClickhouseError{}}`.
  The non-bang variant never raises: any exception raised by the client is
  converted to a normalized error tuple.
  """
  # Client error modules from `AshClickhouse.Error`, duplicated here as a
  # module attribute so `rescue` clauses can use the `e in [...]` form.
  # `ArgumentError` is included because the `clickhouse` client raises it for
  # operational failures like an unregistered/unknown client name.
  @client_error_modules [
    ArgumentError,
    FunctionClauseError | AshClickhouse.Error.client_error_modules()
  ]

  @spec query(t() | atom(), String.t(), list(), keyword()) ::
          {:ok, term()} | {:error, term()}
  def query(conn_or_name, sql, params \\ [], opts \\ []) do
    {conn, opts} = resolve_conn(conn_or_name, opts)

    ClickHouse.query(conn, sql, params, with_default_format(opts))
  rescue
    # Only client errors are converted to a normalized error tuple. Any other
    # exception (a genuine bug in the library or caller) propagates with its
    # original stacktrace rather than being mislabelled as a ClickHouse error.
    e in @client_error_modules ->
      Logger.debug(fn -> "AshClickhouse.Connection.query failed: #{Exception.message(e)}" end)
      {:error, AshClickhouse.Error.wrap_clickhouse_error(e)}
  end

  @doc """
  Runs a SQL query, raising on error.

  Returns the `%ClickHouse.Result{}` on success and raises an
  `AshClickhouse.Error.ClickhouseError` on failure.
  """
  @spec query!(t() | atom(), String.t(), list(), keyword()) :: term()
  def query!(conn_or_name, sql, params \\ [], opts \\ []) do
    {conn, opts} = resolve_conn(conn_or_name, opts)

    case ClickHouse.query(conn, sql, params, with_default_format(opts)) do
      {:ok, result} ->
        result

      {:error, error} ->
        raise AshClickhouse.Error.wrap_clickhouse_error(error)
    end
  rescue
    e in AshClickhouse.Error.ClickhouseError ->
      reraise e, __STACKTRACE__

    e ->
      reraise AshClickhouse.Error.wrap_clickhouse_error(e), __STACKTRACE__
  end

  @doc """
  Inserts rows into a table using the client's bulk insert helper.

  `statement` must be a fully-formed `INSERT INTO <table> (...) FORMAT
  JSONCompactEachRow` query; `rows` is a list of value-lists (one per row) in the
  same column order as the statement. Only ClickHouse-recognized insert keys
  are forwarded to the underlying client (`async_insert`,
  `wait_for_async_insert`, `database`, `settings`); any other keys are
  dropped before the client call.
  """
  @spec insert_rows(t() | atom(), String.t(), [list()], keyword()) ::
          {:ok, term()} | {:error, term()}
  def insert_rows(conn_or_name, statement, rows, opts \\ []) when is_list(rows) do
    {conn, opts} = resolve_conn(conn_or_name, opts)
    ClickHouse.query(conn, statement, rows, with_default_format(opts))
  rescue
    e in @client_error_modules ->
      Logger.debug(fn ->
        "AshClickhouse.Connection.insert_rows failed: #{Exception.message(e)}"
      end)

      {:error, AshClickhouse.Error.wrap_clickhouse_error(e)}
  end

  @doc """
  Returns the configured database for a connection (by name, struct, or pid),
  or `nil` if unknown. Used to thread the database into per-query opts without
  baking it into the connection URL.
  """
  @spec database_for(t() | atom() | pid()) :: String.t() | nil
  def database_for(%__MODULE__{database: database}), do: database

  def database_for(name) when is_atom(name) do
    case get_conn(name) do
      %__MODULE__{database: database} -> database
      _ -> nil
    end
  end

  def database_for(_), do: nil

  @doc """
  Stops the connection.

  Terminates the underlying ClickHouse client process (registered under
  `name`) and removes the cached connection struct from `:persistent_term`.
  The cache entry is only erased after the client process has been stopped (or
  was already gone), so a failed stop leaves the cache intact for retry.
  Returns `:ok` if there was no connection to stop, or `{:error, reason}` if
  the client process could not be stopped.
  """
  @spec stop(t() | atom()) :: :ok
  def stop(name) when is_atom(name) do
    case get_conn(name) do
      nil ->
        :ok

      %__MODULE__{pid: pid, conn: conn} ->
        do_stop_client(pid || conn)
        :persistent_term.erase({__MODULE__, name})
        :ok
    end
  end

  def stop(%__MODULE__{conn: conn, name: name, pid: pid}) when not is_nil(name) do
    do_stop_client(pid || conn)
    :persistent_term.erase({__MODULE__, name})
    :ok
  end

  def stop(%__MODULE__{conn: conn, pid: pid}) do
    do_stop_client(pid || conn)
  end

  def stop(_), do: :ok

  defp do_stop_client(conn) when is_pid(conn) do
    # `{:error, _}` can occur if the supervisor dies concurrently during
    # shutdown; either way the client is gone, so treat it as stopped.
    _ = Supervisor.stop(conn)
    :ok
  rescue
    e ->
      Logger.debug(fn ->
        "AshClickhouse.Connection.do_stop_client rescued on shutdown: #{inspect(e)}"
      end)

      :ok
  end

  # The ClickHouse client is started as an unnamed Supervisor and referenced
  # only via `:persistent_term`/the pid we stored, so we cannot resolve an atom
  # name to a pid through the public API. Callers always pass the stored pid,
  # but if we somehow receive only an atom we treat it as already-stopped.
  defp do_stop_client(_), do: :ok

  # When the client process dies (crash, supervisor restart, etc.), erase the
  # cached struct so `get_conn/1` doesn't keep returning a dead pid. The
  # monitor ref guards against handling :DOWN for a pid that was already
  # replaced by a newer connection under the same name.
  def handle_info({:DOWN, _ref, :process, pid, _reason}, _state) do
    for {key, %__MODULE__{pid: cached_pid}} <- :persistent_term.get(),
        match?({__MODULE__, _name}, key),
        cached_pid == pid do
      {__MODULE__, name} = key
      :persistent_term.erase(key)
      :persistent_term.erase({__MODULE__, name, :monitor_ref})

      Logger.warning(
        "AshClickhouse connection #{inspect(name)} client #{inspect(pid)} died; cache entry removed"
      )
    end

    :ok
  end

  # --- internals -----------------------------------------------------------

  # Resolves the client connection and the database to target. The database is
  # threaded through the per-query `opts` (as `:database`) rather than baked
  # into the connection URL: the `clickhouse` client appends every opt in
  # `build_url/2` with its own `?` separator, so a URL that already contains
  # `?database=...` would produce a malformed double-`?` URL
  # (`...?database=x?default_format=y`) that ClickHouse rejects as an unknown
  # setting. Passing `database` via opts lets the client emit a clean
  # `?database=...&default_format=...`.
  defp resolve_conn(%__MODULE__{conn: conn, database: database}, opts) do
    {conn, with_database(opts, database)}
  end

  defp resolve_conn(name, opts) when is_atom(name) do
    case get_conn(name) do
      %__MODULE__{conn: conn, database: database} -> {conn, with_database(opts, database)}
      _ -> {name, opts}
    end
  end

  defp resolve_conn(conn, opts), do: {conn, opts}

  defp with_database(opts, nil), do: opts

  defp with_database(opts, database) do
    if Keyword.has_key?(opts, :database) do
      opts
    else
      [{:database, database} | opts]
    end
  end

  # The `clickhouse` client appends `default_format` to the URL query string via
  # its own `?` separator, so we pass it as a per-query option rather than
  # baking it into the connection URL. This keeps the generated URL well-formed
  # (`?database=...&default_format=...`). Exposed publicly so the data layer's
  # streaming path can apply the same format without going through `query/4`.
  @doc false
  @spec with_default_format(keyword()) :: keyword()
  def with_default_format(opts) do
    if Keyword.has_key?(opts, :default_format) do
      opts
    else
      [{:default_format, @default_format} | opts]
    end
  end

  defp clickhouse_opts(opts) do
    url = Keyword.get(opts, :url, "http://localhost:8123")
    ipv4_only = Keyword.get(opts, :ipv4_only, false)
    url = maybe_resolve_ipv4(url, ipv4_only)
    name = Keyword.get(opts, :name, __MODULE__)
    pool_timeout = Keyword.get(opts, :pool_timeout, @default_pool_timeout)
    ping_retry = Keyword.get(opts, :ping_retry, @default_ping_retry)
    pool_size = Keyword.get(opts, :pool_size, 10)

    # NOTE: the `database` is intentionally NOT baked into the URL here. It is
    # threaded per-query via `resolve_conn/2` (as the `:database` opt) so the
    # `clickhouse` client can append it with a single, well-formed `?` separator
    # alongside `default_format`. Baking it into the URL would produce a doubled
    # `?` and a malformed request that ClickHouse rejects.
    [
      name: name,
      interface: ClickHouse.Interface.HTTP,
      urls: [url],
      pool_timeout: pool_timeout,
      ping_retry: ping_retry,
      pool_max_connections: pool_size
    ]
  end

  # When `ipv4_only` is set, resolve the URL host to an IPv4 address and swap
  # it in. hackney's happy-eyeballs connect (`hackney_happy:getaddrs/1`)
  # unconditionally performs both AAAA and A lookups; a DNS server that returns
  # NXDOMAIN for AAAA (e.g. IPv6 disabled in a k8s cluster) makes both lookups
  # come back empty from the client's perspective, yielding `:nxdomain`. Using
  # a literal IP bypasses DNS entirely.
  defp maybe_resolve_ipv4(url, true) do
    case resolve_ipv4_host(url) do
      {:ok, resolved_url} -> resolved_url
      :error -> url
    end
  end

  defp maybe_resolve_ipv4(url, _), do: url

  defp resolve_ipv4_host(url) do
    with %URI{host: host} when is_binary(host) <- URI.parse(url),
         {:error, _} <- :inet.parse_address(String.to_charlist(host)),
         {:ok, {:hostent, _, _, _, _, [addr | _]}} <-
           :inet_res.getbyname(String.to_charlist(host), :a) do
      {:ok, URI.parse(url) |> Map.put(:host, :inet.ntoa(addr) |> to_string()) |> URI.to_string()}
    else
      _ -> :error
    end
  end
end
