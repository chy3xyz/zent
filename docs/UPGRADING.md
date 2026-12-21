# Upgrading zent

This guide covers the changes you are likely to hit when upgrading a consumer
to the current release. It focuses on the two kinds of change that need action
from you — a call-site edit, or a database migration — rather than listing every
release; the full change history lives in `CHANGELOG.md`, and the version this
guide is written against is the one in `build.zig.zon` / `src/version.zig`.

The sections are cumulative. §1–§9 are the standing API notes —
`std.array_list`, `std.json`, time, JSON ownership, edges, privacy, queries,
the comptime budget, the build, and the outbox/helpers — and a consumer coming
from the v0.12 era needs all of them. §10 onwards are the per-release breaking
changes and required migrations, so a consumer already on a recent version can
start there.

## 1. std.array_list / Managed API

zig 0.17 moved away from the old `std.ArrayList(T).init(alloc)` /
`.append(x)` shape used by early zent versions.

| Old (v0.12 era) | New |
|---|---|
| `std.ArrayList(T).init(alloc)` | `std.array_list.Managed(T).init(alloc)` (or `.empty`) |
| `list.append(x)` | `list.append(alloc, x)` |
| `list.items[i]` | unchanged |
| `list.deinit()` | `list.deinit()` (allocator stored internally) |

Entity collections returned by queries are `Managed(Entity)`:

```zig
var users = try q.All();
defer {
    for (users.items) |*u| zent.codegen.deinitEntity(infos, infos[0], u, allocator);
    users.deinit();
}
```

## 2. std.json / Stringify

- `std.json.stringify` was replaced by `std.json.Stringify.valueAlloc(...)`.
- `std.json.parseFromSliceLeaky(T, allocator, text, .{})` is the standard
  parsing entry point (see §4 for JSON ownership).

## 3. Time / timestamps

- `std.time.milliTimestamp()` / `nanoTimestamp()` / `std.time.Instant` no
  longer exist in Zig 0.17. Wall-clock reads go through `zent.walltime`
  (`nowMilliChecked` / `nowMilli`); monotonic durations use
  `zent.sql_logger.nowUs()`.
- `field.Time` columns are **BIGINT epoch seconds on every dialect**
  (PostgreSQL included): the application layer reads/writes `i64` epochs and
  the audit default is `EXTRACT(EPOCH FROM now())::bigint` /
  `UNIX_TIMESTAMP()` / `unixepoch()`. Do not expect a `TIMESTAMPTZ` /
  `DATETIME` column — earlier releases mapped `.time` to those types, which
  disagreed with the bigint default and broke CREATE TABLE on Postgres.
- Time predicates take `.int` epoch values:
  `q.Where(.{client.e.timestampGTE(.{ .int = epoch })})`.

## 4. JSON field ownership

Both the Create path and the query/scan path parse JSON into a per-entity
arena (`json_arena`), released by `deinitEntity`. You never free JSON
fields manually — call `deinitEntity` once per entity. Typed JSON fields
use `field.JSON(name, T)`; untyped documents use `field.JSONValue(name)`
(`std.json.Value`).

## 5. Edges / addEdgeFields

- `edge.To(name, Target)` / `edge.From(name, Target).Ref(inverse)` — see
  `examples/start/schema.zig` for the O2M / M2M conventions.
- Cross-referenced O2M edges generate an FK column on the target table
  named `toSnakeCase(source_name) ++ "_id"` (e.g. `user_eager_id`), unless
  the target declares the matching `From` edge.
- `deinitEntity` frees eager-loaded edge arrays (and their JSON arenas)
  recursively; call it on the parent only.

## 6. Privacy

- `PrivacyContext.op` is set by the codegen layer per operation
  (create/update/delete/query).
- `OnCreate` / `OnUpdate` / `OnDelete` / `OnQuery` deny only their own
  operation; other operations pass through. Use `Policy{ .rules = &.{
  OnCreate.rules[0], OnQuery.rules[0] } }` to combine.
- `Rule.on_op` applies a decision only for a matching operation. `.allow` is
  not an allow-list: `allow` is the default decision and only `.deny`
  restricts, so an `on_op` carrying `.allow` restricts nothing. Name the
  operations you mean to deny, or deny the rest explicitly.

## 7. Queries

- `q.paged(page, size)` returns `PagedResult{ items: Managed(Entity), total }`
  — note `items` is a `Managed` list, so iterate `page.items.items` (not
  `page.items`); `All()` returns the `Managed` list directly. Both require
  `deinitEntity` per entity + `deinit()`.
- `q.WhereEntQL("has(cars)")` / `not_has(...)` / `has(cars, price > 5)`
  parse EntQL into EXISTS subqueries (schema-aware).
- `q.All()` returns `Managed(Entity)`; `deinitEntity` per item then
  `users.deinit()`.

## 7a. Comptime budget (large schemas)

- Build cost is dominated by driver-header translation, not by the comptime
  budget below — see README "Build cost, and how to cut it on a small machine"
  (`-Dsqlite=false` / `-Dpg=false` / `-Dmysql=false`, the global cache, `-j`).
- Codegen runs under `@setEvalBranchQuota(1_000_000)` in
  `src/codegen/graph.zig` and `src/codegen/predicate.zig`.
- **Measured limits** (enforced by the "Graph stress" tests in
  `graph.zig`): a single `buildGraph` compiles with 400 minimal
  (2-field) tables, 400 realistic 8-field tables with an index each,
  and 300 hub-and-spoke tables with one edge each. So a ~100–300 table
  application **fits in one graph**; splitting is unnecessary at that
  scale and costs you cross-graph edges.
