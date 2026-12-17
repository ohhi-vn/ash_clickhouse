defmodule AshClickhouse.DataLayer.QueryBuilder.Combination do
  @moduledoc false

  alias AshClickhouse.DataLayer.QueryBuilder.Predicate
  alias AshClickhouse.Identifier
  alias AshClickhouse.Query

  @doc false
  # Builds the ` ORDER BY <cols>` clause for the given sorts.
  def build_order_clause(sorts) when sorts == [] or is_nil(sorts), do: ""

  def build_order_clause(sorts) do
    " ORDER BY " <>
      Enum.map_join(sorts, ", ", fn
        {field, :asc} -> "#{Identifier.quote_name(field)} ASC"
        {field, :desc} -> "#{Identifier.quote_name(field)} DESC"
        {field, :asc_nils_first} -> "#{Identifier.quote_name(field)} ASC NULLS FIRST"
        {field, :asc_nils_last} -> "#{Identifier.quote_name(field)} ASC NULLS LAST"
        {field, :desc_nils_first} -> "#{Identifier.quote_name(field)} DESC NULLS FIRST"
        {field, :desc_nils_last} -> "#{Identifier.quote_name(field)} DESC NULLS LAST"
        field when is_atom(field) -> "#{Identifier.quote_name(field)} ASC"
      end)
  end

  @doc false
  # A query with a distinct sort is rendered as
  # `SELECT <cols> ... GROUP BY <distinct cols> ... ORDER BY <distinct sort>
  # LIMIT 1 BY <distinct cols>`.
  #
  # `LIMIT 1 BY` is ClickHouse's equivalent of Postgres's `DISTINCT ON`: it keeps
  # one row per distinct value, taking the first in the query's output order —
  # so the requested sort decides which row is kept. The columns that are not
  # grouped are aggregated with `argMin`/`argMax` over the sort key, so the
  # whole row of the chosen record is returned.
  @spec build_distinct_sort_query(Query.t(), String.t(), String.t(), list(), list()) ::
          {String.t(), list()}
  def build_distinct_sort_query(query, qualified, where_clause, where_params, select_columns) do
    %Query{distinct: distinct, distinct_sort: distinct_sort, sorts: sorts} = query

    order = distinct_sort ++ sorts
    key = sort_key(order)

    distinct_names = distinct_column_names(distinct)
    grouped = Enum.map(distinct_names, &Identifier.quote_name/1)

    select_clause =
      select_columns
      |> Enum.map_join(", ", fn column ->
        if quoted_name(column) in grouped do
          column
        else
          "#{aggregate_expression(column, key)} AS #{quoted_name(column)}"
        end
      end)

    group_clause = " GROUP BY " <> Enum.join(grouped, ", ")
    order_clause = build_order_clause(order)
    limit_by_clause = " LIMIT 1 BY " <> Enum.join(grouped, ", ")

    sql =
      IO.iodata_to_binary([
        "SELECT ",
        select_clause,
        " FROM ",
        qualified,
        where_clause,
        group_clause,
        order_clause,
        limit_by_clause
      ])

    {sql, where_params}
  end

  # The name of a select column, quoted for comparison with the distinct
  # columns.
  @spec quoted_name(term()) :: String.t()
  defp quoted_name({name, _sql}), do: Identifier.quote_name(name)
  defp quoted_name(name) when is_atom(name) or is_binary(name), do: Identifier.quote_name(name)
  defp quoted_name(name), do: Identifier.quote_name(to_string(name))

  # The distinct columns Ash supplies are `{field, direction}` pairs.
  @spec distinct_column_names(list()) :: [atom()]
  defp distinct_column_names(distinct) do
    Enum.map(distinct, fn
      {field, _direction} -> field
      field -> field
    end)
  end

  # The sort key the aggregated columns are picked by: the first sort entry.
  @spec sort_key(list()) :: {atom(), atom()} | nil
  defp sort_key([{field, direction} | _rest]) when is_atom(field), do: {field, direction}
  defp sort_key(_sorts), do: nil

  # The aggregate that picks the value of a non-grouped column from the row
  # that comes first under the sort.
  @spec aggregate_expression(String.t(), {atom(), atom()} | nil) :: String.t()
  defp aggregate_expression(sql, nil), do: "any(#{sql})"

  defp aggregate_expression(sql, {field, :desc}),
    do: "argMax(#{sql}, #{Identifier.quote_name(field)})"

  defp aggregate_expression(sql, {field, _direction}),
    do: "argMin(#{sql}, #{Identifier.quote_name(field)})"

  # Builds the statement of a combination query: the parts' statements
  # combined with ClickHouse's `UNION` operators.
  #
  # The outer query's own filter, sort, limit and offset apply to the combined
  # result, so they wrap the union in a subquery.
  @spec build(Query.t(), list(), (Query.t() -> {String.t(), list()})) ::
          {String.t(), list()}
  def build(query, parts, builder) do
    {statements, params} =
      parts
      |> Enum.map(fn {_type, part} -> builder.(part) end)
      |> Enum.unzip()

    types = Enum.map(parts, fn {type, _part} -> type end)

    union =
      statements
      |> Enum.with_index()
      |> Enum.map_join(" ", fn {statement, index} ->
        if index == 0 do
          statement
        else
          "#{set_operator(Enum.at(types, index))} #{statement}"
        end
      end)

    params = Enum.concat(params)

    {where_clause, where_params} = Predicate.build_where_clause(query.filters, query.resource)
    order_clause = build_order_clause(query.sorts)
    limit_clause = if query.limit, do: " LIMIT #{validate_integer!(query.limit)}", else: ""

    offset_clause =
      if query.offset && query.offset > 0,
        do: " OFFSET #{validate_integer!(query.offset)}",
        else: ""

    if where_clause == "" and order_clause == "" and limit_clause == "" and offset_clause == "" do
      {union, params}
    else
      select_clause =
        case query.select do
          cols when is_list(cols) and cols != [] ->
            Enum.map_join(cols, ", ", &Identifier.quote_name/1)

          _other ->
            "*"
        end

      {"SELECT #{select_clause} FROM (#{union})#{where_clause}#{order_clause}#{limit_clause}#{offset_clause}",
       params ++ where_params}
    end
  end

  @doc """
  The ClickHouse set operator for a combination type.
  """
  @spec set_operator(atom()) :: String.t()
  def set_operator(:union_all), do: "UNION ALL"
  def set_operator(:union), do: "UNION DISTINCT"
  def set_operator(:base), do: "UNION ALL"
  def set_operator(_type), do: "UNION ALL"

  @doc false
  def validate_integer!(value) when is_integer(value), do: value

  def validate_integer!(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} -> int
      _ -> raise ArgumentError, "limit/offset must be an integer, got: #{inspect(value)}"
    end
  end

  def validate_integer!(value) do
    raise ArgumentError, "limit/offset must be an integer, got: #{inspect(value)}"
  end
end
