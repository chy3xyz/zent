# SQL Cookbook by Intent (zent)

给 AI 和开发者的「按意图复制」手册：先按意图找到标准写法，再用
`zig build run-sql-patterns`、`check_sql --preview` 和
`bash scripts/check-ai-sql.sh` 验证。完整约束见 `docs/AI_SQL_CONTRACT.md`，
API 决策表与内存契约见 `docs/BEST_PRACTICES.md`。

| 意图 | 首选 API | Golden |
|---|---|---|
| 单表 CRUD / 列表 / 计数 | `crud_helpers.*`、`client.X.Query()` | `src/services/crud_helpers.zig:1143` |
| 多条件/排序/分页一次配置 | `QueryOptions` + `QueryBuilder.apply` | `src/codegen/query.zig` (`QueryOptions`) |
| 一语句拿「当前页 + 总数」（须带排序） | `Query().paged()` + `OrderBy` | `src/codegen/query.zig` (`paged()`) |
| 期望恰好命中一行的更新/删除 | `SaveOne()` / `ExecOne()`（返回 `!void`） | `src/codegen/update_delete.zig:1429`、`:1581` |
| entity → plain DTO 深拷贝 | `zent.dto.dupeRow` / `pageResult` + `freeRowStrings` | `src/services/dto.zig` |
| 并发冲突自动重试的事务 / 错误映射状态码 | `retryTx` / `retryTxCtx`、`classify`、`isRetryable` | `src/sql/driver.zig`（`retryTx` 测试） |
| 含 `Sensitive` 字段的实体返回给客户端 | `client.<entity>.toMaskedJson` 或剔除敏感字段的 DTO | `src/codegen/client.zig` (`toMaskedJson`) |
| 金额 Decimal 读写与整数分精确运算 | `field.Decimal` + `zent.decimal.parseCents` / `formatCents` | `src/base/decimal.zig` |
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

## 3. 一条语句拿「当前页 + 总数」（必须显式排序）

**意图**：分页接口只要一次往返，**且**同一页每次请求看到的是同一批行。

```zig
var q = client.pattern_doc.Query();
defer q.deinit();
_ = try q.OrderBy(&.{ sql.OrderDesc("score"), sql.OrderDesc("id") }); // 末键放唯一列做 tiebreaker
var page = try q.paged(1, 10);
defer page.deinit();
// page.items.items / page.total
```

`paged()` **不会自动加 `ORDER BY`**。无排序（或只按非唯一的 `create_time` 排）时，`LIMIT/OFFSET` 跨页可能重复或漏行；裸 SQL 分页同理。

```sql
SELECT "id", "tenant_id", "title", "score", COUNT(*) OVER() AS "__zent_total"
FROM "pattern_doc" ORDER BY "score" DESC, "id" DESC LIMIT 10 OFFSET 0
```

- 单表且无 join/aggregate/group/distinct/having/modify/row-lock 时折叠为窗口函数；否则或页已越过末尾时回退 `Count()`；`page = 0` 视为第一页，超大页码 offset 钳到 `i64` 上限。
- `paged()` 拒绝 `Modify`（Count 忽略 Modify 而 All 执行，会导致 total 与 items 不一致）。
- Golden：`src/codegen/query.zig:2743`、`:5673`。

## 4. 裸 SQL 多表 JOIN + 租户 scope + 可移植占位符

**意图**：typed builder 表达不了的多表/表达式 SQL，且绝不能漏租户条件。

```zig
// `scope` 用默认 arg_index（1）建；renderScoped 会自动把它重编号到头部 $1..$N 之后。
var scope = try zent.scope.forClient(infos, "PatternDoc", &client.pattern_doc, .{ .alias = "d" });
defer scope.deinit();
var q = try zent.scope.renderScoped(scope, allocator,
    "SELECT d.title FROM pattern_doc d WHERE d.score >= ?", &.{.{ .int = 10 }}, true);
defer q.deinit(allocator);
var rows = try drv.query(q.sql, q.args);
defer rows.deinit();
```

`check_sql --preview` 对模板部分的输出（scope 片段的绑定参数排在头部参数之后；`--preview` 只翻译占位符，标识符引号由 builder / `quoteIdent` 负责）：

