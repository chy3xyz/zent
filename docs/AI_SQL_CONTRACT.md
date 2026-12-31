# AI SQL Contract (zent + Zig 0.17.1)

这份文档是给 **AI 编码代理和审阅者** 的可执行约束，不是入门教程。目标：让 AI 在基于 zent 写业务 SQL / 改动 zent 本身时，**先查事实、再按分层 API 生成、最后用仓库门禁证明正确**，把「看起来对」降到最低。

上游依据：`AGENTS.md`（安全不变量与 0.17 踩坑表）、`docs/BEST_PRACTICES.md`（API 决策表、内存契约、方言差异）、`docs/ARCHITECTURE.md`（分层与所有权）、`docs/OPEN_ITEMS.md`（刻意保留的设计，别当 bug 修）。

---

## 0. Preflight（写第一 `.zig` 行之前必须做）

1. 确认工具链：`zig version` = **0.17.1 stable**。不要否认 0.17，也不要凭 0.15/0.16 记忆写 stdlib API。
2. 通过 zig-mcp 加载速查卡：`zbp_guide(topic="quick")`（或读 `zig://zbp/quick-card`）；深入主题按需 `leak` / `memory` / `errors` / `comptime` / `migration`。
3. 不确定语言或 stdlib API 时，**先查** `langref_search` / `langref_section`、本地 `lib/std` 或 ZLS（`zig_hover`、`zig_completion`、`zig_signature_help`、`zig_definition`），再写代码。禁止「先写再等编译器报错」来试探 API。
4. 按查询形状先读 `docs/BEST_PRACTICES.md` 对应章节和本文 §7 的 golden 模板，**优先复制已通过测试的模式**，不要自创 API 拼写。
5. 写 SQL 前查 schema **先小查、别全读**（避免全量 schema JSON 耗损上下文 token）：先用关键词找表名，再只取目标表的精简字段 JSON（`zig build export-schema -- --search order` 然后 `zig build export-schema -- --table orders`；`--table` 可重复）。返回的 `column_name` 是物理列名，`zig_type` 是 Zig 侧字段类型的权威依据（如 Decimal 是 `[]const u8` 十进制文本切片而非 `f64`）。只有确实需要全图时才 `zig build export-schema > schema.json`；库函数层对应 `toJsonDocFiltered` / `toCompactTablesJson`。
6. 声明式查询优先用 `zent.codegen.QueryOptions` 填 `QueryBuilder.apply(...)`（`src/codegen/query.zig`），字段名可由补全发现、拼错编译报错；comptime 专属能力（`Select` / `WithEdge` / `joinEdge` / `Aggregate` / `Modify`）再调对应方法。

> 给 AI 的硬要求：回复里先列出「依据的文档/源码位置」和「准备改动的单个文件/函数」，再动手。

---

## 1. 按形状选 API（禁止默认写裸 SQL）

| 需求 | 必须用 | 依据 |
|---|---|---|
| 单表按条件取一行 / 列表 / 计数 | `crud_helpers.first` / `all` / `count` | `BEST_PRACTICES.md` §1 |
| 单表单条写与部分更新 | `crud_helpers.create` / `update` / `delete`；或 `client.X.Create()` / `Update()` / `Delete()` | §1、§2 |
| 过滤 + 排序 + 分页 | `client.X.Query()`（`.paged()` 优先于手写 Count + All） | §1、§3 |
| 同表 GroupBy + 多聚合 DTO | `GroupBy` + `Aggregate` + `Scan` | §5e |
| 报表 JOIN / 自定义 SELECT | `Query().Modify(...).Scan(DTO)`；单表表达式 SET 用 `Update().setExpr` / `setExprArgs` | §5e、§5c |
| 受控 m2o JOIN（实体 + 邻居） | `Query().joinEdge(...)` | §5g |
| 带事件/统一租户边界的 CRUD | `CrudService(infos, info, tenant_col)` | §1 |
| 多根 / 方言特有 SQL | 裸 `driver.query/exec` **+ `zent.scope`** | §5 |
| 事务 | `client.beginTx()` / `beginTxCtx()` + `defer tx.deinit()` | §6 |

