# AGENTS.md — zent

## Project

- Zig port of [ent](https://entgo.io/) (Go ORM). Toolchain pinned to
  `0.17.1` stable (CI, `build.zig.zon`'s `minimum_zig_version`, README) — bump all of them together, never one.
- Remote: `https://github.com/chy3xyz/zent.git`
- Default branch: `main`
- Build is driven by `build.zig`; CI lives at `.github/workflows/ci.yml`.
- Version: **v1.3.0** (package version synced to tags — see `docs/RELEASING.md`).

## Commands

- `zig build` — build the library and example executables
- `zig build test` — run unit tests (736 tests, 0 leaks; leaks fail the run; count grows when libpq/libmariadb headers are present). Narrow with repeatable `-Dtest-filter=<name-substring>`, e.g. `zig build test -Dtest-filter=health_check_interval_ms`
- `zig build test-integration` — run integration tests (SQLite always; PostgreSQL/MySQL too when their headers were found, otherwise those files are not compiled in. `SKIP_PG`/`SKIP_MYSQL` skip them at runtime; the 3 MySQL TLS cases need `MYSQL_SSL_CA`/`MYSQL_SSL_CERT`/`MYSQL_SSL_KEY` or they skip)
- `zig build benchmark` — run performance benchmarks (builder/scan/pool/cache/eager/upsert)
- `zig build run-start` — run the `examples/start` smoke test
- `zig build run-complex` — run the `examples/complex` e-commerce demo
- `zig build run-pool` — run the `examples/pool` connection-pool demo
- `zig build run-interceptor` — run the `examples/interceptor` multi-tenant demo
- `zig build run-check-sql` — run the `examples/check_sql` raw-SQL checker (Z28 CLI)
- `zig build export-schema` — print a machine-readable JSON schema snapshot for the `examples/start` graph; pass `-- --search <substr>` for matching table names or `-- --table <name>` (repeatable) for compact single-table field JSON
- `zig build run-sql-patterns` — runnable golden SQL patterns by intent (`examples/sql_patterns/`)
- `bash scripts/ai-sql-review.sh [base-ref]` — review SQL added by a diff: scope/dialect lint + offline three-dialect preview + prepare-only check when `$ZENT_DSN` is set
- `zig fmt --check src examples tests build.zig` — formatting
- `bash scripts/check-version.sh` — release-consistency gate (CI)
- `bash scripts/check-ai-sql.sh [--self-test] [--check-pagination|--no-pagination] [path ...]` — static linter for AI-written raw SQL: unscoped `driver.query/exec` / `queryRows`, non-portable dialect constructs and nondeterministic pagination (default path `examples`; `limit-without-order` on by default, `order-without-tiebreaker` with `--check-pagination`; exempt via `// pagination: deterministic <reason>`)
- `bash scripts/check-pg-wire.sh` — PostgreSQL-wire compatibility gate (CI;
  needs a server, `PG_WIRE_DSN` defaults to HeliosDB Nano on 55432). Compares
  the **set** of failing integration tests with
  `tests/integration/pg_wire_baseline.txt`; `--update` rewrites it. The server
  must be **fresh** (in-memory, restarted), because a server that keeps
  `SERIAL` sequences across `DROP TABLE` answers different ids on a second run
- `bash scripts/release.sh <x.y.z> [--push]` — **release** lane: bumps the
  version, promotes CHANGELOG, tags, publishes a GitHub Release. Roughly weekly.
- `bash scripts/tag.sh [name] [--push]` — **snapshot tag** lane: tags the
  current commit without touching the version; as often as needed
  (`docs/RELEASING.md` explains the split)

## CI gates

`.github/workflows/snap-tag.yml` is not a gate: it tags the newest green commit
on `main` once a day (`snap-YYYY-MM-DD`) so consumers can pin "today's verified
main" between weekly releases — see `docs/RELEASING.md`.

fmt → build → unit tests → version consistency → integration tests
(SQLite/PostgreSQL/MySQL).

### Two servers, one file: MySQL tests run on MariaDB in CI

**CI's `mysql` service is MariaDB 10.11; a development machine usually has
MySQL 8/9.** They share the wire protocol and the errno numbering, so the same
driver passes on both, but they are *not* behaviour-compatible — and a test that
asserts one server's behaviour passes locally and fails in CI. This has shipped
a red tag **three times**. To match CI locally, `docker compose up -d` from
`compose.yaml` (MariaDB 10.11 on host **3307** + `pgvector/pgvector:pg17`).
See that file's header for local pitfalls: a host `mysqld` on `:3306` is
why the compose port is remapped; Homebrew `mariadb-connector-c` 3.4's
auth-plugin force-SSL against `have_ssl=DISABLED` is fixed in the driver
(`preferred`/`disabled` clear verify).

| Pinned MySQL, broke on MariaDB | What actually differs |
|---|---|
| `column_default == "kept"` | MySQL 8+ strips the quoting; MariaDB returns the literal expression text (`'kept'`) |
| `CREATE INDEX … ((lower(c)))` | MySQL 8.0.13+ only; MariaDB rejects the syntax (errno 1064) |
| `BEGIN` through `mysql_stmt_prepare` | MySQL errno 1295; MariaDB prepares it fine |

So: for every new MySQL assertion, ask **"does this hold on MariaDB too?"**
before pushing. When the two genuinely differ, branch on
`isMariaDB(&drv)` (in `tests/integration/mysql.zig`, `SELECT VERSION()`) and
keep a meaningful assertion on *both* branches — do not weaken it into
something both happen to satisfy, and do not delete the case. If a case cannot
be set up at all on one server, create it only there and say why in a comment.

`baseline` counts move with this: unit 736, integration 273 passed + 8 skipped
without a replica (277 passed + 4 skipped when `PG_REPLICA_DSN` is a live
standby; the remaining skips are the 3 MySQL TLS cases needing
`MYSQL_SSL_CA`/`CERT`/`KEY` plus `PG_REPLICA_DOWN`); +3 SQLite,
+3 PostgreSQL, +3 MySQL Modify pins; +1 dialect_matrix Aggregate+Scan;
Modify/Agg/TryBulkUpdate harden; Insert/`setExprArgs` OOM + DDL doc audit;
`appliedMigrations`/`nextError` sweep; SQLite `prepareCheck` no-bind pin;
`parseOrder`/`enqueueEvent`/`appliedMigrations` copy-then-append OOM;
`strict_numeric_text` default on; MySQL `.column_size` VarChar width pin).

## Repository conventions

- **Commit and push proactively** after meaningful code changes.
- Match the surrounding code's style and naming. Run `zig fmt` before committing.
- Public API is fluent/chainable like ent (e.g. `client.user.Create()` → `setFieldValue("name", "foo")` → `Save()`; builder methods return `!*Self`, so chain each step with `try`).
- Use `comptime` for schema introspection; no external code generation.
- **An `anytype` parameter is an API contract, and its accepted shapes are part
  of it.** State them in the doc comment and pin every shape in a test, because
  a body that happens to work for value/pointer/tuple/slice variants is easy to
  narrow by accident and only a test notices. v0.40.0 did exactly that to
  `crud_helpers.deinitRows` and broke every consumer passing `&rows`. The
  worked examples: `sql.appendPredicates` (seven shapes, one implementation,
  one table, one test), `codegen.entity.deinitEntityList`'s callers, and
  `setFieldValue`'s value-shape table.
- Drivers: SQLite is first-class, PostgreSQL and MySQL are present but less
  exercised; the library never forces C linkage — consumers link their own
  sqlite/pg/mysql (see README "Consumer wiring").

## Docs map

- `docs/OPEN_ITEMS.md` — **what is still open**, with evidence: needs-a-decision,
  known-shape, and structural gaps. Start here when asking "what is left", not in
  `CHANGELOG.md` (which is history)
- `docs/ISSUES_FROM_ZAPI.md` — the consumer-reported items Z1–Z35, with verdicts
  and file:line evidence
- `docs/RELEASING.md` — release flow + consumer hash-sync
- `docs/ARCHITECTURE.md` — layer map + memory ownership contract
- `docs/AI_SQL_CONTRACT.md` — hard constraints, verification loop and golden template index for AI agents writing zent SQL
- `docs/SQL_COOKBOOK.md` — intent → API → generated SQL / golden file map
- `docs/superpowers/specs/` — design specs (benchmark, …)
- `CHANGELOG.md` — Keep a Changelog (release discipline)

## Zig 0.17 gotchas (learned — avoid regressions)

| Pattern | Do this |
|---|---|
| `std.ArrayList(T).init(alloc)` / `.append(x)` | `.empty` + explicit allocator arg |
| `std.fmt.allocPrint(a, …)` / `allocPrintSentinel` | `a.print(…)` / `a.printSentinel(…)` — deprecated wrappers in 0.17.0; migrated wholesale in v0.83.0 |
| `std.builtin.X` / `builtin.os` | `std.lang.X` / `builtin.target.os` — 0.17.0 deprecates the `std.builtin` spellings (removal slated for 0.18); types are identical, rename only. Migrated in v0.83.1 |
| `"x" ** n` (string/array repetition) | **Gone in 0.17.0** — the `**` operator was removed; unspaced `**` parses as two derefs. Repeat with an explicit loop, `[n]u8 = @splat(x)`, or `std.mem.concat`/`writer.writeByteNTimes` |
| `@branchHint` placement | Only valid as the **first statement of a function body or a conditional branch** (`if`/`else`/`orelse`/`catch` prong) — a bare statement mid-function or inside a labeled block is a compile error (`error: must appear as the first statement…`). To hint a loop's exit tail, extract it into a helper fn or put the hint on a conditional prong |
| `std.mem.trimRight/trimLeft` | `std.mem.trimEnd/trimStart` |
| `@typeInfo(T).fields` | `.field_names` / `.field_types` / `.field_attrs` + `attrs.defaultValue(ft)` |
| `std.meta.hasDecl` | builtin `@hasDecl` |
| `_ = <error union>` | `try` / `catch` (bare statement OK, `_ =` is not) |
| unused fn params | `_`-prefix them (0.17 errors otherwise) |
| query rows | `All()` returns `std.array_list.Managed(Entity)`: `deinitEntity` per item, then `users.deinit()` (never pair a per-item free with a slice free) |
| `@setEvalBranchQuota` | never write a bare number: `budget.flat` or `budget.graph(infos.len)` from `src/base/budget.zig`. A fixed constant is what made a 154-table schema fail to compile (the quota is a ceiling, free when unreached) |
| `std.array_list.Managed` (204 sites) | **Not** deprecated in 0.17 — it is the owning-list wrapper, while `std.ArrayList` is the unmanaged shape. Do not mass-migrate for style |
| `std.time.Instant` / `std.time.timestamp()` | Gone in 0.17 (clocks live under `std.Io.Clock`). Wall-clock reads are one definition — `src/sql/walltime.zig` (exported as `zent.walltime`), which `outbox`, `pool`, `migrate` and `driver`'s REALTIME fallback all call — and durations use `sql/logger.zig`'s monotonic `nowUs`. Not a defect to "fix" into `std.time` |
| keyword tables | `std.StaticStringMapWithEql(T, std.static_string_map.eqlAsciiIgnoreCase).initComptime(.{…})` — comptime-built and allocation-free. Plain `StaticStringMap` is **exact-match**: switching a case-insensitive table to it is a silent behaviour change (it fails six tests today, which is what pins the case-insensitivity) |
| field type | `@FieldType(T, "f")`, not `@TypeOf(@field(v, "f"))` — and never fabricate a value (`zeroInit`, `@as(T, undefined)`) just to ask for a field's type |
| name derivation (`OrderProduct` → `order_product`) | One definition: `codegen/graph.zig`'s `pub fn toSnakeCase`, which the codegen, the DDL layer and the client alias. Four layers must agree on derived names; v0.78.1's From-edge defect was two of them disagreeing |
| dialect dispatch | Branch on `dialect.kind()` (`Dialect.Kind`), never on `dialect.name`: a string comparison cannot be checked, and one asked for `"sqlite"` while `Dialect.sqlite.name` is `"sqlite3"`, so the branch never ran. `Dialect{ .name = "sqlite" }` is *not* `Dialect.sqlite` — tests that want SQLite must use the constant |
| `std.json.Value` (`field.JSONValue`) | Arena-owned tree: its `.string` / `.number_string` bytes, `.array` items and `.object` keys/values live in the entity's `json_arena`. A struct copy — or `dupeDeep`'s generic tagged-union branch — keeps pointers into an arena the caller is about to free. `dupeDeep` has a dedicated recursive branch for it (`dupeJsonDeep`); do not widen it back to a by-value copy |
| libpq argument values | `PQconnectdbParams` with one array entry per keyword, never a `key=value` conninfo string built by `allocPrint`: a value with a space is truncated (its tail read as a stray keyword) and `x sslmode=disable` overrides the keyword, because libpq honours the last occurrence |
| dependency build options | A CLI `-D` is validated against the **root** package's declared options, so a dependency only sees what its parent forwards in `b.dependency("zent", .{…})`. That is why `xroot` is declared in `build.zig` **and** read from `XCOMPILE_ROOT`/`ZENT_XROOT`: the option is the channel for a parent's `-Dxroot=`, the environment is the channel for a shell. `linkDrivers` takes `.{ .root = … }` instead of declaring anything — it runs on the *consumer's* builder, and `b.option` panics on a name declared twice, which a consumer with its own `xroot` triggers immediately |
| driver discovery vs `target` | `pg_config`, `pkg-config` and the Homebrew prefixes answer "what is on the **build machine**", so probing them for a foreign target puts the host's own `-I`/`-L` on a cross link line (a Mach-O archive to `ld`, ~190 errors). Host probing is gated on `isHostTarget`; the target's paths come from `XCOMPILE_ROOT` or the per-driver overrides, every module links through `DriverLink`, and consumers call the exported `linkDrivers` rather than mirroring it — three copies of this discovery existed, and two of them drifted |
| allocation-failure coverage | `src/test/allocation_failures*.zig` fail every allocation in turn and hold the byte ledger (0.17's `std.testing.checkAllAllocationFailures`). Add a path there when you add an assembly routine — they have found twenty-one leaks so far (OPEN_ITEMS), none visible in a non-OOM run |
| diagnostics | Library code emits through `zent.runtime.log` (`src/runtime/log.zig`), which forwards to `std.log` byte-for-byte unless a sink is installed. Do not call `std.log` directly; `sql/logger.zig`'s per-query `Logger` keeps its own contract |

## Memory ownership

Entities and queries are explicitly owned by the caller. See the contract:

- `q.All()` etc. returns `std.array_list.Managed(Entity)`. Free a page with `q.deinitRows(&rows)` or `client.<entity>.deinitRows(&rows)` (page + list, one call, list comes back empty so a second call is a no-op), a single with `client.<entity>.deinitRow(&e)`, and a `QueryEdge` page with `client.<source>.deinitEdgeRows("edge", &rows)`. `q.AllOwned()` is the one-call page for new code (`OwnedRows.deinit()` frees rows and list, safe twice) and `paged()`'s `PagedResult.deinit()` is a third contract — do not mix them, and do not hand a `PagedResult`'s inner list to `deinitRows`. The explicit `deinitEntity(infos, info, &entity, alloc)` per item + `users.deinit()` remains valid for generic code that already holds the graph; all of the shortcuts funnel into `codegen.entity.deinitEntityList`.
- `OwnedQuery` (from `Builder.takeQuery` / `Selector.takeQuery`) MUST be `deinit`'d.
- **Arena pages are one-way.** `AllIn` / `FirstIn` / `SaveIn` / `queryRowsIn` take `*std.heap.ArenaAllocator` and return a plain slice owned by that arena. The release is `arena.deinit()` and **nothing else** — never call `deinitEntity` / `deinitRow` / `deinitRows` / `freeOwnedStrings` on such a page (double free). Do not mix the two shapes on one page.
- **One owner per page.** Freing each row by hand (`deinitEntity` per item) and then calling `deinitRows`/`deinitEntityList` on the same list double-frees every entity — `deinitRows` runs the per-item pass itself. Pick one shape per page. `ShardSet` **borrows** its `ShardRouter` (the caller creates, keeps and deinits it; a router copied by value into the set must not be mutated afterwards — the map is shared, and growth through one copy strands the other).
- **Copy-then-append needs a scoped `errdefer`.** Every list that owns heap items (`Builder` args, `Selector` lists, `join_edges` entries, the drift lists) has the same hole: `list.append(try allocator.dupe(…))` leaks the copy when the append itself fails. Write it as `const copy = try dupe(…); { errdefer free(copy); try list.append(copy); }` — the inner block disarms the guard once ownership moved, which is also why a bare `errdefer` around the *whole* body double-frees instead. Same rule on the read side: a `Selector` taken into a local by `sql.Select(…)` needs `errdefer selector.deinit()` (its buffers are only released by `takeQuery`, so any earlier failure strands them).
- `driver.Tx` MUST be `deinit`'d exactly once, regardless of `commit`/`rollback`.
- **A PostgreSQL cache entry owns a server-side statement, not just a `PGresult`.** Releasing one is `DEALLOCATE "<name>"` first (`PostgresDriver.releaseStmt`), then `PQclear`, then the handle. `PQclear` alone leaves the statement on the server, and the next `PQprepare` under the same content-hash name fails with 42P05 — while after a DDL the kept plan fails with 0A000 (`cached plan must not change result type`). Tolerating 42P05 is not a fix for either. The handle is `*PostgresDriver.PgStmt` because the release hook is handed the handle alone, with no SQL and no name.
- `sql.QueryResult` (`{ sql, args }`) borrows from the builder; `OwnedQuery` (from `Builder.takeQuery` / `Selector.takeQuery`) transfers ownership and MUST be `deinit`'d.
- The root `Client` lazily heap-allocates its `InterceptorChain` on first `client_mod.UseInterceptor(infos, &client, i)`; release it with `client_mod.DeinitClient(infos, &client)` **once, on the value that registered**. Value copies (helpers, `withContext`, tx clients) borrow the same chain and must not be deinit'd; `withInterceptors(chain)` borrows a caller-owned chain, which `DeinitClient` leaves alone. `StoreEnv`/`PooledEnv`/`ShardedEnv` release the clients they created on `deinit` (each shard client individually). Register before `beginTx` — the tx client borrows the same chain.
- Use `std.testing.allocator` in tests so `zig build test` reports leaks with non-zero exit.

## Security invariants (do not regress)

- **Interceptor `whereEq` dedupes on the (column, value) pair, never the
  column.** Column-only dedupe lets a caller predicate suppress the
  interceptor's own value = a tenant bypass. Of the eight `add_eq_fn` sinks,
  the six that *add* a constraint go through `sql.appendEqUnlessPresent` (or its
  unmanaged twin `appendEqUnlessPresentUnmanaged`, for a sink that collects into
  a `std.ArrayListUnmanaged`; both call the same `eqUnlessPresent` rule — the
  edge-target sink was the one that appended a raw predicate, so a chain scoping
  twice emitted the duplicated injected predicate behind the `Column … is
  ambiguous` incident); the two create-path sinks are a
  *filler* (an explicitly set field wins), so a write constraint the caller
  must not override belongs in a privacy policy, not an interceptor.
- **Both bulk neighbour readers share the target read contract.** `WithEdge`
  and `client.queryTargets*`/`QueryEdge` all funnel through
  `codegen.query.appendTargetScopePreds` (soft-delete → privacy →
  interceptors). Never re-implement that chain at a second call site — the
  previous hand-rolled copy is what left `QueryEdge` fail-open while eager
  loading was fail-closed.
- **Neighbour queries qualify injected predicates with the target table.**
  m2o joins the source and m2m joins the junction, so a bare column is
  ambiguous whenever both sides own it. Qualification lives in one helper
  (`sql.appendQualifiedPred`) shared with `zent.scope`; never re-inline it.
- **Raw SQL is unscoped unless it goes through `zent.scope`.** The builders are
  where privacy and interceptors run, so a hand-written statement has to ask
  for the fragment (`forClient` + `withClause`). Any new raw-SQL helper must
  route through `appendTargetScopePreds`, not re-implement the chain — or, if it
  cannot (a statement may join several tables), say loudly that it is a
  pass-through and document the `zent.scope` composition. `crud_helpers.queryRows`
  is that case; `BEST_PRACTICES` §5 has the full path table.
- **Positional row scans are column-count guarded.** `scanRow*` rejects a
  result set narrower than the struct with `error.ColumnCountMismatch`; the
  drivers do not all bounds-check. Keep that check when adding a scanner.
- **MySQL `String`/`Enum` are `VARCHAR(255)`, not `TEXT`.** MySQL will not make
  a `TEXT` column `UNIQUE` (errno 1170), give it a `DEFAULT` (errno 1101), or
  index it without a key length — so a schema declaring
  `field.String(…).Unique()`, `.Default(…)` or an index over such a field fails
  `CREATE TABLE` outright. Do not "simplify" the mapping back to `TEXT` for
  parity with PostgreSQL/SQLite, and do not switch to a key-length prefix
  (`col(255)`): that makes `UNIQUE` constrain only the first 255 characters.
  `field.Text` keeps `TEXT` deliberately — it is the unbounded type, and MySQL
  restrictions on it are reported, not worked around.
- **The DDL guards for those restrictions must stay generation-time and
  fail-closed.** `createTableSQLAlloc` and `createIndexSQLForTableAlloc` call
  `findMySqlTextRestriction` (pure, no allocation, MySQL-only) before emitting
  anything, and return `MySQLTextColumnCannotHaveDefault` /
  `MySQLTextColumnCannotBeIndexed`. Never let this degrade into a raw server
  error, and never "fix" it with a key-length prefix.
- **Index drift is reported only when it can be read reliably.** A false
  `index_columns` drift blocks a deploy; a missed one is a warning nobody reads,
  so the comparison errs towards silence: expression keys, partial indexes,
  non-btree access methods, invalid indexes and `INCLUDE` columns all set
  `columns_comparable = false` and are skipped. `breaksReads()` is **false** for
  `index_columns`, so `read_breaking_only` never fails on it — keep it that way.
  On PostgreSQL read the key columns from `pg_index` + `pg_attribute`, never by
  parsing `indexdef` text.
- **`checkStatement` must never execute (and must not bind).** It prepares and
  discards, on all three dialects (`sqlite3_prepare_v2`, `PQprepare`,
  `mysql_stmt_prepare`) — no `sqlite3_bind_*` / `mysql_stmt_bind_*` /
  `PQexecPrepared`, no `step`/`execute`, no "run then roll back". `args` is
  only for the parameter-count check. A driver that cannot prepare answers
  `not_checkable` rather than erroring, so a bulk audit does not stop halfway;
  that is a normal result, not a failure. Do not restore a `bindArgs(…) catch
  {}` that still answers `.ok` on a bind failure — that made a check look green.
- **SQLite binding is fail-loud.** `bindArgs` compares the argument list with
  `sqlite3_bind_parameter_count` and checks every `sqlite3_bind_*` return code.
  Do not go back to ignoring the return codes: a missing argument then binds as
  NULL and the statement **answers a different question** instead of erroring
  (an empty page where the caller expected rows). Unifying PostgreSQL onto
  `error.ParamCountMismatch` is deliberately not done — it surfaces its own bind
  error as `ProtocolError` (SQLSTATE `08P01`); that is recorded, not papered over.
- **Every MySQL BLOB/TEXT guard covers the ALTER path too.** `CREATE TABLE`,
  `CREATE INDEX` **and** `ALTER TABLE … ADD COLUMN` all go through
  `findMySqlTextRestriction`; the ALTER path is the one reached when the table
  already exists, so it is where a later `field.Text(…).Default(…)` lands. The
  check is handed only what the statement emits (`unique`/`primary_key` cleared
  for ALTER), so it never refuses SQL the server accepts.
- **Index uniqueness and index columns are separate drift kinds.**
  `index_uniqueness` comes from a plain boolean every catalog has and is always
  reported; `index_columns` is reported only when the key list is reliably
  readable. Do not fold one into the other — the result would either silence
  uniqueness drift for expression/prefix/partial indexes or emit a key-list
  verdict that was never established. `breaksReads()` is `false` for both.
- **`unique_constraint` skips a table whose *unique* index is unreadable.**
  `lower(email)` and `email(10)` both do force `email` to be unique, so a table
  carrying such a unique index has no decidable answer and must stay silent — a
  false drift blocks a deploy. A **non-unique** unreadable index suppresses
  nothing (it cannot be the constraint either way), so keep the rule keyed on
  `unique and !columns_comparable`, not on `!columns_comparable`.
- **`release` never pools a connection it could not clean.** The transaction-leak
  rollback is checked: if the `ROLLBACK` fails the connection is closed, not
  returned to `available`, and MySQL's `in_tx` is cleared only on success. A
  `catch {}` here hands the next borrower someone else's transaction.
- **`Tx.rollback` propagates a failed `ROLLBACK`, and a best-effort undo warns.**
  Swallowing the error then marking `.rolled_back` (SQLite used to) tells the
  caller the transaction is gone while the connection is still inside it.
  `crud_helpers.withTx` / `driver.retryTx` / `outbox.claim` / migration
  savepoints / dialect savepoint+tx `deinit` all warn on a stuck undo — do not
  restore a silent `catch {}` on those paths.
- **A view clause is per dialect, and getting it wrong is fatal.** PostgreSQL has
  no `CREATE VIEW IF NOT EXISTS` (42601) and SQLite no `CREATE OR REPLACE VIEW`
  (near `OR`), so `createViewSQLAlloc` emits `OR REPLACE` for everything except
  SQLite. Do not collapse it back to one clause — on PostgreSQL it made a schema
  with a view entity unmigratable, and the unit test pinning each dialect exists
  for exactly that.
- **A data-scope filter that cannot be built denies, never widens.**
  `DataScopeFilter` returns the always-false `deny_pred` for a `dept_ids` list
  longer than `max_dept_ids` and for a `PrivacyContext` without `.extra`. A filter
  rule returning `null` means *"not applicable"*; using it for *"cannot apply"* is
  how a policy layer reads "no restriction" and runs the query over every row. The
  policy layer cannot tell the two apart, so never return `null` for a failure.
- **Every bulk row reader asks `Rows.nextError()` after the loop.** `next() == null`
  means "finished" **or** "broke", and only `nextError()` separates them. Already
  done in `codegen`, `sql/scan.zig`, `sql/schema/migrate.zig`,
  `crud_helpers.queryRows`/`queryRowsIn` and `outbox.collectRows`; a new reader
  that skips it returns a short page as a successful result.
- **`rows_affected` alone cannot tell "0" from "unknown".** Read
  `Result.rows_affected_known` first; `rows_affected == 0` means "the driver
  counted zero rows", not "nothing matched". SQLite reports unknown for a
  non-DML, PostgreSQL for a command with no count tag, and MySQL for a prepared
  `SELECT`.
- **A `!bool` that means "the row exists" must not be `affected > 0` on MySQL.**
  MySQL reports *changed* rows (`CLIENT_FOUND_ROWS` is off) while SQLite and
  PostgreSQL report *matched* rows, so an idempotent write counts 0 on MySQL
  alone. Re-check existence on the zero path — `crud_helpers.updateWithVersion`
  and `crud.update` are the shapes to copy.
- **`dryRun` and the real migration must share one planner.** They both call
  `planMigrateStatements`; a second, hand-rolled "what would we do" branch is how
  a preview starts disagreeing with the run it is previewing. Anything added to
  the migration has to be added to the plan, once.
- **SQLite enforces foreign keys, and the pragma's success is not evidence.**
  `SQLiteDriver.open` / `openWithOptions` issue `PRAGMA foreign_keys = ON` on
  every handle and verify the read-back — the pragma is per connection and a
  silent no-op inside a transaction. `openWithOptions` holds the only
  `sqlite3_open` in library code; a new open path that skips `enforceForeignKeys`
  silently hands out a connection that accepts dangling references. The opt-out
  is `.enforce_foreign_keys = false` and its doc says what it costs.
- **The pool waits only where a waiter can be served.** Waiting means the pool
  is at its ceiling with every connection lent out; with room below the ceiling
  the borrow retries on the bounded path instead, and a call that only met
  failed health checks reports that error rather than `PoolExhausted`.
- **An eager-loaded target's SELECT list is the target's columns in field order,
  never `*`.** The result set is scanned positionally, and `<table>.*` follows the
  *table's* physical order — which `ALTER TABLE … ADD COLUMN` breaks on any
  migrated database, reading every target's values into the wrong fields.
  `Step.to_columns` carries the list (`buildEdgeStep` fills it from the same
  `TypeInfo` the scanner walks); keep the two in step, and remember the symptom
  differs by dialect (MySQL: `TypeMismatch`; SQLite: wrong values, silently).
- **An unknown key is an error, never a value.** `CreateBuilder.Save` answers
  `error.MissingLastInsertId` when the driver reports no `last_insert_id`, and the
  MySQL bulk path sends one statement per row so each id is the one reported for
  that row — never `base + i`, which is wrong as soon as a chunk updates a row
  (an updated row consumes no `AUTO_INCREMENT`). `SaveError` carries the member, so
  an exhaustive switch over it must handle it.
- **A soft delete filters `deleted_at IS NULL`.** Without it a repeat delete
  rewrites the timestamp (losing when the row was really trashed) and counts the
  row again, where the hard path answers 0. Put the condition on the statement,
  not in a predicate group — `requirePredicate()` runs before the group loop, so a
  group-local condition would let a `Where`-less call slip past
  `error.NoPredicate`.
- **An empty `dept_ids` list is a "cannot be built", not a "no restriction".**
  `DataScopeFilter` returns the always-false `deny_pred` for a list longer than
  `max_dept_ids`, for an **empty** list, and for a `PrivacyContext` without
  `.extra`. `.all` is the first-class way to spell "unrestricted", so an empty list
  has no other meaning — and `IN ()` is not portable (PostgreSQL and MySQL reject
  it; SQLite accepts it and matches nothing). A filter rule returning `null` means
  *"not applicable"*; never return it for a failure, because the policy layer reads
  it as "no restriction" and runs the query over every row.
- **A bulk write that constrains nothing is a named error, and a policy's filters
  belong on every delete path.** `BulkDeleteBuilder` answers `error.NoPredicate`
  when no group holds a predicate — do not "resolve" it into either a full-table
  delete or a silent `0`, since which one a caller got used to depend on the
  entity's `soft_delete`. And every delete path must append
  `result.getFilters()`, not only check `decision == .deny`: the bulk soft-delete
  path dropped them and could delete rows outside the policy's scope.
- **EntQL must consume the whole input.** `entql.parse` is a prefix parser, so
  without the EOF check `age > 1 age < 5` parses as `age > 1` and the rest is
  silently dropped — a filter with fewer conditions than was written, i.e. more
  rows. Through `WhereEntQL` the input is user data, so this is the fail-open
  shape to watch for. Keep the EOF requirement and the `errdefer`s that free a
  half-built tree on the failure paths. The OrderBy twin is `entql.parseOrder`:
  each column passes `sql_ident.validateIdent`, and direction tokens are only
  `ASC`/`DESC` — trailing junk (`age DESC drop`) must not be dropped silently.

- **A present junction table's shape is compared to `junctionTableForEdge`, not
  to a second opinion.** Columns are read-breaking; `.junction_pair_uniqueness` is
  not (a write constraint); a *unique* unreadable index suppresses the pair
  report. Do not fold it into `unique_constraint` (that asks about a single
  column) or `index_uniqueness` (that compares a named schema index).
- **The logger renders an unknown row count as `?`, never `0`.** `LogContext`
  carries `rows_affected_known`; a call site with no count to give must mark it.
  Same rule as `driver.Result`: a value that cannot be told apart from a real 0
  is a claim the driver did not make.
- **`missing_junction_table` is read-breaking too, and only M2M needs it.** An M2M
  edge's junction table is not a `TypeInfo`, so it takes its own traversal in
  `checkSchema` (`junctionTableForEdge`, `relation == .m2m` **and no `Through`** —
  a through-edge uses the edge schema's own table, and O2M/O2O have no junction).
  `breaksReads()` is `true`: the relation query errors rather than returning fewer
  rows.
- **A driver failure must not be reported as a value.** `SQLiteRows.next()` leaves
  `next_error` null only for a genuine end of rows — every other step failure sets
  it, because `nextError() == null` is how consumers tell "finished" from "broke".
  PostgreSQL's command tag goes through `rowCountFromCommandTag`, which keeps `""`
  (a command reporting no count) as 0 and fails with `DriverFailed` plus a warn
  for anything unparseable. When adding a default for a fallible call, ask whether
  it can be told apart from a legal value — if it cannot, report instead of
  guessing.
- **`missing_view` is read-breaking.** `checkSchema` asks only whether a relation
  of the declared name exists (`getExistingColumns`, which answers for a view and
  a table on all three dialects); the view *definition* is never compared, because
  PostgreSQL returns a rewritten query and MySQL/SQLite their own text, so a
  comparison would fire on every database and block every deploy. Read
  definitions with `getExistingViews` and normalize per dialect if you must.
- **The pool's invariants have a stress test; keep it honest.** Never weaken an
  invariant or lower the concurrency to make it pass — decide first whether the
  test or the pool is wrong, and say which. A flaky stress test is worse than
  none, so the assertions are invariants (never two borrowers on one connection,
  peak ≤ `max_connections`, `stats()` drains, every waiter woken), not a schedule.
- **Foreign keys are compared by shape, never by name.** PostgreSQL and MySQL
  generate a constraint name and SQLite keeps none, so a name comparison would
  report every FK in every database. `breaksReads()` is `false`: a missing write
  constraint does not break a read. A constraint the database has and the schema
  does not is deliberately **not** reported.

## Layout

- `src/base/` — the shared vocabulary **no package above it may be needed by it**:
  `value.zig` (`Value`/`Filter`), `dialect.zig` (dialect identity +
  `placeholder`/`quoteIdent`), `log.zig`, `budget.zig` (comptime branch budget).
  Imports nothing but `std`; keep it that way — it is what lets `core` stay a leaf.
- `src/ir.zig` — the compile-time IR (`TypeInfo`/`FieldInfo`/`EdgeInfo`/
  `IndexInfo`): *declared* here, built by `codegen/graph.zig`, read by both
  `codegen` and `graph` — in its own file so those two cannot import each
  other. `codegen/graph.zig` re-exports the names.
- `src/core/` — comptime schema definition API (imports `base` and `privacy`
  types only; **never** `sql`)
- `src/codegen/` — comptime client/query/mutation generation
- `src/sql/` — SQL builder, driver interface, SQLite/PostgreSQL/MySQL drivers
  (`builder/driver/scan/sqlite/postgres/mysql`, plus `pool.zig`, `cache.zig`,
  `explain.zig`, `logger.zig`, `statement.zig`, `dialect_expr.zig`)
- `src/migrate.zig` + `src/migrate/` — schema migration: `types.zig` (shapes +
  declared→dialect type mapping), `ddl.zig` (CREATE TABLE/INDEX/VIEW, junction
  tables, MySQL text rules), and `migrate.zig` (introspection, drift, plan,
  execution guards, history table, advisory lock). It sits **above** `sql`
  because it consumes `codegen/graph.zig` — that is why it is not under `sql/`.
- `src/services/` — the layer a consumer wires rather than generates: `crud`,
  `crud_helpers`, `outbox`, `shard`, `helpers`
- `src/runtime/` — hook, interceptor (runtime query rewriting), and error helpers
- `src/privacy/` — privacy policy framework
- `src/graph/` — graph traversal helpers
- `src/entql/` — EntQL expression parser

Layer rule of thumb: a new module imports **downwards** (`base` ← `core`/`ir` ←
`codegen` ← `sql`/`graph`/`runtime`/`privacy`/`entql` ← `migrate` ← `services` ←
`root`). The package graph has **no production-level cycles** and should stay
that way: when a helper seems to need the layer above, pass a value or a function
pointer instead (that is how `sql ↔ graph` and `codegen ↔ graph` were broken —
see `docs/ARCHITECTURE.md`).
- `examples/start/` — schema introspection + CRUD smoke test
- `examples/complex/` — e-commerce demo with advanced SQL operations
- `examples/pool/` — connection-pool usage demo
- `examples/migrate/` — migration-file runner demo
- `examples/interceptor/` — multi-tenant query-rewriting demo (`UseInterceptor`)
- `examples/check_sql/` — raw-SQL checker CLI: `checkStatement` over `.sql` files / `--sql`, exit 1 on a failed statement, 0 when only `not_checkable`
- `tests/integration/` — end-to-end tests

<!-- ZBP_MCP_BIND_START -->
## Zig 0.17.1 + zbp + zig-mcp 绑定规则

- 本机工具链固定为 **Zig 0.17.1 stable**（`/Users/nx3/DevTools/zig/zig`）；不要凭训练记忆判断 stdlib API，也不要否认 0.17 的存在。
- 写/改/审查 `.zig` 前，先调用 MCP 工具 `zbp_guide(topic="quick")`（或读取资源 `zig://zbp/quick-card`）加载 0.17 速查卡；深入规则用 `zbp_guide` 的 `leak`/`memory`/`errors`/`comptime`/`migration` 主题，或读取 `zig://zbp/skill` 与 `zig://zbp/reference/*`。
- 不确定语言规则或 0.17 stdlib API 时，先用 `langref_search(query="关键词")` 检索内嵌的官方 Zig 0.17.1 Language Reference（精确原文片段；`langref_sections()` 列章节、`langref_section(id=...)` 读整节），或查 `/Users/nx3/DevTools/zig-aarch64-macos-0.17.1/lib/std` / 使用 ZLS 工具；禁止凭记忆猜 API。
- 宣称完成前必须实际通过：`zig_build`、`zig_test`（或 `zig build` + `zig build test`，0 leaks）、`zig_fmt_check`、`zig_zbp_lint`；逐条修编译错误，禁止 `catch unreachable` 或删测试绕过。
<!-- ZBP_MCP_BIND_END -->
