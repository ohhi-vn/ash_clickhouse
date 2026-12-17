# Configuration

AshClickhouse is configured in two places: the **Repo** (connection) and the
**resource** (`clickhouse` DSL block).

## Repo configuration

Defined in `config/config.exs` under your OTP app and Repo module:

```elixir
config :my_app, MyApp.Repo,
  url: "http://localhost:8123",
  username: "default",
  password: "",
  database: "my_app_dev",
  pool_size: 10,
  pool_timeout: 30_000,
  ping_retry: 30_000
```

| Option | Default | Description |
| --- | --- | --- |
| `url` | `"http://localhost:8123"` | ClickHouse HTTP URL |
| `username` | `"default"` | Credentials username |
| `password` | `""` | Credentials password |
| `database` | `nil` | Default database name |
| `pool_size` | `10` | Connection pool size |
| `pool_timeout` | `30_000` | Pool checkout timeout (ms) |
| `ping_retry` | `30_000` | Ping retry interval (ms) |

### Repo API

The `use AshClickhouse.Repo` macro provides these functions:

- `MyApp.Repo.config/0` — full repo config
- `MyApp.Repo.database/0` — configured database
- `MyApp.Repo.connection/0` — connection struct
- `MyApp.Repo.query/3` / `query!/3` — run raw SQL
- `MyApp.Repo.insert_rows/4` — batch insert
- `MyApp.Repo.ping/0` — `true`/`false` readiness check
- `MyApp.Repo.create_database/1` / `drop_database/1`

`config/0` and `query/3` / `query!/3` are `defoverridable`, so you can override
them in your own Repo module if needed.

## Application-wide configuration

A few behaviours are controlled via `config :ash_clickhouse`:

| Key | Default | Description |
| --- | --- | --- |
| `:raise_on_untranslatable_filter` | `true` | Raise (instead of warning) when a filter can't be translated to SQL. Fail-closed, so a `base_filter`/tenant scope can't be silently dropped. Set to `false` to revert to warning-only. |
| `:raise_on_aggregate_failure` | `true` | Raise when a batched relationship-aggregate query fails, instead of falling back to each aggregate's `default_value`. Set to `false` to fall back (with a warning) — wrong numbers in reports are usually worse than a loud error. |

```elixir
# config/config.exs
config :ash_clickhouse, :raise_on_untranslatable_filter, false
config :ash_clickhouse, :raise_on_aggregate_failure, false
```

### Fallback behaviour

Both switches above are fail-closed by default: a problem raises rather
than returning silently wrong data. The remaining fallbacks are deliberate
and always logged:

- **In-memory calculations** that cannot be pushed down to SQL are evaluated
  against the decoded record; one that fails (including a value that cannot
  be cast to its declared type) is skipped with a warning and is absent from
  that record, without failing the whole read.
- **Unknown Ash types** with no `storage_type/1`, `subtype_of/0`, or
  `type/0` mapping fall back to a ClickHouse `String` column with a warning,
  so the misconfiguration surfaces instead of failing codegen.
- **Connection failures** are returned as `{:error, reason}` tuples (never
  silently swallowed) and propagated by the data layer.
- **`Release.migrate/3`** treats database creation as best-effort: a failure
  is logged as an error and migration continues; an unreachable database
  then fails the migration itself with its own error.
- **Rollbacks** skip migrations with no reversible statements, and say so
  in the summary.

The resource → repo resolution is cached in an ETS table for the life of the
VM. Test suites that redefine resources or repo config between tests can clear
it with `AshClickhouse.DataLayer.clear_repo_cache!/0`.

## Resource configuration

See [Resources](resources.md) for the full `clickhouse` DSL options. The most
important ones for configuration are:

- `repo` — which Repo the resource uses
- `database` — overrides the repo's default database
- `engine`, `order_by`, `partition_by`, `primary_key`, `settings` — table DDL
- `base_filter` — applied to every query (e.g. soft-delete scoping)
- `default_context` — merged into every query/changeset
- `migrate` — whether the resource participates in migrations

## Connection options

The connection wrapper (`AshClickhouse.Connection`) accepts:

| Option | Default | Description |
| --- | --- | --- |
| `name` | — | Register the connection under this name |
| `url` | `"http://localhost:8123"` | ClickHouse HTTP URL |
| `username` / `password` | `"default"` / `""` | Credentials |
| `database` | `nil` | Default database |
| `otp_app` | — | App to read config from (used by Repo) |

The default response format is `JSONCompactEachRow`.
