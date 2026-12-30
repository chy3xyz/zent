# SQL Cookbook by Intent (zent)

给 AI 和开发者的「按意图复制」手册：先按意图找到标准写法，再用
`zig build run-sql-patterns`、`check_sql --preview` 和
`bash scripts/check-ai-sql.sh` 验证。完整约束见 `docs/AI_SQL_CONTRACT.md`，
API 决策表与内存契约见 `docs/BEST_PRACTICES.md`。

| 意图 | 首选 API | Golden |
|---|---|---|
| 单表 CRUD / 列表 / 计数 | `crud_helpers.*`、`client.X.Query()` | `src/services/crud_helpers.zig:1143` |
| 多条件/排序/分页一次配置 | `QueryOptions` + `QueryBuilder.apply` | `src/codegen/query.zig` (`QueryOptions`) |
| 一语句拿「当前页 + 总数」 | `Query().paged()` | `src/codegen/query.zig:2743`、`:5673` |
| 自动按当前租户过滤所有读写 | `Client.UseInterceptor` + `whereEq` | `examples/interceptor/main.zig:23` |
| 裸 SQL JOIN / 报表 / 多根 | `zent.sql_statement.render` + `zent.scope` | `tests/integration/postgres.zig:2739` |
| 同表 GroupBy + 多聚合 DTO | `GroupBy` + `Aggregate` + `Scan` | `src/codegen/query.zig:7178` |
| 受控 m2o JOIN 填充邻居 | `Query().joinEdge()` | `src/codegen/query.zig:5965`、`:6254` |
| 事务 + 每请求统计 | `Lease` + `beginTxCtx` + `QueryStats` | `src/codegen/client.zig:717`、`src/sql/pool.zig:6437` |

---

## 1. 按当前租户自动过滤读写

**意图**：每个查询/更新/删除自动带 `tenant_id = ?`，Create 未填时自动补齐。

```zig
try Client.UseInterceptor(infos, &client, .{
    .ctx = &tenant,
    .intercept = struct {
        fn f(ctx: ?*anyopaque, view: *zent.runtime.intercept.QueryView) anyerror!void {
            const id: *i64 = @ptrCast(@alignCast(ctx.?));
            try view.whereEq("tenant_id", .{ .int = id.* });
        }
    }.f,
});
defer Client.DeinitClient(infos, &client);
```

- `whereEq` 按 `(column, value)` 去重，不能只按列去重；显式设置的 `tenant_id` 在 Create 路径优先（filler 语义）。
- 裸 SQL 不会自动走这条链，见 §4。
- Golden：`examples/interceptor/main.zig:23`、`examples/sql_patterns/main.zig` Intent 1。

## 2. 声明式过滤 + 排序 + 分页

**意图**：AI 填一个具名 struct，而不是拼十步 `!*Self` / `*Self` 链式调用。

```zig
var q = client.pattern_doc.Query();
defer q.deinit();
try q.apply(zent.codegen.QueryOptions{
    .where = &.{sql.GT("score", .{ .int = 0 })},
    .order_by = &.{sql.OrderAsc("title")},
    .limit = 10,
    .offset = 20,
    .stats = &stats,
});
var rows = try q.All();
defer q.deinitRows(&rows);
```

生成的 LEFT join 无关的 PG 语句（占位符与参数一一对应）：

```sql
SELECT "id", "tenant_id", "title", "score" FROM "pattern_doc"
WHERE "score" > $1 ORDER BY "title" ASC LIMIT $2 OFFSET $3
```

- `where` / `where_entql` / `group_by` / `order_by` 追加；`limit` / `offset` 覆盖；`null` / `false` 跳过。
- `Select` / `WithEdge` / `joinEdge` / `Aggregate` / `Modify` / `OrderByEdgeCount` / `CursorKeyset` 需要 comptime 参数，仍直接调方法。
- Golden：`src/codegen/query.zig:1318`（`apply`）、`QueryOptions` 测试。

## 3. 一条语句拿「当前页 + 总数」

**意图**：分页接口只要一次往返。

```zig
var q = client.pattern_doc.Query();
defer q.deinit();
var page = try q.paged(1, 10);
defer page.deinit();
// page.items.items / page.total
```

```sql
SELECT "id", "tenant_id", "title", "score", COUNT(*) OVER() AS "__zent_total"
FROM "pattern_doc" LIMIT 10 OFFSET 0
```