**禁止**：为了「简单」把单表查询写成裸 SQL；为了「统一」把多表 JOIN 硬塞进 `Query()`；在 `Modify` 里缩小拦截器谓词（会变成多租户旁路）。

---

## 2. zent builder 契约（高频编译/逻辑错误来源）

- 公开 API 是 fluent/chainable，但**返回类型不统一**：`Where` / `SetFieldValue` / `Create` 等常返回 `!*Self`，每步要 `try`；`Limit` / `Offset` 等返回 `*Self`，`try` 反而是编译错误。不确定就看签名（`zig_signature_help` 或源码），不要套模板。
- **字段名 ≠ 列名**：logical field name、物理 `column_name`、自定义 `StorageKey` 是三套名字。`Select` / `OrderBy` / `WhereRaw` 用哪个名字按 `BEST_PRACTICES.md` §3「Field names vs column names」确认；动态列名先 `sql_ident.validateIdent`。
- `withStats(&stats)` 挂在所有生成 builder 上；`QueryStats` 属于单请求线程，不跨线程共享。
- `Page` / `paged` 的 offset 已钳制到 `i64` 上限，`page = 0` 视为第一页；`paged()` 在单表无 join/aggregate/group/distinct/having/row-lock 时折叠 `COUNT(*) OVER()` 为一次查询，其余形状回退 `Count() + All()`。**`paged()` 不会自动加 `ORDER BY`**：分页查询必须有显式 `ORDER BY` 且末键含唯一列（tiebreaker，如 `id`），否则跨页可能重复或漏行；裸 SQL `LIMIT/OFFSET` 同理。
- **单行写**：当期望恰好命中一行时，优先 `try u.SaveOne()` / `try d.ExecOne()`（返回 `!void`：0 行 `NotFound`、>1 行 `NotSingular`、行数未知 `RowsAffectedUnknown`），不要用 `_ = try u.Save()` 丢弃行数而让 0 行更新静默成功。
- **entity → plain DTO**：要把已取出的 entity 转成独立生命周期 DTO 时，用 `zent.dto.dupeRow` / `pageResult` + `freeRowStrings` / `page.free`（深拷贝含 `?[]const u8`，`null` 保留，默认值回退会 dupe，OOM 原样返回）；禁止浅拷贝借用指针、`dupe(...) catch ""` 或把 `?i64` null 悄悄当 `0` 用。
- **结果集所有权四选一，不能混**：
  - `All()` / `First()` / `Save()` → `q.deinitRows(&rows)` 或 `client.X.deinitRow(&e)`；
  - `AllOwned()` → `OwnedRows.deinit()`；
  - `paged()` → `PagedResult.deinit()`（不要把内部 list 交给 `deinitRows`）；
  - `*In(arena)` / `queryRowsIn` → **只** `arena.deinit()`，再调用任何 `deinitEntity/deinitRows` 都是 double free。
- `getOwned` 拷进调用者的 allocator，释放要用同一个 allocator（`deinitRowWith(alloc, &e)` / `deinitEntity(..., &e, alloc)`）。

---

## 3. 安全红线（多租户 / 隐私 / 拦截器）

1. **裸 SQL 默认不 scoped**：`driver.query*` / `exec*` / `crud_helpers.queryRows` 都不走 builder 的隐私与拦截器链。必须 `zent.scope.forClient` + `withClause` / `writeClause` 拼接，详见 `BEST_PRACTICES.md` §5「Scoping raw SQL」与 `src/codegen/scope.zig:160`、`:475`。
   - `table` 用 comptime 字符串（实体名或物理表名），拼错是编译错误；
   - 有 JOIN 必须传 `.alias`，注入谓词全部带表限定，避免 `column reference is ambiguous`；
   - 头部已绑定参数时 `.arg_index = head_arg_count + 1`（PG `$N`），或用 `.marker = .question` 自行 renumber；
   - 用 `withClause` 而不是手工字符串拼接：它处理顶层 `OR` 括号、`--` / `#` 行注释和尾随 `ORDER BY`/`LIMIT`/`;`。
   - **`render` + `scope` 组合首选 `zent.scope.renderScoped(scope, alloc, template, head_args, has_where)`**：自动把 scope 的 `$n` 重编号到头部参数之后。若手工拼接 `render` 结果与 `withClause`，`forClient` **必须**传 `.arg_index = head_args.len + 1`，否则 PG 上 `$1` 撞号甚至把头部参数错绑到 `tenant_id` 上（跨租户串数据）。