```text
sqlite3:  SELECT d.title FROM pattern_doc d WHERE d.score >= ? params=1
mysql:    SELECT d.title FROM pattern_doc d WHERE d.score >= ? params=1
postgres: SELECT d.title FROM pattern_doc d WHERE d.score >= $1 params=1
```

- **首选 `renderScoped`**：内部完成头部 `render`（PG `$1..$N`）+ scope `$n` 重编号（从 `$N+1` 起）+ `withClause` 与参数合并，杜绝 `$1` 撞号或跨租户参数错绑。返回 `q.sql` / `q.args`，用 `q.deinit(allocator)` 释放。
- 若手工拆写 `render` + `withClause`：`scope.forClient` **必须**显式传 `.arg_index = head_args.len + 1`，否则 PG 上 scope 谓词也从 `$1` 编号，轻则绑定个数报错，重则把头部参数值绑进 `tenant_id` 谓词（静默跨租户串数据）。
- `render` 统一写 `?`，PG 自动编号（用于已构造好的 `[]const sql.Value`）；参数个数不符返回 `ParamCountMismatch`，混用 `$n` 与 `?` 返回 `MixedPlaceholders`。
- **手里是裸 Zig 值或可选过滤值时直接用 `renderArgs(dialect, alloc, template, args)`**（`args` 支持元组/切片/`&.{...}`，元素自动包装 `?T`→`.null`、整型→`.int`、字符串→`.string`、`Value`→透传；`r.deinit(alloc)` 同时释放内部包装的 args 缓冲；注意 PG 对纯 `? IS NULL` 无法推断参数类型，需写 `?::int8` 或类型注解）：
  ```zig
  var r = try zent.sql_statement.renderArgs(drv.dialect(), allocator,
      "SELECT * FROM t WHERE (?::int8 IS NULL OR user_id = ?) AND status = ?",
      .{ user_id, user_id, status });
  defer r.deinit(allocator);
  ```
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

## 6. 单行写：期望恰好命中一行时用 `SaveOne` / `ExecOne`

**意图**：更新或删除「这一行」时，0 行匹配不应静默成功。

```zig
try u.SaveOne();   // UpdateBuilder：!void；0 行 -> NotFound，>1 行 -> NotSingular
try d.ExecOne();   // DeleteBuilder：同上；ForceExecOne() 强制硬删同样语义
```

- 两者内部走 `requireExactlyOne`，会先检查 `rows_affected_known`（未知时报 `error.RowsAffectedUnknown`），不会像裸 `rows_affected == 0` 那样把未知当未命中。
- 替代 `_ = try u.Save()` / `_ = try d.Exec()`：后者返回 `usize` 时若丢弃返回值，0 行更新静默成功；也不需要再写 `_ =`。
- Golden：`src/codegen/update_delete.zig:1429`（`SaveOne`）、`:1581`（`ExecOne`）。

## 7. 反例速查（看到这些就改）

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
| `paged()` / `LIMIT` 不带 `ORDER BY` 或末键不含唯一列 | 显式 `OrderBy`，末键加唯一 tiebreaker（如 `id`） |
| `_ = try u.Save()` 丢弃受影响行数（期望 1 行时） | `try u.SaveOne()` / `try d.ExecOne()` |

## 8. `entity → plain DTO` 深拷贝（不把借用指针留给 JSON 序列化）

**意图**：entity 用完即释放，而 DTO 还要交给序列化/缓存，因此字符串必须深拷贝到同一 allocator。

```zig
const UserDTO = struct {
    id: i64,
    nickname: []const u8,
    remark: ?[]const u8 = null,
};

var dto = try zent.dto.dupeRow(UserDTO, allocator, &entity, .{ .nickname = "name" });
defer zent.dto.freeRowStrings(allocator, &dto);
// 需要序列化后再释放时：先序列化，最后 freeRowStrings。
```

- `?[]const u8` 同样深拷贝且保留 `null`；绝不写 `dupe(...) catch ""`（把 OOM 伪装成空串）。
- 源为 `null` 而 DTO 非可选时：默认 `.zero` 填零值（未声明默认值时）；`dupeRowOpts` 传 `.null_policy = .strict` 则报 `error.UnexpectedNull`。若只是不想让业务可空值归零，DTO 字段写成可选 `?` 即可。
- `pageResult` / `ListResult` 释放时优先调用 Row 自己的 `free`（值或指针接收器），否则 `freeRowStrings`；`free()` 重复调用安全。
- 只支持字符串切片与标量 bool/int/float；JSON/向量/嵌套切片编译报错（请用 `dupeEntityTo` arena 拷贝处理整图）。
- Golden：`src/services/dto.zig`、`docs/BEST_PRACTICES.md` §2b。

