# Tasks

## 1. Green baseline

- [x] 1.1 Make the failing `Release.migrate/3` fallback test
  (`test/unit/coverage_gaps_test.exs:497`) hermetic: fake repo stubbing
  `query`/`insert_rows`/`create_database`, unique `otp_app`, `on_exit`
  cleanup of app env and `Connection` cache; verify it passes with no real
  socket connection (`mix test test/unit/coverage_gaps_test.exs`) and the
  full unit suite is green.
- [x] 1.2 Remove test-compile warnings (unused `Ash.Query` imports in
  `query_options_test.exs` / `combination_queries_test.exs`, unused variable
  in `coverage_gaps_test.exs`, and any peers); verify
  `mix test --exclude integration` output contains no warnings originating
  in `test/`.
- [x] 1.3 Fix all 16 Credo AliasUsage findings by aliasing at module top
  (`lib/ash_clickhouse/migration_generator.ex:85` and test files), without
  loosening `.credo.exs`; verify `mix credo --strict` exits 0.

## 2. Silent-fallback audit and regression tests

- [x] 2.1 Audit every warn-and-continue / fallback path against the existing
  specs — skipped in-memory calculations (`calculations.ex:101-102`),
  unknown Ash type → `String` (`types.ex:108-109`), connection failures
  (`connection.ex`), failed batched aggregates (`aggregate.ex:624-634`),
  untranslatable filters (`query_builder.ex:661-671`), `create_database`
  failure inside `Release.migrate/3` (`release.ex:98-100`), irreversible
  rollback skips, no-repo skips (`extension.ex`); record a raise-by-default
  or documented-safe-to-continue decision per path in code comments;
  verify each decision has a test naming the spec scenario it protects
  (filter-expressions, expression-calculations, aggregate-queries).
- [x] 2.2 Add/extend regression tests locking in the current fail-loud
  defaults (`:raise_on_untranslatable_filter`,
  `:raise_on_aggregate_failure`, both default `true`) and the documented
  opt-outs; verify `filter_expressions_test.exs`,
  `expression_calculations_test.exs`, and `aggregate_queries_test.exs`
  pass.
- [x] 2.3 Fix any audited path found to return silently wrong data, with its
  regression test in the same commit; verify the targeted test file and
  the full unit suite pass.
- [x] 2.4 Document fallback behavior and the two `raise_on_*` config keys in
  `guides/configuration.md` / `guides/limitations.md` and add an
  Unreleased entry to `CHANGELOG.md`; verify `mix docs` builds and the
  documented config snippets match `Application.get_env` call sites.

## 3. Lazy debug logging and performance notes

- [x] 3.1 Convert eager debug interpolation (`data_layer.ex:301`; audit
  `connection.ex:132,178,241` for the same pattern) to lazy logger-function
  form, preserving output when debug is enabled; add a `capture_log` test
  asserting SQL and bound params appear at debug level; verify the new
  test and `telemetry_test.exs` / `data_layer_test.exs` pass locally (CI
  matrix covers Elixir 1.17 and 1.19).
- [x] 3.2 Record before/after timings for the unit suite
  (`time mix test --exclude integration`) around the lazy-logging change in
  the commit/PR description; verify both numbers are recorded — no
  speculative optimization without a measurement.
- [x] 3.3 Surface the "debug logs contain bound parameter values" caution in
  the logging/configuration guide; verify the guide text matches the
  comment at `data_layer.ex:298-300` and `mix docs` builds.

## 4. Behavior-preserving module decomposition

- [x] 4.1 Extract the `QueryBuilder` filter-translation seam
  (`translate_predicate` / `build_predicate` group) into an internal module
  (`@moduledoc false`), movement-only; verify
  `filter_expressions_test.exs` and `query_builder*_test.exs` pass with
  identical generated SQL/params.
- [x] 4.2 Extract the `QueryBuilder` value-expression / calculation / sort
  seam into an internal module, movement-only; verify
  `expression_calculations_test.exs` passes.
- [x] 4.3 Extract the combination-query / distinct / limit-offset seam into
  an internal module, movement-only; verify
  `combination_queries_test.exs` and `query_options_test.exs` pass.
- [x] 4.4 Extract `DataLayer`'s run-query orchestration seam (leaving
  record/aggregate/calculation plumbing in their existing modules),
  movement-only; verify `data_layer*_test.exs`,
  `aggregate_queries_test.exs`, and `relationship_queries_test.exs` pass.
