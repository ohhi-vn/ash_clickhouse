# Proposal

## Why

AshClickhouse is behaviorally mature — seven OpenSpec capabilities, ~700 unit
tests, guides, telemetry, and a CI matrix — but its current health signals are
mixed: the unit suite does not pass cleanly (701/702, one failure in
`test/unit/coverage_gaps_test.exs:497` where a `Release.migrate/3` test depends
on global connection/app-env state and reaches a real socket), `mix credo
--strict` reports 16 findings and exits non-zero, and test compilation emits
warnings. Two modules (`data_layer.ex`, 1,339 lines; `data_layer/query_builder.ex`,
1,283 lines) concentrate most query/filter/aggregate logic, which makes every
change riskier than it needs to be. This change improves correctness,
reliability, performance, maintainability, test quality, and developer
experience in one coordinated pass, without changing the public API or the
behavior already specified in `openspec/specs/`.

## What Changes

- **Green baseline first**: fix the failing `Release` test so it is hermetic
  (no real connections, no leaked app env/connection cache), remove
  compile warnings in tests, and make `mix credo --strict`, `mix format
  --check-formatted`, `mix compile --warnings-as-errors`, and the unit suite
  all pass locally and in CI.
- **Correctness and reliability hardening**: audit every silent-fallback path
  (untranslatable filters, failed batched aggregates, failed in-memory
  calculations, unknown Ash types, connection failures, migration
  create-database/rollback errors) against the existing specs; keep the
  current fail-loud defaults, add regression tests locking them in, and fix
  any path found to return silently wrong data.
- **Maintainability**: incrementally decompose the two oversized modules
  (`AshClickhouse.DataLayer`, `AshClickhouse.DataLayer.QueryBuilder`) along
  existing seams (filter translation, calculations/sorts, combinations,
  aggregates) behind the unchanged public behavior, reducing duplication
  flagged by the already-configured ExDNA plugin without enabling noisy new
  checks wholesale.
- **Performance and log safety**: make per-query debug logging lazy so SQL and
  bound parameters are not interpolated/inspected on every query, and document
  the existing warning that debug logs may contain row data
  (`lib/ash_clickhouse/data_layer.ex:298-301`); profile obvious hot spots
  (connection cache lookups, telemetry handler usage in tests) with
  before/after notes rather than speculative rewrites.
- **Test quality**: reduce order-dependence and global-state coupling
  (`Connection` cache, application env, `async: false` modules, telemetry
  handlers attached as anonymous functions), consolidate coverage-driven
  regression files (`coverage_gaps_test.exs`, `review_fixes_test.exs`) into
  feature-named tests where they duplicate existing coverage, and keep the
  85% coverage threshold in `mix.exs` meaningful by reporting uncovered
  hotspots in lib code.
- **Developer experience and docs**: align the `quality`/`test.ci` aliases
  with what CI actually runs, add the missing lib modules to the HexDocs
  module groups in `mix.exs`, refresh guides/CHANGELOG where behavior or
  commands changed, and update outdated dependencies only where lockfile
  churn is reviewed and tests stay green.
- No **BREAKING** changes are intended: Ash resource/DSL syntax, repo
  callbacks, configuration keys, telemetry event names, and query results
  remain compatible. Any unavoidable behavior correction is treated as a
  bug fix toward the existing specs and called out in the changelog.

## Capabilities

### New Capabilities

None. This change introduces no new system behavior; it brings the
implementation, tests, and tooling into compliance with behavior that is
already specified.

### Modified Capabilities

None. No requirement in `openspec/specs/` (aggregate-queries, bulk-create,
combination-queries, expression-calculations, filter-expressions,
query-options, relationship-queries) changes. Correctness work is framed as
conformance fixes plus regression tests against those existing requirements,
so this change sets `skip_specs: true` in `.openspec.yaml` rather than
inventing delta requirements to satisfy validation.

## Impact

- **Code**: `lib/ash_clickhouse/data_layer.ex`,
  `lib/ash_clickhouse/data_layer/query_builder.ex`, `data_layer/aggregate.ex`,
  `data_layer/calculations.ex`, `data_layer/types.ex`, `connection.ex`,
  `release.ex`, `migration_runner.ex`; possible new internal modules under
  `lib/ash_clickhouse/data_layer/` if decomposition warrants them.
- **Tests**: `test/unit/coverage_gaps_test.exs` and other `async: false` /
  global-state-coupled suites; unused-import and unused-variable warnings in
  `query_options_test.exs`, `combination_queries_test.exs`, and peers.
- **Tooling/CI**: `.credo.exs`, `.github/workflows/ci.yml`, `mix.exs` aliases
  and docs groups; no new runtime dependencies expected.
- **Docs**: `CHANGELOG.md`, guides under `guides/` where commands or logging
  guidance change.
- **Risk surface**: refactors are behavior-preserving and guarded by the
  existing suite; the main risk is churn in the two large modules, mitigated
  by small, separately tested extraction steps.
