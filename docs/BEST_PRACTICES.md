# zent best practices

Companion to `ARCHITECTURE.md`. This is the "how to write persistence code
with zent" guide — decision tables, memory contracts, and the pitfalls that
surface in real projects. Codified from the zmshop migration (42 modules,
700+ call sites converted sqlx → zent).

## 1. Choosing the right API

Pick the tool by the shape of the query — do **not** reach for the raw driver
when a typed builder exists, and do **not** fight a builder when the SQL is
exotic.

| Need | Use | Example |
|------|-----|---------|
| One row by predicates | `crud_helpers.first` | `first(client.order, .{preds.order_idEQ(...)})` |
| List by predicates | `crud_helpers.all` | `all(client.tag, .{preds.is_deleteEQ(...)})` |
| Row count | `crud_helpers.count` | `count(client.user, .{preds.app_idEQ(...)})` |
| Insert from a struct | `crud_helpers.create` | `create(client.coupon, .{ .name = n })` |
| Partial update | `crud_helpers.update` | `update(client.coupon, .{ .status = 20 }, .{preds})` |
| Delete / soft-delete | `crud_helpers.delete` | `delete(client.ad, .{preds.ad_idEQ(...)})` |
| Filter + sort + limit | `client.X.Query()` | see §3 |
| Aggregate (COUNT/SUM) | `q.Count()` / `q.Sum("col")` | §4 |
| Same-table GroupBy + multi-agg DTO | `GroupBy` + `Aggregate` + `Scan` | §5e |
| Report JOIN + GROUP BY / custom SELECT | `Query().Modify(…).Scan(Row)` | §5e |
| Scalar after Modify (`COUNT(*)`) | `Modify` + `ScanInt` / `ScanOne` | §5e |
| Controlled m2o JOIN (entity + neighbour) | `Query().joinEdge(…)` | §5g |
| Multi-table `UPDATE…JOIN/FROM` | `Update.Modify` + `as`/`join` | §5c |
| Multi-root / fully exotic SQL | `driver.query/exec` raw + `zent.scope` | §5 |
| Single-table expression SET | `Update().setExpr` / `setExprArgs` / `Modify` | §5c |
| Transaction | `beginTx()` (codegen) | §6 |

### `crud_helpers` vs `CrudService`

zent ships two "CRUD sugar" layers — they do **not** overlap; pick by whether
you need side effects:

| | `crud_helpers` (`src/crud_helpers.zig`) | `CrudService` (`src/crud.zig`) |
|---|---|---|
| Shape | Stateless free functions | Stateful `CrudService(infos, info, tenant_col)` |
| Derives from | the typed accessor (`client.order`) | `(infos, info)` + an explicit `tenant_col` |
| Tenant isolation | opt-in via `scoped`/`scopedBy` | `tenant_id` is a **parameter** on every op, including `create` |
| Events | none | publishes `CrudEvent{created,updated,deleted}` to a listener (the after-hook surface) |
| Use when | plain CRUD, or when you already filter manually | you need an audit trail / outbox trigger / a uniform tenant boundary |

`CrudService.create(entity, tenant_id)` takes the tenant as an argument rather
than reading it from `entity`: the write loop used to copy every field, tenant
column included, and the interceptor that scopes creates only fills a column it
finds *missing* — so a freshly built entity (whose tenant field is the zero
value) wrote `0` while the service was bound to a real tenant.

Rule of thumb: default to `crud_helpers` for terse reads/writes; reach for
`CrudService` when several entities share the same tenant column and you want
created/updated/deleted events emitted consistently (e.g. to feed the outbox).

`Query().AllOwned()` is the one-call shape for a page: `struct { items, deinit() }`
— `deinit()` frees every entity and the list, and a second call is a no-op. Use it
for new code; `All()` + `q.deinitRows(&rows)` and `paged()`'s `PagedResult.deinit()`
stay as they are, and mixing their exits (a `PagedResult`'s inner list handed to
`deinitRows`, say) is a double free.

`CrudService.getOwned(allocator, tenant_id, id)` copies the row into **your**
allocator, so release it with that allocator — `client.<entity>.deinitRowWith(allocator, &e)`
or `deinitEntity(infos, info, &e, allocator)`. `client.<entity>.deinitRow(&e)`
frees with the *client's* allocator and is for rows the client produced
(`All()`, `First()`, `Create().Save()`); mixing the two is a mismatched free —
an arena's bookkeeping corrupted, or "free of invalid memory" taking the process
down. The name `getOwned` is the reminder; the release call states the
allocator out loud. A JSON column's document is no exception: the copy carries
its own arena (`json_arena`), so the same release call frees the strings and the
payload — nothing the copy points at belongs to the row `getOwned` released.

**Rule of thumb**: typed builders cover single-table + aggregates. Anything
that references two tables, computes a `CASE`, or needs a correlated subquery
goes to the raw driver. Don't force `Query()` to express a JOIN you could
write in one raw line.

**Money: use `field.Decimal`, never `field.Float` (Z11, v0.31.0).** Decimal
fields map to PG `NUMERIC`, MySQL `DECIMAL(38,10)`, SQLite `TEXT`, and scan
into an owned `[]const u8` — the exact wire text, no f64 rounding, no silent
truncation. MySQL pads to the declared scale (`19.99` reads back as
`19.9900000000`); parse to cents/fixed-point in application code before
arithmetic. Use `zent.decimal.parseCents` / `parseScaledInt(scale, s)` and `zent.decimal.formatCents` / `formatScaledInt(alloc, scale, v)` (`src/base/decimal.zig`): exact integer arithmetic without float rounding; non-zero digits beyond `scale` return `error.PrecisionOverflow`. In `toMaskedJson` / JSON serialization a Decimal field is a **quoted string** (`{"price":"123.45"}`), which preserves precision better than a JSON float.

**`field.String` vs `field.Text` on MySQL — pick by whether you need to index
it.** `String`/`Enum` map to `VARCHAR(255)` on MySQL (and `TEXT` on PostgreSQL
and SQLite); `Text`/`JSON`/`Other` map to `TEXT` everywhere. The reason is that
MySQL will not let a `TEXT` column be `UNIQUE` (errno 1170), carry a `DEFAULT`
(errno 1101), or take an index without a key length — so a `field.Text` field
declared `.Unique()`, `.Default(x)`, or with an index over it fails `CREATE
TABLE` outright, while the same declarations on `field.String` work.

The catch runs the other way: `VARCHAR(255)` is a 255-**character** cap that
`String` does not express in its API, so a longer value that PostgreSQL and
SQLite accept errors on MySQL under a strict `sql_mode` (the default) and is
truncated silently under a permissive one. Choose `String` for anything
indexed, unique or defaulted (emails, slugs, statuses, names), and `Text` for
genuinely unbounded content — accepting that MySQL will then refuse to make it
unique or defaulted. Existing MySQL tables created before v0.57.0 hold `TEXT`
where the schema now says `VARCHAR(255)`; see `UPGRADING.md` §12 for the
conversion and the length check to run first.