- 单表且无 join/aggregate/group/distinct/having/modify/row-lock 时折叠为窗口函数；否则或页已越过末尾时回退 `Count()`；`page = 0` 视为第一页，超大页码 offset 钳到 `i64` 上限。
- `paged()` 拒绝 `Modify`（Count 忽略 Modify 而 All 执行，会导致 total 与 items 不一致）。
- Golden：`src/codegen/query.zig:2743`、`:5673`。

## 4. 裸 SQL 多表 JOIN + 租户 scope + 可移植占位符

**意图**：typed builder 表达不了的多表/表达式 SQL，且绝不能漏租户条件。

```zig
var scope = try zent.scope.forClient(infos, "PatternDoc", &client.pattern_doc, .{ .alias = "d" });
defer scope.deinit();
var rendered = try zent.sql_statement.render(drv.dialect(), allocator,
    "SELECT d.title FROM pattern_doc d WHERE d.score >= ?", &.{.{ .int = 10 }});
defer rendered.deinit(allocator);
const stmt = try zent.scope.withClause(scope, allocator, rendered.sql, true);
defer allocator.free(stmt);
var args = std.array_list.Managed(sql.Value).init(allocator);
defer args.deinit();
try args.appendSlice(rendered.args);
try args.appendSlice(scope.args);
var rows = try drv.query(stmt, args.items);
defer rows.deinit();
```

`check_sql --preview` 对模板部分的输出（scope 片段的绑定参数排在头部参数之后；`--preview` 只翻译占位符，标识符引号由 builder / `quoteIdent` 负责）：

```text
sqlite3:  SELECT d.title FROM pattern_doc d WHERE d.score >= ? params=1
mysql:    SELECT d.title FROM pattern_doc d WHERE d.score >= ? params=1
postgres: SELECT d.title FROM pattern_doc d WHERE d.score >= $1 params=1
```

- `render` 统一写 `?`，PG 自动编号；参数个数不符返回 `ParamCountMismatch`，混用 `$n` 与 `?` 返回 `MixedPlaceholders`。
- `scope.forClient` 的 `table` 是 comptime 字符串（拼错是编译错误）；JOIN 必带 `.alias`，注入谓词带表限定；`withClause` 处理顶层 `OR` 括号与 `--`/`#` 注释。
- 若某条裸 SQL 确实不针对租户表（如 `sqlite_master` catalog），必须显式标注 `// zent-scope: pass-through <reason>`，CI 的 `check-ai-sql.sh` 会核对。
- Golden：`examples/sql_patterns/main.zig` Intent 3、`tests/integration/postgres.zig:2739`、`docs/BEST_PRACTICES.md` §5。

## 5. 事务 + 每请求 QueryStats

**意图**：一次请求持有一个连接、统计语句数与事务提交，并复用预编译缓存。

```zig
var stats: sql_driver.QueryStats = .{};
var ctx: sql_driver.ExecutionContext = .{ .stats = &stats };
var lease = try pool.leaseCtx(&ctx);
defer lease.release();
var tx = try lease.asDriver().beginTxCtx(&ctx);
defer tx.deinit();
// ... 通过 tx.client.<entity> 读写 ...
try tx.commit();
// stats.queries / stats.execs / stats.tx_commit / stats.wait_us
```

- `QueryStats` 由连接池层（`Lease` / `pool.asDriver()` / pooled tx）更新，裸驱动不统计。
- 事务 `deinit` 恰好一次；`ROLLBACK` 失败要传播并 warn。
- Golden：`src/sql/pool.zig:6437`、`src/codegen/client.zig:717`、`examples/sql_patterns/main.zig` Intent 4。

## 6. 反例速查（看到这些就改）

| 反例 | 正确做法 |
|---|---|
| PG 裸 SQL 写 `?` 或手工 `$3` 编号错位 | `zent.sql_statement.render(dialect, alloc, sql, args)` |
| `driver.query("...")` 手工拼 `tenant_id` | `zent.scope.forClient` + `withClause`，参数绑定 |
| `while (rows.next())` 后直接返回 | 末尾必须 `if (rows.nextError()) \|e\| return e;` |
| 把 `getText(0)` 的切片存进结构体 | `row.textDup(alloc, 0)` 或 `alloc.dupe` |
| `All()` / `AllOwned()` / `paged()` / `*In(arena)` 混用释放 | 每页只选一种释放契约，见 `BEST_PRACTICES.md` §2 |
| MySQL 给 `field.Text` 加 `.Unique()`/`.Default()` | 用 `field.String`（或 `.VarChar(n)`） |
| 金额用 `field.Float` | 用 `field.Decimal` |
| `paged()` + `ForUpdate` 期望一条窗口语句 | 行锁查询按设计回退 `Count()` + `All()` |