- If a still-larger graph hits a quota error, raise the value in the
  relevant `src/codegen/*.zig` file rather than splitting the graph —
  the graph is meant to span all tables of an application (edges
  resolve across it).
- **Consumer note:** multi-tenant commerce ports (~100+ tables) split
  graphs against older guidance. On current zent a single graph at that
  size compiles; if you must split, keep each graph self-contained (no
  cross-graph edges) and pass the matching `infos` to every
  client/tx/helper. Tracked as **Z3** in
  [`ISSUES_FROM_ZAPI.md`](ISSUES_FROM_ZAPI.md).

## 8. Build & toolchain

- The toolchain is pinned to `0.17.1` (stable): CI installs exactly
  that release and `build.zig.zon`'s `minimum_zig_version` names it, so an older
  build fails immediately with "zig version … does not satisfy" rather than
  somewhere inside the build. A newer toolchain is accepted, but it is not what
  CI verifies — bump the pin in one commit (CI, `minimum_zig_version`, README,
  `AGENTS.md`) after a green local run.
- `zig build test` compiles without libpq/libmariadb headers; PG/MySQL
  integration tests are optional (`SKIP_PG` / `SKIP_MYSQL` to skip at
  runtime).
- Consumer projects depend via `build.zig.zon`; run
  `bash scripts/check-version.sh` after bumping the version to keep
  README/README_CN/tag in sync.

## 9. Outbox / helpers

- `zent.outbox.Outbox(infos, zent.outbox.info)` — enqueue inside a
  transaction via `tx.client` (use `zent.codegen.beginTx(infos, client)`),
  dispatch with a `zent.outbox.Publisher`.
- `examples/advanced/` demonstrates composite unique indexes, paged
  listing, sensitive-field masking (`toMaskedJson`) and the outbox
  (`zig build run-advanced`).

## 10. v0.36 API changes and required migrations

Adopting v0.36 on an existing database or codebase needs these four steps.

**Schema migration (outbox).** `OutboxMessage` gained a nullable `claimed_at`
column, written when a row is claimed. Existing deployments must run a
migration to add it; `migrateSchema` adds missing columns automatically, and
downgrading requires dropping the column by hand. Without it, claiming still
works but `requeueStale` cannot tell how long a row has been processing.

**Allocator argument (table creation).** `Client.createAllTables` and
`migrate.createAllTables`/`createTables` now take an allocator as the first
argument:

```zig
// before
try Client.createAllTables(infos, drv.asDriver());
// after
try Client.createAllTables(allocator, infos, drv.asDriver());
```

The migration module no longer reaches for `std.heap.page_allocator`
internally, so allocate/free pair on the allocator you pass.

**Migrations now lock by default.** `MigrateOptions.lock_timeout_ms` defaults
to 10 s and takes an advisory lock for the duration (`pg_advisory_lock` on
PostgreSQL, `GET_LOCK` on MySQL; SQLite relies on its single-writer
transaction). Concurrent instances therefore serialise instead of racing, and
contention returns `error.MigrationLockTimeout`. Pass `lock_timeout_ms = 0` to
restore the old unlocked behaviour, or if your database role cannot take
advisory locks — an unsupported or denied lock statement degrades to a warning
and the migration proceeds.

**Pool waiting is opt-in but changes `max_wait_ms` meaning.** It used to be
dead configuration; it is now the total budget for one `borrow`, after which
the caller parks on the pool condition instead of failing immediately. The
default is `0`, which keeps the previous non-blocking behaviour exactly, so
nothing changes until you set it — but if you were passing it expecting no
effect, you now get queueing.

Two smaller notes: `FieldInfo` gained `column_name` alongside `name` (only
relevant if you construct `TypeInfo` values yourself — `fromSchema` fills it),
and `queryTargetsByValue` accepts `.string` primary keys for UUID-keyed
entities, with `queryTargets` unchanged as the integer-only wrapper.

## 11. `queryTargets*` is now fail-closed

`queryTargets` and `queryTargetsByValue` used to apply only the target's
soft-delete scope, while the eager loader (`WithEdge`) additionally ran the
target's privacy policy and the client's interceptor chain. That made the two
bulk neighbour readers disagree on tenant isolation: the same edge read
fail-closed through `WithEdge` and fail-open through `QueryEdge`.

The scoped contract is now the default and is implemented once, in
`codegen.query.appendTargetScopePreds`, for both readers.

```zig
// before — 6 arguments, soft-delete only
try client_mod.queryTargets(infos, "User", "cars", ids, alloc, driver);
// after — 8 arguments; pass the client's own context and chain
try client_mod.queryTargets(infos, "User", "cars", ids, alloc, driver, privacy_ctx, interceptors);
```

`EntityClient.QueryEdge` needs no call-site change: it now forwards the
client's `privacy_ctx`/`interceptors`, so it scopes exactly like
`Query()...WithEdge()`. Two consequences to check on upgrade:

- An entity that carries a privacy policy makes `QueryEdge` return
  `error.PrivacyDenied` unless the client has a context. That is the intended
  fail-closed behaviour; previously the policy was silently skipped on this
  path.
- Callers that deliberately want the old soft-delete-only traversal use the
  renamed `queryTargetsUnscoped` / `queryTargetsByValueUnscoped`, which keep
  the original six-argument signature. The explicit name is the point: it is
  now visible at the call site that the ids were scoped elsewhere.

## 12. MySQL string columns are now `VARCHAR(255)`