**Since v0.86.0 `String` can declare the cap itself**: `field.String("sku").VarChar(120)`
emits `VARCHAR(120)` on MySQL (still `TEXT` on PostgreSQL/SQLite — the width is
MySQL's problem to solve) and makes the write path reject a longer value with
`error.ValidationFailed` on **every** dialect, so the trap surfaces at the call
site instead of at MySQL. Without `.VarChar`, behaviour is exactly as before
(`VARCHAR(255)`, no check). `.VarChar` on anything but `field.String` is a
compile error. On MySQL, `checkSchema` reports a width disagreement as
`.column_size` (`breaksReads` false — it does not block `read_breaking_only`);
the type name comparison still strips lengths, so a `VARCHAR` stays
type-matched. Auto-resize is not planned — fix the column with the
`UPGRADING.md` §12 recipe when you want the width enforced server-side.

## 2. Memory contract (the one thing to get right)

zent results are **owned**; the caller frees exactly once. Three ownership
shapes:

| Result | Owner | Free with |
|--------|-------|-----------|
| `first` → `?Entity` | caller | `client.<entity>.deinitRow(&e)` |
| `create` → `Entity` | caller | `client.<entity>.deinitRow(&created)` |
| `q.All()` → `Managed(Entity)` | caller | `q.deinitRows(&rows)` (or `client.<entity>.deinitRows(&rows)`) |
| `QueryEdge` → `Managed(Target)` | caller | `client.<source>.deinitEdgeRows("edge", &rows)` |
| `q.AllIn(arena)` → `[]Entity` | **arena** | `arena.deinit()` — and nothing else |
| `q.ScanIn` / `ScanStrictIn(arena)` → `[]Row` | **arena** | `arena.deinit()` — and nothing else (never `deinitScanRows`) |
| `q.ScanOneIn` / `ScanOneStrictIn(arena)` → `Row` | **arena** | `arena.deinit()` — and nothing else (never `freeDto`) |
| `q.ScanIntIn(arena)` → `i64` | n/a (scalar) | same as `ScanInt`; `arena` is session-shape only |
| raw `driver.query` → `Rows` | caller | `rows.deinit()` (iterator) |
| `crud_helpers.Rows(T)` | caller | `rows.deinit()` (frees strings + slice) |

The `client.<entity>.deinit*` / `q.deinitRows` forms are the ones to reach for:
they carry the graph, so the call site names neither `infos` nor the allocator,
and `deinitRows` frees the page **and** the list in one line (the list comes
back empty and reusable, so calling it twice is a no-op). `deinitEntity` /
`codegen.deinitEntityList` / `crud_helpers.deinitRows` remain as the explicit
forms for generic code that already holds the graph.

**One page, one release mechanism.** A page from `AllIn` / `FirstIn` / `SaveIn` /
`queryRowsIn` / `ScanIn` / `ScanStrictIn` / `ScanOneIn` / `ScanOneStrictIn`
belongs to the arena that was passed in, and `arena.deinit()` is the **only**
thing that frees it. Do not call `deinitEntity`, `deinitRow`, `deinitRows`,
`deinitScanRows` or `freeOwnedStrings` on such rows — the arena already owns
them and those calls free the same memory twice. The slice-shaped `*In` calls
return a plain slice for exactly this reason: a slice has no `deinit` to be
reached for out of habit. `ScanIntIn` is the scalar session twin (`i64` needs
no owner) so handlers can keep one `*In` shape. If you need per-row release
instead, use the non-arena form (`All()` + `deinitRows`,
or `Scan` + `deinitScanRows`); never mix the two on one page.

```zig
// (a) arena: one release for the whole page
var arena = std.heap.ArenaAllocator.init(alloc);
defer arena.deinit();
const users = try client.user.Query().Where(...).AllIn(&arena);
// no deinitRows, no deinitEntity — arena.deinit() at scope exit is all of it

// (b) explicit: per-item, then the list
var users = try client.user.Query().Where(...).All();
defer client.user.deinitRows(&users);
```

**Rules that prevent the classic bugs:**

1. **`var`, never `const`, for `first` results.** The entity is captured by
   mutable pointer so `deinitEntity` can free it:
   ```zig
   var maybe = try first(client.product, .{preds.product_idEQ(.{ .int = id })});
   if (maybe) |*e| { defer deinitEntity(infos, PRODUCT_INFO, e, alloc); ... }
   ```
   `const maybe` makes `|*e|` a `*const` → `deinitEntity` comptime-rejects it.

2. **`create` returns a value; free with `&created`** (mutable pointer):
   ```zig
   var created = try create(client.order_address, .{ .user_id = u, ... });
   defer deinitEntity(infos, ORDER_ADDRESS_INFO, &created, alloc);
   ```

3. **Never free a string literal.** Owned-slice fields must be `allocator.dupe`'d
   from borrowed row text. `catch ""` in a mapper returns a literal that
   `Rows(T).deinit()` will try to `free` → crash. Return `!T` from mappers and
   `try a.dupe(...)`.

4. **`Managed.deinit()` frees the backing, not the strings.** If you collect
   rows that own duped strings, an error path must free both:
   ```zig
   var list = std.array_list.Managed(T).init(alloc);
   errdefer { freeStrings(T, list.items, alloc); list.deinit(); }  // crud_helpers.queryRows does this
   ```

5. **HTTP handlers: prefer the request arena over the client allocator.**
   Two helpers remove the wrong-allocator footgun (Z8):
   ```zig
   // (a) bind the allocator to the entity once:
   var m = zent.codegen.managedEntity(infos, USER_INFO, user, client_alloc);
   defer m.deinit();                       // always frees with client_alloc
   use(m.get().name);

   // (b) or deep-copy everything into the request arena and never deinit:
   const copy = try zent.codegen.dupeEntityTo(infos, USER_INFO, &user, req_arena);
   // copy borrows from req_arena — do NOT call deinitEntity on it.
   ```
   `dupeEntityTo` copies strings, typed JSON structs and up to two levels of
   eager edges. Untyped `std.json.Value` fields are copied shallowly (their
   payloads stay in the source's `json_arena`) — dupe those by hand if the
   source must die first.

### Sensitive fields are not masked by `std.json` (`#18`)

`.Sensitive()` masks fields in query-log arguments and `formatEntity` — **not**
when you serialize the entity struct with `std.json`, `jsonStringify`, or an
HTTP framework's `jsonStruct` / `ctx.json` helper (the generated `@Struct` has
no `jsonStringify` decl slot). Returning a raw entity with a sensitive column
leaks hashes/tokens to clients. Serialize it with:

```zig
const json = try client.user.toMaskedJson(allocator, &user); // sensitive -> "***"
defer allocator.free(json);
// or: zent.toMaskedJson(allocator, infos, info, &user)
// or: map to a DTO that omits the sensitive fields (`zent.dto.dupeRow`, §2b).
```

## 2b. `entity → plain Row DTO` deep copy (`zent.dto`, #15)

When you already hold an entity (from `First()` / `get()` / `paged()`) and need a
plain DTO for JSON serialization **without borrowing the entity's strings**,
do not hand-write `alloc.dupe(...) catch ""` or shallow struct copies — use
`zent.dto`:

```zig
const Row = struct {
    title: []const u8,
    remark: ?[]const u8 = null, // ?string 深拷贝且保留 null
    label: []const u8 = "N/A", // 源缺该字段或源为 null 时回退到默认值（也会 dupe）
};
// `names` 重命名：`title` ← entity 的 `name`；不存在的 Row 键会给出映射编译提示
var row = try zent.dto.dupeRow(Row, allocator, &entity, .{ .title = "name" });
defer zent.dto.freeRowStrings(allocator, &row);

var page = try zent.dto.pageResult(Row, allocator, entities.items, page_total, .{ .title = "name" });
defer page.free(allocator); // 可重复调用：Row 自定义 free(值或指针接收器)优先，否则 freeRowStrings
```

- Strings (`[]const u8` / `[]u8` and optionals) and scalar bool/int/float are
  supported; JSON structs, vectors and nested slices are rejected at compile
  time rather than shallow-copied into a leak.
- `null_policy = .zero` (default) zero-fills a non-nullable target without
  default when the source is `null`; `.strict` returns `error.UnexpectedNull`
  and frees what it already copied. Nullable DTO fields always keep `null`.
- OOM is returned as `error.OutOfMemory`, never turned into `""`; the teardown
  is pinned by `checkAllAllocationFailures` in `src/services/dto.zig`.

## 3. Typed query builder

Two equivalent styles are supported: direct fluent calls for one or two
clauses, and `q.apply(.{ … })` when several options come from one
request/filter object.

```zig
var q = client.order.Query();
defer q.deinit();
q = try q.Where(.{
    client.order.predicates.app_idEQ(.{ .int = app_id }),
    client.order.predicates.pay_statusEQ(.{ .int = 20 }),
});
q = try q.OrderBy(&.{ zent.sql.OrderDesc("create_time"), zent.sql.OrderDesc("id") });
q = q.Limit(page_size);
q = q.Offset(offset);
const rows = try q.All();
defer crud_helpers.deinitRows(ORDER_INFO_accessor_infos, ORDER_INFO, rows, alloc);
for (rows.items) |*e| { /* dupe strings with alloc */ }
```

**Pagination needs a deterministic `ORDER BY` ending in a unique tiebreaker.**
Neither `Page()` nor `paged()` adds an implicit `ORDER BY`: ordering only by a
non-unique column (`create_time`) or not ordering at all lets `LIMIT/OFFSET`
pages repeat or skip rows. Append `id` (or another unique column) last, as
above, and use the same rule for raw SQL `ORDER BY create_time DESC, id DESC`.

**Expecting exactly one row to be updated or deleted? Prefer `SaveOne()` /
`ExecOne()` over `Save()` / `Exec()`.** They return `!void` (no `_ =` needed) and
fail with `error.NotFound` on 0 rows, `error.NotSingular` on >1 rows and
`error.RowsAffectedUnknown` when the driver reported no count — whereas
`_ = try u.Save()` discards the count and lets a 0-row update pass silently.

**Predicates go in a tuple `.{ ... }`**, not `&.{ ... }`. Both forms are
accepted by `Where` on query, update, and delete builders; the tuple form is
preferred for consistency. The builders normalize pointer-to-tuple,
pointer-to-predicate, arrays, and slices at comptime, so pick one style and
stick with it across the codebase.

**`Limit`/`Offset` return `*Self`, not an error union** — don't `try` them.
Since existing setters keep their fluent return types, the application-level
spelling for discarding a pointer is `q = q.Limit(n);` (or
`q = try q.Where(...)` for fallible methods). The new bulk helpers return
`!void`, so they need neither `_ =` nor reassignment.

### Query options: when to use `apply`

`QueryBuilder.apply(.{ … })` configures several runtime options from one
struct value in one place. Use it when options come from request parameters or
a reusable filter object; use `crud_helpers` for plain single-table CRUD, and
call comptime-shaped methods directly (see below).

```zig
const ListUsers = struct {
    where: ?zent.sql.Predicate = null,
    order_by: ?[]const zent.sql.Order = null,
    limit: ?usize = null,
    offset: ?usize = null,
    with_trashed: bool = false,
    stats: ?*zent.sql_driver.QueryStats = null,
};

var stats: zent.sql_driver.QueryStats = .{};
var q = client.user.Query();
defer q.deinit();
try q.apply(ListUsers{
    .where = client.user.predicates.app_idEQ(.{ .int = app_id }),
    .order_by = &.{zent.sql.OrderDesc("create_time")},
    .with_trashed = true,
    .stats = &stats,
});
```

Supported fields: `where`, `where_entql`, `order_by`, `group_by`, `having`,
`limit`, `offset`, `distinct`, `with_trashed`, `for_update`, `for_share`,
`for_update_with`, `timeout_ms`, `stats`. Rules and best practices:

- `opts` is an anonymous or named struct value. Unknown field names and
  non-struct arguments are a `@compileError`; optional fields whose value is
  `null` are skipped, and omitted fields are no-ops.
- A named options struct's `where` field needs a concrete type:
  `?zent.sql.Predicate` for one predicate, `?[]const zent.sql.Predicate` for a
  slice. Anonymous options literals can use `Where`'s tuple form directly
  (`.where = .{ pred1, pred2 }`).
- `where`, `where_entql`, `order_by` and `group_by` **append**, like their
  individual methods; `limit`/`offset` **overwrite**. Configure a query once
  rather than calling `apply` repeatedly with overlapping predicates.
- Flags (`distinct`, `with_trashed`, `for_update`, `for_share`) apply when
  `true`; `false` is a no-op. They do not turn off flags already set on the
  builder.
- Use `?T = null` on reusable options structs to distinguish "not provided"
  from a value such as `limit = 0`. Avoid putting dynamic filters into
  `(? = 0 OR col = ?)` sentinel SQL; build the predicate list in Zig and pass
  it as `where`:

```zig
var conditions: [2]zent.sql.Predicate = undefined;
var n: usize = 0;
conditions[n] = client.user.predicates.app_idEQ(.{ .int = app_id });
n += 1;
if (status) |s| {
    conditions[n] = client.user.predicates.statusEQ(.{ .int = s });
    n += 1;
}
try q.apply(.{ .where = conditions[0..n] });
```

  The slice must stay alive until `All()` / `paged()` / `Scan*()` runs — a
  stack array in the same function is the usual shape.
- Do not combine `limit`/`offset` with `paged(page, page_size)`: `paged()`
  manages the window itself. Choose one: `apply` options plus `All()` for
  manual pagination, or `paged()` for the combined count+page query.
- `timeout_ms` feeds `withTimeout`; `stats` (a `*QueryStats`) feeds `withStats`
  and is how a request-level `apply` feeds per-request query accounting.
- Comptime/callback-shaped options are **not** fields of `apply`: call
  `Select`, `WithEdge`, `WithEdgeOptions`, `joinEdge`, `OrderByEdgeCount`,
  `Aggregate`, `Modify` and `CursorKeyset` directly, before or after `apply`.
- As with a failed `Where`/`OrderBy`, options already applied stay on the
  builder if a later option errors; discard it via `defer q.deinit()`. Do not
  catch the error and reuse a partially configured builder.

### Setting several fields: `setFields`

`CreateBuilder.setFields`, `UpdateBuilder.setFields`, `BulkInsertBuilder.setFields`
and `BulkUpdateBuilder.setFields` take a struct value — anonymous literal or
named struct — whose field names are entity field names and route each entry
through `setFieldValue`:

```zig
var b = try client.user.Create();
defer b.deinit();
try b.setFields(.{
    .name = "alice",
    .age = 20,
    .nickname = null, // explicit SQL NULL for an optional field
});
var created = try b.Save();
defer client.user.deinitRow(&created);

var u = client.user.Update();
defer u.deinit();
try u.setFields(NamedPatch{ .status = 20, .update_time = now });
_ = try u.Where(.{client.user.predicates.idEQ(.{ .int = id })});
try u.Save();
```

They inherit every `setFieldValue` rule: compile-time field-name and type
checking, JSON/Vector encoding, owned-string cleanup, and `UpdateBuilder`'s
rejection of immutable fields. An empty struct is a no-op. Edges still use the
edge methods; expression updates still use `setExpr` / `setExprArgs` /
`Modify`.

Important semantics:

- **`null` is not "skip".** `setFields(.{ .nickname = null })` writes SQL
  NULL. For partial updates where omitted fields must stay untouched, test the
  optional input and set only provided fields (`if (patch.nickname) |v|
  _ = try u.setFieldValue("nickname", v);`), or use a separate patch shape.
- **String values are borrowed.** As with `setFieldValue`, a string passed
  through `setFields` must stay alive until `Save()` / `SaveExec()` / `Exec()`
  finishes. JSON/Vector serialized strings are owned by the builder and freed
  by its `deinit()`.
- **Errors leave earlier fields applied.** The contract matches repeated
  `setFieldValue` calls; discard/deinit the builder after an error.
- **Bulk builders:** `BulkInsertBuilder` starts with one current row — call
  `setFields` for it, then `Next()` between subsequent rows. Every row in a
  batch must set the same fields in the same order (set `.nickname = null`
  explicitly for rows missing an optional value) or `Save()` answers
  `error.InconsistentRowFields`. `BulkUpdateBuilder` sets the current row after
  `Row(id)`:

```zig
var bi = try client.user.BulkInsert();
defer bi.deinit();
try bi.setFields(.{ .name = "a", .age = 1, .nickname = null });
_ = try bi.Next();
try bi.setFields(.{ .name = "b", .age = 2, .nickname = "bee" });
var ids = try bi.Save();
defer ids.deinit();

var bu = client.user.BulkUpdate();
defer bu.deinit();
const row = try bu.Row(id);
try row.setFields(.{ .status = 40 });
try bu.Save();
```

### Request-level combination

A typical request combines the helpers rather than mixing styles per call:

```zig
var lease = try pool.leaseCtx(&ctx);
defer lease.release();

var stats: zent.sql_driver.QueryStats = .{};
var q = client.user.Query();
defer q.deinit();
try q.apply(.{
    .where = conditions[0..n],
    .order_by = &.{zent.sql.OrderDesc("create_time")},
    .stats = &stats,
});
var page = try q.paged(page_num, page_size);
defer page.deinit();

try zent.crud_helpers.withTx(client, struct {
    fn run(tx: anytype) !void {
        var u = tx.user.Update();
        defer u.deinit();
        try u.setFields(.{ .status = 30, .update_time = now });
        _ = try u.Where(.{tx.user.predicates.idEQ(.{ .int = user_id })});
        try u.Save();
    }
}.run);
```

`Lease` keeps one connection and prepared-statement cache for the request;
`QueryStats` records query count/duration/wait; `apply` centralises query
conditions; `paged()` folds count and page into one statement where eligible;
`withTx` + `setFields` keep multi-write changes consistent.

### Anti-patterns for the bulk helpers

| Anti-pattern | Do this instead |
|---|---|
| Using `apply`'s `limit`/`offset` and also `paged()` | Pick one: manual window + `All()`, or `paged()` |
| Passing a DTO with `?T` fields to `setFields` and expecting `null` to be skipped | `null` writes SQL NULL; filter optional inputs and call `setFieldValue` per present field |
| `setFields` on immutable `UpdateBuilder` fields | Fix the schema/call site; compile-time check rejects it |
| `Select`/`WithEdge`/`Aggregate`/`Modify` as `apply` options | Call those methods directly (comptime arguments/callbacks) |
| Bulk insert rows with different field sets | Set the same fields in every row; write `null` explicitly for missing optionals |
| Reusing a builder after `apply`/`setFields` returned an error | Discard it; earlier options/fields remain applied |
| Repeating `_ = try q.Where(...)` across a function | Use a named options struct with `apply`, or a repository query builder |

**Eager edges: `WithEdgeOptions` (Z10, v0.31.0).** Default `WithEdge("posts")`
is a LEFT join — parents without posts survive with `edges.posts == null`.
For "only parents that HAVE targets", pass `.join = .inner`:

```zig
_ = try q.WithEdgeOptions("posts", .{ .join = .inner });
```

This adds a schema-aware `EXISTS` filter in SQL (not a post-load filter), so
`Limit(n)` returns exactly n qualifying parents — no limit skew. Nested dot
paths (`"posts.comments"`) filter on the head edge only. Edges must live in
the same graph as the parent (see §8a); cross-graph eager loading is a
compile error by design.

### Field names vs column names (`StorageKey`)

A field has a **Zig name** (the struct field, used by every user-facing API)
and a **column name** (the SQL identifier). They are equal by default; use
`StorageKey` when the field name and the physical column differ (mapping an
existing table):

```zig
const User = schema("User", .{
    .table_name = "users",
    .fields = &.{
        field.String("userName").StorageKey("user_name"),
        field.String("emailAddr").StorageKey("email_address"),
    },
});

// APIs take the field name; SQL is generated with the column name.
_ = try b.setFieldValue("userName", "alice");
_ = try q.Where(.{client.user.predicates.userNameEQ(.{ .string = "alice" })});
_ = try q.OrderBy(&.{zent.sql.OrderAsc("userName")});
```

Only one name is exposed per layer:

- **Field names** (what you pass): `setFieldValue` / `setValue`, the typed
  `predicates.<field>…`, `Select`, `OrderBy` (plain `.column` terms),
  `GroupBy`, `Cursor`/`CursorAfter`, `WhereIn`, interceptor `whereEq`,
  `SaveOrUpdateOn`, and the `crud_helpers` wrappers (`increment`,
  `updateWithVersion`, `batchSaveOrUpdate`, `scopedBy`, `paginatedWithOptions`,
  `latest`, `cursorPage`). Unknown names fall back to the string you passed,
  so raw column names still work.
- **Column names** (what zent emits): DDL and migration columns, index
  columns/names, `INSERT` column lists, `UPDATE … SET`, `WHERE`/`ORDER BY`/
  `GROUP BY`, and the projection used by `Select` (rows are matched by column
  and written back to the struct by field name).

Raw escape hatches stay SQL-level: `sql.EQ`/`sql.OrderAsc` handed to the
low-level `Selector`/`Update` builders, `SelectExpr`, `UpsertSetExpr.column`
and its `{t:col}`/`{x:col}` tokens, and edge `.OrderBy("col")` all take the
**physical column name**. With `StorageKey` that means writing `user_name`,
not `userName`.

**EntQL (v0.84.0) is field-name-first.** A `WhereEntQL` ident is resolved
against the entity in scope at lowering: it matches a field's **API name** →
the predicate is rewritten to that field's column (so `"userName = …"` filters
`user_name`); it matches a physical **column** name but no field name → the
column spelling keeps working; neither → `error.UnknownField` before any SQL
is built (same for idents inside `has(...)` — they resolve against the edge
*target*). If an entity declares a field whose API name equals another field's
column name, the field-name reading wins. Hand-built `sql.Predicate`s entering
through `Has{Edge}With` are checked against the target's columns the same way,
so a junction-only bare column fails with `UnknownField` instead of binding to
the junction table; `sql.Raw` stays verbatim by design.

## 3a. Predicate catalogue

Every field gets these (`client.<entity>.predicates.<field><Suffix>`):

| Suffix | Signature | Renders |
|---|---|---|
| `EQ` `NE` `GT` `GTE` `LT` `LTE` | `(sql.Value)` | `col = ?` / `<> ?` / `> ?` / `>= ?` / `< ?` / `<= ?` |
| `In` `NotIn` | `([]const sql.Value)` | `col IN (?, ?)` / `col NOT IN (?, ?)` |
| `IsNull` `NotNil` | `()` | `col IS NULL` / `col IS NOT NULL` |

`string`/`text` fields additionally get:

| Suffix | Renders |
|---|---|
| `Like` | `col LIKE ?` — `v` is bound **verbatim**, so **you supply the wildcards**: `xLike("%foo%")` matches a substring, `xLike("foo")` is an exact match. Parameterised, so it is the MySQL-safe one. |
| `Contains` | Identical to `Like` (an alias kept for compatibility). **The name is misleading** — it does not wrap the value, so `xContains("foo")` is an exact match. Prefer `Like` in new code. |
| `ContainsEscaped` | `col LIKE '%v%' ESCAPE …` — `%` is added for you and any `%`/`_` in `v` is escaped, so `v` is a **literal substring** |
| `HasPrefix` `HasSuffix` | `col LIKE 'v%'` / `col LIKE '%v'`, escaped like `ContainsEscaped` |
| `ContainsFold` | `LOWER(col) LIKE LOWER('%v%')` — non-sargable |
| `EQFold` | `LOWER(col) = LOWER(?)` |

`Like` (and its alias `Contains`) is the odd one out: it does **not** wrap the
value, because it binds it as a parameter (which is what makes it safe on
MySQL — see `ISSUES_FROM_ZAPI.md` Z1). `ContainsEscaped`, `HasPrefix`,
`HasSuffix` and `ContainsFold` all add the wildcards themselves and escape the
user input, so they take a literal substring. Passing an unescaped `%foo%` to
`ContainsEscaped` would therefore search for a literal `%`.

Historical note: the predicate was called `Contains` only, and both the name
and the docs read as "substring search". `Like` was added as the honest name —
it is the same predicate, so nothing breaks; a rename of `Contains` is still
open (Z14).

Edges get `Has<Edge>()`, `NotHas<Edge>()`, and `Has<Edge>With(preds)`. The
`With` form takes the **target entity's own typed predicates**, so a
traversal filter never needs hand-written SQL:

```zig
_ = try q.Where(.{client.user.predicates.HasCarsWith(&.{
    client.car.predicates.modelEQ(.{ .string = "Tesla" }),
    client.car.predicates.yearGTE(.{ .int = 2020 }),
})});
```

Prefer these over `sql.Raw`/`sql.Like` + hand-written column names: the typed
forms validate the column against the schema and pick the right quoting and
placeholder style per dialect.

**What a subquery predicate carries, and what it cannot.** `Has<Edge>()`,
`NotHas<Edge>()` and `Has<Edge>With(…)` are `EXISTS` subqueries over the target
table, and they apply the target's **soft-delete** scope — a trashed row does
not satisfy them (ent behaves the same way). They do **not** apply the target's
privacy filters or the interceptor chain: a bare predicate is a value with no
runtime context, so there is nothing to consult. A tenant-scoped existence check
passes its tenant predicate through the `With` form:

```zig
_ = try q.Where(.{client.user.predicates.HasCarsWith(&.{
    client.car.predicates.app_idEQ(.{ .int = tenant }),
})});
```

The same boundary applies to the raw subquery predicates — `sql.InSelect`,
`sql.InSubquery`, `sql.ExistsSubquery` render exactly what they are given, and
the `sql` layer has no graph to widen that. Add the inner table's scope
yourself, or express the traversal through an edge so the schema-aware path
builds it for you.

## 4. Aggregates

```zig
// COUNT
var q = client.user.Query();
defer q.deinit();
_ = try q.Where(.{client.user.predicates.app_idEQ(.{ .int = app_id })});
const total = try q.Count();

// SUM — returns f64. An empty set (or an all-NULL column) is SQL NULL, which
// is `error.EmptyAggregate`, not `error.TypeMismatch` (a value that is not a
// number). They used to share one error.
const amount = q.Sum("pay_price") catch |err| switch (err) {
    error.EmptyAggregate => 0,
    else => return err,
};
```

`Avg` answers the same three ways: a value, `error.EmptyAggregate` for an
empty set, `error.TypeMismatch` for a value it cannot read as a number.
`SumOrZero` is the variant that answers `0` instead, and `Max` / `Min` return
`sql.Value` so their NULL stays visible in the value.

