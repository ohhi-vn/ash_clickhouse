defmodule AshClickhouse.DataLayer.QueryBuilder.ValueExpression do
  @moduledoc false

  alias AshClickhouse.DataLayer.Types
  alias AshClickhouse.Identifier

  # ============================================================================
  # Value expressions (calculation expressions)
  # ============================================================================

  # The arithmetic operators a calculation's expression tree can contain,
  # mapped to the SQL operator they render as.
  @value_operators %{+: "+", -: "-", *: "*", /: "/"}

  # The operator structs a calculation's expression tree can contain, mapped to
  # the SQL operator they render as. Ash rewrites an operator call into the
  # corresponding operator struct when it hydrates the expression's references.
  @value_operator_structs %{
    Ash.Query.Operator.Eq => "=",
    Ash.Query.Operator.NotEq => "!=",
    Ash.Query.Operator.GreaterThan => ">",
    Ash.Query.Operator.GreaterThanOrEqual => ">=",
    Ash.Query.Operator.LessThan => "<",
    Ash.Query.Operator.LessThanOrEqual => "<=",
    Ash.Query.Operator.Basic.Plus => "+",
    Ash.Query.Operator.Basic.Times => "*",
    Ash.Query.Operator.Basic.Minus => "-",
    Ash.Query.Operator.Basic.Div => "/"
  }

  # The operator structs whose SQL rendering is not a plain infix operator.
  @special_value_operator_structs [
    Ash.Query.Operator.Basic.Concat,
    Ash.Query.Operator.Basic.Or,
    Ash.Query.Operator.Basic.And,
    Ash.Query.Operator.IsNil
  ]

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
  def build_value_expression(expression, params \\ [])

  def build_value_expression(
        %Ash.Query.Function.Type{arguments: [inner, type, _constraints]},
        params
      ) do
    case build_value_expression(inner, params) do
      {sql, params} ->
        {"CAST(#{sql} AS #{Types.ash_type_to_clickhouse(type)})", params}

      nil ->
        nil
    end
  end

  def build_value_expression(%{__operator__?: true} = expr, params) do
    operator_sql = Map.get(@value_operator_structs, expr.__struct__)

    cond do
      not is_nil(operator_sql) ->
        with {l_sql, params} <- build_value_expression(expr.left, params),
             {r_sql, params} <- build_value_expression(expr.right, params) do
          {"(#{l_sql} #{operator_sql} #{r_sql})", params}
        end

      expr.__struct__ == Ash.Query.Operator.Basic.Concat ->
        with {l_sql, params} <- build_value_expression(expr.left, params),
             {r_sql, params} <- build_value_expression(expr.right, params) do
          {"concat(#{l_sql}, #{r_sql})", params}
        end

      expr.__struct__ == Ash.Query.Operator.Basic.Or ->
        with {l_sql, params} <- build_value_expression(expr.left, params),
             {r_sql, params} <- build_value_expression(expr.right, params) do
          {"(#{l_sql} OR #{r_sql})", params}
        end

      expr.__struct__ == Ash.Query.Operator.Basic.And ->
        with {l_sql, params} <- build_value_expression(expr.left, params),
             {r_sql, params} <- build_value_expression(expr.right, params) do
          {"(#{l_sql} AND #{r_sql})", params}
        end

      expr.__struct__ == Ash.Query.Operator.IsNil ->
        with {l_sql, params} <- build_value_expression(expr.left, params) do
          {"(#{l_sql} IS NULL)", params}
        end

      true ->
        nil
    end
  end

  def build_value_expression(%Ash.Query.Ref{} = ref, params) do
    case column_name(ref) do
      nil -> nil
      name -> {Identifier.quote_name(name), params}
    end
  end

  def build_value_expression(%Ash.Query.Call{name: name, args: args}, params) do
    build_value_call(name, args, params)
  end

  def build_value_expression(value, params)
      when is_binary(value) or is_number(value) or is_boolean(value) or is_atom(value) do
    {"?", params ++ [{nil, value}]}
  end

  def build_value_expression(_expression, _params), do: nil

  defp build_value_call(name, [left, right], params) when is_map_key(@value_operators, name) do
    with {l_sql, params} <- build_value_expression(left, params),
         {r_sql, params} <- build_value_expression(right, params) do
      {"(#{l_sql} #{@value_operators[name]} #{r_sql})", params}
    end
  end

  # String concatenation.
  defp build_value_call(:<>, [left, right], params) do
    with {l_sql, params} <- build_value_expression(left, params),
         {r_sql, params} <- build_value_expression(right, params) do
      {"concat(#{l_sql}, #{r_sql})", params}
    end
  end

  defp build_value_call(:||, [left, right], params) do
    with {l_sql, params} <- build_value_expression(left, params),
         {r_sql, params} <- build_value_expression(right, params) do
      {"(#{l_sql} OR #{r_sql})", params}
    end
  end

  defp build_value_call(:&&, [left, right], params) do
    with {l_sql, params} <- build_value_expression(left, params),
         {r_sql, params} <- build_value_expression(right, params) do
      {"(#{l_sql} AND #{r_sql})", params}
    end
  end

  defp build_value_call(_name, _args, _params), do: nil

  # ============================================================================
  # Expression normalization
  # ============================================================================

  # The Ash operator structs the layer can translate into a ClickHouse
  # predicate, mapped to the canonical operator atom used by
  # `build_value_comparison/3`.
  #
  # This table is the single source of truth shared with
  # `supported_expression?/1` (which backs `can?({:filter_expr, expr})`), so the
  # reported capability and the delivered translation cannot drift apart.
  @supported_operators %{
    Ash.Query.Operator.Eq => :eq,
    Ash.Query.Operator.NotEq => :not_eq,
    Ash.Query.Operator.GreaterThan => :>,
    Ash.Query.Operator.GreaterThanOrEqual => :>=,
    Ash.Query.Operator.LessThan => :<,
    Ash.Query.Operator.LessThanOrEqual => :<=,
    Ash.Query.Operator.In => :in,
    Ash.Query.Operator.IsNil => :is_nil,
    Ash.Query.Operator.Has => :has,
    Ash.Query.Operator.Overlaps => :overlaps
  }

  # The Ash function structs the layer can translate, mapped to the operator
  # atom used by `build_value_comparison/3`. `is_nil` takes a single argument
  # and is normalised to the null comparison; the rest take two.
  @supported_functions %{
    Ash.Query.Function.Contains => :contains,
    Ash.Query.Function.StringStartsWith => :starts_with,
    Ash.Query.Function.StringEndsWith => :ends_with,
    Ash.Query.Function.IsNil => :is_nil,
    Ash.Query.Function.Has => :has,
    Ash.Query.Function.Intersects => :intersects
  }

  # The functions the layer publishes for use in filters, mapped to the SQL
  # function they are translated into.
  @published_functions %{
    AshClickhouse.Functions.Match => "match"
  }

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
  def supported_expression?(expr) do
    match?({:ok, _operator, _left, _right}, normalize_expression(expr)) or
      match?({:ok, _operator, _left, _right}, normalize_value_expression(expr))
  end

  @doc """
  Normalises a value expression — the tree of a calculation's expression —
  into a shared `(operator, left, right)` triple.
  """
  @spec normalize_value_expression(term()) :: {:ok, atom(), term(), term()} | :error
  def normalize_value_expression(%{__operator__?: true} = expr) do
    if Map.has_key?(@value_operator_structs, expr.__struct__) or
         expr.__struct__ in @special_value_operator_structs do
      {:ok, expr.operator, expr.left, expr.right}
    else
      :error
    end
  end

  def normalize_value_expression(_expr), do: :error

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
  def normalize_expression(%{__operator__?: true} = expr) do
    case Map.fetch(@supported_operators, expr.__struct__) do
      {:ok, operator} -> {:ok, operator, expr.left, expr.right}
      :error -> :error
    end
  end

  def normalize_expression(%{__function__?: true} = expr) do
    case Map.fetch(@supported_functions, expr.__struct__) do
      {:ok, :is_nil} ->
        case expr.arguments do
          [argument] -> {:ok, :is_nil, argument, true}
          _ -> :error
        end

      {:ok, operator} ->
        case expr.arguments do
          [left, right] -> {:ok, operator, left, right}
          _ -> :error
        end

      :error ->
        case Map.fetch(@published_functions, expr.__struct__) do
          {:ok, _function} ->
            case expr.arguments do
              [_left, right] -> {:ok, :published_function, expr, right}
              _ -> :error
            end

          :error ->
            :error
        end
    end
  end

  # Legacy shape uses `:op` / `:name` / `:right`.
  def normalize_expression(%{op: operator, name: name, right: right})
      when is_atom(operator) do
    {:ok, operator, name, right}
  end

  # Generic shape uses `:operator` / `:left` / `:right`.
  def normalize_expression(%{operator: operator, left: left, right: right})
      when is_atom(operator) do
    {:ok, operator, left, right}
  end

  def normalize_expression(_), do: :error

  # Resolves the column a filter operand refers to. Accepts an `Ash.Query.Ref`,
  # a plain `%{name: name}` map, or a bare atom/binary column name. Returns
  # `nil` for anything else (including aggregate and calculation references,
  # which are not plain columns).
  @spec column_name(term()) :: atom() | String.t() | nil
  def column_name(%Ash.Query.Ref{attribute: %{name: name}}), do: name
  def column_name(%Ash.Query.Ref{attribute: name}) when is_atom(name), do: name
  def column_name(%Ash.Query.Ref{attribute: name}) when is_binary(name), do: name
  def column_name(%{__struct__: _}), do: nil
  def column_name(%{name: name}) when is_atom(name), do: name
  def column_name(%{name: name}) when is_binary(name), do: name
  def column_name(name) when is_atom(name), do: name
  def column_name(name) when is_binary(name), do: name
  def column_name(_), do: nil

  # Resolves a column *reference*. Unlike `column_name/1`, a bare binary is not
  # accepted: in a right-hand operand a binary is a literal value, not a
  # column name.
  @spec referenced_column(term()) :: atom() | String.t() | nil
  def referenced_column(%Ash.Query.Ref{attribute: %{name: name}}), do: name
  def referenced_column(%Ash.Query.Ref{attribute: name}) when is_atom(name), do: name
  def referenced_column(%Ash.Query.Ref{attribute: name}) when is_binary(name), do: name
  def referenced_column(%{__struct__: _}), do: nil
  def referenced_column(%{name: name}) when is_atom(name), do: name
  def referenced_column(%{name: name}) when is_binary(name), do: name
  def referenced_column(_), do: nil

  # The legacy filter shape wrapped literals in `%{value: value}`.
  @spec unwrap_value(term()) :: term()
  def unwrap_value(%{__struct__: _} = value), do: value
  def unwrap_value(%{value: value}), do: value
  def unwrap_value(value), do: value

  @doc false
  @spec published_functions() :: %{optional(module()) => String.t()}
  def published_functions, do: @published_functions
end