`field.String` and `field.Enum` map to `VARCHAR(255)` on MySQL instead of
`TEXT`. PostgreSQL and SQLite are unchanged (still `TEXT`).

**Why.** MySQL refuses all three things a string column is normally asked to do
when that column is `TEXT`:

| Declaration | Emitted DDL | MySQL |
|---|---|---|
| `field.String("email").Unique()` | `` `email` TEXT NOT NULL UNIQUE `` | `ERROR 1170` — no key length |
| `field.String("status").Default("new")` | `` `status` TEXT DEFAULT 'new' `` | `ERROR 1101` — no DEFAULT on TEXT |
| an index over a `String` column | `` CREATE INDEX … (`status`) `` | `ERROR 1170` — no key length |

Each is a hard failure of table creation, so such a schema could not be built at
all. `VARCHAR(255)` has none of the restrictions. The key-length prefix
(`email(255)`) was **not** used to keep `TEXT`: for `UNIQUE` it constrains only
the first 255 characters, which is not the constraint the schema declares.

`field.Text` still maps to `TEXT` on MySQL, and keeps all three limitations —
that is the type to reach for when the content is genuinely unbounded.

**What to do.** An existing MySQL table holds `TEXT` where the schema now says
`VARCHAR(255)`. Nothing changes unbidden: `migrateSchema` without
`.allow_data_loss` performs no type change, and drift is reported rather than
applied. To converge, convert each column by hand, restating every attribute —
MySQL's `MODIFY COLUMN` replaces the whole definition, which is why
`migrateSchemaWithOptions(.{ .allow_data_loss = true })` fails closed with
`error.MySQLTypeChangeUnsafe` here:

```sql
ALTER TABLE t MODIFY col VARCHAR(255) NOT NULL DEFAULT 'new';
```

**Measure before you convert.**

```sql
SELECT MAX(CHAR_LENGTH(col)) FROM t;
```

255 is 255 *characters* under `utf8mb4`. On a strict `sql_mode` (the default in
MySQL 8) a longer value errors; on a permissive one it is silently truncated. If
the column really does hold longer values, keep it `TEXT` by declaring the field
`field.Text` and accept that MySQL will not let it be unique, indexed without a
key length, or defaulted.

After converting, `sql_schema.checkSchema` stops reporting those columns. It
compares normalized types (`varchar(255)` → `varchar`, `text` → `text`), so
before the conversion each such column appears as `type_mismatch`. A
**width-only** disagreement between two `VARCHAR`s is `.column_size`
(unreleased; `breaksReads` false) — still resize by hand with the recipe
above; `migrateSchema` does not auto-`MODIFY`.

## 13. v0.83 → v0.91: the changes a consumer has to act on

Ten releases' worth of behaviour, DDL and ownership changes accumulated while
`CHANGELOG.md` recorded them one release at a time. This section is the
consumer-side view: **what can break when you upgrade, what needs a database
rebuild, and what is worth adopting.** Anything not listed here was additive or
purely internal.

### 13.1 Toolchain

The pin moved from a `0.17.0-dev` snapshot to **Zig 0.17.0 stable** (v0.82.0)
and `build.zig.zon`'s `minimum_zig_version` is `"0.17.0"`. A pre-release sorts
below the release, so **an older dev snapshot is now refused** with
"zig version … does not satisfy" — move the toolchain at the same time as the
dependency. `std.builtin.*` spellings throughout the library were migrated to
`std.lang.*` (v0.83.1); that is invisible to consumers.

### 13.2 Behaviour changes that can break a running consumer

| Change | What to do |
|---|---|
| **MySQL: a `Save` on a table without `AUTO_INCREMENT` now fails** (v0.84.0). `mysql_insert_id()` answers `0` when no auto-increment value was set; the driver now maps that to "no id", so the row's id is no longer silently written as `0` — the call answers `error.MissingLastInsertId` instead. `SaveIgnore` that did not insert keeps the cross-dialect `id = 0` convention, and `SaveOrUpdate` is unaffected (ODKU's update branch reports the updated row's id) | If you relied on the old behaviour, your table is missing its auto-increment (or the schema declares a key your DDL never created). Fix the schema; if the row genuinely has no generated key, read it back explicitly |
| **EntQL addresses field names first** (v0.84.0). A `WhereEntQL` ident that matches a field's API name is rewritten to that field's physical column (`StorageKey`-aware, and inside `has(...)` against the edge target); a physical column spelling still works; neither answers `error.UnknownField`. If a field's API name equals another field's column name, the **field name wins** | Audit `WhereEntQL` strings that name a `StorageKey` column directly — they still work, but one that happens to spell a *field* name now filters that field |
| **MySQL: a `SELECT` through the prepared `exec` path reports its row count** (v0.86.0). The prepared path used to answer `rows_affected_known = false` where the unprepared one answered a count (a divergence documented since v0.63.0) | Nothing, unless you branched on `rows_affected_known` for a SELECT sent to `exec` — prefer `query()` for reads |
| **`ShardSet` borrows its `ShardRouter`** (v0.85.0). `ShardSet.deinit` no longer releases the router, and the old module-header example double-freed. A router **copied by value** into the set must not be mutated afterwards (the tenant map is shared; growing through one copy strands the other) | Callers must `deinit` the router they created. In-repo `helpers.ShardedEnv` already does |
| **OOM propagates on four assembly paths** (v0.89.0): `scope.forTable`, `client.queryTargetsImpl`, the eager `loadEdgePath` and `BulkDeleteBuilder.init`. They used to build through `Builder.init`, which swallows a failed preallocation and degrades silently | Nothing, unless a caller assumed those calls cannot return `error.OutOfMemory` (it was already in their error sets) |
| **`error.JoinWithGroupBy`** (v0.88.0; unreleased: now a `QueryError` member) — was config-time on `joinEdge`/`GroupBy`; now only for `joinEdge`+`GroupBy` without `Aggregate` on `Scan`/entity readers. `joinEdge`+`GroupBy`+`Aggregate`+`Scan` is allowed. **`error.MissingLastInsertId`** is reachable (v0.84.0) | Exhaustive `switch` over `QueryError` needs the member (or `else =>`) |
| **`sql.MultiInsert`'s length assertion was removed** (v0.90.0) — it asserted the flat buffer's total size, the one thing a row-shape mistake leaves intact | Nothing; the row-shape check (`error.InconsistentRowFields`) is unchanged |
| **SQLite `strict_numeric_text` defaults to on** (unreleased). `open` / `openWithOptions(.{…})` parse a TEXT-affinity column instead of letting `sqlite3_column_int64` truncate `"12.34"` → `12`. Matches PG/MySQL | If a consumer relied on the silent coercion, pass `.{ .strict_numeric_text = false }`. Prefer fixing the DTO mapping (do not point an integer field at a `Decimal`/TEXT column) |
| **MySQL `VARCHAR` width is a drift** (unreleased). `checkSchema` reports `.column_size` when the declared width disagrees with `CHARACTER_MAXIMUM_LENGTH` (`breaksReads` false). Type comparison still strips lengths | Review / resize with the §12 recipe; `migrateSchema` does **not** auto-`MODIFY` yet |

