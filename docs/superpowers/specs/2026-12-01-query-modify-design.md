# Query.Modify + Scan — design

Status: **shipped (unreleased)**. Aligns zent with ent's `Query.Modify` + `Scan`
middle layer for report-shaped SELECTs, without widening `joinEdge`.
`Update.Modify` / `setExpr` shipped as the write-side twin (P2).

## 0. Why

Controlled JOIN (`joinEdge`) covers single-hop m2o lookups. Report shapes
(`JOIN` + `GROUP BY` + aggregate expressions, custom SELECT lists) were
pushed to raw `driver.query` + `zent.scope`. ent keeps those on the query
builder via `Modify(func(*sql.Selector))` + `Scan` into a DTO — privacy and
hooks still run on the root query.

zent already has:

- single-table expression SET → `setExprArgs` (no Update.Modify needed)
- bare `sql.Selector` + `SelectExpr` (no automatic scope)
- `joinEdge` (scoped; refuses `GroupBy`)

The gap is a **scoped** escape hatch on `QueryBuilder`.

## 1. Hook point

`buildQueryWithFirst`, **after** soft-delete / privacy / interceptor
predicates (and joinEdge assembly) are on the `Selector`, **before**
`takeQuery()`. Explain / All / First / Iterate / Scan share this path.

`Count` / `CountBy` / `AggregateBy` build their own selectors and **do not**
run Modify — callers who need a modified count write the aggregate into
Modify + `Scan` / `ScanInt`. `Sum` / `Avg` / `Min` / `Max` / `AggregateOne`
/ `AggregateText` share `buildAggregateQuery` and **do** run Modify (same
as All / Scan / Explain).

## 2. API

```zig
pub const ModifyFn = *const fn (?*anyopaque, *sql.Selector) anyerror!void;

pub fn Modify(self: *Self, ctx: ?*anyopaque, modify_fn: ModifyFn) *Self;

pub fn Scan(self: *Self, comptime Row: type) QueryError!std.array_list.Managed(Row);
pub fn ScanStrict(self: *Self, comptime Row: type) QueryError!std.array_list.Managed(Row);
pub fn ScanIn(self: *Self, comptime Row: type, arena: *ArenaAllocator) QueryError![]Row;
pub fn ScanStrictIn(self: *Self, comptime Row: type, arena: *ArenaAllocator) QueryError![]Row;
pub fn ScanOneIn(self: *Self, comptime Row: type, arena: *ArenaAllocator) QueryError!Row;
pub fn ScanOneStrictIn(self: *Self, comptime Row: type, arena: *ArenaAllocator) QueryError!Row;
pub fn ScanInt(self: *Self) QueryError!i64;
pub fn ScanIntIn(self: *Self, arena: *ArenaAllocator) QueryError!i64; // session-shape; scalar needs no owner
// caller-owned → freeDto / deinitScanRows; arena → arena.deinit() only
```