2. **fail-closed 不能改成 fail-open**：`DataScopeFilter` 对空 `dept_ids`、超长 `dept_ids`、缺 `.extra` 返回 `deny_pred`；隐私上下文缺失返回 `error.PrivacyDenied`。`null` 只能表示「不适用」，绝不能表示「无法应用」。
3. 拦截器 `whereEq` 按 `(column, value)` 去重，不能只按列去重；`QueryEdge` 与 `WithEdge` 共用 `appendTargetScopePreds`；邻居查询里的注入谓词必须带目标表限定（`sql.appendQualifiedPred`）。
4. 用户输入过滤走 `WhereEntQL`（`CONTAINS` 已转义通配符）；排序字段走 `entql.parseOrder` / `paginatedWithOptions`，并保留 EOF 检查。
5. **禁止**用字符串格式化把租户 id 拼进 SQL；绑定参数必须走 `sql.Value` / `Builder.arg`。
6. **`.Sensitive()` 不等于自动防序列化泄漏**：它只脱敏查询日志参数与 `formatEntity`，实体**直接传给 `std.json` / `ctx.json` / `ctx.jsonStruct` 仍会原样输出敏感字段**。含敏感列的实体对外返回时必须用 `try client.<entity>.toMaskedJson(allocator, &e)`（或 `zent.toMaskedJson(allocator, infos, info, e)`），或用 `zent.dto` 映射到**不含敏感字段**的 DTO。

---

## 4. 正确性与内存红线

- **每个 `while (rows.next())` 后必须 `if (rows.nextError()) |e| return e;`**；`next() == null` 只表示结束或中断，只有 `nextError()` 能区分。
- `Row.getText` / `getBlob` / `columnName` 返回驱动借用视图，有效到下一次 `next()` 或 `deinit()`；要留存必须 `row.textDup(alloc, n)` / `alloc.dupe`。
- `rows_affected_known` 为假时，`rows_affected == 0` 表示「未知」不是「0 行」；MySQL 报 changed rows，幂等写判存在要回查。
- `Tx` 必须 `deinit` 恰好一次；`rollback` 失败要传播并 warn，不要用 `catch {}` 吞掉；`withTx` / `retryTxCtx` / `outbox.claim` / migration savepoint 都遵循这条。
- **并发冲突重试与错误映射**：判断能否重试用 `zent.sql_driver.isRetryable(err)`（接受 `anyerror`，宽业务错误集直接传，不要手写 SQLSTATE 匹配）；可能死锁/序列化失败（`DeadlockDetected` / `SerializationFailure`）的多步写事务用 `zent.sql_driver.retryTx` / `retryTxCtx` 包裹**整个可重入 body**（body 必须幂等可重入，外发 HTTP/扣款等不可逆副作用放在提交后），不要失败后手工重开半截事务。HTTP 状态码映射用 `zent.sql_driver.classify(err)`（`Class`：`.capacity`→503、`.transient`→重试、`.constraint`→409/400、`.client`(`NotFound`)→404、`.statement`/`.bug`→500；完整映射表见 `docs/BEST_PRACTICES.md`「From an error to a status code」）。
- 关键分配路径用 `std.testing.allocator` + `std.testing.checkAllAllocationFailures`；copy-then-append 用内层 `errdefer` 作用域。
- 禁止 `catch unreachable`、删测试绕过失败；`errdefer` 清理部分初始化数组时按已初始化计数收尾（见 `zbp_guide(topic="quick")` §2.1）。

---

## 5. 跨方言红线（CI 是 SQLite + PG + MariaDB 10.11）