### 13.3 DDL changes that need a rebuild on an existing database

These change what the migration *derives*, so a table created by an older
release stays as it was — `migrateSchema` will not repair it for you (the one
exception is opt-in, below).

| Change | Symptom on an existing database | What to do |
|---|---|---|
| **Z40: an edge FK's referenced column** (v0.84.0). `REFERENCES <table> (<col>)` now takes the target's `.pk` override / `StorageKey`-renamed column instead of a literal `"id"` | The child's INSERT fails with SQLite's `foreign key mismatch` (or the FK dangles on PG/MySQL) although reads work | Drop and recreate the constraint — SQLite: rebuild the table. `PRAGMA foreign_key_list(<child>)` shows what it points at today. The Z40 write-up in `ISSUES_FROM_ZAPI.md` has a discriminator query |
| **Implicit-M2M junctions** (v0.87.0): the junction's table name and both columns now use the ends' declared `table_name`/`.pk` | An existing junction under the old short name is no longer the one the relation query reads (`no such table` on the first m2m write) | Rename/rebuild the junction table, or keep the old name by declaring the ends without overrides |
| **A `Through` schema's declared `table_name`** (v0.88.0) now names the junction | Same shape: the through table exists under the declared name, the relation looks for the short one | Rebuild or rename |
| **MySQL `bool`/`float` columns** (v0.85.0): the false `type_mismatch` is gone (`BOOLEAN` ≡ `tinyint`, `REAL` ≡ `double`) | A migration that used to **fail** while planning (`MySQLTypeChangeUnsafe`, including dry runs) now succeeds and reports no drift | Nothing — this one only removes a false alarm |
| **MariaDB: `TEXT`/`BLOB` may carry a `DEFAULT`** (v0.90.0). The migration detects MariaDB and keeps MySQL's errno-1101 refusal for MySQL only | On MariaDB, a schema with a text default used to fail table creation; now the DDL is emitted | Nothing; MySQL behaviour is unchanged |

### 13.4 Worth adopting

