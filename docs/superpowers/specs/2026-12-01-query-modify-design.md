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

`Count` / `AggregateBy` / `Aggregate*` build their own selectors and **do
not** run Modify — document that; callers who need a modified count write
the aggregate into Modify + `Scan`.

## 2. API

```zig
pub const ModifyFn = *const fn (?*anyopaque, *sql.Selector) anyerror!void;

pub fn Modify(self: *Self, ctx: ?*anyopaque, modify_fn: ModifyFn) *Self;

pub fn Scan(self: *Self, comptime Row: type) QueryError!std.array_list.Managed(Row);
pub fn ScanStrict(self: *Self, comptime Row: type) QueryError!std.array_list.Managed(Row);
// strings owned → freeDto / deinitScanRows / EntityClient.deinitScanRows
```

`Selector.setColumns` replaces the SELECT list (ent's `s.Select(...)`).
Projection order: default/`Select` → `Aggregate` → `Modify`/`setColumns`.

## 3. Safety

- Predicate lists are **append-only under Modify**: if
  `predicates.len` or `qualified_preds.len` shrinks after the callback →
  `error.ModifyRemovedPredicates`.
- Callback failures (other than OOM) → `error.ModifyFailed`.
- Tables joined **inside** Modify are **not** auto-scoped (same as ent).
  Prefer `joinEdge` for a scoped neighbour; otherwise qualify by hand.
- Builder-level `JoinWithGroupBy` stays. Report JOIN+GROUP BY happens
  inside the callback on `*Selector`.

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
- **Done (P0 polish):** `AggExpr` helpers quote columns; `ScanStrict` /
  `ScanOneStrict`; Aggregate+Having+Scan; CHANGELOG / examples /
  `EntityClient.deinitScanRows`.
- Still out: multi-table `UPDATE … JOIN/FROM`; auto-scope for Modify-added
  joins; lifting builder `JoinWithGroupBy`; entity dynamic `Value(alias)` bag.