- 裸 SQL 占位符不翻译：PG `$1, $2…`，SQLite/MySQL `?`；动态拼 `WHERE` 时按 `args.len + 1` 重编号。**首选** `zent.sql_statement.render`（已构造好的 `[]const Value`）或 **`renderArgs`**（裸 Zig 值/`?T` 元组或切片，`null` 自动变 SQL NULL，整数自动 `.int`）；统一写 `?` 自动转 PG `$N` 并核对参数个数，不匹配直接 `error.ParamCountMismatch`（整数超 `i64` 范围报 `IntOutOfRange`）。
- 金额 `field.Decimal`（不用 `Float`）：其 Zig entity 字段类型是 ``[]const u8``（精确十进制文本，不是 `f64`；`export-schema` 的 `zig_type` 字段可核对），`toMaskedJson`/JSON 序列化默认输出带引号字符串，业务计算用 `zent.decimal.parseCents`/`parseScaledInt`（或 `formatCents`/`formatScaledInt`）转整数分/定点数运算，禁止转 `f64` 乘 100；MySQL `String` 是 `VARCHAR(255)`，`Text` 不能 `UNIQUE` / `DEFAULT` / 无前缀建索引；需要显式宽度用 `.VarChar(n)`。
- JOIN 中同名列（如 `is_delete`、`deleted_at`、`tenant_id`）必须限定表名；软删除统一 `deleted_at IS NULL`（或声明的 soft-delete 列）。
- PG 保留字（`key` / `order` / `values` / `user`）要加引号；`ON DUPLICATE KEY UPDATE` → `ON CONFLICT … DO UPDATE SET x = EXCLUDED.x`。
- `paged()` 的窗口统计排除行锁查询（PG 拒绝窗口函数与 `FOR UPDATE` 同句）；只写 `Offset` 不写 `Limit` 由 zent 补 dialect-safe 的 `LIMIT`。
- 本地验 MySQL 断言时请先 `docker compose up -d`（MariaDB 10.11 在 `:3307`），不要把 MySQL 8/9 的通过当成 CI 通过。

---

## 6. 强制验证闭环（没有证据不算完成）

按这个顺序执行，并在交付信息里贴出结果：

```bash
zig fmt --check src examples tests build.zig     # 或 zig-mcp: zig_fmt_check
zig build                                        # zig_build
zig build test --summary all                     # zig_test，std.testing.allocator，0 leaks
zig build test-integration --summary all         # SQLite 始终；PG/MySQL 有服务时跑
bash scripts/check-version.sh                    # 版本一致性
# zig-mcp 已接入时再跑：zig_zbp_lint（默认扫 src）
# 快速迭代：zig build test -Dtest-filter=<子串>（repeatable）
```

针对「AI 写的 SQL」的额外低成本门禁：

1. **裸 SQL 先离线预览、再 prepare**：
   - `./zig-out/bin/check_sql --preview --sql "SELECT ... WHERE a = ?" --param 1`（`examples/check_sql/cli.zig:312`）：无需数据库，把 `?` 模板渲染成 SQLite/MySQL/PostgreSQL 三份 SQL，并核对 `--param` 个数；`zig build` 后即可用。
   - `sql_statement.checkStatement`（`src/sql/statement.zig:204`）再对真实连接做 prepare-only 验证，不 step/execute；CLI 见 `examples/check_sql/cli.zig:99` 与 `zig build run-check-sql`。
   - `bash scripts/check-ai-sql.sh --self-test && bash scripts/check-ai-sql.sh examples`：静态检查裸调用是否接了 `zent.scope`、PG/MySQL 方言混用、JOIN 中未限定共享列与 `LIMIT` 无 `ORDER BY`（默认开启 `limit-without-order`，`--check-pagination` 再开末键 tiebreaker 检查，`--no-pagination` 关闭）；确有正当直通的调用标注 `// pagination: deterministic <reason>` 或 `// zent-scope: pass-through <reason>`。
   - `bash scripts/ai-sql-review.sh HEAD~1`：对一次 diff 自动跑「应用代码 scope lint → 完整 SQL 字面量的三方言离线预览 → 若设了 `$ZENT_DSN` 则 prepare-only 校验」，不执行任何语句。