## 9. 并发冲突自动重试的事务与错误分类

**意图**：死锁/序列化冲突发生时重试整个事务，而不是冒泡成 500 或只重跑一半 SQL。

```zig
const Transfer = struct {
    fn run(c: *Ctx, tx: zent.sql_driver.Tx) anyerror!void {
        // body 必须幂等可重入：每次 attempt 会重新执行这里全部语句。
        // 不要在这里面发 HTTP 回调/扣款/写消息队列（放到 commit 之后）。
        _ = try tx.exec("UPDATE account SET bal = bal - 10 WHERE id = ?", &.{.{ .int = c.from }});
        _ = try tx.exec("UPDATE account SET bal = bal + 10 WHERE id = ?", &.{.{ .int = c.to }});
    }
};
try zent.sql_driver.retryTx(drv, &ctx, Transfer.run, .{ .max_attempts = 5 }); // 或 retryTxCtx 传 ExecutionContext + QueryStats

// 非 retryTx 场景：宽业务错误集也可直接传给 isRetryable；HTTP 层用 classify。
if (zent.sql_driver.isRetryable(err)) { /* 延迟重试 */ }
const cls: zent.sql_driver.Class = zent.sql_driver.classify(err); // .capacity / .transient / .constraint / .statement / .client / .bug
```

- `isRetryable` 接受 `anyerror`；`classify` 的完整状态码表见 `BEST_PRACTICES.md`「From an error to a status code」。
- Golden：`src/sql/driver.zig`（`retryTx replays the whole transaction on a retryable error`）。

## 10. 含 `.Sensitive()` 字段的实体返回（防 JSON 泄漏）

**意图**：entity 上有密码哈希/token 等 `.Sensitive()` 列，接口返回时绝不能裸序列化 entity。

```zig
// ❌ 错：try ctx.jsonStruct(200, user);  // std.json 会原样输出密码哈希（Sensitive 只管日志）
// ✅ 对：脱敏 JSON（敏感列输出 "***"），用完释放返回的切片
const body = try client.user.toMaskedJson(allocator, &user);
defer allocator.free(body);

// 或者更干净：映射到不含敏感字段的 DTO 再序列化
const PublicUser = struct { id: i64, nickname: []const u8 };
var dto = try zent.dto.dupeRow(PublicUser, allocator, &user, .{ .nickname = "name" });
defer zent.dto.freeRowStrings(allocator, &dto);
```

- `client.<entity>.toMaskedJson(allocator, entity)` 内部绑定 accessor 自带的 `infos`/`info`，无需手动找常量；等价于 `zent.toMaskedJson(allocator, infos, info, &user)`。
- Golden：`src/codegen/client.zig`（`accessor.toMaskedJson masks Sensitive fields...`）。

## 11. 金额 Decimal 与无浮点整数分运算

**意图**：金额用精确十进制，不用 `f64` 做加减。

```zig
// entity 里 `field.Decimal("price")` 的 Zig 字段类型是只读十进制文本切片 `[]const u8`。
const a_cents = try zent.decimal.parseCents("19.99");
const b_cents = try zent.decimal.parseCents("0.01");
const total = a_cents + b_cents; // i64 分，整数运算精确无浮点误差
const text = try zent.decimal.formatCents(allocator, total); // "20.00"
defer allocator.free(text);
```

- 需要 3~N 位小数用 `zent.decimal.parseScaledInt(scale, s)` / `formatScaledInt(allocator, scale, v)`（`scale` 0..18）：超过 `scale` 的非零小数位报 `error.PrecisionOverflow`（绝不静默舍入或转 float），非法格式报 `error.InvalidDecimal`。
- JSON 输出默认是带引号字符串（如 `"price":"19.99"`），比 JSON number 更保精度；前端按字符串处理。
- Golden：`src/base/decimal.zig`（`"0.1" + "0.2"` 精确等于 `"0.30"` 测试）。
