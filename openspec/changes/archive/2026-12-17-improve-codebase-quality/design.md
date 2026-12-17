# Design

## Context

See `proposal.md` for motivation. Constraints that shape the approach:

- Public surface is an Ash data layer: resource DSL (`clickhouse` block), repo
  callbacks (`query/3`, `insert_rows/3`, `create_database`), app-env config
  keys, and telemetry events (`[:ash_clickhouse, :query, ...]` in
  `lib/ash_clickhouse/telemetry.ex`). All must stay compatible.
- Behavior is already specified by seven capabilities in `openspec/specs/`
  and exercised by ~700 unit tests plus two integration suites
  (`test/integration/`, testcontainers, excluded by default). Those tests are
  the characterization net for any refactor.
- Current baseline (verified 2026-12-16): format passes; unit suite 701/702
  with one state-dependent failure (`coverage_gaps_test.exs:497`);
  `mix credo --strict` fails with 16 AliasUsage findings; test compilation
  warns on unused imports/variables. `lib` is ~7,300 lines, dominated by
  `data_layer.ex` (1,339) and `data_layer/query_builder.ex` (1,283).
- Two fail-loud switches already exist and default to raising:
  `:raise_on_untranslatable_filter` (`query_builder.ex:33`) and
  `:raise_on_aggregate_failure` (`aggregate.ex:621`). Other fallbacks are
  softer: failed in-memory calculations are skipped with a warning
  (`calculations.ex:101-102`), unknown Ash types map to `String` with a
  warning (`types.ex:108-109`).

## Goals / Non-Goals

**Goals:**

- A reproducible green gate: format, compile `--warnings-as-errors`, Credo
  strict, unit tests, and Dialyzer (CI job) all pass from a clean checkout.
- No remaining path that silently returns wrong data without either raising
  (default) or being an explicit, documented, tested opt-in.
- Smaller, seam-aligned modules for the two oversized files, extracted in
  small behavior-preserving steps.
- Hermetic, order-independent unit tests; no test opens a real socket or
  leaks app env / connection-cache entries.
- Docs and HexDocs groups covering all public modules actually shipped.

**Non-Goals:**

- New features (new aggregate kinds, new filter functions, write actions
  beyond `bulk_create`), new DSL options, or new config keys.
- Major-version upgrades of `ash` or `clickhouse`, or API renames. Dependency
  bumps are limited to reviewed patch/minor updates.
- Rewriting the integration suites or making them run in default CI.
- Speculative performance rewrites; only measured hot spots (starting with
  eager debug-log interpolation) are addressed.

## Decisions

### 1. Land the green baseline before any refactor

Fix the failing `Release` test, test compile warnings, and Credo findings
first, in their own commits. Rationale: refactors against a red suite cannot
prove behavior preservation. For the `Release` test, follow the fake-repo
pattern already used throughout `coverage_gaps_test.exs` (stub
`query/2,3`, `insert_rows/3`, `create_database/0` returning canned results),
give the repo a unique `otp_app`, and clean up app env and any
`Connection` cache entry in `on_exit` — instead of letting
`ensure_repo_started/1` dial `127.0.0.1:1`. Alternative considered: inject a
connection-starter function into `Release` for testability; rejected as a
public-API change for a test-only problem.

### 2. Keep fail-loud defaults; audit fallbacks against them

The two existing `raise_on_*` defaults stay `true`. Each remaining fallback
(calculations, unknown types, connection errors, `create_database` failure
inside `migrate/3` at `release.ex:98-100`, skipped irreversible rollback
statements) gets an explicit decision recorded in code/docs: raise by
default, or warn-and-continue only where continuing is semantically safe
(e.g. irreversible-statement skips during rollback, which already log a
warning). Flipping any default would be breaking and is out of scope;
changing a fallback's *default* requires returning to the proposal phase.
Alternative considered: make every fallback raise unconditionally; rejected
because some paths (rollback skips) are documented operator-facing behavior.

### 3. Extract along existing seams, not a rewrite

Split `DataLayer` and `QueryBuilder` incrementally along seams that already
exist as private function groups: filter translation (`build_predicate` /
`translate_predicate`), value/calculation expressions and sorts, combination
queries, limit/offset and distinct handling in `QueryBuilder`; run-query
orchestration vs. record/calculation plumbing in `DataLayer`. New modules
are internal (no HexDocs group, `@moduledoc false` where they are not meant
to be public), public function heads keep their names/signatures, and each
extraction is its own commit guarded by the feature test files
(`filter_expressions_test.exs`, `aggregate_queries_test.exs`,
`combination_queries_test.exs`, `expression_calculations_test.exs`,
`query_options_test.exs`, `relationship_queries_test.exs`). Alternative
considered: restructure by layer (all SQL generation in one module); rejected
— higher churn, same coupling, harder rollback.