2. **断言生成的 SQL 文本**：typed builder 用 `Selector.query()` / 测试 spy driver 的 `last_sql_owned`；裸 SQL 用 `zent.scope.withClause` 的输出字符串断言参数顺序、括号与表限定。
3. **真实结果闭环**：`zent.sql_testing.withSqliteMemory(std.testing.allocator, infos, body)`（`src/services/testing.zig`）一行完成 `:memory:` + `migrateSchema` + 关闭，0-leak 验证；真实 PG 用 `beginTx` + `defer rollback` 探针，并在事务外断言无残留；跨方言差异进 `tests/integration/dialect_matrix.zig`。
4. **静态形状扫描**：`zig_ast_query`（`empty_catch` / `catch_unreachable` / `undefined_init` / `unreachable_literal` / `panic`）+ `zig_zbp_lint`。
5. **OOM 泄漏回归**：新写装配路径补进 `src/test/allocation_failures*.zig`；列表增长 sweep 需要 `NoRemap` 包装以避免 Linux `mremap` 导致的 `NondeterministicMemoryUsage`。

---

## 7. Golden 模板索引（复制这些，别从零发明）

按「自然语言意图 → API → 三方言生成 SQL」查找时，先看 `docs/SQL_COOKBOOK.md`，再按下面的 `file:line` 读可运行代码。

| 模式 | 权威位置 | 它钉住什么 |
|---|---|---|
| Schema / comptime graph | `examples/start/main.zig:23`；`src/codegen/graph.zig` (`toSnakeCase`, `buildGraph`) | 名称派生四层一致、comptime 内省 |
| 机器可读 schema JSON | `src/graph/doc_exporter.zig` (`toJsonDoc`)；`examples/export_schema/main.zig` | logical/物理列名、三方言类型、边/索引/视图 |
| SQLite 测试脚手架 | `src/services/testing.zig` (`withSqliteMemory`)；`docs/BEST_PRACTICES.md` §8 | `:memory:` + `migrateSchema` + 0-leak 收尾 |
| entity → plain DTO 深拷贝 | `src/services/dto.zig`；`docs/BEST_PRACTICES.md` §2b；`docs/SQL_COOKBOOK.md` §8 | 可选字符串 dupe、`names` 映射、`.zero/.strict`、三种 `free` |
| 单表 CRUD / matched vs changed rows | `src/services/crud_helpers.zig:1143`、`:1230` | tuple predicate、MySQL 幂等写语义 |
| 分页与游标 | `src/codegen/query.zig:2743`、`:5673`；`src/services/crud_helpers.zig:831`、`:1856`、`:2525` | 窗口统计分页与回退、溢出钳制、keyset |
| `withStats` / `QueryStats` | `src/codegen/query.zig:1259`；`src/sql/driver.zig:566`；`src/sql/pool.zig:6437` | 每请求统计与事务计数 |
| `GroupBy`+`Aggregate`+`Scan` / `Modify`+`Scan` | `src/codegen/query.zig:6646`、`:7178`；`src/codegen/query_aggregate_test.zig` | DTO 投影、Modify 不能缩小拦截器 |
| `joinEdge` 受控 JOIN | `src/codegen/query.zig:1707`、`:5965`、`:6254` | 目标 scope 进 ON/WHERE、别名限定 |
| 多租户拦截器（create filler） | `examples/interceptor/main.zig:23` | `whereEq` 注入、显式值优先、DeinitClient |
| 裸 SQL + `zent.scope` | `tests/integration/postgres.zig:2739`；`tests/integration/sqlite.zig:4230`；`src/codegen/scope.zig:160`、`:475` | `alias` / `arg_index` / `withClause` |
| scope 边缘用例 | `src/codegen/scope.zig:972`、`:1015`、`:1131` | 顶层 OR、`--`/`#` 注释、复合语句拒绝 |
| 事务 / 重试 | `src/codegen/client.zig:690`、`:717`；`src/services/crud_helpers.zig:562`、`:2599`；`src/sql/driver.zig:873` | `defer tx.deinit()`、rollback warn、retryTxCtx |
| Pool / Lease / 指标 | `src/sql/pool.zig:1865`；`src/sql/pool_metrics.zig:172`；`tests/integration/pool.zig:18` | Lease 持有、onBorrowHold/onSlowQuery、stats |
| 可移植 raw SQL 渲染 | `src/base/dialect.zig:104`；`src/sql/statement.zig:103` | `?` → `$N`、参数个数核对 |
| raw SQL 检查器与离线预览 | `src/sql/statement.zig:204`；`examples/check_sql/cli.zig:99`、`:312`；`tests/integration/check_sql_cli.zig` | prepare-only、不执行、三方言 `--preview` |
| raw SQL 静态 linter | `scripts/check-ai-sql.sh`；`examples/start/main.zig:100` | scope 门禁、方言混用、pass-through 标注 |
| 按意图组织的可运行模式 | `examples/sql_patterns/main.zig`（`zig build run-sql-patterns`） | 租户拦截器、QueryOptions、raw+scope+render、tx+stats、paged |
| PR SQL 审查 | `scripts/ai-sql-review.sh` | diff → scope lint + 离线预览 + prepare-only |
| `UnknownField` 诊断 | `src/codegen/field_suggest.zig` | 最近字段/列名提示（编辑距离，无分配） |
| 三方言矩阵 | `tests/integration/dialect_matrix.zig:1463` | 同一操作在三方言上的统一答案 |
| OOM 泄漏 sweep | `src/test/allocation_failures_plan.zig:63`、`:1597` | `checkAllAllocationFailures` + `NoRemap` |

