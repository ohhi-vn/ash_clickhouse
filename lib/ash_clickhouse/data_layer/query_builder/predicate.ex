defmodule AshClickhouse.DataLayer.QueryBuilder.Predicate do
  @moduledoc false

  alias Ash.Resource.Info
  alias AshClickhouse.DataLayer.QueryBuilder.ValueExpression
  alias AshClickhouse.DataLayer.Types
  alias AshClickhouse.Identifier

  require Logger

  # Escape character used when quoting `%`/`_` wildcards inside LIKE patterns
  # (see `escape_like/1`). Chosen as a backslash because it is unlikely to
  # appear in real search input and is a valid ClickHouse LIKE escape char.
  @like_escape "\\"

  # When `true`, an untranslatable filter raises instead of being silently
  # dropped. Configure via `config :ash_clickhouse, :raise_on_untranslatable_filter, true`.
  #
  # Defaults to `true` (fail-closed). An untranslatable filter on a `base_filter`
  # (commonly used for tenant scoping or soft-delete) that is silently dropped
  # makes the query *less* restrictive than intended — a fail-open default that
  # can leak rows across tenants. We default to raising so such misconfigurations
  # surface loudly rather than silently returning too many rows.

  @spec raise_on_untranslatable?() :: boolean()
  defp raise_on_untranslatable? do
    Application.get_env(:ash_clickhouse, :raise_on_untranslatable_filter, true)
  end

  def build_where_clause([]), do: {"", []}

  def build_where_clause(filters) when is_list(filters) do
    build_where_clause(filters, nil)
  end

  # Builds a WHERE clause from a list of Ash filter expressions. When `resource`
  # is provided, string parameters that belong to a UUID-typed column are
  # converted to their 16-byte binary form — but only for columns that are
  # provably UUID-typed. This avoids the old heuristic that mangled any
  # 36-character string (e.g. a legitimate `:string` business identifier).
  @spec build_where_clause(list(), module() | nil) :: {String.t(), list()}
  def build_where_clause(filters, resource) when is_list(filters) do
    uuid_fields =
      if resource, do: MapSet.to_list(Types.uuid_attribute_names(resource)), else: []

    {parts, param_chunks} =
      Enum.reduce(filters, {[], []}, fn filter, {parts_acc, chunks_acc} ->
        case translate_predicate(filter, resource) do
          {sql, _columns, new_params} ->
            mapped_params =
              Enum.map(new_params, fn {col, val} ->
                Types.convert_uuid_param(val, col, uuid_fields)
              end)

            {[sql | parts_acc], [mapped_params | chunks_acc]}

          nil ->
            {parts_acc, chunks_acc}
        end
      end)

    parts = Enum.reverse(parts)
    params = param_chunks |> Enum.reverse() |> Enum.concat()

    case parts do
      [] -> {"", []}
      parts -> {" WHERE " <> Enum.join(parts, " AND "), params}
    end
  end

  # Builds a single predicate (SQL fragment + column + params) from an Ash filter
  # expr. Returns `{sql, column, params}` where `column` is the referenced column
  # name (used for type-aware UUID parameter conversion) and `params` is a list
  # of `{column, value}` tuples, or `nil` when the predicate is untranslatable.
  @spec build_predicate(term(), module() | nil) :: {String.t(), term(), list()} | nil
  defp build_predicate(nil, _resource), do: nil

  defp build_predicate(%{op: :and, left: left, right: right}, resource) do
    case {build_predicate(left, resource), build_predicate(right, resource)} do
      {{l_sql, l_col, l_p}, {r_sql, _r_col, r_p}} ->
        {"(#{l_sql} AND #{r_sql})", l_col, l_p ++ r_p}

      # A child that cannot be translated makes the whole conjunction
      # untranslatable. Returning `nil` lets the top-level `translate_predicate`
      # warn/raise instead of silently dropping part of the filter.
      _ ->
        nil
    end
  end

  defp build_predicate(%{op: :or, left: left, right: right}, resource) do
    case {build_predicate(left, resource), build_predicate(right, resource)} do
      {{l_sql, l_col, l_p}, {r_sql, _r_col, r_p}} ->
        {"(#{l_sql} OR #{r_sql})", l_col, l_p ++ r_p}

      _ ->
        nil
    end
  end

  defp build_predicate(%Ash.Query.BooleanExpression{op: :not, left: left, right: right}, resource) do
    child = if right != nil, do: right, else: left

    case build_predicate(child, resource) do
      {sql, col, params} -> {"(NOT #{sql})", col, params}
      nil -> nil
    end
  end

  # Ash 3.x represents `not` as a dedicated operator struct rather than a
  # BooleanExpression with an `:expr` field.
  defp build_predicate(%Ash.Query.Not{expression: expression}, resource) do
    case build_predicate(expression, resource) do
      {sql, col, params} -> {"(NOT #{sql})", col, params}
      nil -> nil
    end
  end

  # An existence check over an unrelated resource becomes `EXISTS (SELECT 1
  # FROM <resource's table> WHERE <predicate>)`.
  defp build_predicate(
         %Ash.Query.Exists{related?: false, resource: related, expr: expr},
         _resource
       )
       when not is_nil(related) do
    case translate_predicate(expr, related) do
      {inner_sql, _columns, params} ->
        {"EXISTS (SELECT 1 FROM #{related_table(related)} WHERE #{inner_sql})", nil, params}

      nil ->
        nil
    end
  end

  # Every remaining filter shape — the concrete Ash operator and function
  # structs and the legacy `{op, name, right}` map — is normalised into a
  # shared `(operator, left, right)` triple and translated from there, so both
  # shapes reach the same translation.
  defp build_predicate(expr, resource) do
    case ValueExpression.normalize_expression(expr) do
      {:ok, operator, %Ash.Query.Ref{relationship_path: path} = left, right} when path != [] ->
        build_semi_join(expr, operator, left, right, path, resource)

      {:ok, operator, left, right} ->
        build_comparison(operator, left, right)

      :error ->
        nil
    end
  end

  # Translates a filter that references an attribute of a related resource into
  # a semi-join: the queried resource's join key is tested against a subquery
  # over the related table. A semi-join keeps the number of returned rows
  # independent of how many related rows match, which a full join would not.
  @spec build_semi_join(term(), atom(), term(), term(), list(), module() | nil) ::
          {String.t(), term(), list()} | nil
  defp build_semi_join(_expr, _operator, _left, _right, path, _resource)
       when length(path) > 1,
       do: nil

  defp build_semi_join(expr, _operator, _left, _right, [relationship_name], resource)
       when not is_nil(resource) do
    relationship = Info.relationship(resource, relationship_name)

    if is_nil(relationship) do
      nil
    else
      related = relationship.destination
      source_attribute = relationship.source_attribute
      destination_attribute = relationship.destination_attribute

      inner_expression = strip_relationship_path(expr, [relationship_name])

      case translate_predicate(inner_expression, related) do
        {inner_sql, _columns, inner_params} ->
          inner_params =
            Enum.map(inner_params, fn {column, value} ->
              {column,
               Types.convert_uuid_param(
                 value,
                 column,
                 MapSet.to_list(Types.uuid_attribute_names(related))
               )}
            end)

          subquery =
            "SELECT #{Identifier.quote_name(destination_attribute)} " <>
              "FROM #{related_table(related)} WHERE #{inner_sql}"

          {"#{Identifier.quote_name(source_attribute)} IN (#{subquery})", source_attribute,
           inner_params}

        nil ->
          nil
      end
    end
  end

  defp build_semi_join(_expr, _operator, _left, _right, _path, _resource), do: nil

  # Rewrites the references of an expression so that the leading relationship
  # of `path` is removed from them — the expression is then translated against
  # the related resource.
  @spec strip_relationship_path(term(), list()) :: term()
  def strip_relationship_path(expr, path) do
    do_strip_relationship_path(expr, path)
  end

  defp do_strip_relationship_path(%Ash.Query.Ref{relationship_path: [first | rest]} = ref, [
         first | prefix
       ]) do
    %{ref | relationship_path: prefix ++ rest}
  end

  defp do_strip_relationship_path(%{__operator__?: true} = expr, path) do
    %{
      expr
      | left: do_strip_relationship_path(expr.left, path),
        right: do_strip_relationship_path(expr.right, path)
    }
  end

  defp do_strip_relationship_path(%{__function__?: true} = expr, path) do
    %{expr | arguments: Enum.map(expr.arguments, &do_strip_relationship_path(&1, path))}
  end

  defp do_strip_relationship_path(expr, _path), do: expr

  # The qualified table of a resource, used by the semi-join and existence
  # subqueries.
  @spec related_table(module()) :: String.t()
  defp related_table(resource) do
    AshClickhouse.DataLayer.qualified_table(resource)
  end

  # Translates a single filter, logging a warning (or raising, when
  # `:raise_on_untranslatable_filter` is enabled) when the filter cannot be
  # expressed in SQL. A silently-dropped filter would produce a *less*
  # restrictive query (e.g. for `base_filter` or tenant scoping) and can leak
  # rows, so we surface it instead of ignoring it.
  @spec translate_predicate(term(), module() | nil) :: {String.t(), term(), list()} | nil
  # A filter whose expression is `true` matches every row, so it adds no
  # restriction to the query. Ash produces it for a filter that was emptied
  # out (e.g. an aggregate with no filter of its own), and it is not an
  # untranslatable filter — there is simply nothing to express.
  defp translate_predicate(true, _resource), do: nil

  defp translate_predicate(filter, resource) do
    case build_predicate(filter, resource) do
      nil ->
        handle_untranslatable_filter(filter)
        nil

      {_sql, _column, _params} = other ->
        other
    end
  end

  defp handle_untranslatable_filter(filter) do
    message =
      "AshClickhouse: dropping untranslatable filter #{inspect(filter)}. " <>
        "This makes the query less restrictive than intended."

    if raise_on_untranslatable?() do
      raise AshClickhouse.Error.QueryError, message
    else
      Logger.warning(message)
    end
  end

  @doc false
  def ref_name(%Ash.Query.Ref{attribute: %{name: name}}), do: name
  def ref_name(%Ash.Query.Ref{attribute: name}) when is_atom(name), do: name
  def ref_name(%Ash.Query.Ref{attribute: name}) when is_binary(name), do: name
  # When `true`, `contains` uses a case-sensitive substring search
  # (`position()`), matching the case-sensitivity of `starts_with`/`ends_with`.
  # Defaults to `false` (case-insensitive `positionCaseInsensitive`), which is
  # the historical behaviour. Configure via
  # `config :ash_clickhouse, :case_sensitive_contains, true`.
  @spec case_sensitive_contains?() :: boolean()
  defp case_sensitive_contains? do
    Application.get_env(:ash_clickhouse, :case_sensitive_contains, false)
  end

  # Builds a comparison predicate from a normalised `(operator, left, right)`
  # triple.
  #
  # `left` is the column being compared — an `Ash.Query.Ref`, a plain
  # `%{name: name}` map, or a bare atom/binary column name. `right` is the
  # value (or, for the two-array operators, the second column) it is compared
  # against.
  @spec build_comparison(atom(), term(), term()) :: {String.t(), term(), list()} | nil
  defp build_comparison(:published_function, function, right) do
    with name when not is_nil(name) <-
           Map.get(ValueExpression.published_functions(), function.__struct__),
         [left | _rest] <- function.arguments,
         {l_sql, params} <- ValueExpression.build_value_expression(left, []),
         {r_sql, params} <- ValueExpression.build_value_expression(right, params) do
      {"#{name}(#{l_sql}, #{r_sql})", nil, params}
    else
      _other -> nil
    end
  end

  defp build_comparison(operator, left, right) do
    case ValueExpression.column_name(left) do
      nil -> nil
      name -> build_column_comparison(operator, name, right)
    end
  end

  # `intersects` compares two array *columns*, so both sides are columns.
  defp build_column_comparison(:intersects, name, right) do
    case ValueExpression.referenced_column(right) do
      nil ->
        nil

      other ->
        {"notEmpty(arrayIntersect(#{Identifier.quote_name(name)}, " <>
           "#{Identifier.quote_name(other)}))", name, []}
    end
  end

  # `overlaps` compares an array column against a list of values; the list is
  # bound as a single array parameter.
  defp build_column_comparison(:overlaps, name, right) do
    values =
      right
      |> ValueExpression.unwrap_value()
      |> to_value_list()

    {"notEmpty(arrayIntersect(#{Identifier.quote_name(name)}, ?))", name, [{name, values}]}
  end

  defp build_column_comparison(operator, name, right) do
    build_value_comparison(operator, name, ValueExpression.unwrap_value(right))
  end

  # Normalises a value that may be a list, a `MapSet` (which is how Ash's `in`
  # and `overlaps` operators carry their value set), or a single value.
  @spec to_value_list(term()) :: list()
  defp to_value_list(value) when is_list(value), do: value
  defp to_value_list(%MapSet{} = value), do: MapSet.to_list(value)
  defp to_value_list(value), do: [value]

  @spec build_value_comparison(atom(), atom() | String.t(), term()) ::
          {String.t(), term(), list()} | nil
  defp build_value_comparison(operator, name, value)

  defp build_value_comparison(:eq, name, value) when is_atom(name) or is_binary(name) do
    {Identifier.quote_name(name) <> " = ?", name, [{name, value}]}
  end

  defp build_value_comparison(:==, name, value) when is_atom(name) or is_binary(name) do
    {Identifier.quote_name(name) <> " = ?", name, [{name, value}]}
  end

  defp build_value_comparison(:not_eq, name, value) when is_atom(name) or is_binary(name) do
    {Identifier.quote_name(name) <> " != ?", name, [{name, value}]}
  end

  # Ash's `!=` operator (`Ash.Query.Operator.NotEq`) carries `operator: :!=`;
  # the legacy shape used `:not_eq`. Both spellings are accepted.
  defp build_value_comparison(:!=, name, value) when is_atom(name) or is_binary(name) do
    {Identifier.quote_name(name) <> " != ?", name, [{name, value}]}
  end

  defp build_value_comparison(:>, name, value) when is_atom(name) or is_binary(name) do
    {Identifier.quote_name(name) <> " > ?", name, [{name, value}]}
  end

  defp build_value_comparison(:>=, name, value) when is_atom(name) or is_binary(name) do
    {Identifier.quote_name(name) <> " >= ?", name, [{name, value}]}
  end

  defp build_value_comparison(:<, name, value) when is_atom(name) or is_binary(name) do
    {Identifier.quote_name(name) <> " < ?", name, [{name, value}]}
  end

  defp build_value_comparison(:<=, name, value) when is_atom(name) or is_binary(name) do
    {Identifier.quote_name(name) <> " <= ?", name, [{name, value}]}
  end

  defp build_value_comparison(:in, name, value)
       when (is_atom(name) or is_binary(name)) and is_list(value) do
    build_in(name, value, "IN")
  end

  defp build_value_comparison(:in, name, value) when is_atom(name) or is_binary(name) do
    if is_struct(value, MapSet) do
      build_value_comparison(:in, name, MapSet.to_list(value))
    else
      {Identifier.quote_name(name) <> " IN (?)", name, [{name, value}]}
    end
  end

  defp build_value_comparison(:not_in, name, value)
       when (is_atom(name) or is_binary(name)) and is_list(value) do
    build_in(name, value, "NOT IN")
  end

  defp build_value_comparison(:not_in, name, value) when is_atom(name) or is_binary(name) do
    if is_struct(value, MapSet) do
      build_value_comparison(:not_in, name, MapSet.to_list(value))
    else
      {Identifier.quote_name(name) <> " NOT IN (?)", name, [{name, value}]}
    end
  end

  # ClickHouse's `has(array, value)` tests array membership.
  defp build_value_comparison(:has, name, value) when is_atom(name) or is_binary(name) do
    {"has(#{Identifier.quote_name(name)}, ?)", name, [{name, value}]}
  end

  # `%` and `_` in the value are treated literally (no LIKE-wildcard
  # injection) because `position`/`positionCaseInsensitive` are substring
  # searches, not LIKE patterns.
  defp build_value_comparison(:contains, name, value) when is_atom(name) or is_binary(name) do
    if case_sensitive_contains?() do
      {"position(#{Identifier.quote_name(name)}, ?) > 0", name, [{name, to_string(value)}]}
    else
      {"positionCaseInsensitive(#{Identifier.quote_name(name)}, ?) > 0", name,
       [{name, to_string(value)}]}
    end
  end

  defp build_value_comparison(:like, name, value) when is_atom(name) or is_binary(name) do
    {"#{Identifier.quote_name(name)} LIKE ?", name, [{name, to_string(value)}]}
  end

  defp build_value_comparison(:ilike, name, value) when is_atom(name) or is_binary(name) do
    {"#{Identifier.quote_name(name)} ILIKE ?", name, [{name, to_string(value)}]}
  end

  defp build_value_comparison(:starts_with, name, value) when is_atom(name) or is_binary(name) do
    escaped = escape_like(value)

    {"#{Identifier.quote_name(name)} LIKE ? ESCAPE '#{@like_escape}'", name,
     [{name, escaped <> "%"}]}
  end

  defp build_value_comparison(:ends_with, name, value) when is_atom(name) or is_binary(name) do
    escaped = escape_like(value)

    {"#{Identifier.quote_name(name)} LIKE ? ESCAPE '#{@like_escape}'", name,
     [{name, "%" <> escaped}]}
  end

  defp build_value_comparison(:is_nil, name, true) when is_atom(name) or is_binary(name) do
    {"#{Identifier.quote_name(name)} IS NULL", name, []}
  end

  defp build_value_comparison(:is_nil, name, false) when is_atom(name) or is_binary(name) do
    {"#{Identifier.quote_name(name)} IS NOT NULL", name, []}
  end

  defp build_value_comparison(_operator, _left, _right), do: nil

  # An empty list would render as `col IN ()`, which ClickHouse rejects as a
  # syntax error. Semantically `col IN ()` is always false and
  # `col NOT IN ()` is always true, so emit those instead.
  defp build_in(name, [], operator) do
    literal = if operator == "IN", do: "0", else: "1"
    {"#{Identifier.quote_name(name)} #{operator} (#{literal})", name, []}
  end

  defp build_in(name, value, operator) do
    placeholders = Enum.map_join(value, ", ", fn _ -> "?" end)

    {"#{Identifier.quote_name(name)} #{operator} (#{placeholders})", name,
     Enum.map(value, &{name, &1})}
  end

  # Escapes ClickHouse `LIKE` wildcards (`%` and `_`) as well as the escape
  # character itself, so a literal value such as `"50% off"` matches only that
  # exact substring rather than any row containing `50` followed by anything.
  @spec escape_like(term()) :: String.t()
  defp escape_like(value) do
    value
    |> to_string()
    |> String.replace(@like_escape, @like_escape <> @like_escape)
    |> String.replace("%", @like_escape <> "%")
    |> String.replace("_", @like_escape <> "_")
  end
end