**Grouped queries.** `Count()` on a builder with `GroupBy` answers the number of
**groups** (it wraps the grouped select in a derived table, so an empty grouping
is `0`, not `NotFound`). The single-value aggregates — `Sum`, `Avg`, `Max`,
`Min`, `SumOrZero`, `AggregateOne`, `AggregateText` — refuse a grouped query
with `error.GroupByNotSupported`: a grouped set has one aggregate per group and
each of them returns exactly one value, so the only possible answers are "the
first group's" (wrong) or an error. Use `GroupCount` or `AggregateBy` instead —
they return one entry per group:

```zig
// How many groups, and each group's own value.
_ = try q.GroupBy(&.{"status"});
const groups = try q.Count();               // the number of distinct statuses
var per_group = try q.AggregateBy("SUM(amount)");   // free with freeGroupMetrics
```

`COUNT(DISTINCT …)` on a report DTO: `AggExpr.countDistinct("col", "n")` with
`Aggregate` + `Scan` — helpers dialect-quote the column at apply time. Raw
`AggExpr{ .expr, .as }` is for expressions that are not a single column
(`COUNT(*)`, `SUM(a)+SUM(b)`, …).

### Error sets that grow

The write and query error sets (`SaveError`, `DeleteBuilder.ExecError`,
`QueryError`, …) are explicit, and a **minor release may add a member** to one:
v0.67.0 added `error.MissingLastInsertId`, v0.69.0
`error.InconsistentRowFields` and `error.MissingPrimaryKey`, v0.73.0
`error.EmptyAggregate` for `Sum`/`Avg` only, v0.78.0
`error.GroupByNotSupported` for the seven single-value aggregates and
`error.RowsAffectedUnknown` for `SaveOne`/`ExecOne`/`ForceExecOne`. Members are added for failures a
caller can act on and are never renamed — but a `switch` over one of these sets
has to end with `else =>`, or an upgrade stops compiling:

```zig
const row = b.Save() catch |err| switch (err) {
    error.MissingPrimaryKey, error.MissingLastInsertId => return error.NoKey,
    error.UniqueViolation => return error.Duplicate,
    else => return err,   // keep this: the set is expected to grow
};
```

Where a member only one method can produce, it lives in that method's own set
(`Sum`/`Avg` return `QueryError || error{EmptyAggregate}`) so the shared
readers are not widened with an error they cannot return.

## 5e. `GroupBy`+`Aggregate`+`Scan` and `Modify` (ent-style reports)

### Same-table multi-aggregate (prefer this over Modify)

```zig
const Report = struct {
    status: []const u8 = "",
    count: i64 = 0,
    buyers: i64 = 0,
    sum: i64 = 0,
};

var q = client.order.Query();
defer q.deinit();
_ = try q.GroupBy(&.{"status"});
_ = try q.Aggregate(&.{
    zent.codegen.AggExpr.count("count"),
    zent.codegen.AggExpr.countDistinct("buyer_id", "buyers"),
    zent.codegen.AggExpr.sum("amount", "sum"),
});
var rows = try q.ScanStrict(Report); // prefer Strict for report DTOs
defer client.order.deinitScanRows(Report, &rows);
```

Entity readers and fixed aggregates (`Count`/`Sum`/…) refuse with
`error.AggregateRequiresScan`. Without `GroupBy`, `Aggregate` alone yields
one row (ent multi-`Aggregate`+`Scan`). `Scan` is lenient (mistyped
`AggExpr.as` → silent `0`/`""`); `ScanStrict` answers `error.MissingColumn`.
Projection order: default/`Select` → `Aggregate` → `Modify`/`setColumns`
(later wins).

### JOIN / expression SELECT — `Modify` + `Scan`

```zig
_ = q.Modify(null, struct {
    fn modify(_: ?*anyopaque, s: *zent.sql.Selector) anyerror!void {
        _ = try s.setColumns(&.{
            .{ .table = null, .name = "status", .raw = false },
            zent.sql.SelectExpr("SUM(amount)", "total"),
        });
        _ = try s.groupBy(&.{"status"});
    }
}.modify);
var rows = try q.ScanStrict(Report);
defer client.order.deinitScanRows(Report, &rows);
```

### Scalar (`Modify(…).Int()`)

```zig
_ = q.Modify(null, struct {
    fn modify(_: ?*anyopaque, s: *zent.sql.Selector) anyerror!void {
        _ = try s.setColumns(&.{zent.sql.SelectExpr("COUNT(*)", "n")});
    }
}.modify);
const n = try q.ScanInt(); // or ScanOne(struct { n: i64 }) / ScanIntIn(&arena)
```

`ScanInt` / `ScanIntIn` / `ScanOne` / `ScanOneStrict`: empty → `NotFound`;
extra rows → `NotSingular`. All set `Limit(2)` before build (same as `Only`)
so a multi-row match fails without materialising the rest of the page. That
overwrites a prior caller `Limit(n)`; a Modify callback's `s.limit(…)` runs
*after* and can replace it again (e.g. `limit(1)` disables the
`NotSingular` probe). `ScanInt` / `Scan` share the `JoinWithGroupBy` refuse
when `joinEdge`+`GroupBy` has no `Aggregate`. `Modify` also runs on the
`AggregateOne` / `Sum`/`Avg`… build path. `Explain` shares the same build
path (including `Aggregate` projection + Modify) and does **not** refuse
with `AggregateRequiresScan` — it diagnoses the statement that would be
scanned.

Rules:

- **Modify hook**: after soft-delete / privacy / interceptor predicates;
  shrinking them → `ModifyRemovedPredicates`.
- **Tables joined inside Modify are not auto-scoped** (same as ent). Prefer
  `joinEdge`, or opt in with `zent.scope.appendForClient(infos, table,
  &client.<entity>, s, .{ .alias = "…" })` / `appendToSelector` so the
  neighbour gets the same soft-delete → privacy → interceptor contract.
- **`joinEdge` + `GroupBy` + `Aggregate` + `Scan`** is allowed (JOIN filters
  the neighbour; Aggregate replaces the SELECT). Without `Aggregate`,
  `joinEdge`+`GroupBy` → `error.JoinWithGroupBy`. Hand-rolled joins still
  use Modify.
- **Modify runs on** `All`/`First`/`Scan*`/`Exist`/`Explain` and the
  single-value aggregate build path (`Sum`/`Avg`/`AggregateOne`…).
- **`IDs` runs Modify then re-pins the PK column** — WHERE/order from the
  callback apply; `setColumns` cannot replace the key (same contract as
  ignoring `Select(...)`).
- **Modify is ignored by** `Count` / `CountBy` / `AggregateBy` (fixed
  SELECT) — use `ScanInt` / `Scan` when the projection must change.
- **`paged` refuses Modify** (`error.PagedIncompatibleWithModify`): `Count`
  ignores Modify while `All` runs it, so a callback would desync
  `total`/`items`. Compose `Count` + `All`/`Scan` yourself instead.
- **Having over an aggregate expression** needs a raw fragment —
  `sql.Raw("COUNT(*) > 1")` or
  `sql.RawArgs("COUNT(*) > ?", &.{.{ .int = 1 }})`. `GT("COUNT(*)", …)`
  quotes the name as a column and does not filter.
- **`Aggregate(...)`** + entity readers (`All`/`First`/`Only`/`Iterate`/
  `Exist`/`IDs`/`paged`) **and** fixed aggregates (`Count`/`CountBy`/
  `Sum`/`Avg`/…/`AggregateBy`) → `error.AggregateRequiresScan` (use
  `Scan`/`ScanStrict`).
- Owned DTO strings: `deinitScanRows` / `EntityClient.deinitScanRows` /
  `sql.scan.freeDto`. Arena reports: `ScanIn` / `ScanStrictIn` /
  `ScanOneIn` / `ScanOneStrictIn` / `ScanIntIn` + `arena.deinit()` only
  (scalar `ScanIntIn` needs no free).
- **Entity `Value(alias)`** — keep entity columns and append an expression
  with `s.appendSelectAs("LENGTH(name)", "name_length")` inside Modify,
  then `All`/`First` and `client.<entity>.selectValue(&e, "name_length")`
  (or `zent.selectValue`). Absent alias → `error.ValueNotSelected`.
  `joinEdge` projection aliases never enter the bag. Prefer `Scan(Row)`
  when the whole projection is a DTO.

vs `joinEdge` vs raw:

| | Scope on root | Scope on joined table | Shape |
|---|---|---|---|
| `GroupBy`+`Aggregate`+`Scan` | yes | n/a | same-table report DTO |
| `joinEdge`+`GroupBy`+`Aggregate`+`Scan` | yes | yes (target) | join-filter report DTO |
| `joinEdge` | yes | yes (target) | m2o/o2o-From → eager field |
| `Modify`+`Scan` | yes | **no** by default; opt-in `scope.appendForClient` | arbitrary SELECT / JOIN / GROUP BY → DTO |
| raw + `zent.scope` | only if you splice it | only if you splice it | anything |

## 5. Raw driver (multi-root / exotic SQL)

Same-table reports and scoped JOIN+GROUP BY belong in §5e
(`GroupBy`+`Aggregate`+`Scan` / `Modify`+`Scan`). Use raw here for
multi-root `UPDATE…FROM`, several aliases of the same table, or SQL the
builder cannot express — and splice privacy with `zent.scope`.

```zig
var rows = try client.driver.query(
    "SELECT o.order_id, o.order_no, u.nick_name, COALESCE(s.stock_num, 0) " ++
        "FROM zigshop_order o JOIN zigshop_user u ON o.user_id = u.user_id " ++
        "LEFT JOIN zigshop_product_sku s ON o.product_id = s.product_id " ++
        "WHERE o.app_id = $1 AND o.is_delete = 0 ORDER BY o.create_time DESC LIMIT $2",
    &[_]zent.sql.Value{ .{ .int = app_id }, .{ .int = limit } },
);
defer rows.deinit();
while (rows.next()) |row| {
    const id: i64 = row.getInt(0) orelse 0;
    const f: f64 = row.getFloat(2) orelse 0;
    const s: []const u8 = row.getText(1) orelse ""; // borrowed — dupe if kept
    _ = try alloc.dupe(u8, s);
}
```

**Postgres dialect rules:**
- Placeholders are `$1, $2, ...` — never `?` (MySQL/SQLite style).
- `?` placeholders inside dynamic clauses (built with `where_parts`) must be
  renumbered as the arg list grows. Compute the next index from
  `args.len + 1`.
- `key`, `order`, `values`, `user` are reserved words — quote as `"key"`.
- `ON DUPLICATE KEY UPDATE` → `ON CONFLICT (cols) DO UPDATE SET
  x = EXCLUDED.x` — requires a UNIQUE constraint on `(cols)`.
- `DATE()`/`CURDATE()`/`FROM_UNIXTIME()`/`DATE_FORMAT()` →
  `to_timestamp(x)`, `to_timestamp(x)::date`, `to_char(to_timestamp(x),'YYYY-MM')`,
  `EXTRACT(EPOCH FROM date_trunc('day', now()))::bigint`.
- **Qualify `is_delete` (and any same-named column) when a JOIN is present**:
  `p.is_delete = 0`, or Postgres errors "column reference is ambiguous".
- `LIMIT ? OFFSET ?` → `LIMIT $N OFFSET $N+1` with correct numbering.

**Collect rows generically** with `crud_helpers.queryRows(T, driver, sql, args,
alloc, mapRow)` — it returns an owned `Rows(T)` that frees strings + slice in
one `deinit()`. It runs the statement **as written**, so pair it with
`zent.scope` (below) exactly like a bare `driver.query` call.

### Which raw paths need scoping

Every path here executes SQL that you wrote; none of them can apply the read
contract on your behalf. The scope fragment comes from `zent.scope`, and you
splice it in.

| Path | Scoped by default? | What to do |
|---|---|---|
| `driver.query` / `driver.exec` | no | `zent.scope` + `withClause` |
| `crud_helpers.queryRows` | no | same (it is a mapper over `driver.query`) |
| `driver.queryCtx` / `execCtx` | no | same — the context carries a deadline only |
| `sql.Explain` (`explainSql`) | n/a | diagnostic only: it wraps the statement in `EXPLAIN` and never executes it |
| `sql_statement.checkStatement` | n/a | diagnostic only: it prepares the statement with the driver and discards it — no `step`/`execute`, and it takes the args, so it catches what `EXPLAIN` cannot |
| `QueryBuilder` / `QueryEdge` / `WithEdge` | **yes** | nothing to do |
| `QueryBuilder.Modify` + `Scan` | **yes (root only)** | joined tables inside Modify are not auto-scoped — qualify by hand or use `joinEdge` |
| `QueryBuilder.joinEdge` (controlled JOIN, v0.88.0) | **yes** | nothing to do — the joined target's scope chain is appended and qualified to its alias by the builder |
| `crud_helpers` entity helpers (`first`/`all`/…) | **yes** | they go through a builder |
| `entql` (`Parse`) | **yes** | it lowers to builder predicates |
| `PreparedCache` | n/a | keyed on the final SQL text, byte-compared — two tenants produce two entries, never a shared statement |

### Row values are borrowed — the lifetime rule to write down once

`Row.getText`, `getBlob` and `columnName` hand back a **view into memory the
driver owns**, never a copy. The portable rule (the intersection of all three
drivers — each keeps its bytes at least this long, and SQLite exactly this
long):

> A text or blob value is valid until the next `Rows.next()` on the rows that
> produced it, or `Rows.deinit()` — whichever comes first.

Anything that outlives its row must be copied **while the row is current**.
Two ways, and the first is now in the API:

```zig
while (rows.next()) |row| {
    const name = try row.textDup(allocator, 1) orelse continue;  // owned; free it
    defer allocator.free(name);
    try list.append(allocator, name);   // safe: this copy is yours
}
```

`row.blobDup(allocator, i)` is the same for blobs; both answer `null` exactly
when the getter answers `null` (and allocate nothing in that case). The
hand-rolled `allocator.dupe(u8, row.getText(i).?)` remains fine but re-states
the lifetime rule at every call site — which is how a program ends up correct
on PostgreSQL (whose pointer lasts as long as the result) and dangling on
SQLite (where the next step invalidates it). Two more details that only matter
once they bite: MySQL overwrites each column's buffer on the next fetch, and
the bytea decoder reuses one buffer per column, so re-reading the *same*
column overwrites the bytes an earlier read of that column returned.

### Public helpers for the things everyone re-implements

| Helper | Why it exists |
|---|---|
| `zent.walltime.nowSecs()/nowMilli()/nowMicros()/nowNanos()` | Wall-clock reads. Zig 0.17 removed the `std.time` getters, and zent's own wall-clock reads used to be private — consumers were each writing their own module. A failure answers `0` and warns (the same policy the drivers use); for **durations** use `sql_logger.nowUs()`, which is monotonic — a wall clock can step or jump backwards |
| `zent.sql_dialect_expr.nowSecs(dialect)` | The dialect's "current epoch seconds" SQL expression (`UNIX_TIMESTAMP()`, `EXTRACT(EPOCH FROM now())::bigint`, `(unixepoch())`) — the same one the audit defaults use, so a raw statement can match them |
| `zent.sql_dialect_expr.insertIgnore(dialect)` | `{prefix, suffix}` for a raw ignore-insert: `INSERT IGNORE ` / `INSERT OR IGNORE ` / `INSERT ` + ` ON CONFLICT DO NOTHING`. It is a pair because PostgreSQL's form is a suffix — a prefix-only helper would silently produce a non-ignoring statement. Builder-level callers should use `sql.InsertOrIgnore` / `SaveIgnore` instead |
| `zent.sql_dialect_expr.numericTextAsNumber(dialect, buf, expr)` | `CAST(expr AS …)` for the `Decimal`-as-text columns (SQLite has no native numeric type). It converts; it does not make SQLite arithmetic exact |
| `driver.cacheStats()` on each driver | Prepared-statement cache counters (`hits`, `misses`, `taken_misses`, `prepares`, `evictions`, …) — per connection, so a pool-wide number is a sum over the connections you hold |


Raw SQL is written by hand, and until v0.58.0 there was no way to ask "will this
even run?" other than running it:

```zig
var d = try zent.sql_statement.checkStatement(alloc, drv, sql, args);
defer zent.sql_statement.freeStatementDiagnosis(alloc, &d);

switch (d.problem) {
    .none => {},                                  // prepared cleanly
    .syntax => return error.BadSql,
    .missing_relation, .missing_column => return error.SchemaDrift,
    .parameter_mismatch => return error.WrongArgs,
    .not_checkable => {},                         // this driver/statement cannot say
    else => std.log.warn("{s}", .{d.message orelse "?"}),
}
```