---

## 8. AI 作业节奏（一次只改一个文件/一个函数）

1. **计划**：输出「选哪层 API + 引用行号 + 要新增/更新的测试清单」，等确认或自行核对后动手。
2. **骨架**：先写最小可编译版本，跑 `zig build`；再逐步补逻辑。不要一次生成几百行再排查。
3. **修错**：只看第一条编译错误及对应行号，逐条修；日志太长只取前 40 行，不反复重读全量输出。
4. **证明**：改完贴出 §6 的验证命令与通过结果（含 0 leaks），再宣称完成。

可直接复用的提示词片段：

> 你是 zent（Zig 0.17.1）的实现者。开始写/改 `.zig` 前先调用 `zbp_guide(topic="quick")` 并阅读 `docs/AI_SQL_CONTRACT.md` 与 `docs/BEST_PRACTICES.md` 对应章节；不确定 API 先用 zig-mcp / 本地 stdlib 源码确认，禁止凭记忆。一次只改一个文件/一个函数，先最小骨架过 `zig build` 再补逻辑。宣称完成前必须实际通过 `zig fmt --check`、`zig build`、`zig build test`（0 leaks）、`zig build test-integration`、`zig_zbp_lint`，并贴出命令与结果；禁止 `catch unreachable` 或删测试绕过。

---

## 9. PR / 交付自检表（复制进提交说明）

- [ ] 0.17.1 事实锚定：未凭记忆写 stdlib API；不确定处已查 langref / ZLS / std 源码
- [ ] API 分层：单表走 typed builder；报表走 Modify/Scan；多表/特殊 SQL 才用裸驱动
- [ ] 裸 SQL 已接 `zent.scope.forClient` + `withClause`/`writeClause`，`alias` 与 `arg_index` 正确，无字符串拼租户
- [ ] builder 每步 `try` 核对过返回类型；field / column / `StorageKey` 未混用
- [ ] 所有权与释放配对（`All` / `AllOwned` / `PagedResult` / arena 不混）
- [ ] `rows.nextError()`、`rows_affected_known`、`textDup`、 borrowed row 生命周期均已处理
- [ ] `Tx` 恰好 `deinit` 一次；`ROLLBACK` 失败传播并 warn
- [ ] 方言占位符、MySQL TEXT/VARCHAR、Decimal、JOIN 列限定、MariaDB 差异已核对
- [ ] 新增/更新的 SQL 有文本断言 + SQLite/PG/MySQL 结果断言；关键路径补了 OOM sweep
- [ ] 含 `.Sensitive()` 字段的实体未直接裸 `std.json` 序列化，已用 `client.<entity>.toMaskedJson` 或剔除敏感字段的 DTO
- [ ] 分页查询都有显式 `ORDER BY` 且末键含唯一 tiebreaker（`paged()` 不加隐式排序）
- [ ] 期望单行写入时用 `SaveOne` / `ExecOne`，未丢弃行数静默放过 0 行更新
- [ ] 裸 SQL 已过 `check_sql --preview` 与 `scripts/check-ai-sql.sh`；`render()` 校验了参数个数
- [ ] `zig fmt --check` / `zig build` / `zig build test` / `zig build test-integration` / `zig_zbp_lint` 全绿（0 leaks）
