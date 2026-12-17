defmodule AshClickhouse.DataLayer.QueryBuilder do
  @moduledoc """
  Builds ClickHouse SQL from an `AshClickhouse.Query` struct.

  ClickHouse is a full SQL dialect, so most Ash query features map directly:
  `WHERE`, `ORDER BY`, `LIMIT`, `OFFSET`, `SELECT`, `DISTINCT`, `GROUP BY`, and
  aggregate functions are all natively supported.
  """

  alias AshClickhouse.DataLayer.QueryBuilder.Combination
  alias AshClickhouse.DataLayer.QueryBuilder.Predicate
  alias AshClickhouse.DataLayer.QueryBuilder.ValueExpression
  alias AshClickhouse.Identifier
  alias AshClickhouse.Query

  # ORDER BY rendering, distinct-sort queries, combination queries, and
  # limit/offset validation live in `Combination`; delegates preserve the
  # existing internal call sites.
  defp build_order_clause(sorts), do: Combination.build_order_clause(sorts)

  defp build_group_clause(group_by) when is_nil(group_by) or group_by == [], do: ""

  defp build_group_clause(group_by) do
    " GROUP BY " <> Enum.map_join(group_by, ", ", &Identifier.quote_name/1)
  end

  @doc """
  Builds the final SELECT query and parameter list.
  """
  @spec build_optimized_query(Query.t()) :: {String.t(), list()}
  def build_optimized_query(%Query{combination_of: [_ | _] = parts} = query) do
    build_combination_query(query, parts)
  end

  def build_optimized_query(%Query{} = query) do
    %Query{
      resource: resource,
      table: table,
      database: database,
      filters: filters,
      sorts: sorts,
      limit: limit,
      offset: offset,
      select: select,
      distinct: distinct,
      group_by: group_by,
      calculations: calculations,
      distinct_sort: distinct_sort
    } = query

    qualified = qualified_table(table, database)

    {where_clause, where_params} = build_where_clause(filters, resource)

    select_columns = resolve_select_columns(distinct, select)

    order_clause = build_order_clause(sorts)
    limit_clause = if limit, do: " LIMIT #{validate_integer!(limit)}", else: ""
    offset_clause = if offset, do: " OFFSET #{validate_integer!(offset)}", else: ""
    group_clause = build_group_clause(group_by)

    if distinct_sort != [] and is_list(distinct) and distinct != [] do
      build_distinct_sort_query(query, qualified, where_clause, where_params, select_columns)
    else
      # ClickHouse requires every ORDER BY expression to appear in the SELECT list
      # for DISTINCT queries. When a sort references a column that is not selected,
      # append it to the select list so the query is valid (the extra column is
      # harmless for dedup semantics since DISTINCT dedupes on the full row).
      select_columns = maybe_add_sorted_distinct_columns(select_columns, sorts, distinct, select)

      select_clause =
        if select_columns == [], do: "*", else: Enum.map_join(select_columns, ", ", & &1)

      distinct_prefix = if is_list(distinct) and distinct != [], do: "DISTINCT ", else: ""

      sql =
        IO.iodata_to_binary([
          "SELECT ",
          distinct_prefix,
          select_clause,
          " FROM ",
          qualified,
          where_clause,
          group_clause,
          order_clause,
          limit_clause,
          offset_clause
        ])

      # The select list comes first in the statement, so its bound parameters
      # precede the WHERE clause's.
      {sql, select_params(select, calculations) ++ where_params}
    end
  end

  defp build_distinct_sort_query(query, qualified, where_clause, where_params, select_columns),
    do:
      Combination.build_distinct_sort_query(
        query,
        qualified,
        where_clause,
        where_params,
        select_columns
      )

  # Collects the bound parameters of the expression entries in the select list,
  # in the order the expressions appear in it.
  @spec select_params(term(), list()) :: list()
  defp select_params(select, calculations) do
    params_by_name = Map.new(calculations, &{to_string(&1.name), &1.params})

    select
    |> List.wrap()
    |> Enum.filter(&match?({_name, _sql}, &1))
    |> Enum.flat_map(fn {name, _sql} ->
      Map.get(params_by_name, to_string(name), [])
    end)
    |> Enum.map(fn
      {_column, value} -> value
      value -> value
    end)
  end

  # Resolves the SELECT list as a list of already-quoted column strings.
  # Returns `[]` when the query selects the whole row (`*`).
  defp resolve_select_columns(distinct, select) do
    case {distinct, select} do
      {cols, _} when is_list(cols) and cols != [] ->
        # ClickHouse dedupes on the full selected row, so we emit the merged
        # select list (which `distinct/3` already unions with the distinct
        # columns) rather than only the distinct columns — otherwise an
        # explicit `select` would silently lose columns. When there is no
        # explicit select, fall back to the distinct columns.
        merged = if select && select != [], do: select, else: cols
        Enum.map(merged, &render_select_column/1)

      {_, cols} when is_list(cols) and cols != [] ->
        Enum.map(cols, &render_select_column/1)

      _ ->
        []
    end
  end

  # A plain column renders as its quoted name; an expression renders as
  # `<sql> AS <quoted name>` so the result column can be addressed by name.
  @spec render_select_column(term()) :: String.t()
  defp render_select_column({name, sql}) when is_binary(sql) do
    "#{sql} AS #{Identifier.quote_name(name)}"
  end

  defp render_select_column({name, _direction}) when is_atom(name) or is_binary(name) do
    Identifier.quote_name(name)
  end

  defp render_select_column(name) when is_atom(name) or is_binary(name) do
    Identifier.quote_name(name)
  end

  defp render_select_column(name), do: Identifier.quote_name(to_string(name))

  defp maybe_add_sorted_distinct_columns(select_columns, sorts, distinct, select)
       when is_list(distinct) and distinct != [] and select_columns != [] do
    sorted_columns = Enum.flat_map(sorts, &sort_columns/1)
    selected = selected_names(select)

    case Enum.reject(sorted_columns, &(to_string(&1) in selected)) do
      [] -> select_columns
      missing -> select_columns ++ Enum.map(missing, &Identifier.quote_name/1)
    end
  end

  defp maybe_add_sorted_distinct_columns(select_columns, _sorts, _distinct, _select),
    do: select_columns

  # The names of the columns the select list covers, so a sorted column that is
  # already selected is not appended twice.
  @spec selected_names(term()) :: [String.t()]
  defp selected_names(select) do
    select
    |> List.wrap()
    |> Enum.map(fn
      {name, _sql} -> to_string(name)
      name when is_atom(name) or is_binary(name) -> to_string(name)
      _other -> nil
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp sort_columns({field, _direction}) when is_atom(field), do: [field]
  defp sort_columns(field) when is_atom(field), do: [field]
  defp sort_columns(_), do: []

  @doc """
  Builds a WHERE clause from a list of Ash filter expressions.

  Returns `{clause, params}` where `clause` is either `""` or
  `" WHERE <expr>"`.
  """
  @spec build_where_clause(list()) :: {String.t(), list()}
  def build_where_clause(filters), do: Predicate.build_where_clause(filters)

  # Builds a WHERE clause from a list of Ash filter expressions. When `resource`
  # is provided, string parameters that belong to a UUID-typed column are
  # converted to their 16-byte binary form — but only for columns that are
  # provably UUID-typed. This avoids the old heuristic that mangled any
  # 36-character string (e.g. a legitimate `:string` business identifier).
  @spec build_where_clause(list(), module() | nil) :: {String.t(), list()}
  def build_where_clause(filters, resource),
    do: Predicate.build_where_clause(filters, resource)

  @doc """
  Combines two WHERE clauses into one.

  Both clauses are the `{clause, params}` pairs `build_where_clause/2` returns.
  The parameters of the left clause come first, matching the order the
  predicates appear in the combined clause.
  """
  @spec merge_where_clauses({String.t(), list()}, {String.t(), list()}) ::
          {String.t(), list()}
  def merge_where_clauses({left, left_params}, {right, right_params}) do
    case {left, right} do
      {"", _} ->
        {right, right_params}

      {_, ""} ->
        {left, left_params}

      _ ->
        {" WHERE " <> strip_where(left) <> " AND " <> strip_where(right),
         left_params ++ right_params}
    end
  end

  @doc """
  Builds the ` ORDER BY <cols>` clause for the given sorts.
  """
  @spec order_clause(list()) :: String.t()
  def order_clause(sorts), do: build_order_clause(sorts)

  defp strip_where(" WHERE " <> rest), do: rest
  defp strip_where(clause), do: clause

  @doc """
  Returns the deepest relationship path the expression filters across.

  The layer expresses a relationship filter as a semi-join over a single
  related table, so a path of more than one hop cannot be translated.
  """
  @spec relationship_path_depth(term()) :: non_neg_integer()
  def relationship_path_depth(expression) do
    case expression do
      %Ash.Query.Ref{relationship_path: path} ->
        length(path)

      %Ash.Query.Not{expression: expression} ->
        relationship_path_depth(expression)

      %Ash.Query.BooleanExpression{left: left, right: right} ->
        max(relationship_path_depth(left), relationship_path_depth(right))

      %{__operator__?: true} ->
        max(
          relationship_path_depth(expression.left),
          relationship_path_depth(expression.right)
        )

      %{__function__?: true} ->
        Enum.reduce(expression.arguments, 0, fn argument, depth ->
          max(depth, relationship_path_depth(argument))
        end)

      _ ->
        0
    end
  end

  defp build_combination_query(query, parts),
    do: Combination.build(query, parts, &build_optimized_query/1)

  @doc """
  The ClickHouse set operator for a combination type.
  """
  @spec set_operator(atom()) :: String.t()
  def set_operator(type), do: Combination.set_operator(type)

  # Filter translation (predicates, semi-joins, comparisons) lives in
  # `Predicate`; this delegate preserves the public path-rewriting API.

  @spec strip_relationship_path(term(), list()) :: term()
  def strip_relationship_path(expr, path), do: Predicate.strip_relationship_path(expr, path)

  # Value-expression rendering and filter-expression normalization live in
  # `ValueExpression`; these delegates preserve this module's public API.

  @doc """
  Renders a calculation's expression tree to a SQL fragment.

  Handles the `%Ash.Query.Function.Type{arguments: [expr, type, constraints]}`
  wrapper Ash supplies for a typed calculation by casting the inner
  expression, the column references within, and the operators between them.
  Literals are bound as query parameters rather than interpolated into the
  SQL text.

  Returns `{sql, params}` where `params` is a list of `{column, value}` tuples
  (the column is `nil` for a literal), or `nil` when the expression cannot be
  rendered — the caller then falls back to evaluating the expression against
  the decoded record.
  """
  @spec build_value_expression(term(), list()) :: {String.t(), list()} | nil
  def build_value_expression(expression, params \\ []),
    do: ValueExpression.build_value_expression(expression, params)

  @doc """
  Returns `true` when `expr` can be translated into a ClickHouse predicate.

  This is the single source of truth behind `can?({:filter_expr, expr})`: the
  table it consults is the same one the translator uses, so an expression the
  layer reports as unsupported is never attempted, and one it reports as
  supported is always translatable.

  The value operators a calculation's expression tree contains are reported as
  supported too — Ash consults the same capability when it hydrates a
  calculation's expression.
  """
  @spec supported_expression?(term()) :: boolean()
  def supported_expression?(expr), do: ValueExpression.supported_expression?(expr)

  @doc """
  Normalises a value expression — the tree of a calculation's expression —
  into a shared `(operator, left, right)` triple.
  """
  @spec normalize_value_expression(term()) :: {:ok, atom(), term(), term()} | :error
  def normalize_value_expression(expr),
    do: ValueExpression.normalize_value_expression(expr)

  @doc """
  Normalises an Ash filter expression into a shared `(operator, left, right)`
  triple.

  Returns `:error` for expressions the layer cannot translate. Both the
  concrete Ash operator/function structs and the legacy
  `%{op: operator, name: name, right: right}` map (still produced by
  `set_tenant/3` for attribute-based multitenancy) normalise to the same
  triple, so both reach the same translation.
  """
  @spec normalize_expression(term()) :: {:ok, atom(), term(), term()} | :error
  def normalize_expression(expr), do: ValueExpression.normalize_expression(expr)

  @doc """
  Returns the set of column names referenced by a list of filters.
  """
  @spec get_filter_columns(list()) :: [atom()]
  def get_filter_columns(filters) when is_list(filters) do
    Enum.reduce(filters, [], fn filter, acc -> collect_columns(filter) ++ acc end)
    |> Enum.uniq()
  end

  defp collect_columns(%{op: :and, left: left, right: right}) do
    collect_columns(left) ++ collect_columns(right)
  end

  defp collect_columns(%{op: :or, left: left, right: right}) do
    collect_columns(left) ++ collect_columns(right)
  end

  defp collect_columns(%Ash.Query.BooleanExpression{op: :not, left: left, right: right}) do
    child = if right != nil, do: right, else: left
    collect_columns(child)
  end

  defp collect_columns(%Ash.Query.Not{expression: expression}) do
    collect_columns(expression)
  end

  defp collect_columns(%{operator: _operator, left: %Ash.Query.Ref{} = left, right: _right}) do
    [Predicate.ref_name(left)]
  end

  defp collect_columns(%{name: name}) when is_atom(name), do: [name]
  defp collect_columns(%{left: %{name: name}}) when is_atom(name), do: [name]

  # Concrete Ash operator and function structs, plus the legacy map shapes.
  defp collect_columns(expr) do
    case normalize_expression(expr) do
      {:ok, _operator, left, right} ->
        List.wrap(ValueExpression.column_name(left)) ++
          List.wrap(ValueExpression.referenced_column(right))

      :error ->
        []
    end
  end

  @doc """
  Quotes a table name, optionally qualifying it with a database.
  """
  @spec qualified_table(String.t() | nil, String.t() | nil) :: String.t()
  def qualified_table(table, database) when is_binary(table) do
    quoted = Identifier.quote_name(table)

    case database do
      nil -> quoted
      db when is_binary(db) -> "#{Identifier.quote_name(db)}.#{quoted}"
      _ -> quoted
    end
  end

  def qualified_table(table, database), do: qualified_table(to_string(table), database)

  @doc """
  Quotes a ClickHouse identifier.
  """
  @spec cql_identifier(String.t() | atom()) :: String.t()
  def cql_identifier(name), do: Identifier.quote_name(name)

  defp validate_integer!(value), do: Combination.validate_integer!(value)
end