| API | Since | Why |
|---|---|---|
| `field.String("x").VarChar(n)` | v0.86.0 | Expresses the MySQL `VARCHAR(255)` cap (DDL `VARCHAR(n)` on MySQL, `TEXT` elsewhere) **and** enforces it on the write path on every dialect (`error.ValidationFailed`) |
| `client.<entity>.AllOwned(allocator)` | v0.86.0 | The one-call page release for a consumer holding a client without a live builder (same `OwnedRows` as the builder's `AllOwned`) |
| `QueryBuilder.joinEdge(edge, .inner\|.left, .{ where, select, alias })` | v0.88.0 | A controlled single-round-trip JOIN for m2o lookups, with the target's full read contract and its columns projected into the eager edge field. Requires the entity to *declare* the edge — see §13.5 |
| `InsertBuilder`/`UpdateBuilder`/`DeleteBuilder`/`BulkUpdateBuilder`'s `initCapacity` | v0.90.0 | Fallible twins of the constructors whose `init` swallows an allocation failure |
| `client.<entity>.TryBulkUpdate()` | unreleased | Fallible twin of `BulkUpdate()` (codegen `initCapacity`); prefer in new / OOM-sensitive code. `BulkUpdate()` stays non-`try` |
| `SQLiteDriver.openWithOptions(…, .{ .strict_numeric_text = false })` | v0.90.0 opt-in; **unreleased default on** | Opt out of strict TEXT-numeric parsing if you need the historical SQLite coercion |
| `MigrateOptions.add_missing_foreign_keys` | v0.91.0 | Adds declared-but-absent foreign keys to **existing** tables (MySQL one statement; PostgreSQL `NOT VALID` + `VALIDATE`). Off by default; a violating row fails the migration loudly. SQLite is a documented no-op (it has no `ADD CONSTRAINT`) |

### 13.5 PostgreSQL types: two fixes and the new declarations (v0.92.0)

**`field.Bytes` was wrong on PostgreSQL in both directions.**

- *Writing* sent the value as a text parameter, so `byteain` parsed it:
  non-UTF-8 bytes failed (`invalid byte sequence for encoding "UTF8"`), a NUL
  byte silently truncated the value, a lone backslash was a syntax error, and
  any `\nnn` sequence in the payload was decoded into different bytes. Payloads
  with none of those happened to work, which is why this survived. The write
  path now sends a **binary** parameter (the `Value.bytes` tag, chosen from the
  field's declared type rather than the Zig type).
- *Reading* handed back the server's **escaped text** — `\xdeadbeef` for a
  4-byte value — because PostgreSQL answers `bytea` as hex-escaped text in the
  text protocol. `getText`/`getBlob` now decode it (both the hex and the legacy
  `escape` output, so no session setting can surprise you).

  If you worked around either by stripping `\x` or avoiding binary payloads,
  remove the workaround — it will now corrupt the value.

**New declarations** (all additive):

| API | What it gives you |
|---|---|
| `field.Other(name, "vector(1536)")` / `.SqlType("citext")` on any field | Any PostgreSQL type the library does not model — extension types, arrays (`integer[]`), `tsvector`, `inet`, `jsonpath`, ranges. `checkSchema` compares them through the server's `udt_name`, so a matching column is drift-free while a different type is still reported |
| `field.Vector(name, dims)` | A pgvector column: `vector(dims)` on PostgreSQL, `TEXT` (same text form) on MySQL/SQLite. The entity field is `[]const f32`; a wrong-length write is refused with `error.ValidationFailed` |
| `sql.VectorL2Distance/CosineDistance/InnerProduct/L1Distance(col, value, cmp, threshold)` | `WHERE "col" <-> $1 < $2` and friends — PostgreSQL/pgvector only, rejected by the other servers |
| `sql.OrderByVectorDistance(col, op, value, desc)` | `ORDER BY "col" <=> $1` for nearest-neighbour pages |
| `index.…Using(method, opclass)` / `.Method(…)` / `.OpClass(…)` | `CREATE INDEX … USING hnsw (embedding vector_cosine_ops)`. MySQL renders `USING BTREE\|HASH`, SQLite ignores both; an opclass over a multi-column index is refused |

pgvector must be installed before the first migration
(`CREATE EXTENSION IF NOT EXISTS vector;`); zent does not create extensions.

**Error set growth.** `Client.createAllTables`'s error set now also carries
`InvalidIndexMethod`, `InvalidIndexOpClass` and `OpClassNeedsSingleColumn` (a
malformed index declaration in your schema). A `switch` over it needs its
`else =>` arm, as always.

### 13.6 Time, borrowed rows, and the rest of the re-implemented helpers (v0.93.0)

**If you were calling `sql_logger.nowUs()` for timestamps, that was broken by
v0.83.0** — the function measures **durations** and now reads a monotonic
clock, so a timestamp taken with it becomes process uptime (and Zig 0.17
removed the `std.time` getters that would have been the obvious replacement).
v0.93.0 closes that hole with a public wall clock:

```zig
const now_s = zent.walltime.nowSecs();      // also nowMilli/nowMicros/nowNanos
```

It is one implementation (libc `CLOCK_REALTIME`, warning and answering `0` on
failure) that `outbox`, the pool's eviction timestamps, the migration's
`applied_at` and the driver's own fallback all use. Use it for stored
timestamps; keep `sql_logger.nowUs()` for how long something took.

**`Row`'s borrowed-slice contract is now written down**, and the copy step has
an API: `row.textDup(allocator, index)` / `row.blobDup(allocator, index)`
answer an owned copy (or `null`, with no allocation, when the column is NULL).
The rule they exist for: a text or blob slice lives only until the next
`Rows.next()` or `Rows.deinit()`, whichever comes first — the intersection of
the three drivers, and the only lifetime portable consumer code may rely on.
Where you wrote `allocator.dupe(u8, row.getText(i).?)`, `textDup` says the same
thing without re-stating the rule.

**Three helpers nobody should write a fourth time:**

| Helper | Replaces |
|---|---|
| `zent.sql_dialect_expr.nowSecs(dialect)` | A hand-rolled "current epoch seconds" expression to match the audit defaults (`UNIX_TIMESTAMP()`, `EXTRACT(EPOCH FROM now())::bigint`, `(unixepoch())`) |
| `zent.sql_dialect_expr.insertIgnore(dialect)` | The `INSERT IGNORE` / `INSERT OR IGNORE` / `ON CONFLICT DO NOTHING` switch — returned as `{prefix, suffix}` because PostgreSQL's form is a suffix |
| `zent.sql_dialect_expr.numericTextAsNumber(dialect, buf, expr)` | `CAST(… AS NUMERIC/DECIMAL)` for `Decimal` columns (which are `TEXT` on SQLite) |

**Prepared-statement cache counters** are readable per connection:
`sqlite_driver.cacheStats()`, `mysql_driver.cacheStats()`,
`postgres_driver.cacheStats()` (each `null` when no cache is attached), with
`hits`/`misses`/`taken_misses`/`prepares`/`evictions`/`invalidations`/… —
`hits + misses + taken_misses` is every lookup, and `stale_returns` is the
path the v0.85.0 fix introduced (a slot evicted while its statement was lent
out). It is per connection by design: a pool-wide figure is the sum over the
connections you hold.

**Comptime quotas are per-path since v0.83.0 — a graph split done to dodge a
quota can be merged back.** `buildGraph` and every hot codegen consumer
(`codegen/entity.zig`'s `@Struct` constructors, the `Client`/`EntityClient`
entry points, `predicate.zig`'s `lowerHasEdge`, `graph.zig`'s
`buildEdgeStep`/`fieldColumns`, the migrate table builders, `core/schema.zig`'s
mixin merges) now size their own `@setEvalBranchQuota` instead of inheriting a
caller's, and a 300-entity graph is exercised end-to-end by a stress test, so a
mid-sized schema no longer fails with a random "quota exceeded". The value is a
large fixed budget, not unlimited: a schema large enough to exhaust it should
raise the quota in the relevant `src/codegen/*.zig` file, not split the graph —
see BEST_PRACTICES §8a and `src/core/schema.zig`.

### 13.7 If you are chasing raw SQL: declare the edges first

A measured example, from a consumer with ~180 schemas and ~543 raw-SQL call
sites (153 of them JOIN-shaped): **62% of its JOINs are single-hop m2o lookups
and another 15% are several independent m2o lookups in one statement** — both
of which `joinEdge` already expresses, including several `joinEdge` calls on
one query. What blocked them was not the library: **their schemas declared no
edges at all**, and every edge-based API (`joinEdge`, `WithEdge`,
`WithEdgeOptions`) needs one. Declaring the m2o edges is the highest-yield step
for that codebase, ahead of any new feature.

Report aggregation that should keep the **root** entity's privacy /
interceptor / soft-delete: same-table → `GroupBy`+`Aggregate`+`Scan`;
admissible m2o join → `joinEdge`+`GroupBy`+`Aggregate`+`Scan`; arbitrary
JOIN → `Query().Modify(…).Scan(Row)` — see `BEST_PRACTICES` §5e.
`AggExpr.sum`/`avg`/… now dialect-quote at apply (`SUM(\`col\`)` on MySQL,
`SUM("col")` elsewhere); a raw `AggExpr{ .expr = "SUM(\"col\")", … }` on
MySQL is still a string-literal trap — prefer the helpers.
Arena-owned report pages use `ScanIn` / `ScanStrictIn` / `ScanOneIn` /
`ScanOneStrictIn` / `ScanIntIn` (`arena.deinit()` only; `ScanIntIn` is
session-shape for the `i64` scalar). A Modify-joined neighbour is not
auto-scoped (ent parity) — opt in with `zent.scope.appendForClient` /
`appendToSelector`. Self-joins with several aliases stay raw +
`zent.scope`. Multi-table `UPDATE` uses `Update.Modify` + `as`/`join`
(MySQL JOIN / PG·SQLite FROM). Extra expression columns on an entity row
use Modify `appendSelectAs` + `client.<entity>.selectValue(&e, alias)`
(ent `Value`; a selected SQL NULL is `.null`, not
`ValueNotSelected`); full DTO projections stay on `Scan`.

### 13.7a `QueryError` / `Update.Save` gained Modify / Aggregate members (unreleased)

`QueryError` (shared by `All` / `First` / `Only` / `Iterate` / `Exist` /
`IDs` / `Scan*` / `ScanInt` / `Count` / … and the client `AllOwned` pin)
gained:

- `ModifyRemovedPredicates` / `ModifyFailed` — `Modify` callback shrank
  predicates or failed (reachable from readers that run Modify)
- `AggregateRequiresScan` — `Aggregate(...)` was set but the caller used an
  entity reader or a fixed aggregate (`Count`/`Sum`/…) instead of
  `Scan` / `ScanStrict`
- `PagedIncompatibleWithModify` — **only `paged` returns this** (`Count`
  ignores Modify while `All` runs it). Other `QueryError` methods carry the
  member so exhaustive switches / the `AllOwned` pin stay one set; they do
  not produce it.
- `JoinWithGroupBy` — `joinEdge`+`GroupBy` without `Aggregate` on `Scan` /
  entity readers (config-time refuse lifted for the Aggregate+Scan report)

`Count` / `CountBy` / `AggregateBy` **ignore** `Modify` (fixed SELECT); use
`ScanInt` / `Scan` when the projection must change. `IDs` runs Modify then
re-pins the PK column. `Sum`/`Avg`/… and `Explain` do run Modify.

`Update.Save` / `SaveOne` also answer `ModifyRemovedPredicates` /
`ModifyFailed` when `Update.Modify` shrinks WHERE or fails. BulkUpdate is
unchanged. An exhaustive `switch` over `QueryError` (or `Update.Save`'s
set) must add the new arms, or an `else =>` — same compile-break rule as
§13.8.

### 13.8 Two new error members, for servers that cannot answer a comparison (unreleased)

`sql_schema`'s error sets gained two members, both PostgreSQL-only and both
returned *before* a statement that would be rejected rather than after it:

- `error.IndexCatalogUnavailable` — no `pg_am` in the server's catalog (and no
  access-method-free read accepted either), so indexes cannot be compared.
- `error.ForeignKeyCatalogUnavailable` — no `pg_proc`, so `generate_subscripts`
  cannot exist and the foreign-key read cannot be sent.

`IntrospectionError`, `NullabilityError` and `assertSchema`'s error set all carry
both, which is what a consumer switching exhaustively over them has to act on:
add the two arms, or an `else =>` (a `switch` on either now fails to compile
until you do). Neither member reaches a consumer that never points zent at a
server with a partial catalog — `checkSchema` catches both and skips the
comparison, so the drift list is simply shorter there.

The behavior behind them is documented in the README, "Which database:
PostgreSQL-wire servers": on such a server indexes are matched by name and
uniqueness, foreign keys are left alone, and the extension check is skipped,
each with one warning naming the table.

### 13.9 A cross-graph edge contributes no foreign key (unreleased)

A migration builds its tables from the `infos` it is given. When an edge's
target is **not** in that slice — a multi-database deployment that migrates each
graph on its own, or a large schema migrated in chunks — the table name of the
target cannot be resolved: the entity that would have said `.table_name` is not
there. zent used to fall back to `toSnakeCase(target_name)` and emit
`FOREIGN KEY … REFERENCES "<derived>"`. That fallback is gone from the migration
path:

- the **column** is still generated (the query side reads it either way), and a
  junction table keeps both columns and its two-column primary key;
- the **constraint** is left out, so the `CREATE TABLE` succeeds;
- one warning names the edge, the source and the target.

**Why it had to change.** The derived name is a guess, and a wrong guess is not
a harmless dangling reference: PostgreSQL rejects the whole `CREATE TABLE`
(`relation "upload_file" does not exist`) when the real table is
`xdaofood_upload_file`, so a chunked migration failed on every retry. SQLite
accepted the DDL and failed later, at the child's first INSERT — both worse than
not emitting a key this layer cannot name.

**What a consumer has to do.** Nothing, in the normal case: a graph that carries
every edge target (every `buildGraph(&.{…all…})` call) emits exactly the same
DDL as before. Two cases see a difference:

- **Chunked / per-database migration**: the cross-chunk key is no longer
  created. That is the point. If you want it, migrate once with the whole graph,
  or let the second pass add it — `opts.add_missing_foreign_keys` reads the live
  catalog, so it adds what the graph can name.
- **Someone relying on the dangling reference**: pass the target entity in the
  same `infos` slice (it need not be migrated by the same call to *exist* — the
  DDL only needs its `.table_name` and `.pk`).

**Opt-in refuse.** When every edge target is expected in the same `infos` slice
and a silent omit would be a deploy bug, set
`MigrateOptions.reject_cross_graph_edges = true`. The planner still emits the
warning (same names), then returns `error.CrossGraphEdge` and executes nothing
for that entity — dry_run and the real run share the check. Default stays
`false` so multi-database / chunked migrations keep working. The legacy
`createAllTables` helper does not take `MigrateOptions` and stays warn-only.

`tableFromTypeInfo` (the `pub` helper that takes one table and no graph) used to
emit the same short-name/`"id"` guess; **unreleased** it keeps the FK **column**
and omits the constraint — same safe half as a cross-graph edge. Prefer
`tableFromTypeInfoCrossRef` (or `migrateSchema`) when you need the real key.

### 13.10 `error.MigrationStatementRejected`, and the savepoint around each planned statement

A migration now runs **each planned statement inside a savepoint** (PostgreSQL
and SQLite; MySQL's DDL commits implicitly and is unchanged). This is not a new
option — there is nothing to switch on — but it changes two things a consumer can
observe:

- **A refused statement is undone and named.** Before, a server that does not
  implement what the schema asked for (`ALTER COLUMN … SET NOT NULL`,
  `ALTER COLUMN … TYPE`, `COMMENT ON` on a wire-compatible server, measured on
  HeliosDB Nano 4.41.1) answered with a driver error that named no statement and
  left the transaction unusable, so every later read failed too and the offending
  line had to be found by bisecting the plan. Now one warning carries the SQL,
  the transaction stays usable, and the error is the new
  **`error.MigrationStatementRejected`** — *when the driver could not classify
  the failure*. A classified error is returned unchanged: a `VALIDATE CONSTRAINT`
  that fails on an orphan row still surfaces as `error.ForeignKeyViolation`,
  which is `planMissingForeignKeys`' documented behaviour and more specific than
  anything this layer can say.
- **A caller switching exhaustively over a migration entry point's error set**
  needs an arm for the new member (`migrateSchema` / `migrateSchemaWithOptions` /
  `migrateSchemaInTx` / `createAllTables`). An `else =>` covers it.

Cost: two extra round trips (`SAVEPOINT` + `RELEASE`) per planned statement, on
dialects that have transactional DDL. A migration is not a hot path, and the
alternative is a failure mode whose diagnosis costs far more.

**Not covered.** A server without `ALTER COLUMN` support does not get a
table-rebuild fallback (add column → copy → drop → rename): those statements are
only planned when `allow_nullability_change` / `allow_data_loss` are on, which are
opt-in, and a rebuild has to recreate every index and foreign key that the drop
takes with it — a data-destructive path this layer should not enter silently.
The refusal is named instead, and the schema can be migrated on a server that
supports the operation.

### 13.11a `entql.parseOrder` refuses bad names and trailing junk (unreleased)

`parseOrder("age DESC, created_at ASC")` still works. What changed:

- A column outside `[A-Za-z_][A-Za-z0-9_]*` answers `error.InvalidIdentifier`
  (`sql_ident.validateIdent`, Z28) instead of being handed to `quoteIdent`.
- Anything after the column that is not a single `ASC` / `DESC` answers
  `error.UnexpectedToken` — `age DESC drop` used to sort DESC and drop the
  rest. Callers feeding a user-supplied order string should handle both
  members (or keep an `else =>`).

### 13.11b `outbox.requeueStale` can answer `error.RowsAffectedUnknown` (unreleased)

An exhaustive switch over `requeueStale`'s error set needs an arm for
`RowsAffectedUnknown` (or an `else =>`). In-tree drivers always know the
UPDATE count; the member is for a driver that cannot, so a sweeper does not
read "reclaimed 0" when the driver made no claim.

### 13.11 SQLite `Tx.rollback` no longer swallows a failed `ROLLBACK` (unreleased)

MySQL and PostgreSQL already propagated a failed `ROLLBACK`. SQLite used to
`catch {}`, mark `.rolled_back`, and unlock — so a caller that checked the
error (or relied on `withTx` / `retryTx` / `outbox.claim`'s `errdefer`) could
believe the transaction was gone while the connection was still inside it.
`rollback()` now returns the driver error, and savepoint/tx `deinit` warn on a
failed undo instead of staying silent. A healthy connection almost never hits
this; the change matters when the handle is already broken mid-transaction.
Prefer `crud_helpers.withTx` (it already warns) over a hand-rolled
`errdefer tx.rollback() catch {}`.

### 13.12 `ReadWritePool` / `PoolSet` circuit (#7, v0.99.0)

Shipped in v0.98.0 without a failure policy. v0.99.0 call-site edits:

| Old (v0.98.0) | New |
|---|---|
| `ReadWritePool(D).init(&primary, &reads, opts)` | `try …init(allocator, &primary, &reads, opts)` + `defer rw.deinit()` |
| `const d = rw.read();` | `const d = try rw.read();` — can answer `error.ReplicaUnavailable` under `.fail` / `.retry_other_replica` |
| `PoolSet(D).init(a, n, pools)` | `…init(a, n, pools, .{})` (circuit options; defaults match the previous always-route behaviour until you trip a shard) |
| `poolForKey` / `driverForKey` | same names; can answer `error.ShardUnavailable` when that shard's circuit is open — **no** cross-shard fallback |

`readYourWrites()` / sticky-primary are unchanged (always primary). Wire
`noteReplicaFailure` / `probeReplicas` (and the shard twins) from your request
path or a timer; scrape with `writePrometheusLabeled` + `Labels`. Local + CI
compose E2E: `BEST_PRACTICES` §5f / job `integration-rw`.

### 13.13 Pool env keys + size not hot-reloadable (#8, unreleased)

zent still does not read the environment. Apps (zmodu `loadZentPool`) map
`ZENT_POOL_*` / `ZENT_POOL_PRESET=production` onto `Options` /
`productionRecommended()`, and replica DSNs as `PG_REPLICA_DSN` or
`DB_REPLICA_URL`. Prefer `opts.with(.{ .max_connections = n })` over mutating
a shared live options value when composing from env. **Pool size and the
connect factory are restart-only** — writing `max_connections` after `init`
does not grow the pool.

### 13.14 `driver.Class`: `.constraint` / `.statement` (#11) + pool min floor (#10)

**Breaking for exhaustive `switch` on `driver.classify`.** `.client` no longer
covers constraint violations or statement failures:

| Error | Was | Now | Typical HTTP |
|---|---|---|---|
| `UniqueViolation` / `NotNullViolation` / `ForeignKeyViolation` | `.client` | `.constraint` | 409 / 400 |
| `ExecFailed` / `QueryFailed` / `ParamCountMismatch` | `.client` | `.statement` | **500** |
| `NotFound` | `.client` | `.client` | 404 |

Add arms for `.constraint` and `.statement`. Mapping every former `.client`
case to 4xx was the bug this fixes — statement failures looked like "user
typed wrong" in monitors. `isRetryable` is unchanged (none of these retry).

**Pool (#10, non-breaking):** `reapIdleConnections` keeps `min_connections` as
a floor; new `ensureMinConnections()` refills after a failed ping / lifetime
eviction. Timer shape: `pingIdle` → `reapIdle` → `ensureMin`.

### 13.15 Lost connection is `ConnectionFailed` (#12)

A consumer that treated every PostgreSQL `DriverFailed` as a 500 will now
see `ConnectionFailed` for a dropped socket (retryable, `.capacity` / 503)
and `ExecFailed` / `QueryFailed` / `DeadlockDetected` for statements the
driver already classified. Match `ConnectionFailed` (or `classify ==
.capacity`) for reconnect / 503; keep `DriverFailed` for the unclassified
remainder. Wrong-length Bind on PostgreSQL is `ProtocolError`, not a dead
connection.

### 13.16 Pool cache, lease, session reset, replica LSN wait (unreleased)

Behaviour changes for a pooled connection; direct `Driver.open` is unchanged.

- **`statement_cache` defaults to true** on `ConnPool`. A consumer that
  inspected `conn.cache == null` after `borrow` will now see a cache. Set
  `statement_cache = false` to keep the old default.
- **`reset_session_on_release` defaults to true.** Session GUCs, user
  variables, temp tables and advisory locks do not survive `release`. A
  caller that issued `SET app.tenant_id` and expected it to stick on the
  next borrow of the same connection must set the variable again, or turn
  the reset off. A failed reset drops the connection.
- **`pool.lease()`** holds one connection for a request. `asDriver()` is
  unchanged (borrow per statement).
- **`ReadWritePool.Options.lsn_wait_ms`** defaults to 0 (sticky-only, same
  as before). Set it to wait for replica apply after `noteWrite`.
- **`PooledEnv` `max_wait_ms` defaults to 2000** instead of the pool's
  fail-fast 0. Pass `0` to restore immediate `PoolExhausted`.
- **`retryTx` delays are jittered** inside `[delay/2, delay]`. Callers that
  asserted an exact sleep will see a range.