`Selector.setColumns` replaces the SELECT list (ent's `s.Select(...)`).
Projection order: default/`Select` → `Aggregate` → `Modify`/`setColumns`.

## 3. Safety

- Predicate lists are **append-only under Modify**: if
  `predicates.len` or `qualified_preds.len` shrinks after the callback →
  `error.ModifyRemovedPredicates`.
- Callback failures (other than OOM) → `error.ModifyFailed`.
- Tables joined **inside** Modify are **not** auto-scoped (same as ent;
  closed as won't-auto). Prefer `joinEdge` for a scoped neighbour; otherwise
  qualify by hand, or opt in with `zent.scope.appendForClient` /
  `appendToSelector` (soft-delete → privacy → interceptors onto the
  Selector via `whereQualified`).
- Builder-level `joinEdge` + `GroupBy` + `Aggregate` + `Scan` is allowed
  (lifted). `joinEdge`+`GroupBy` without `Aggregate` →
  `error.JoinWithGroupBy` (Scan, ScanInt, and entity readers). Arbitrary
  JOIN+GROUP BY still uses Modify.

## 4. Scan vs All

- `All` / `First` assume entity projection (+ optional `joinEdge` /
  `WithEdge`). Replacing columns via Modify → use `Scan(Row)`.
- `Scan` / `ScanStrict` run the same policy → privacy → interceptor →
  build(+Modify) chain; do **not** materialise `joinEdge` / `WithEdge`.
- `Scan` is lenient (`scanRowNamedLenient`); `ScanStrict` uses
  `scanRowNamedRequire` (`error.MissingColumn` on a mistyped alias).
- Row strings are owned; release with `deinitScanRows` /
  `EntityClient.deinitScanRows` / `sql.scan.freeDto`.

## 5. Follow-ups

- **Done (P1):** `GroupBy` + `Aggregate` + `Scan`; `ScanOne` / `ScanInt`;
  `Modify` on `buildAggregateQuery`.
- **Done (P2):** `Update.Modify` + `setExpr`; `AggExpr` helpers; Having +
  `sql.Raw` report test.
- **Done (P0 polish):** `AggExpr` helpers (unquoted cols; MySQL-safe); `ScanStrict` /
  `ScanOneStrict`; Aggregate+Having+Scan; CHANGELOG / examples /
  `EntityClient.deinitScanRows`.
- **Done (release harden):** `Exist`/`IDs`/`paged` → `AggregateRequiresScan`;
  `joinEdge`↔`Aggregate` refuse both ways; Having Raw examples; Modify
  run/ignore matrix documented; Count-ignores-Modify + Aggregate soft-delete
  pins.
- **Done (Modify interaction):** `IDs` re-pins PK after Modify; `paged`
  → `PagedIncompatibleWithModify`; fixed aggregates refuse `Aggregate(...)`;
  docs/UPGRADING/CHANGELOG aligned.
- **Done (follow-up polish):** `ScanOne*` / `ScanInt` `Limit(2)`;
  CountBy/AggregateBy ignore-Modify pins; Scan*/paged error-set pins;
  `examples/start` Aggregate+ScanStrict; OPEN_ITEMS release-harden note;
  `AggExpr.countDistinct`; design/UPGRADING/§5e wording catch-up;
  `ScanIn` / `ScanStrictIn` / `ScanOneIn` / `ScanOneStrictIn` (AllIn /
  OnlyIn twins for report DTOs).
  S-sized release polish for this lane is closed.
- **Done (Modify-join scope helper):** `zent.scope.appendToSelector` /
  `appendForClient` — opt-in neighbour scope inside a Modify callback.
  Auto-scope of every Modify-added join stays out (ent parity).
- **Done (multi-table UPDATE):** `UpdateBuilder.as` / `join` — MySQL JOIN /
  PostgreSQL·SQLite FROM; intended for `Update.Modify`.
- **Done (Update-join scope helper):** `whereQualified` +
  `zent.scope.appendToUpdate` / `appendUpdateForClient`.
- **Done (JoinWithGroupBy lift):** `joinEdge`+`GroupBy`+`Aggregate`+`Scan`;
  `JoinWithGroupBy` remains in `QueryError` for join+group without Aggregate.
- **Done (`Value(alias)` bag):** Entity `select_values` + `zent.selectValue` /
  `EntityClient.selectValue`; `Selector.appendSelectAs`; All/First/Only/
  Iterate fill non-schema / non-joinEdge columns. `ownedCopy` drops the bag.
  joinEdge coexistence pinned (projection aliases stay out of the bag).
- **Done (ScanInt harden + dialect pins):** `ScanIntIn`; `ScanInt` shares
  `JoinWithGroupBy` refuse; PostgreSQL/MySQL integration pins mirror the
  three SQLite ones. PG pin caught illegal `SET "o"."col"`; MySQL pin
  caught `AggExpr` double-quote string-literal SUM and DECIMAL `getInt`.
- **Done (MySQL Aggregate harden):** `AggExpr` helpers store `column` +
  `fn_name`; `applyAggregateProjection` dialect-quotes at apply (Zig 0.17
  comptime format — no runtime `{s}` template); dialect_matrix
  Aggregate+ScanStrict SUM totals case; MySQL `parseIntText` accepts
  integer-valued DECIMAL (`15.0000`).
- **Done (Aggregate OOM):** `checkAllAllocationFailures` over multi-helper
  `GroupBy`+`Aggregate` `buildQuery` (`owned_aggs` + Selector).
- **Closed (won't auto):** auto-scope for Modify-added joins — same as ent;
  keep opt-in `appendForClient` / `appendToSelector`. This lane is
  feature-complete for the Modify/Scan/Value middle layer.
- **Closed (won't-add): `JoinRow`** — a `{source, target}` tuple family was a
  controlled-join v2 candidate; ent's answer is `Modify`+`Scan` into a DTO,
  which zent already ships. No separate JoinRow type.