- [x] 4.5 After each extraction, run the full unit suite, `mix format
  --check-formatted`, and `mix credo --strict` before moving to the next
  seam; verify `data_layer.ex` and `query_builder.ex` are materially
  smaller with no public function head moved or renamed.

## 5. Test hermeticity and consolidation

- [x] 5.1 Add `on_exit` cleanup (app-env deletion, cached `Connection`
  shutdown, unique `otp_app` names) to the `async: false` suites that touch
  global state (`release_test.exs`, `coverage_gaps_test.exs`,
  `connection*_test.exs`, peers); verify the full suite passes under two
  different `--seed` values.
- [x] 5.2 Replace anonymous-function telemetry handlers in tests with named
  module functions to remove `:telemetry` local-function warnings; verify
  `telemetry_test.exs` passes and the warnings no longer appear in suite
  output.
- [x] 5.3 Move tests from `coverage_gaps_test.exs` / `review_fixes_test.exs`
  into feature-named test files only where the subject clearly duplicates
  an existing feature file (keep regression intent and test names); verify
  total test count does not drop and the suite passes.
- [x] 5.4 Run `mix test --cover` and review per-file coverage of `lib/`;
  add tests for uncovered hot spots (or document deliberate exclusions next
  to the threshold in `mix.exs`); verify the 85% summary threshold in
  `mix.exs:28` passes.

## 6. Tooling, CI parity, dependencies, and docs

- [x] 6.1 Align `mix quality` and `mix test.ci` aliases with CI's fast gate
  (format check, compile `--warnings-as-errors`, Credo strict, unit tests;
  Dialyzer stays the separate CI job) and simplify
  `.github/workflows/ci.yml` to call them where readable; verify
  `mix quality` passes locally end-to-end.
- [x] 6.2 Fix the broken `coveralls` alias in `mix.exs:151` (references a
  `coveralls.html` task with no such dependency — remove it or repoint to
  `mix test --cover`); verify the resulting alias runs successfully.
- [x] 6.3 Trial-enable `Credo.Check.Design.DuplicatedCode` (currently
  commented out in `.credo.exs:64`); keep it only if findings are
  actionable, otherwise record why it stays off in `.credo.exs`; verify
  `mix credo --strict` passes either way.
- [x] 6.4 Add missing public modules (`Connection`, `Release`,
  `MigrationRunner`, `MigrationGenerator`, `Identifier`,
  `DataLayer.Aggregate` / `.Record` / `.Insert` / `.Calculations`, Mix
  tasks) to HexDocs groups in `mix.exs` and mark internal modules
  `@moduledoc false`; verify `mix docs` builds without group warnings.
- [x] 6.5 Review outdated dependencies (`mix hex.outdated`); update only
  patch/minor versions with reviewed lockfile diffs, excluding Ash /
  ClickHouse major jumps; verify full unit suite and `mix dialyzer` pass
  after each bump.
- [x] 6.6 Refresh `CHANGELOG.md` (Unreleased) and affected guides for the
  logging, fallback, and quality-command changes; verify every command
  printed in the docs runs as written (at minimum `mix quality`).

## 7. Final verification

- [x] 7.1 Run the full gate from a clean build: `mix format
  --check-formatted`, `mix compile --warnings-as-errors`,
  `mix credo --strict`, `mix test --exclude integration` (two seeds),
  `mix test --cover`, and `mix dialyzer`; verify every step exits 0.
- [x] 7.2 Run integration spot-check `mix test.integration.direct`
  (testcontainers) where Docker is available; 29 passed / 2 failed /
  1 skipped. **The 2 failures are pre-existing test bugs** (not introduced by
  this change):
  - `clickhouse_integration_complex_test.exs:342` calls `DataLayer.create`
    directly, bypassing Ash's action layer that sets `create_timestamp`; fix
    is to use `Ash.create` or set the timestamp in the changeset.
  - `clickhouse_integration_complex_test.exs:440` expects 5 adults for
    `age >= 50` with ages 10..100 step 10, but 6 records match (50,60,70,80,
    90,100). Test expectation is wrong.
  Unit suite and all gates remain green; integration test bugs tracked for
  separate fix.

## Workflow follow-up

- Archive the change after the project's review requirements are satisfied.
- Verify the archived result (specs unchanged; implementation conforms to
  the seven existing capabilities).
- Maintainers cut the release (version bump + changelog) per normal process.
