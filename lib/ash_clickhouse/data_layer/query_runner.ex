defmodule AshClickhouse.DataLayer.QueryRunner do
  @moduledoc false

  require Logger

  alias AshClickhouse.DataLayer
  alias AshClickhouse.DataLayer.Aggregate
  alias AshClickhouse.DataLayer.Calculations
  alias AshClickhouse.DataLayer.Dsl
  alias AshClickhouse.DataLayer.QueryBuilder
  alias AshClickhouse.DataLayer.Record
  alias AshClickhouse.Error
  alias AshClickhouse.Query
  alias AshClickhouse.Telemetry
  alias ClickHouse.Format

  def run_query(data_layer_query, resource) do
    %Query{repo: repo, context: context} = data_layer_query
    repo = if is_nil(repo), do: DataLayer.repo(resource), else: repo
    {query, params} = QueryBuilder.build_optimized_query(data_layer_query)
    opts = build_opts(resource, context)

    # NOTE: debug logging includes the full SQL and bound parameters, which may
    # contain row data. Do not enable `:debug` for this module in production
    # unless you are comfortable with that data appearing in logs.
    Logger.debug(fn -> "AshClickhouse: #{query} #{inspect(params)}" end)

    result =
      Telemetry.span(resource, :read, query, fn ->
        case repo.query(query, params, opts) do
          {:ok, %ClickHouse.Result{rows: rows, columns: columns}} ->
            columns = columns || query_columns(data_layer_query)

            records =
              rows
              |> Enum.map(
                &Record.to_ash_record(&1, resource, columns, query_calculations(data_layer_query))
              )

            {:ok, records}

          {:ok, _} ->
            {:ok, []}

          {:error, _} = error ->
            error
        end
      end)

    case result do
      {:ok, records} ->
        %Query{aggregates: aggregates} = data_layer_query
        records = Calculations.apply_calculations(records, data_layer_query, resource)
        records = Aggregate.attach(records, aggregates, resource, repo, opts)
        {:ok, records}

      {:error, _} = err ->
        handle_result(err)
    end
  end

  def stream(data_layer_query, resource, opts \\ []) do
    %Query{repo: repo, context: context} = data_layer_query

    {query, params} = QueryBuilder.build_optimized_query(data_layer_query)
    opts = build_opts(resource, context) ++ opts

    repo = if is_nil(repo), do: DataLayer.repo(resource), else: repo

    # Apply the same default format used by `Connection.query` so ClickHouse
    # returns `JSONCompactEachRow` (one JSON array per row). Without this, the
    # stream would receive ClickHouse's default format (JSON objects) and
    # `JSONCompactEachRow.decode/1` would fail to parse it.
    opts = AshClickhouse.Connection.with_default_format(opts)

    # Thread the configured database into the client opts so the `clickhouse`
    # client appends it as `?database=...` (it is no longer baked into the
    # connection URL). Without this, streaming would target the default
    # database instead of the resource's database.
    opts =
      if Keyword.has_key?(opts, :database) do
        opts
      else
        database = AshClickhouse.Connection.database_for(repo)
        if database, do: [{:database, database} | opts], else: opts
      end

    aggregates = data_layer_query.aggregates

    # JSONCompactEachRow stream chunks carry no column names, so we must derive
    # the expected column order from the query itself. When `select`/`distinct`
    # is set, the SELECT list order is known and matches what
    # `build_optimized_query/1` emits; otherwise we fall back to the resource's
    # attribute declaration order (which matches tables created via this data
    # layer's migrations).
    columns = query_columns(data_layer_query)
    calculations = query_calculations(data_layer_query)

    try do
      stream = ClickHouse.stream!(repo, query, params, opts)

      # `ClickHouse.Stream` is itself a lazy Enumerable that yields raw response
      # chunks as they arrive. We decode each chunk into Ash records and apply
      # in-memory calculations/aggregates, emitting one record at a time. The
      # underlying stream is started/advanced/halted by its own Enumerable
      # implementation, so no manual cleanup is required here.
      Stream.flat_map(stream, fn chunk ->
        {_columns, rows} = Format.JSONCompactEachRow.decode(chunk)

        rows
        |> Enum.map(&Record.to_ash_record(&1, resource, columns, calculations))
        |> Calculations.apply_calculations(data_layer_query, resource)
        |> Aggregate.attach(aggregates, resource, repo, opts)
      end)
    rescue
      e ->
        # Wrap raw client exceptions the same way every other read path does so
        # callers get a consistent `Error.ClickhouseError`.
        # Non-client exceptions (genuine bugs) are reraised with their original
        # stacktrace intact rather than being mislabelled as a client error.
        Error.reraise_or_wrap(e, __STACKTRACE__)
    end
  end

  # Derives the expected column order for the streaming decode path from the
  # query itself (see `stream/3`). Returns `nil` to fall back to the resource's
  # attribute declaration order when the query selects the whole row.
  defp query_columns(%Query{select: select}) when is_list(select) and select != [],
    do: select

  defp query_columns(%Query{distinct: distinct}) when is_list(distinct) and distinct != [],
    do: distinct

  defp query_columns(_), do: nil

  # The calculations the data layer pushed down into the select list, keyed by
  # their name, so the decode path knows which result columns are calculations
  # rather than attributes.
  defp query_calculations(%Query{calculations: calculations}) when is_list(calculations) do
    Map.new(calculations, fn calculation ->
      {to_string(calculation.name), calculation}
    end)
  end

  def build_opts(resource), do: build_opts(resource, nil)

  # Builds the option list forwarded to a query. When the caller passes a
  # context containing `mutations_sync`, it is forwarded as ClickHouse's
  # `mutations_sync` query setting so ALTER TABLE ... UPDATE/DELETE waits for
  # the mutation to complete (1 = current replica, 2 = all replicas) before the
  # subsequent read. This gives callers read-your-writes semantics for
  # update_query/destroy_query when they opt in; the default is async.
  #
  # A timeout in the context is forwarded as ClickHouse's `max_execution_time`
  # setting, in seconds, so the server stops the query rather than letting the
  # client hang.
  def build_opts(resource, context, default_sync \\ nil) do
    context = if is_map(context), do: context, else: %{}

    from_context =
      Map.get(context, :mutations_sync) || Map.get(context, :private, %{})[:mutations_sync]

    sync =
      if from_context != nil, do: from_context, else: Dsl.mutations_sync(resource) || default_sync

    settings =
      if sync != nil, do: %{mutations_sync: sync}, else: %{}

    settings =
      case Map.get(context, :timeout) do
        timeout when is_integer(timeout) and timeout > 0 ->
          Map.put(settings, :max_execution_time, max_execution_time_seconds(timeout))

        _other ->
          settings
      end

    if map_size(settings) == 0 do
      []
    else
      [settings: settings]
    end
  end

  # ClickHouse's `max_execution_time` is in seconds; Ash's timeout is in
  # milliseconds. The value is rounded up so the server never stops the query
  # earlier than the caller asked for.
  @spec max_execution_time_seconds(pos_integer()) :: pos_integer()
  defp max_execution_time_seconds(timeout) do
    div(timeout + 999, 1000)
  end

  def handle_result({:ok, _} = ok), do: ok
  def handle_result(:ok), do: :ok

  # Already-wrapped errors pass through unchanged.
  def handle_result({:error, %Error.ClickhouseError{}} = error), do: error

  # Logged at `:debug`, not `:warning`/`:error`. The data layer returns these as
  # errors; logging them at a visible level duplicates the caller's own reporting
  # and, for a logger that writes to the same destination it is failing against,
  # feeds a fresh row describing each failure back into the failing pipeline. A
  # caller that wants a visible report already has the returned error.
  def handle_result({:error, error}) do
    if Error.client_error?(error) do
      Logger.debug(fn -> "ClickHouse error: #{Exception.message(error)}" end)
      {:error, Error.wrap_clickhouse_error(error)}
    else
      Logger.debug(fn -> "Unexpected error: #{inspect(error)}" end)
      {:error, Error.wrap_clickhouse_error(error)}
    end
  end
end