It **prepares and discards** — `sqlite3_prepare_v2`, `PQprepare`,
`mysql_stmt_prepare`, with no `step`/`execute` — so a checked `INSERT`,
`UPDATE` or `DELETE` changes nothing. `d.message` is the driver's own text
(plus `native_code`, and PostgreSQL's `sqlstate`), which is the part you cannot
get from an errno.

Three things it deliberately does not do:

- **It does not flatten the dialects.** SQLite reports every prepare failure as
  `SQLITE_ERROR`, so its label is read from the message and flagged
  `problem_heuristic = true`; MySQL and PostgreSQL have structured codes. A
  constraint violation is invisible to all three — that happens at execution.
- **`not_checkable` is not a failure.** PostgreSQL's `25P02`/`0A000` and MySQL's
  errno `1295` (`BEGIN`, `LOCK TABLES`, `PREPARE` — the prepared protocol does
  not take them) mean *this channel cannot judge the statement*, not that the
  statement is broken. A driver with no prepare channel answers the same way, so
  a bulk audit runs to the end instead of stopping at the first unsupported
  statement.
- **It does not execute to find out.** There is no "run it inside a rolled-back
  transaction" path; the only thing it touches is the parse/bind phase.

Use `explainSql` instead when you want the *plan*; it accepts no parameters, so
it cannot answer the bound-parameter question this exists for.

There is a CLI form of the same loop: `zig build run-check-sql` (or the installed
`zig-out/bin/check_sql`) takes `.sql` files and `--sql` text, splits them into
statements without being fooled by semicolons in strings, identifiers, comments or
`$tag$` bodies, checks each against `--dsn`, and exits **1** on a failed statement
and **0** when the only findings are `not_checkable` — which is what lets it sit in
a pre-commit hook or a CI step. See `examples/check_sql`.

### The wrong number of arguments, per dialect

Passing the wrong argument count is the most common raw-SQL mistake, and the
three drivers do **not** agree about what happens. Since v0.59.0 SQLite refuses
it like the others, but the error you get still differs:

| Dialect | What you get | Where it is caught |
|---|---|---|
| SQLite | `error.ParamCountMismatch` | zent compares `sqlite3_bind_parameter_count` with your list |
| MySQL | `error.ParamCountMismatch` | zent compares `mysql_stmt_param_count` — **except** when your list is *empty*, which takes the non-prepared path and surfaces as the server's own error |
| PostgreSQL | `error.ProtocolError` | libpq's Bind ("bind message supplies N parameters, but prepared statement requires M"); SQLSTATE `08P01` |

`driver.classify` maps `ParamCountMismatch` to `.statement` — the SQL/bindings
are wrong (an application defect → 500), not a constraint the caller can fix
with different input, and retrying cannot help. Before v0.59.0 SQLite
**silently accepted both directions**: surplus bindings were dropped and
missing ones read as NULL, so the statement ran and answered a different
question (one argument short produced an empty page, not an error). If you
have code that was passing the wrong count, it was not working — it was
querying something else.

Two boundaries to know: a statement using explicit `?NNN` indices with a gap
reports the *highest* slot number, so a list sized to the used parameters is
rejected (the builder only ever emits `?`); and unifying PostgreSQL onto the same
error is not done yet, which is why the table above still has three rows.

### Reading numbers back: `getInt` over a DECIMAL column, per dialect

`field.Decimal` maps to a text column on every dialect, and `getInt` over that
text does **not** agree across the drivers. This matters most when a DTO/struct
field is an integer but the column holds a decimal string like `"12.34"`:

| Dialect | strict scan | lenient scan |
|---|---|---|
| MySQL | parse fails → `error.TypeMismatch` | field default (documented lenient contract) |
| PostgreSQL | parse fails → `error.TypeMismatch` | field default |
| SQLite (default / strict) | parse fails → null → `TypeMismatch` | field default |
| SQLite (`strict_numeric_text = false`) | `sqlite3_column_int64` coerces → **`12`, silently** | **`12`, silently** |

**Default (unreleased):** `strict_numeric_text = true` — SQLite parses a
TEXT-affinity column the way PG/MySQL do. Opt out with
`SQLiteDriver.openWithOptions(allocator, path, .{ .strict_numeric_text = false })`
for the historical C-API coercion. Integers reject a fractional part, a
separator and an overflow (each answers `null`); `+`/`-` and surrounding
whitespace are accepted; expression columns (no declared type) keep the
coercing read. **Advice:** still prefer not pointing an integer DTO field at a
`Decimal` column — use text access or a Decimal-typed destination.

### `Save()`'s returned id when there is no generated key

`Save` reads the new row's id from `RETURNING` (PG/SQLite) or
`mysql_insert_id()` (MySQL). The MySQL C API answers `0` when the statement did
not touch an `AUTO_INCREMENT` value, and since v0.84.0 the driver maps that to
"no id", so:

- **Table without `AUTO_INCREMENT`** (externally managed or no default):
  `Save` fails with `error.MissingLastInsertId` instead of writing a row whose
  id is `0` and returning it as the new key.
- **`SaveIgnore` that did not insert** (unique conflict): still returns
  `id = 0` with no error — that is the cross-dialect convention for "no row
  written", matching PG/SQLite's RETURNING miss.
- **`SaveOrUpdate`** is unaffected: `ODKU`'s update branch reports the
  *updated* row's id, never `0`.

### Scoping raw SQL (`zent.scope`)

Raw SQL bypasses the builders, and the builders are where privacy and the
interceptor chain live — so a hand-written statement is **unscoped by
default**. `zent.scope` renders the same contract (`appendTargetScopePreds`:
soft-delete → privacy → interceptors) into a fragment you splice in, so the
two paths cannot disagree:

```zig
// The head binds one argument of its own, so the fragment must start at $2.
// (SQLite/MySQL heads use `?`, where `arg_index` has no effect.)
var scope = try zent.scope.forClient(infos, "order", &client.order, .{
    .alias = "o",
    .arg_index = 2, // = head_arg_count + 1
});
defer scope.deinit(); // owns the fragment + its bound args

const stmt = try zent.scope.withClause(
    scope,
    alloc,
    "SELECT o.id FROM order o WHERE o.amount > $1",
    true, // this head already has a WHERE → the fragment ANDs into it
);
defer alloc.free(stmt);

// Your own arguments first, then the fragment's.
var rows = try client.driver.query(stmt, &.{ .{ .float = amount }, .{ .int = tenant } });
```

Placeholders are the dialect's, so a head written for PostgreSQL must use `$N`
(§5) — a `?` head is not translated by the driver. If you would rather renumber
the statement yourself, `.marker = .question` renders the fragment with `?`
placeholders regardless of dialect, and then nothing can collide.

- `forClient(infos, table, &entity_client, opts)` takes the allocator, driver,
  `privacy_ctx` and interceptor chain from the entity client — pass the client
  whose entity the statement is about. `forTable(...)` is the same thing with
  the four inputs spelled out.
- `table` is a **comptime** string, resolved against the graph at compile time
  — a typo is a compile error, not an unscoped query. Either the physical
  table name (`"order"`) or the entity name (`"Order"`) works.
- `.alias = "o"` renders every injected predicate qualified
  (`"o"."app_id" = ?`). **Set it whenever the statement joins anything**: a
  bare column is rejected as ambiguous the moment a second table owns the same
  column, which is a fail-loud description of the bug this prevents.
- `.with_trashed = true` drops the soft-delete half; `.op = .update` / `.delete`
  is what the privacy policy and interceptors see for a statement that writes.
- `.arg_index` (default `1`) is where the fragment's first placeholder number
  starts — the head's `$1` and the fragment's `$1` are the same parameter, so a
  head that binds anything needs `head_arg_count + 1`. `.marker = .question`
  forces `?` placeholders for a caller that renumbers the statement itself.
- The fragment is empty (`scope.sql.len == 0`) when the table contributes no
  scope at all, and `withClause` / `writeClause` then append nothing — so it is
  safe to call unconditionally for every statement on that table.
- Fail-closed: a table with a privacy policy and no `privacy_ctx` returns
  `error.PrivacyDenied` rather than an unscoped fragment.
- Predicate shapes that cannot be rewritten safely (a policy filter carrying
  its own SQL, raw fragments, subqueries) are appended verbatim. `eq`,
  `is_null` and `is_not_null` are the ones that get qualified.

## 5a. Upserts (INSERT ... ON CONFLICT / ODKU)

zent supports three upsert modes on `CreateBuilder`:

| Mode | MySQL | PostgreSQL | SQLite |
|------|-------|------------|--------|
| `Save()` | `INSERT INTO` | `INSERT INTO ... RETURNING` | `INSERT INTO ... RETURNING` |
| `SaveOrUpdate()` | `INSERT ... ON DUPLICATE KEY UPDATE` | `INSERT ... ON CONFLICT (pk) DO UPDATE SET ...` | `INSERT OR REPLACE` |
| `SaveIgnore()` | `INSERT IGNORE INTO` | `INSERT ... ON CONFLICT DO NOTHING` | `INSERT OR IGNORE` |

**Business-key upsert** (e.g. `(key, app_id)` settings table):

```zig
var b = try client.setting.Create();
defer b.deinit();
_ = try b.setFieldValue("key", .{ .string = "site_name" });
_ = try b.setFieldValue("app_id", .{ .int = app_id });
_ = try b.setFieldValue("value", .{ .string = "zent" });
_ = try b.SaveOrUpdate();
```

`SaveOrUpdate` targets the primary key by default. For a business-key
conflict target (e.g. a `@unique` index on `(key, app_id)`), ensure the
schema marks the columns unique and the builder generates the correct
`ON CONFLICT ("key", "app_id")` clause (see Z2).

## 5b. SELECT / ORDER BY expressions (Z5)

`FROM_UNIXTIME`, Haversine distance, `CONCAT`, `UNIX_TIMESTAMP()` and friends
no longer require hand-written SQL strings. Build the SELECT list with
`sql.SelectExpr(expr, alias)` and order with `sql.OrderExprSql(expr, desc)`,
then execute through `driver.queryOwned`:

```zig
var s = try zent.sql.Select(alloc, dialect, &.{
    .{ .table = null, .name = "id" },
    zent.sql.SelectExpr("UNIX_TIMESTAMP(created_at)", "created_ts"),
});
defer s.deinit();
_ = s.from(zent.sql.Table("orders"));
_ = try s.where(zent.sql.EQ("app_id", .{ .int = app_id }));
_ = try s.orderBy(zent.sql.OrderExprSql("UNIX_TIMESTAMP(created_at)", true));
_ = s.limit(50);

const q = try s.takeQuery();
defer q.deinit();
var rows = try client.driver.queryOwned(q);
defer rows.deinit();
while (rows.next()) |row| {
    const ts_idx = row.columnIndex("created_ts") orelse continue;
    const created_ts = row.getInt(ts_idx) orelse 0;
    _ = created_ts;
}
```

- The expression is emitted **verbatim** — never interpolate user input.
  Bind values with `?` / `$N` placeholders via `where`, never string concat.
- The alias is quoted as an identifier (`AS "created_ts"`) on all dialects.
- `Row.columnIndex(name)` maps an alias to its index for DTO mapping; combine
  with `tryGetInt`/`tryGetText` (error on NULL) or `getInt`/`getText`
  (`null` on NULL).
- For one-value queries (scalar aggregates) keep using `Count()` /
  `CountBy(...)` when they fit; reach for `SelectExpr` when the projection
  itself is an expression.

## 5c. Complex UPDATE expressions (Z12)

Single-table column expressions are fluent — no raw SQL needed:

```zig
var u = client.stock.Update();
defer u.deinit();
_ = try u.setExprArgs("num", "GREATEST(num - ?, 0)", &.{.{ .int = delta }});
_ = try u.Where(.{preds.sku_idEQ(.{ .int = sku_id })});
const affected = try u.Save();
```

- `setExpr(field, "UPPER(name)")` — parameter-free expression.
- `setExprArgs(field, "expr with ?", args)` — placeholders bind in order
  (SET args before WHERE args).
- **`Update.Modify`** (ent-style): mutate the assembled `*sql.UpdateBuilder`
  after privacy / interceptor / audit columns; shrinking WHERE →
  `ModifyRemovedPredicates`. Useful when SET comes only from the callback.

```zig
_ = u.Modify(null, struct {
    fn modify(_: ?*anyopaque, b: *zent.sql.UpdateBuilder) anyerror!void {
        _ = try b.setExpr("name", "UPPER(name)");
    }
}.modify);
```

- **Multi-table UPDATE** via `Update.Modify` + `b.as("o")` + `b.join(…)`:
  MySQL emits `UPDATE t AS a JOIN … SET …`; PostgreSQL/SQLite emit
  `UPDATE t AS a SET … FROM …` (ON folded into WHERE; SQLite ≥ 3.33).
  Pass dotted SET names (`"o.status"`) uniformly — MySQL keeps the
  qualifier; PG/SQLite strip it in SET (PG rejects qualified SET targets).
  Joined neighbours are **not** auto-scoped — opt in with
  `zent.scope.appendUpdateForClient(…, .{ .alias = "c", .op = .update })`.
  Fully exotic shapes still use `driver.exec`.

```zig
_ = u.Modify(&client.customer, struct {
    fn modify(ctx: ?*anyopaque, b: *zent.sql.UpdateBuilder) anyerror!void {
        const customer = @as(*@TypeOf(client.customer), @ptrCast(@alignCast(ctx.?)));
        _ = b.as("o");
        _ = try b.join(.{
            .kind = .inner,
            .table = .{ .name = "customer", .alias = "c" },
            .on_columns = .{
                .left = "buyer_id", .left_qualifier = "o",
                .right = "id", .right_qualifier = "c",
            },
        });
        try zent.scope.appendUpdateForClient(infos, "customer", customer, b, .{ .alias = "c", .op = .update });
        _ = try b.set("o.status", .{ .string = "done" });
    }
}.modify);
```

## 5d. Interceptors (runtime query rewriting)

Interceptors observe and transparently rewrite a query *before* it runs —
the ent `Intercept` counterpart. Register once on the root client; every
`Query`/`Update`/`Delete`/`Create` (and `Bulk*` variant) from any entity
client runs the chain. The canonical use is multi-tenant row scoping:

```zig
var client = Client.makeClient(infos, allocator, drv.asDriver());
defer Client.DeinitClient(infos, &client); // frees the owned chain

var tenant: i64 = currentTenantId();
try Client.UseInterceptor(infos, &client, .{
    .ctx = &tenant,
    .intercept = struct {
        fn f(ctx: ?*anyopaque, view: *zent.runtime.intercept.QueryView) anyerror!void {
            const id: *i64 = @ptrCast(@alignCast(ctx.?));
            // Query/Update/Delete: WHERE tenant_id = ?.
            // Create: set tenant_id when the caller omitted it.
            try view.whereEq("tenant_id", .{ .int = id.* });
        }
    }.f,
});
```

- Division of labor: **privacy** answers allow/deny plus *static* row
  filters tied to a policy (`withContext`); **interceptors** rewrite or
  observe queries at runtime (tenant injection, soft-scope enforcement,
  query counters) and are registered once per client.
- `view.whereEq` validates the field against the entity schema —
  `error.UnknownField` surfaces as `error.InterceptFailed` on the query.
  **That includes an eager-loaded target**: a `WithEdge` load asks the target's
  own builder to render the predicate, so a schema where only some tables carry
  the tenant column needs the scoped form below, or the load fails rather than
  silently widening.
- Scope by table when the schema is heterogeneous — `view.table_name` is the
  physical name the operation targets:

  ```zig
  fn f(ctx: ?*anyopaque, view: *zent.runtime.intercept.QueryView) anyerror!void {
      const id: *i64 = @ptrCast(@alignCast(ctx.?));
      if (std.mem.indexOf(u8, view.table_name, "order") != null)
          try view.whereEq("tenant_id", .{ .int = id.* });
  }
  ```

  The `interceptor × eager-load` cells this covers (o2m / m2o / m2m, shared
  column names, the junction carrying the column, a target with no scoped column
  at all) are listed as a table at the top of
  `tests/integration/sqlite.zig`'s "an interceptor scopes the eager load by
  table" test.
- Interceptor errors abort the operation: the first error wins, and all
  errors collapse to `error.InterceptFailed` at the builder boundary
  (execution methods keep explicit error sets).
- `whereEq` is **deduped on the (column, value) pair**, never on the column
  alone: a query that already says `tenant_id = 1` does not get a second
  placeholder, while a caller predicate carrying a *different* value is kept.
  That asymmetry is deliberate — deduping by column would let a caller
  suppress the interceptor's own value, turning "add a predicate" into a
  tenant-scope bypass.
- Create / BulkInsert are intercepted differently, and the difference matters:
  `whereEq` **fills an omitted column** (if-missing). An explicit value on the
  builder wins. That makes create-time injection a *default filler*, not an
  enforcement point — a caller who sets `tenant_id` explicitly still writes
  that value. Use a privacy policy (`Deny`) for a write constraint the caller
  cannot override, and treat the interceptor's fill as convenience. Tables
  without the field still return `UnknownField` (swallow it in the interceptor
  when the column is optional across the graph).
- `beginTx` copies the chain pointer into the TxClient, so registered
  interceptors also apply inside transactions. Register before `beginTx`.
- Per-entity registration (without a root client): borrow a caller-owned
  chain via `entity_client.withInterceptors(&chain)`.

## 5e. Edge writes (associations)

Associations are maintained on the `Update` builder; the statements are
scoped to the rows the update's own `Where` matches.

```zig
var u = client.user.Update();
defer u.deinit();
_ = try u.Where(.{client.user.predicates.idEQ(.{ .int = uid })});

_ = try u.AddEdgeIDs("groups", &.{ g1, g2 });   // idempotent
_ = try u.RemoveEdgeIDs("groups", &.{g1});
_ = try u.ClearEdge("groups");                   // every matched source
_ = try u.Save();
```

Semantics per edge kind:

| Edge | `Add` | `Remove` | `Set` | `Clear` |
|---|---|---|---|---|
| M2M | insert junction rows | delete junction rows | — | delete all junctions |
| `To` o2m/o2o (FK in target) | — | — | detach old owner, attach `ids` | NULL the FK |
| `From` m2o/o2o (FK on this row) | — | — | write the FK column (at most one id) | NULL the FK |

- Wrong edge kind for the method is a **compile error** with the reason.
- `SetEdgeIDs` is replace-semantics and empty `ids` behaves like `ClearEdge`.
  For a `To` edge it requires the `Where` to match **exactly one** source row
  (the attach resolves the source id with a scalar subquery, so a multi-row
  match is rejected by the database instead of silently picking one).
- **A `From` edge is written differently, on purpose**: its FK is a column of
  the row you are updating, so `SetEdgeIDs`/`ClearEdge` put it in the UPDATE's
  own `SET` clause instead of emitting a second statement against the target
  table. One statement, one predicate, one transaction, and the
  interceptor/privacy scope covers it like any other column. It also means an
  association change needs no companion `setFieldValue` — the write *is* a SET
  field. At most one id is meaningful (`error.TooManyEdgeTargets` from the call
  otherwise); clearing needs a nullable FK, rejected at comptime by `ClearEdge`
  and at runtime by `SetEdgeIDs(…, &.{})` (`error.EdgeNotDetachable`).
- Detaching a `To` edge requires a nullable FK on the target; a `NOT NULL` FK is
  rejected at comptime.
- `To`/M2M edge writes run **after** the UPDATE body, so wrap both in
  `beginTx` when they must be atomic. A `From` edge write is part of the UPDATE
  itself and needs no such care.
- An edge-only update needs **no** companion field: with nothing to `SET`, the
  statement touches the matched rows with a primary-key self-assignment, so the
  hooks fire and `rows_affected` keeps meaning "rows the predicate matched".
  (Before v0.45 this emitted `UPDATE … WHERE …` and failed to prepare — which is
  why older code, and the tests, pair every edge call with a `setFieldValue`.)
- An update with neither a field nor an edge action is
  `error.NoFieldsToUpdate` rather than a driver syntax error.
- Prefer them over raw junction SQL: table and column names come from the
  schema, so quoting and placeholders follow the dialect.

### Connection health in the pool

Drivers expose a `dead` flag (`PostgresDriver` and `MySQLDriver` both), which the
pool consults when a connection is released: a connection that failed with
`ConnectionFailed` — a server restart, a `pg_terminate_backend`, an idle-timeout
kill — is closed instead of going back into `available`. PostgreSQL marks it
lazily from `PQstatus`, so the *failing* call sets it and the next borrower fails
fast; at most one request pays for a break.

**From an error to a status code.** `driver.classify(err)` answers the question
a handler actually has, so no handler has to enumerate the three error sets:

| Class | Errors | Answer |
|---|---|---|
| `.capacity` | `ConnectionFailed`, `PingFailed`, `PoolExhausted`, `PoolClosed`, `OutOfMemory`, `QueryTimeout` | 503, back off |
| `.transient` | `DeadlockDetected`, `SerializationFailure`, `LockTimeout`, `TxFailed`, `OptimisticLockConflict` | retry the same work |
| `.constraint` | `UniqueViolation`, `NotNullViolation`, `ForeignKeyViolation` | 409 / 400 |
| `.statement` | `ExecFailed`, `QueryFailed`, `ParamCountMismatch` | **500** (app SQL / schema drift — not 4xx) |
| `.client` | `NotFound` | 404 |
| `.bug` | `PrepareFailed`, `BindFailed`, `ProtocolError`, `DriverFailed`, and anything from outside this library | 500 |

A lost connection is `ConnectionFailed` (SQLSTATE class `08` except `08P01`, `57P01`–`57P04`, or `PQstatus` already bad) and classifies as `.capacity` / 503. `DriverFailed` stays `.bug`: it is the unclassified remainder, not a stand-in for a dropped socket (issue #12).

`driver.isRetryable(err)` is the narrower "would retrying help?" — the transient
and connection/pool classes, **not** `OutOfMemory`/`QueryTimeout`, where a retry
usually makes things worse.

**Seeing inside the pool.** `pool.stats()` takes the mutex and returns
`total` / `in_use` / `available` / `waiters` / `exhausted_total` / `closed` —
enough for a gauge plus a counter that says "the pool is too small, or the
database is gone". Size the pool against the server:
*instances × max_connections + reserved roles ≤ the server's `max_connections`.*

**Draining vs overloading vs a spent budget.** `error.PoolExhausted` means the
pool reached `max_connections` with everything lent out — a capacity signal, and
the one worth mapping to 503. A connection that could not be *opened* surfaces as
the driver's own error (`ConnectionFailed`, `PingFailed`), i.e. a configuration
or connectivity fault, which `driver.isRetryable` also classifies for you.
`error.PoolWaitTimeout` is the third case: the budget ran out while parking, so
the pool may well have capacity moments later — it is retryable, where
`PoolExhausted` with `max_wait_ms = 0` is not. `driver.classify` maps all three
for you. The give-up path logs a `warn` naming the reason, and `Metrics.onError`
gets the real error rather than a constant.

Whether that health check runs on *borrow* is a separate knob:
`health_check_on_borrow` pings the selected connection **outside** the pool mutex
— a borrow picks a candidate under the lock and pings it after unlocking, taking
the lock again only to close a connection that failed. Concurrent borrows
therefore do not queue behind each other's round trips. It is **on by default**.
`asDriver()` borrows per statement, so a request pays the ping once per
statement; hold a `Lease` for the request to pay it once.

**`health_check_interval_ms`**: when set (> 0) a connection whose last health check is younger than the interval skips the ping. Useful when a request holds a `Lease` (one borrow per request → one extra round trip otherwise). `0` (default option value) keeps the ping-every-borrow behavior; `productionRecommended()` sets `5_000` (5s), so a Lease request reuses a recently checked connection without an extra round trip — overlay `health_check_interval_ms = 0` to restore ping-every-borrow, or `health_check_on_borrow = false` to disable checking entirely. `ConnPool.stats()` exposes `ping_total` and `last_health_check_age_ms` to verify the interval is suppressing pings.


### `rows_affected` is not portable

MySQL reports **changed** rows; SQLite and PostgreSQL report **matched** rows.
A no-op `UPDATE` (all values already equal) therefore returns `0` on MySQL and
`1` on the others. Never write `if (affected == 0) return error.NotFound` —
use an explicit `SELECT`/`Count()` or check a genuinely changing column.

This is the trap `crud.update` used to fall into: it returned `affected > 0`, so
an idempotent PUT that wrote the values back unchanged answered `false` on MySQL
and the caller turned that into a 404. Since v0.64.0 `crud.update` and
`crud_helpers.update` re-check existence on the `0` path instead of trusting the
count — `false` now means "no such row" on all three dialects, and
`crud_helpers.updateWithVersion` was always the shape to copy.

### "0 rows" and "no count" are different answers

`rows_affected` is a `usize`, which cannot express *unknown*, so since v0.63.0
there is a second field:

```zig
if (res.rows_affected_known and res.rows_affected == 0) {
    // the statement really matched nothing
}
```

**Read the flag before the count.** Without it, a driver that never obtained a
count answers `0`, and `if (affected == 0) return error.NotFound` — or the
optimistic-lock check — reads "I don't know" as "nothing matched".

Which statements report a count is not uniform, and the differences are real
rather than smoothed over:

| Statement | SQLite | PostgreSQL | MySQL |
|---|---|---|---|
| `INSERT`/`UPDATE`/`DELETE` | known | known | known |
| `SELECT` through `exec` | **unknown** | known (rows returned) | known (unprepared) / **unknown** (prepared) |
| DDL, `BEGIN`/`COMMIT`, `SET` | **unknown** | **unknown** | known (`0`) |

SQLite has no count for anything but DML — `sqlite3_changes` is the *previous*
DML's number, which is why it is no longer handed back for a `SELECT`, a
`PRAGMA` or a DDL statement. PostgreSQL publishes no count for a command that
returns no `PQcmdTuples` tag. MySQL reports a genuine `0` for DDL, and its
prepared path never drains the result set, so it cannot count a parameterised
`SELECT`.

In-tree, the three optimistic-lock checks and `DeleteBuilder.Restore` read the
flag. `UPDATE`/`DELETE` counts are known on all three dialects, so that changed
nothing — it is there for the driver that one day cannot count.

## 5f. Connection pool

`ConnPool(D)` wraps any driver implementing `asDriver()` + `close()` and
exposes the same `driver.Driver`, so pooled and direct drivers are
interchangeable.

**Non-blocking vs production.** The default `max_wait_ms = 0` is fail-fast
(low-latency CLIs, tests): saturation returns `error.PoolExhausted` immediately
and the pool WARNs with a hint to set `max_wait_ms`. Request-serving apps almost
always want a short queue instead — start from
`ConnPool(D).Options.productionRecommended()` and overlay `connect` / size:

```zig
var opts = ConnPool(SQLiteDriver).Options.productionRecommended();
opts.connect = openFn;
opts.slow_query_threshold_ms = 200;
opts.metrics = bridge.metrics(ConnPool(SQLiteDriver).Metrics); // optional
var pool = try ConnPool(SQLiteDriver).init(allocator, opts);
defer pool.deinit();
const drv = pool.asDriver();
```

`productionRecommended` sets `max_wait_ms = 2_000`, `health_check_on_borrow =
true`, `health_check_interval_ms = 5_000`, `min_connections = 4`,
`max_connections = 16`, idle/lifetime caps. Size
`max_connections` so `instances × max_connections` fits the server; for a write
half-pool pattern (zim) use something like `min(max_conns/2, 16)` and keep
`max_wait_ms` non-zero. Field overlays from env belong in the app — see
**Consumer env 约定** below; `Options.with(.{ .max_connections = n })` is the
pure-value helper when you prefer not to mutate a local `opts`.

**Consumer env 约定 (interop with zmodu APP_CONFIG).** zent does **not** read
the environment. Mapping env → `ConnPool.Options` / DSNs is the application's
job (zmodu: `loadZentPool` / `ZENT_POOL_PRESET=production` →
`productionRecommended()`). Keep these key names so zent / zmodu / zim do not
invent a third dialect:

| Kind | Keys |
|---|---|
| Shared SQL surface (with sqlx) | `DB_DRIVER`, `DB_HOST`, `DB_PORT`, `DB_USER`, `DB_PASS` / `DB_PASSWORD`, `DB_NAME` / `DB_DATABASE`; PostgreSQL also `DB_POSTGRES_CONNINFO` or `DATABASE_URL` (libpq `PG*` remain accepted aliases) |
| Pool sizing / behaviour | `ZENT_POOL_MIN`, `ZENT_POOL_MAX`, `ZENT_POOL_MAX_WAIT_MS`, `ZENT_POOL_MAX_IDLE_SECS`, `ZENT_POOL_MAX_LIFETIME_SECS`, `ZENT_POOL_HEALTH_CHECK_ON_BORROW`, `ZENT_POOL_PRESET=production` |
| Read replica | `PG_REPLICA_DSN` (integration tests / libpq conninfo) or `DB_REPLICA_URL` (URI form) — same standby, two spellings |

Cross-repo: [zmodu `docs/guide/APP_CONFIG.md`](https://github.com/chy3xyz/zmodu/blob/master/docs/guide/APP_CONFIG.md) §1.1–1.2.

**Pool size is not hot-reloadable.** `init` calls `ensureTotalCapacity` for
`max_connections` and warms `min_connections` once. Changing those fields (or
swapping `connect` / `connectCtx`) on a live `ConnPool` is **not** a supported
resize — restart the process (or build a new pool and drain the old one).
Timeouts and app-level feature flags can still move without touching the pool.
A future dynamic-grow feature would be a separate issue; do not treat silent
field writes as that feature.

**Concurrency acceptance (#6).** `zig build benchmark` includes
`pool/concurrent_wait_30x12` (30 workers, 12 slots, `max_wait_ms=2000` → **0**
`PoolExhausted`, prints max/p99 wait) and `pool/concurrent_noblock_cliff`
(same shape with `max_wait_ms=0` while every slot is held → expects
`PoolExhausted`). The wait case fails the suite if any borrow exhausts.

**Prometheus bridge.** `zent.sql_pool_metrics.Bridge` accumulates borrow-wait
histograms, borrow-hold histograms, error counters and slow-query durations via
`Options.metrics`, and
`bridge.writePrometheus(writer, "write", pool.stats())` emits
`zent_pool_in_use` / `available` / `waiters` / `oldest_borrow_ms` /
`exhausted_total` / `borrow_wait_ms_*` / `borrow_hold_ms_*`, plus `zent_pool_ping_total`,
`zent_pool_last_health_check_age_ms` (when a check has run),
`zent_pool_prepare_total` / `prepare_hit_total` / `prepare_miss_total` /
`prepare_oversized_total` / `statement_uncached_total` /
`statement_evict_total{reason="capacity"|"invalidation"}` from the pooled
prepared-statement cache, and `zent_slow_query_total` / `zent_slow_query_ms_*`
from `onSlowQuery` (set `slow_query_threshold_ms` to enable; it fires for
statements issued through `pool.asDriver()`, `Lease.asDriver()` and pooled
transactions/savepoints). `zent_pool_borrow_hold_ms_*`
comes from `Metrics.onBorrowHold` and measures how long a connection was held
from borrow to release (statement-scoped borrows show sub-millisecond holds; a
long tail points at a `Lease` held across slow work or leaked). Compatible with zmodu
`PrometheusMetrics` (serve the text, or copy into the registry). Distinguish
`PoolExhausted` vs `PoolWaitTimeout` vs other via
`zent_pool_error_total{kind=…}`. For a `ReadWritePool` / `PoolSet` member use
`writePrometheusLabeled` with `Labels{ .pool, .role, .replica, .shard }` so
slow replicas and shards show up as separate series. The cache counters are
summed across connections still open in the pool (`pool.stats()`), so they
reflect what the current connections have reused.

**Per-request query accounting.** Attach a `sql_driver.QueryStats` to any
builder with `withStats(&stats)` (or call `leaseCtx(&ctx)` / `beginTxCtx(&ctx)`
with `ctx.stats = &stats`). `queries`, `execs`, `query_us`, `wait_us` and
`tx_begin` / `tx_commit` / `tx_rollback` update in place while the request runs;
read `stats.statementCount()` at the end to emit `zent_queries_per_request` or
`zent_query_duration_seconds`, and `stats.wait_us` to separate pool wait from
database time. This is how you see "one request issued N SQL statements"
without instrumenting every builder or re-parsing logs.

**Paginated lists.** `QueryBuilder.paged(page, page_size)` uses a single
`SELECT … COUNT(*) OVER() AS __zent_total … LIMIT ? OFFSET ?` for eligible
single-table queries (no join/aggregate/group/distinct/having/modify/row lock),
returning
`PagedResult{ items, total }` from one round trip. Shapes that cannot share the
row set, and an empty page past the first, fall back to `Count()` for the exact
total. Window functions require PostgreSQL, SQLite >= 3.25 or MySQL >= 8.0 /
MariaDB >= 10.2.

```zig
var pool = try ConnPool(SQLiteDriver).init(allocator, .{
    .connect = openFn,
    .min_connections = 4,
    .max_connections = 16,
    .max_wait_ms = 2_000,          // queue instead of failing instantly
    .max_idle_secs = 300,
    .max_lifetime_secs = 3_600,
    .health_check_on_borrow = true,
    .slow_query_threshold_ms = 200,
    .metrics = metrics,
});
defer pool.deinit();
const drv = pool.asDriver();
```

- **`max_wait_ms`** is a **hard ceiling** on how long one `borrow` may wait when
  every connection is checked out: the caller parks on the pool condition and is
  woken by a `release`. `0` (the default) keeps the non-blocking behaviour —
  immediate `error.PoolExhausted` (and a WARN naming the non-blocking default).
  Expiry reports `error.PoolWaitTimeout`.
  Fairness is best-effort: later arrivals defer to older tickets, but there is
  no wake-up forwarding, so do not rely on strict FIFO.
- **A request deadline can shorten the wait, never lengthen it.** Use
  `borrowWithTimeout(ms)`, `borrowCtx(&ctx)` or `borrowWithBudget(ms, &ctx)`
  when the caller has its own budget: the effective wait is
  `min(requested, max_wait_ms)`, so the pool's ceiling still applies. A statement
  or transaction deadline covers the wait for a connection as well as the run —
  `execCtx`/`queryCtx` merge the context before borrowing, and `beginTxCtx` does
  the same for transactions (drivers without that hook fall back to `beginTx`).
- **`health_check_on_borrow` pings outside the pool mutex** — a borrow selects a
  candidate under the lock and pings it after unlocking, re-taking the lock only
  to close a connection that failed. Concurrent borrows do not serialise behind
  each other's round trips. **On by default** (`Options.health_check_on_borrow =
  true`, and `productionRecommended()` keeps it on); set `false` explicitly to
  skip the round trip on a fast local server where the ping costs more than the
  tail latency it saves. `asDriver()` borrows per statement, so prefer
  `pool.lease()` for a request that issues several statements: one ping, one
  connection, and the statement cache stays warm until `Lease.release`.
- **Pooled connections attach the prepared-statement cache by default**
  (`Options.statement_cache = true`). Direct `Driver.open` is still opt-in.
  Set `statement_cache = false` to keep the old per-connection default.
- **Released connections reset session state by default**
  (`Options.reset_session_on_release = true`): leftover temp tables, session
  GUCs / user variables, advisory locks and timeouts do not leak to the next
  borrower. A reset that fails drops the connection. The round trip is
  skipped when the borrower issued no statement (`session_dirty` stays
  false after a ping-only borrow). PostgreSQL resets with `RESET ALL`
  (not `DISCARD ALL`, which refuses to run in a multi-statement round trip)
  and evicts cached named statements on release by default, because they
  bind relation OIDs to the previous borrower's `search_path` / temp
  objects; the eviction is folded into the same cleanup round trip via
  `DEALLOCATE ALL`. Set
  `Options.preserve_prepared_on_reset = true` if pooled borrowers never
  change `search_path`/`ROLE` or use TEMP objects / DDL, so prepared
  statements survive release and repeated short transactions skip
  re-prepare. SQLite keeps its cache across the reset; MySQL
  `mysql_reset_connection` drops prepared statements, so that connection's
  cache is evicted on release — hold a `Lease` across the request if MySQL
  cache hits between statements matter.
- **Metrics callbacks run outside the mutex** and may re-enter the pool.
- **`deinit` requires quiescence**: no thread may be inside
  `borrow`/`release`/`asDriver`, *including threads parked waiting for a
  connection*. `deinit` destroys the mutex and the pool's `Io` immediately
  after dropping the mutex, so interrupting a parked borrower is undefined.
  Drain your workload first (or stop accepting requests) before you deinit.
- The pool does not run a background reaper: call `reapIdleConnections` /
  `pingIdleConnections` / `ensureMinConnections` from your own timer if you
  need them. Each `pingIdleConnections` call is **one pass** over the idle
  set (budgeted to the `available` length at entry — v0.99.2); do not expect
  it to loop until the pool is empty. `reapIdleConnections` keeps
  `min_connections` as a floor (issue #10) — only connections *above* the
  floor are eligible. Call `ensureMinConnections` after a failed-ping /
  lifetime eviction path if you want the floor refilled without waiting for
  the next cold borrow.
- Each connection gets the driver's fixed session setup
  (`client_encoding` on PostgreSQL, `utf8mb4` on MySQL), and a pooled
  release resets session state (see above). There is still no per-connection
  init hook, so session variables such as `SET app.tenant_id` for
  row-level security have to be issued by the caller on a borrowed
  connection — and they will not survive `release` unless
  `reset_session_on_release = false`.

### Read / write pools and string sharding

**Read replicas (`ReadWritePool`).** Explicit roles only — fluent CRUD is not
auto-routed (privacy / interceptors / transactions stay on one driver). After a
write call `noteWrite()` (or use `readYourWrites()` for that request):

```zig
var rw = try zent.sql_read_write_pool.ReadWritePool(Pg).init(allocator, &primary, &.{&replica}, .{
    .sticky_ms = 1_000,
    .lsn_wait_ms = 200, // 0 keeps sticky-only; PG waits on WAL LSN, MySQL on GTID
    .on_replica_error = .fallback_primary, // or .fail / .retry_other_replica
    .circuit_failures = 3,
    .circuit_cooldown_ms = 5_000,
});
defer rw.deinit();
const write_drv = rw.write();
rw.noteWrite();
const read_drv = try rw.read(); // primary while sticky; skips open circuits
```

`on_replica_error`: `.fallback_primary` (default) serves primary when every
replica is tripped; `.fail` returns `error.ReplicaUnavailable` (map to 503);
`.retry_other_replica` walks peers first and fails only when none remain.
Call `noteReplicaFailure(i)` / `noteReplicaSuccess(i)` from your request path
(or `probeReplicas()` on a timer). Sticky and `readYourWrites()` always hit
primary — they do not consult the circuit. Set `lsn_wait_ms` to wait until
the replica has applied the primary's WAL LSN (PostgreSQL) or GTID set
(MySQL) recorded by `noteWrite`; a wait that expires follows
`on_replica_error`. SQLite ignores the wait.

**Local PG primary + replica.** `compose.yaml` starts `postgres` (host **5434**)
and `postgres-replica` (**5433**). Primary is remapped off `:5432` so a local
Homebrew `postgres` cannot silently absorb `PG_DSN` while the standby streams
from the compose primary. After `docker compose up -d`:

```bash
PG_DSN="host=127.0.0.1 port=5434 dbname=zent_test user=postgres password=postgres" \
PG_REPLICA_DSN="host=127.0.0.1 port=5433 dbname=zent_test user=postgres password=postgres" \
zig build test-integration
```

`tests/integration/read_write_pool.zig` skips when the standby is absent (the
plain `test` / `integration-db` jobs stay green without one). The CI job
`integration-rw` brings compose primary+replica up and sets `PG_DSN` /
`PG_REPLICA_DSN` so those cases actually run. Live-stop failover: start the
standby, then `PG_REPLICA_DOWN=1 zig build test-integration` (the case runs
`docker compose stop postgres-replica` and asserts `probeReplicas` +
`fallback_primary`). If the primary volume predates the replication init
script: `docker compose down -v && docker compose up -d`.

**String keys (`StringShardRouter` + `PoolSet`).** For conversation / user ids:

```zig
var keys = try zent.shard.StringShardRouter.init(allocator, 4);
defer keys.deinit();
try keys.assign("si_a_b", 0);
var set = try zent.shard.PoolSet(Pg).init(allocator, 4, &.{ &p0, &p1, &p2, &p3 }, .{
    .circuit_failures = 3,
    .circuit_cooldown_ms = 5_000,
});
defer set.deinit();
const drv = try set.driverForKey(&keys, "sg_42"); // hash fallback; ShardUnavailable if tripped
```

Empty keys are refused (`EmptyShardKey`). A tripped shard returns
`error.ShardUnavailable` — there is **no** cross-shard fallback (wrong data).
Replace the pool under `at(i)` and `noteShardSuccess(i)` when it recovers;
`probeShards()` pings every member. Rebalance with `keys.move`; zent does not
move rows — dual-write / backfill stays in the app (issue #5). The i64
`ShardRouter` / `ShardSet` path is unchanged; use `poolForTenantChecked` /
`driverForTenant` when a dead shard must surface 503.

## 5g. Eager loading (`WithEdge`)

```zig
var q = client.owner.Query();
defer q.deinit();
_ = try q.WithEdge("items.notes");
const owners = try q.All();
```

- **One query per level**, not per parent. `items.notes` costs three
  statements (owners, items, notes) regardless of how many owners match;
  nested levels are gathered into a single batch rather than recursed per
  parent.
- **Parents over the parameter limit are chunked**: an eager load spanning more
  than 500 parent rows splits its `IN` list into several statements.
- **The target's read contract is applied inside the neighbour `WHERE`** —
  soft-delete filtering, privacy policy/row filters and the interceptor chain —
  before any per-parent `LIMIT` ranking, so a filtered row cannot consume a
  per-parent limit slot. `WithTrashed()` includes soft-deleted targets too.
- `QueryEdge` / `queryTargets(ById)` apply **the same contract**: they route
  through `codegen.query.appendTargetScopePreds`, the one implementation the
  eager loader uses, so an edge read is scoped identically whether you take it
  inside a builder or outside one. `QueryEdge` forwards the client's own
  `privacy_ctx`/`interceptors` and needs no extra arguments; a target carrying
  a policy denies the traversal (`error.PrivacyDenied`) unless the client has a
  context.
- `queryTargetsUnscoped` / `queryTargetsByValueUnscoped` are the deliberate
  escape hatch: soft-delete only, no policy, no interceptor. They return a
  foreign tenant's row if you hand them that tenant's parent id, so treat a
  call site as an audited decision that the ids were scoped elsewhere.

### `joinEdge` vs `WithEdge` — pick by shape

Building from v0.88.0, `QueryBuilder.joinEdge(edge, kind, opts)` puts a
controlled JOIN in the statement itself. Both APIs apply the full read
contract (soft delete → privacy → interceptor) to the target; they differ in
what they can express:

| | `WithEdge` / `WithEdgeOptions` | `joinEdge` (v1) |
|---|---|---|
| Round trips | two (main query + one batch query per edge) | one |
| Admitted edges | all (o2m / m2m / m2o, nested `a.b` paths) | only edges whose FK lives in this table (m2o / o2o-`From`) |
| `.inner` | EXISTS filter; the target loads afterwards | real `INNER JOIN`: filters **and** materialises in place |
| `.left` | no filter; the edge slice may be null | `LEFT JOIN`: same rows, target may be null |
| `Limit` / `Offset` / `Cursor` | `limit_mode` decides whether the page applies before or after the edge filter | unchanged — an admitted edge matches at most one row, so the page never multiplies |
| Target columns | a separate result set, `to_columns` explicit | inlined as `<alias>__<column>` aliases, scanned into the eager edge field |
| Reads as | `row.edges.customer` (after the load) | the same field, filled by the single statement |

So: a **display lookup** (order → customer, product → brand) is one
`joinEdge(..., .inner, .{})` away and saves a round trip; a **to-many load**
(o2m, m2m) or a nested path stays `WithEdge`. Left-joining a lookup keeps the
outer row when the target is missing (`row.edges.customer == null`), which is
what `WithEdgeOptions(..., .{ .join = .left })` cannot express as inline
columns.

Two rules worth knowing before adopting it:

- **The target's scope goes into `ON` for a left join, `WHERE` for an inner
  one.** A left join with the target's soft-delete predicate in `WHERE` would
  silently become an inner join; the builder places it correctly, and that is
  the one place this path deliberately deviates from the other
  `appendQualifiedPred` call sites.
- **`select` is a whitelist of *target* field names, and the primary key is
  always projected** even when you leave it out — the loader needs it to tell
  "no match" from a match. `alias` defaults to the edge name, which is also
  how a self-join stays unambiguous.

`joinEdge` + `GroupBy` + `Aggregate` + `Scan` is the join-filter report path;
without `Aggregate`, `joinEdge`+`GroupBy` answers `error.JoinWithGroupBy`.
`right`/`full` joins, o2m/m2m projection joins and cross-graph joins stay out
of joinEdge scope — see
`docs/superpowers/specs/2026-10-09-controlled-join-design.md`.

## 5h. Nullability: schema vs database

zent's DDL says `NOT NULL` unless a field is `Optional()`/`Nillable()`, and the
scanners fail a non-optional field on NULL with `error.TypeMismatch`. A database
that predates the schema — a ported PHP app, a hand-managed DDL — can disagree,
and the disagreement is silent until a read hits a NULL.

`migrateSchema` reports it (one summary line at `warn`, per-column detail at
`debug`), because that is the moment the two are known to meet. The full list is
one call:

```zig
const drifts = try zent.sql_schema.checkNullability(allocator, client.driver, infos);
defer zent.sql_schema.freeNullabilityDrift(allocator, drifts);
for (drifts) |d| {
    if (d.breaksReads()) // database allows NULL, schema does not
        std.log.err("{s}.{s}", .{ d.table, d.column });
}
```

`d.breaksReads()` is the direction that hurts: the database allows NULL where
the schema declares a non-optional field, so rows already in the table fail to
scan. The other direction (schema optional, database NOT NULL) rejects a NULL
insert instead.

When a scan does fail, the message names the table and the column — the
diagnosis runs on the failure path only, so a successful read pays nothing:

```
zent: table 'xdaofood_order' column 'remark' is NULL, but field 'remark'
      ([]const u8) is not optional — the database allows NULL where the schema
      does not; make the field Optional()/Nillable(), or fix the column
```

### What `migrateSchema` does **not** do

It converges the database towards the schema, and it stops short of anything
that needs a data decision. Knowing the list is the difference between "the
migration ran, so the shape is right" and being surprised later:

| Not done | Consequence | What to do |
|---|---|---|
| An added column is **`NOT NULL` only with `allow_nullability_change`** (the default emits the type and any `DEFAULT`, and the code comment says why: SQLite rejects `NOT NULL` without a default) | by default `migrateSchema` **creates** the drift `checkNullability` then reports — an "optional" column where the schema says otherwise | turn on `allow_nullability_change` (below), or backfill and `ALTER COLUMN … SET NOT NULL` yourself, or make the field `Optional()` |
| An existing column's nullability is changed **only with `allow_nullability_change`** (and only on PostgreSQL) | the database keeps whatever it had, silently | see `checkSchema`/`assertSchema` above |
| **Unique** on an added column is not emitted (SQLite cannot, and the `CREATE TABLE` path carries it for PG/MySQL) | an old table gains the column without the constraint | add the constraint in a real migration |
| **Foreign keys** exist only in `CREATE TABLE`; `ALTER` never adds one | old tables stay unconstrained | same |
| A **changed `view_sql`**: on SQLite it still never takes effect (`CREATE VIEW IF NOT EXISTS` leaves an existing name alone) | the definition you upgraded to is not the one in the database | `DROP VIEW` then re-run, or version the view name |
| A **changed index definition is reported but not repaired** — `ExistingIndex.columns` now carries the key list, but `migrateSchema` still only asks whether the name exists | a declared index the database holds under the same name with different columns stays as it is | drop and recreate it by hand; `checkSchema` names the difference |

#### What `checkSchema` covers, and what it does not

Everything the schema declares, against what `checkSchema` compares:

| Schema declares | Reported as | When |
|---|---|---|
| a table | `missing_table` | always |
| a column | `missing_column` / `extra_column` | always |
| a column's type | `type_mismatch` | always (text-normalized) |
| a column's nullability | `nullability` | always |
| an index (by name) and its key list | `index_columns` | only when the database's key list is readable |
| an index's uniqueness | `index_uniqueness` | always |
| a view | `missing_view` | always — any relation of that name, view or table |
| an M2M junction table (implicit) | `missing_junction_table`, plus `missing_column` / `junction_pair_uniqueness` / `missing_foreign_key` for a **present** one | existence always; the shape is compared against `junctionTableForEdge` when the relation is there. Only `.m2m` edges without `Through` need one |
| a junction name that is also a **declared entity's table** | `junction_name_collision` — reported *instead of* the shape questions, which are its consequences | always; asked before the relation is read, because it is a fact about the schema rather than the database |
| a field's `Unique()` | `unique_constraint` | unless a unique index forces that column alone, or a *unique* unreadable index makes it undecidable |
| a foreign key | `missing_foreign_key` | by shape; `ON DELETE`/`ON UPDATE` not compared |

**Not covered at all** — do not read a green `assertSchema` as "the shape is
right":

| Not covered | Consequence |
|---|---|
| a present junction table's column **types**, its `NOT NULL`, and any **extra** column it carries | the two columns the relation query names, the pair's key and the two foreign keys *are* compared; a wider type or an extra column is not drift |
| **view definitions** | a changed `view_sql` is not reported — the database stores a canonical rewrite (PostgreSQL) or its own normalization, so comparing would fire on every database |
| a declared index **missing** from the database | only indexes present under both are compared; a missing one is a performance matter, never reported |
| the primary key's shape | columns, order and name are not compared |
| `ON DELETE` / `ON UPDATE` | an FK can point at the right place with the wrong action |
| a constraint the database has and the schema does not | deliberately ignored — it only rejects writes the schema never promised |
| `DEFAULT`, `CHECK`, charset, collation | never compared |

Two more things worth knowing:

- **`missing_view`, `missing_junction_table`, `junction_name_collision` and a
  junction's missing column are read-breaking**, unlike every index and
  constraint kind: a
  missing view or junction table makes the read fail outright (and a junction
  whose name an entity's table took has the relation query read that table's
  columns), so `read_breaking_only` blocks a deploy on them exactly as it does
  for a missing table — while `.junction_pair_uniqueness` does **not** (whether the pair is
  keyed affects writes, not reads).
- **A colliding junction name is reported, never repaired**, because only one of
  the two names can exist: `checkSchema` names both surfaces, and
  `migrateSchema` says the same thing at `warn` while it plans the junction's
  `CREATE TABLE IF NOT EXISTS` (the dry run included). Renaming is the caller's
  decision.
- **`unique_constraint` and `missing_foreign_key` are reports, not repairs.**
  `migrateSchema` still does not add either with `ALTER TABLE … ADD CONSTRAINT`;
  non-destructiveness is deliberate.
- **On SQLite, the pragma is what enforces an FK, and the driver turns it on.**
  SQLite ships `PRAGMA foreign_keys = OFF`, so a `FOREIGN KEY` clause is only
  worth what the connection carrying it is worth — and the pragma is **per
  connection**. `SQLiteDriver.open` / `openWithOptions` issue it on every handle
  they return and verify the read-back, so under this library an FK in the DDL
  is enforced, on pooled connections too. Two things still hold: `checkSchema`
  compares the **DDL shape** and cannot see the switch, so `missing_foreign_key`
  means "the constraint is not declared" and a *clean* result means "it is
  declared" (enforcement is the driver's default, not something the check can
  observe); and a connection you open yourself — a raw `sqlite3_open`, or a
  `SQLiteDriver{ … }` literal around your own handle — enforces nothing until
  you call `SQLiteDriver.enforceForeignKeys` on it. `openWithOptions(…, .{
  .enforce_foreign_keys = false })` is the supported way to keep a database that
  already holds dangling references writable, and it means exactly that:
  references are no longer checked.

Everything in that table is also what `checkSchema` reports, which is the point:
the migration path is not a substitute for the check.

#### Index drift: reported only when it can be read reliably

`ExistingIndex.columns` carries the ordered key columns from all three dialects
(MySQL `information_schema.statistics`, PostgreSQL `pg_index` + `pg_attribute`,
SQLite `PRAGMA index_info`), so a declared index that the database holds under
the same name with a different key list is reported as
`SchemaDrift.Kind.index_columns` with a detail like
`schema wants (a, b), database has (a)`.

The comparison **errs towards silence**, on purpose. A false drift blocks a
deploy; a missed one is a warning nobody reads. So it is skipped rather than
guessed whenever the database's key list cannot be read reliably:

| Skipped | Why |
|---|---|
| expression keys (`lower(email)`, PG attnum 0) | the key is not a column, so "the columns differ" is not a statement about this index |
| prefix keys (`KEY (c(10))`, MySQL `sub_part`) | the key covers part of the column — its name reads as a match for a full-column index, so this is the case where a naive column comparison lies |
| partial indexes (`WHERE …`) | same key list, different coverage — not comparable by name+columns |
| non-btree access methods (`USING gin`/`hash`/…) | column order and meaning do not map onto the schema's list |
| `indisvalid = false` | a half-built index is not a definition to compare against |
| `INCLUDE` columns, key-count mismatch, empty key list | the introspection would be comparing different things |
| a *unique* index on a junction's pair whose key list cannot be read | the pair question has no answer, so `.junction_pair_uniqueness` stays silent (same rule as `unique_constraint`) |

Two consequences worth knowing:

- **`breaksReads()` is `false` for `index_columns`.** An index cannot break a
  read, only slow it down, so `DriftStrictness.read_breaking_only` — the mode
  that gates a deploy — never fails on it. Only `.any` does.
- **`migrateSchema` does not repair it.** Non-destructiveness is deliberate: it
  creates missing indexes and leaves differing ones alone. The report is the
  deliverable; the `DROP INDEX` + `CREATE INDEX` is yours.

#### Index uniqueness: the drift that lets duplicate rows in

`SchemaDrift.Kind.index_uniqueness` is a **separate kind** from `index_columns`,
and the split is deliberate. An index the schema declares `Unique()` that the
database holds *without* `UNIQUE` means the application believes the constraint
is enforced while duplicates land — so unlike a key list, this is always
reported, in both directions:

```
schema declares UNIQUE, database index is not unique     <- the dangerous one
schema declares a non-unique index, database index is UNIQUE
```

The reason it is not folded into `index_columns`: uniqueness is a plain boolean
in every catalog that has it (MySQL `statistics.non_unique`, PostgreSQL
`pg_index.indisunique`, SQLite `PRAGMA index_list`), so it is *always* readable —
while a key list is skipped whenever it cannot be read reliably. Folding them
together would either silence uniqueness drift precisely for indexes with
expression/prefix/partial keys, or produce a key-list verdict that was never
established. `breaksReads()` is `false` for both (a wrong uniqueness breaks
*writes*, not reads), so `read_breaking_only` does not fail on this either — it
is a report, and `.any` is the mode that gates on it.

One gap to know about: a **field-level** `.Unique()` on a column the table does
not yet have is an inline column constraint, not a named index, so an existing
table gaining it gets a plain column and **neither** drift kind can see it
(there is no index by that name on either side). Add such a constraint in a real
migration.

#### Refusing cross-graph edges (`reject_cross_graph_edges`)

A migration that is handed a partial `infos` slice (chunked / per-database)
warns and omits the foreign key it cannot name — see UPGRADING §13.9. When
every edge target is expected in the same slice and a silent omit would be a
deploy bug, turn the refuse on:

```zig
try zent.sql_schema.migrateSchemaWithOptions(alloc, drv.asDriver(), infos, .{
    .reject_cross_graph_edges = true, // error.CrossGraphEdge after the warning
});
```

Default stays `false`. Dry-run shares the check. `createAllTables` does not
take `MigrateOptions` and stays warn-only.

#### Converging nullability (`allow_nullability_change`)

The first two rows of that table are the drift a long-lived deployment can never
get out of on its own. `MigrateOptions.allow_nullability_change` (default
`false`) adds both halves of the fix:

```zig
try zent.sql_schema.migrateSchemaWithOptions(alloc, drv.asDriver(), infos, .{
    .allow_nullability_change = true,   // opt-in: SET NOT NULL may hit live data
    .check_nullability = true,          // report whatever is still left
});
```

- An **added** column the schema declares `NOT NULL` is emitted
  `NOT NULL DEFAULT …`, using the field's own default or the audit-timestamp
  one. A non-optional field with **neither** fails the migration with
  `error.NotNullNeedsDefault` — the value that backfills the rows already in the
  table is your decision, not this layer's, and guessing it silently is how you
  end up with a column full of zeros. The whole batch rolls back.
- An **existing** column whose nullability differs is altered: `SET NOT NULL` /
  `DROP NOT NULL` on **PostgreSQL**.

Dialect differences are not smoothed over, because each one is a real
constraint rather than an implementation gap:

| Dialect | Added `NOT NULL` column | Existing column nullability |
|---|---|---|
| PostgreSQL | yes, with the backfill `DEFAULT` | `SET`/`DROP NOT NULL` |
| SQLite | yes, with the backfill `DEFAULT` | **not possible** — no `ALTER COLUMN`; `check_nullability` reports it |
| MySQL | yes, with the backfill `DEFAULT` | **fails closed** with `error.MySQLNullabilityChangeUnsafe` |

The MySQL refusal is deliberate. `MODIFY COLUMN` replaces the entire column
definition, and this layer does not introspect enough to reproduce one: it reads
`column_default` (then drops it — `ExistingColumn` keeps only name, type and
nullability) and nothing at all of `EXTRA` (`AUTO_INCREMENT`,
`ON UPDATE CURRENT_TIMESTAMP`), charset, collation, comment, or generated-column
expressions. A rewrite would silently drop every one of those, which is the same
reason `MySQLTypeChangeUnsafe` already fails closed for type changes. Widening
it means introspecting those attributes first.

For the same reason, and covering everything a schema can drift on rather than
just NULL:

```zig
const drifts = try zent.sql_schema.checkSchema(alloc, drv.asDriver(), infos);
defer zent.sql_schema.freeSchemaDrift(alloc, drifts);
for (drifts) |d| if (d.breaksReads()) std.log.err("{s}.{s}: {s}", .{ d.table, d.column, @tagName(d.kind) });
// or, as a gate:
try zent.sql_schema.assertSchema(alloc, drv.asDriver(), infos, .read_breaking_only);
```

`breaksReads()` is true for a missing table or column and for a column the
database made nullable under a non-optional field — the drifts that fail reads.
Type differences and extra columns are reported but do not fail a gate.

If your DDL is a set of `.sql` files and you never call `migrateSchema`, the
automatic report never runs. Call the check yourself, as a gate:

```zig
// Fails with error.NullabilityDrift; the detail goes to the log as well.
try zent.sql_schema.assertNullability(alloc, drv.asDriver(), infos, .read_breaking_only);
```

`.read_breaking_only` refuses only the direction that breaks reads;
`.any` refuses every difference (a schema-optional column that the database
declares NOT NULL fails a NULL *insert* loudly, so it is usually not worth
blocking a deploy over).

## 5i. PostgreSQL types that need saying out loud (jsonb, bytea, arrays, pgvector)

`field.JSON`/`JSONValue` (→ `JSONB`), `field.UUID` (→ `UUID`), `field.Decimal`
(→ `NUMERIC`) and `field.Bytes` (→ `BYTEA`) map to native PostgreSQL types out
of the box. Four things are worth knowing before you reach for the rest.

**`field.JSON` is `jsonb`, so the stored bytes are not the bytes you wrote.**
The server parses the serialized text and stores its own form: whitespace
disappears (`{"k":1}` reads back as `{"k": 1}`), numbers are canonicalized,
duplicate keys are dropped, and **key order is not preserved**. Never match on
that text — no `LIKE '%"k":1%'` / `strstr` substring scans, no whole-text `=`
comparison, no hash over the raw string, no length check. Use `jsonb`
operators instead. The trap is dialect skew: SQLite and MySQL map the field to
`TEXT` and keep the exact bytes, so a substring scan works in a local/in-memory
test and fails against production PostgreSQL. And if what you need is the
exact text, do not reach for `json` by accident — declare the escape hatch
explicitly: `field.Text("payload").SqlType("json")` keeps the input verbatim on
PostgreSQL (no GIN index, no key dedup, textual comparison), or `field.Bytes`
holds raw bytes. Otherwise keep `jsonb`: it is indexable (GIN), deduplicates
keys, and parses once at write time. Ownership: the parsed document hangs off
the entity's `json_arena` and is released by `deinitEntity`/`deinitRows`, like
any other owning field — and for `JSONValue` a shallow copy (e.g.
`dupeEntityTo`) keeps its strings in the source's arena.

**`field.Bytes` is a byte column, not a text column.** The write path sends it
as a *binary* parameter and the read path decodes the server's representation,
so NUL bytes, backslashes and non-UTF-8 payloads survive a round trip
(v0.92.0 — before that, writes went out as text and `byteain` rejected or
truncated them, and reads handed back the escaped `\x…` text). Do not strip a
`\x` prefix in your own code; that was a workaround, and it is now wrong.

**A type the library does not model: declare it.** `.SqlType("…")` on any field
(or `field.Other(name, "…")`, which is the same thing for a field whose Zig
type is `[]const u8`) puts your spelling into the DDL verbatim:

```zig
field.Text("slug").SqlType("citext"),
field.Other("tags", "integer[]"),
field.Other("search", "tsvector"),
field.Other("addr", "inet"),
```

`checkSchema` still compares: PostgreSQL's `information_schema` answers
`USER-DEFINED` for an extension type (the real name lives in `udt_name`) and
`ARRAY` for an array (`udt_name` is `_int4` for `integer[]`), and the
comparison resolves both against your declaration — so a matching column is
drift-free while a genuinely different type is still reported. `.SqlType` wins
over `VarChar(n)` when both are present.

**Vectors: `field.Vector(name, dims)`.** PostgreSQL with
[pgvector](https://github.com/pgvector/pgvector) is the only dialect that can
search them; on MySQL and SQLite the column is `TEXT` holding the same
`[1,2,3]` text, which stores and reads fine but cannot compute distances. The
extension has to exist before the first migration:

```sql
CREATE EXTENSION IF NOT EXISTS vector;
```

```zig
const Doc = schema("Doc", .{
    .fields = &.{
        field.Text("title"),
        field.Vector("embedding", 1536),      // → vector(1536) on PostgreSQL
    },
    .indexes = &.{
        index.Named("idx_doc_embedding_hnsw", &.{"embedding"})
            .Using("hnsw", "vector_cosine_ops"),   // USING hnsw (embedding vector_cosine_ops)
    },
});
```

The entity field is `[]const f32` (owned, released by `deinitRows` like every
other owning field); a write whose length is not `dims` fails with
`error.ValidationFailed` instead of reaching the server. To bind a query
vector, encode it once with `zent.field.encodeVector(allocator, &values)` and
pass the text form:

```zig
const q = try zent.field.encodeVector(allocator, &query_vector);
defer allocator.free(q);

// WHERE: distance below a threshold  →  "embedding" <-> $1 < $2
_ = try qb.Where(.{sql.VectorL2Distance("embedding",
    .{ .string = q }, .lt, .{ .float = 0.5 })});

// ORDER BY nearest neighbour (cosine)  →  ORDER BY "embedding" <=> $1
_ = try qb.OrderBy(&.{sql.OrderByVectorDistance("embedding", .cosine, .{ .string = q }, false)});
_ = qb.Limit(10);
```

The four operators are `VectorL2Distance` (`<->`), `VectorCosineDistance`
(`<=>`), `VectorInnerProduct` (`<#>`, negative inner product) and
`VectorL1Distance` (`<+>`); each takes the column, the bound value, a
comparison (`.lt`/`.lte`/`.gt`/`.gte`) and the threshold, because a bare
`"col" <-> $1` is not a boolean. **They are PostgreSQL/pgvector-only**: the
fluent `QueryBuilder` has no dialect at construction time, so on MySQL and
SQLite the statement is built and the server rejects it (SQLite: syntax error;
MySQL: errno 1064). Keep the query itself behind a dialect check, or keep it in
`zent.scope`-wrapped raw SQL.

Index methods and opclasses go through the same index declaration used
everywhere else — `.Method("hnsw")`, `.OpClass("vector_cosine_ops")`, or
`.Using(method, opclass)` for both. An opclass covers exactly one column, so a
multi-column index declaring one is a compile-time-shaped error
(`error.OpClassNeedsSingleColumn`); a non-identifier method or opclass is
refused (`InvalidIndexMethod`/`InvalidIndexOpClass`) because the DDL
concatenates it. MySQL renders `method` as its `USING BTREE|HASH` clause and
has no opclass; SQLite ignores both. `checkSchema` does not compare index
methods, so a declared `hnsw` index stays drift-free.

## 6. Transactions

```zig
var tx = try beginTx(infos, client.*);   // or zent_layer.beginTx() in the app
defer tx.deinit();                        // frees the Tx struct
errdefer tx.rollback() catch |rb_err| {
    // Same stance as `withTx` / `retryTx` / `outbox.claim`: the body error
    // is what the caller sees, but a stuck transaction must not be silent.
    std.log.warn("rollback failed ({s}); the transaction may still be open", .{@errorName(rb_err)});
};

_ = try tx.client.driver.exec("UPDATE ... SET money = money + $1 WHERE ...", args);
var created = try create(tx.client.supplier_capital, .{ ... });
try tx.commit();
```

- `rollback()` + `deinit()` are **both** required; `deinit` frees the Tx
  struct (PG auto-rolls-back an active tx on close). Prefer
  `crud_helpers.withTx` when you do not need the fluent client — it already
  warns if the undo fails. Do not restore a silent `catch {}` on rollback.
- Nested `beginTx` degrades to savepoints — safe to nest in service
  orchestration.
- Relative updates (`SET balance = balance + $1`) are fluent on a single
  table: `u.setExprArgs("balance", "balance + ?", &.{.{ .int = delta }})`
  (§5c). Multi-table `UPDATE … JOIN/FROM` goes through `Update.Modify` +
  `as`/`join` (§5c); fully exotic SQL stays `driver.exec`.

## 7. Anti-patterns (each cost a debugging session)

| Pitfall | Symptom | Fix |
|---------|---------|-----|
| `const e = first(...)` then `\|*e\|` | "deinitEntity requires a mutable entity pointer" | `var e` |
| `create(...)` freed as value, not `&created` | same compile error | `deinitEntity(..., &created, ...)` |
| Predicates as `&.{ ... }` to update/delete | historical comptime failure; now normalized | tuple `.{ ... }` for consistency |
| `comptime_int` for a Float field in `create` values | "Type mismatch for field 'x': expected f64, got comptime_int" | `@floatFromInt` / `0.0` |
| Unqualified `is_delete` in a JOIN | runtime "column reference is ambiguous" | `p.is_delete = 0` |
| `{d:0>4}` on a signed int (Zig 0.17) | dates render `+2026-+8-+10` | cast to `usize`/`u32` before formatting |
| SQLite-only SQL on PG (`?`, `DATE()`, backticks, `ON DUPLICATE KEY`) | runtime error | see §5 dialect rules |
| Owning string fields set to literals | crash in `free()` on deinit | always `allocator.dupe` borrowed text |
| `q.Limit(...)` wrapped in `try` | "expected error union, found *Self" | drop the `try` |

## 8. Testing

- **Logic** (no DB): pure functions only — test pricing, state machines,
  commission math directly.
- **Typed surface**: sqlite in-memory (`SQLiteDriver.open(allocator, ":memory:")`
  + `migrateSchema`) — fast, hermetic. See `crud_helpers` tests. The one-call
  `zent.sql_testing.withSqliteMemory(std.testing.allocator, infos, body)`
  (`src/services/testing.zig`) opens, migrates and closes the fixture for you,
  so an SQL test is ~10 lines instead of 60.
- **Real PG, rolled back**: `beginTx` + `defer rollback` — writes never
  persist; probe connectivity first and `return error.SkipZigTest` when the
  DB is down. Use unique fixture IDs (e.g. `9_999_xxx`) to avoid colliding
  with seeded data.
- **Verify rollback leaves no trace**: after the tx test, `SELECT` outside the
  tx and assert 0 rows.

## 8a. Multi-graph strategy

zent assumes one graph spans all tables of an application; edges resolve
across it at comptime. **You do not need to split the graph for quota
reasons.** Since v0.83.0 every hot path carries its own comptime budget —
`buildGraph` and its `addEdgeFields`/`buildIncomingTable` subtrees,
`codegen/entity.zig`'s `@Struct` constructors, the `Client`/`EntityClient`
entry points, `predicate.zig`'s `lowerHasEdge`, `graph.zig`'s
`buildEdgeStep`/`fieldColumns`/`getEdgeFKColumn`, the migrate
`tableFromTypeInfo*` pair and `core/schema.zig`'s mixin merges — so a
mid-sized schema no longer hits a random "quota exceeded" in an unbudgeted
subtree. The "Graph stress" tests pin a single `buildGraph` at 400 minimal
tables, 400 realistic 8-field tables with an index each, and 300 hub-and-spoke
tables with one edge each, and a 300-entity graph is instantiated through
`Client` + `Entity` + predicates (UPGRADING §7a).

Each budget is a **large fixed value, not infinity** — 1M branches on the
codegen entry paths, 10M on the two O(n²) graph subtrees named above, and
smaller pins (50k for the migrate table builders, 10k for the mixin merges)
where the work is bounded. A schema large enough to exhaust one is possible in
principle; if that happens, the fix is to raise the quota inside the function
that holds it and report the measured limit — **not** to split the graph. The
`src/core/schema.zig` mixin-merge comment shows the same "a comptime subtree
must not inherit the caller's budget" wrapping applied one level up.

**If you still split, say why — and quota is no longer one of the reasons.**
Splitting remains the right call when the pieces belong to different
databases/services, when compilation time is genuinely the bottleneck, or when
memory at comptime is the constraint. The cost is unchanged and real:
cross-graph edges do not resolve, `Client` types are not interchangeable, and
transactions across graphs need Driver-first APIs (Z9). Keep each graph
self-contained and use raw `Driver` calls to cross graphs. The zapi app
(~114 tables, ~20 ms/entity ⇒ ~2.5 s comptime) split under the older guidance;
at that size a single graph compiles fine, and merging back is the cheaper fix.

**Driver-first transactions (Z9, v0.31.0):** when several graphs share one
`pool.asDriver()`, open a typed transaction for any graph without building
a root `Client`:

```zig
var tx = try zent.codegen.beginTxFromDriver(order_infos, pool.asDriver(), alloc);
defer tx.deinit(); // exactly once, regardless of commit/rollback
var b = try tx.client.order.Create();
...
try tx.commit();
```

Re-entrant calls inside an active transaction degrade to a savepoint,
same as `beginTx`.

We plan first-class typed subgraphs with bridge edges (Z3). Until then,
prefer a single graph — measured limits (UPGRADING §7a) cover ~300+ tables.

## 9. Promotion checklist (moving a pattern INTO zent)

Before shipping an app-side pattern up to the library, it must be:
1. **Generic** — no dependency on app globals (schema_infos / a global client /
   a specific allocator). `first/create/update/delete/deinitRows/Rows/queryRows`
   qualify; `getClient()/beginTx()` (app-wired globals) do not.
2. **Tested** — an sqlite round-trip + a negative case (no-match / error path
   with a leak check via `std.testing.allocator`).
3. **Documented** — memory contract stated on the doc comment so the consumer
   knows who frees what.
4. **Consumed** — at least one real caller switched to it, then the app-side
   copy is deleted (the app re-exports via its `zent_layer`).

Consumer-driven open items from the zapi port:
[`ISSUES_FROM_ZAPI.md`](ISSUES_FROM_ZAPI.md).

### Escape ledger template

When your app must bypass the typed API with raw SQL, log it in a
`DATA_ESCAPES.md` (or equivalent) so the library can absorb the pattern
later. Use this template:

```markdown
| # | Pattern | Why raw | zent version | min zent version | GitHub issue |
|---|---------|---------|--------------|------------------|--------------|
| 1 | `INSERT IGNORE INTO t ...` | idempotent relation insert | v0.29.8 | v0.30.0 (Z4) | #123 |
| 2 | `UPDATE stock SET num = GREATEST(num - ?, 0)` | no fluent GREATEST | v0.29.8 | v0.31.0 (Z12: `setExprArgs`) | #124 |
```

- `zent version`: the version you first wrote the escape against.
- `min zent version`: the release that makes the escape unnecessary.
- Keep the table sorted by escape count / criticality so the most painful
  gaps float to the top.

## 10. Style

- **Dialect branching goes through `Dialect.kind()`.** `switch (dialect.kind())`
  is exhaustive, so a dialect added later is a compile error at every site that
  has to think about it; `std.mem.eql(u8, dialect.name, "mysql")` is a string
  comparison that silently answers "no" when it is misspelt (one did, and cost a
  dead branch on SQLite's parameter cap). Use the constants
  (`Dialect.sqlite`, `.postgres`, `.mysql`) — `Dialect{ .name = "sqlite" }` is a
  *different* dialect (`"sqlite3"` is the SQLite one) and lands in `.unknown`.

- Dupe strings with the **method's** allocator param (not a global) so the
  result's lifetime matches the caller's expectation.
- Free zent results with `deinitEntity`/`deinitRows`/`Rows.deinit()` — never
  `allocator.free` a raw entity.
- `errdefer` for rollback/cleanup; `defer` for forward-only cleanup.
- Preserve query constants (`pay_status = 20`, `apply_status = 10`, ...)
  verbatim across migrations — do not "fix" a number you don't understand.

## Pool: borrows outlive nothing

A borrowed connection is the caller's until it is returned — and there is no
scope guard for it, so two rules keep a pool healthy:

- **Release before borrowing again.** A transaction holds its connection until
  `tx.deinit()`, which is usually a `defer` at the end of the enclosing scope.
  Code that runs *inside* that scope and borrows a second connection (an event
  flush, a second query outside the tx) needs a second connection to exist. With
  a pool sized 1 that borrow waits out `max_wait_ms` and reports
  `PoolWaitTimeout`; size the pool for the concurrency, or finish the transaction
  first.
- **A cancelled borrower leaks its connection.** zent cannot see a fiber being
  abandoned, so a request that is timed out mid-borrow never runs its `release`.
  The pool makes that visible rather than mysterious: `stats().oldest_borrow_ms`
  is how long the oldest lent-out connection has been gone, and the
  "no connection could be handed out" warning carries the same number — an age
  that keeps growing with `in_use == total` is a leaked borrow, not a pool that
  is too small.

## 11. Production & Cross-Dialect Pitfalls (Lessons from Hardening)

Concrete rules distilled from real defects fixed across the driver, codegen,
migration, and service layers. Following them avoids subtle cross-dialect
failures, memory leaks, and multi-tenant leaks in application code.

### 11a. Schema relations & primary keys

- **O2M vs O2O `.Unique()` placement:**
  - Standard **O2M/M2O** (`User` has many `Car`s): `edge.To("cars", Car)` on
    `User` + `edge.From("owner", User).Ref("cars").Unique()` on `Car`. The
    `.Unique()` on `From` means "each car has at most one owner" — the
    synthesized `car.owner_id` FK column is **not** `UNIQUE`.
  - **O2O** (`User` has one `Card`): `edge.To("card", Card).Unique()` on `User`
    + `edge.From("owner", User).Ref("card")` on `Card`. The FK column `owner_id`
    gets `UNIQUE` even if the `From` side omits `.Unique()`.
- **Self-referencing M2M requires `.Through(EdgeSchema)`:** An implicit
  self-referencing M2M edge (e.g. `User.friends -> User`) would generate two
  identical `user_id` columns in `user_user` and is rejected at compile time.
  Always declare an explicit edge schema with distinct FK columns and
  `.Through(...)`.
- **Non-integer primary keys (UUID / String / BIGINT):**
  - Auto-generated FK columns (both M2M junction tables and O2M/M2O/O2O FKs)
    inherit the target primary key's SQL type automatically — you do not need
    manual `.SqlType(...)` workarounds for UUID or string PKs on PostgreSQL or
    MySQL.
  - `SetEdgeIDs` on an O2M/O2O edge attaches children to a **single** matched
    source row; matching multiple source rows returns `error.ValidationFailed`.
  - On SQLite, `SaveOrUpdateOn` uses `ON CONFLICT (...) DO UPDATE` (preserving
    the existing row's `id` and FK references) rather than `INSERT OR REPLACE`
    (which deletes and re-inserts).

### 11b. Soft delete, privacy & multi-tenant safety

- **Soft delete applies uniformly across reads and writes:** `Query`, `Update`,
  `BulkUpdate`, `Delete`, `BulkDelete`, `OrderByEdgeCount` (including M2M
  junction counts), and `Has<Edge>With` (including `Delete().Restore()`) all
  filter `deleted_at IS NULL` automatically. Do not expect `Update()` or
  `BulkUpdate()` to modify a soft-deleted row; restore it first.
- **`DataScopePolicy` is fail-closed on reads and creates:** A `.create`
  without `PrivacyContext.extra`, with an empty `dept_ids` slice, or with
  `dept_ids.len > max_dept_ids` is denied. Use `.all` when an operation is
  intentionally unrestricted.
- **Composing raw SQL with `zent.scope.withClause`:** Prefer `withClause` over
  manual string concatenation — it automatically parenthesizes a caller's
  `WHERE` clause containing a top-level `OR` (`(a = 1 OR b = 2) AND tenant_id = ?`)
  and inserts a newline after a trailing `--` line comment.
- **User-supplied filters (`WhereEntQL`):** `CONTAINS` automatically escapes
  `%`, `_`, and `\` wildcards, and string literals unescape `\"`, `\'`, `\\`,
  `\n`, `\r`, `\t`. Always pass untrusted sort columns through `entql.parseOrder`
  or `crud_helpers.paginatedWithOptions` (which accepts string literals like
  `"created_at"` directly and validates against schema fields).

### 11c. Connection pools, read/write split & session hygiene

- **Always bound borrows with `ExecutionContext`:** Use `beginTxCtx` /
  `borrowCtx` / `withTimeout` on request paths. An already-expired deadline
  (`0ms` remaining) performs a single non-blocking attempt and returns
  `error.PoolWaitTimeout` immediately without sleeping through retry backoff.
- **Hold a `Lease` or `Tx` when you want prepared-statement reuse on PostgreSQL:**
  `PostgresDriver.resetSession` evicts the per-connection statement cache on
  pool release so a previous borrower's `search_path` or `TEMP TABLE` cannot
  leak relation OIDs across tenants or trigger SQLSTATE `0A000`. If the
  application never changes `search_path`/`ROLE` and never uses TEMP objects
  on pooled connections, `Options.preserve_prepared_on_reset = true` keeps
  named statements across release (still resetting temp objects, GUCs,
  advisory locks and encoding) so short per-statement/per-transaction borrows
  do not re-prepare every time.
- **Do not leave raw `BEGIN` open on pooled connections:** All three drivers
  (including MySQL via `SERVER_STATUS_IN_TRANS`) detect ambient transactions on
  `release()` and roll them back, and PostgreSQL skips `SET statement_timeout`
  when `PQTRANS_INERROR` so `ROLLBACK` never fails with `25P02`. Still, prefer
  `client.beginTx()` + `defer tx.deinit()` so transactions are explicit.
- **`ReadWritePool` read-after-write:** Call `noteWrite()` after committing a
  write so subsequent reads honor `sticky_write_ms` / `lsn_wait_ms` (monotonic
  on both PostgreSQL LSN and single-UUID MySQL GTID). Failed replica LSN probes
  trip the replica circuit breaker immediately rather than burning the full
  `lsn_wait_ms` budget.

### 11d. Migrations, views & cross-dialect SQL

- **Views can reference any table, M2M junction, or newly added column:**
  `migrateSchema` and `createAllTables` always create/update views *after* all
  entity tables, M2M junction tables, and `ALTER TABLE ... ADD COLUMN` steps,
  satisfying PostgreSQL and MySQL eager view validation regardless of schema
  declaration order.
- **Dialect-specific PK DDL:**
  - PostgreSQL `INT8`/`BIGINT` auto-increment PKs emit `BIGSERIAL`; `SMALLINT`/`INT2`
    emit `SMALLSERIAL`.
  - SQLite `AUTOINCREMENT` is only emitted for `INTEGER PRIMARY KEY` (never
    `INT`), and non-`INTEGER` PKs (UUID/String) emit explicit `NOT NULL`.
- **Online DDL / zero-downtime migrations:** see [`ONLINE_DDL.md`](ONLINE_DDL.md)
  for what the migration layer guarantees (advisory lock, dry-run, per-statement
  savepoints on PostgreSQL/SQLite, fail-safe opt-in flags), what it leaves to
  you (`CONCURRENTLY`, `ALGORITHM=…`, expand/contract, backfills), and the
  dialect notes for PostgreSQL, MySQL/MariaDB and SQLite.
- **Portable pagination without `LIMIT`:** Calling `.Offset(n)` without
  `.Limit(...)` is safe across all three dialects — zent emits `LIMIT -1` on
  SQLite and `LIMIT 18446744073709551615` on MySQL/MariaDB.
- **PostgreSQL `E'...'` and `$` in identifiers:** Placeholder translation, CTE
  rebasing, and migration SQL splitting all recognize PostgreSQL `E'...'`
  backslash escapes and ignore `$` inside identifiers (e.g. `col$1`), so you do
  not need to avoid them in raw SQL or migration files.

### 11e. Scanning, JSON ownership, vectors & UUIDs

- **Lenient scans on optional fields with defaults:** `scanRowLenient` returns
  `null` when the database column is SQL `NULL`, even if the Zig struct field
  has a non-null default (e.g. `nickname: ?[]const u8 = "anon"`). The default is
  only used when the column is absent or fails a lenient type conversion.
- **Entity copying (`ownedCopy` / `dupeEntityTo`):** `ownedCopy` deep-copies
  all typed JSON fields (including tagged unions with slice payloads) into a
  fresh `json_arena` even when the source entity came from an arena copy
  (`json_arena == null`). Free every owned entity with `deinitEntity` /
  `deinitRows` (never manually free `field.JSON` slices, including `[]const f32`).
- **pgvector inputs must be finite:** `field.encodeVector` and entity writes
  reject `NaN` and `+/-Inf` (`error.InvalidVector` / `error.ValidationFailed`).
  Sanitize embeddings from external ML models before writing or querying.
- **UUIDv7 timestamps & `fork()`:** Always pass Unix **milliseconds** (not
  microseconds or nanoseconds) to `zent.id.uuidv7(now_ms)` — values above 48
  bits are clamped to `maxInt(u48)` rather than wrapping. On POSIX, the
  thread-local CSPRNG automatically re-seeds after `fork()`, so prefork worker
  processes never emit duplicate UUIDs.