### 4. Lazy, documented query debug logging

Replace eager string interpolation at `data_layer.ex:301` with Elixir's
lazy logger-function form so the query and `inspect(params)` are only built
when `:debug` is actually enabled for the logger, keeping output identical
when enabled. Verify the lazy form on both CI versions (1.17/OTP 26 and
1.19/OTP 27). Keep the existing caution comment and surface it in the
logging/configuration guide: debug logs contain bound parameter values.
Alternative considered: a manual `Logger.level()` guard; rejected because
the level can be filtered per-handler and the lazy form is the idiomatic,
race-free mechanism.

### 5. Hermetic tests via cleanup discipline, not global redesign

Keep the `async: false` modules that genuinely share the `Connection` cache
or app env, but make each such test clean up after itself (`on_exit`:
delete app env, stop/kill cached connection pids like
`coverage_gaps_test.exs:472-484` already does in one place), use unique
`otp_app` names and repo modules per test file, and attach telemetry
handlers as named module functions (the suite currently triggers
`:telemetry` "local function handler" perf warnings). Move tests out of
`coverage_gaps_test.exs` / `review_fixes_test.exs` only when they clearly
duplicate a feature file's subject; do not rename all 47 test files.
Alternative considered: a full test-support harness redesign; rejected as
churn disproportionate to the risk.

### 6. Credo strict stays on; fix findings, don't tune them away

Resolve the 16 AliasUsage findings by aliasing at the top of the invoking
module (in tests, alias the nested support modules), rather than excluding
`test/` or raising `if_nested_deeper_than` in `.credo.exs`. Duplication
checks stay as configured (ExDNA plugin already runs); enable
`Credo.Check.Design.DuplicatedCode` only if a trial run shows actionable,
non-noisy findings, and record that decision in the task notes.

### 7. One definition of "quality" shared by aliases and CI

Make `mix quality` run exactly the local equivalent of CI's fast gate
(format check, compile `--warnings-as-errors`, Credo strict, unit tests)
and point `test.ci` at the same steps, leaving Dialyzer as the separate CI
job because of PLT build time. `.github/workflows/ci.yml` keeps its matrix;
only steps that duplicate alias logic are replaced by the alias call if
that stays readable in workflow YAML.

### 8. Document shipped modules; hide internal ones deliberately

Add the missing public modules (`Connection`, `Release`, `MigrationRunner`,
`MigrationGenerator`, `Identifier`, `DataLayer.Aggregate`, `.Record`,
`.Insert`, `.Calculations`, Mix tasks as appropriate) to the groups in
`mix.exs` `docs/1`, and mark purely internal modules with
`@moduledoc false` during extraction so HexDocs stays intentional rather
than exhaustive. Guides gain only the logging-caution and fallback-behavior
notes the code changes require; `CHANGELOG.md` gets an Unreleased entry
summarizing fixes (no version bump in this change).

## Risks / Trade-offs

- [Refactor drift in the two large modules silently changes generated SQL]
  → Extract one seam per commit; feature test files assert exact SQL/params
  for filters, combinations, aggregates, and sorts; no extraction lands on
  a red suite.
- [Lazy logging form behaves differently across Elixir 1.17 vs 1.19]
  → Verify with a `capture_log` test at debug level on both matrix versions;
  fallback is keeping the current format with the caution documented.
- [Hermetic-test cleanup unmasks other tests that depended on leaked state]
  → Run the full suite (and with a different `--seed`) after each cleanup
  group; fix leaks at the source rather than re-adding shared state.
- [Credo alias fixes in tests collide with nested `defmodule` helpers]
  → Alias only after the nested module is defined, or reference via the
  alias consistently within the file; compile warnings gate catches misses.
- [Dialyzer flags pre-existing specs exposed by refactors]
  → Keep extraction movement-only (no signature changes in the same commit)
  so Dialyzer failures localize to movement mistakes.

## Migration Plan

No data or schema migration; this is a library-internal change. Rollout is
a normal release: land groups in order (baseline → fallbacks → logging →
extraction → test hygiene → tooling/docs), each independently green and
revertible. Rollback strategy is plain `git revert` of the offending group —
extraction commits are behavior-preserving by construction, and fallback /
logging changes touch no persisted state. After implementation, maintainers
cut the release per normal process (version bump + changelog) outside this
change.

## Open Questions

- Exact names/boundaries of extracted internal modules — decidable during
  implementation from the seam list in Decision 3 without changing scope.
- Whether the DuplicatedCode trial (Decision 6) yields findings worth
  fixing in this change or only in a follow-up — does not affect the plan.
