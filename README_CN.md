<div align="center">

<img src="assets/banner.svg" alt="zent — 零代码生成、编译期驱动的 Zig 实体框架与图 ORM" width="100%" />

<br />

<p>
  <strong>零外部代码生成、编译期驱动的 Zig 实体框架与图 ORM</strong><br />
  灵感源自 Meta 开源的 <a href="https://entgo.io/">ent</a> —— Schema 即代码、编译期静态类型安全、纳秒级热路径、零内存泄漏。
</p>

<p>
  <a href="https://github.com/chy3xyz/zent/actions/workflows/ci.yml"><img src="https://github.com/chy3xyz/zent/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <a href="https://github.com/chy3xyz/zent/releases/tag/v1.1.1"><img src="https://img.shields.io/badge/release-v1.1.1-f7a41d?style=flat" alt="Release v1.1.1" /></a>
  <a href="https://ziglang.org/"><img src="https://img.shields.io/badge/zig-0.17.1-f7a41d?style=flat&logo=zig&logoColor=white" alt="Zig 0.17.1" /></a>
  <img src="https://img.shields.io/badge/databases-SQLite%20%7C%20PostgreSQL%20%7C%20MySQL%20%7C%20MariaDB-38bdf8?style=flat" alt="Databases" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-34d399?style=flat" alt="MIT License" /></a>
</p>

<p>
  <a href="#为什么选择-zent">核心优势</a> •
  <a href="#性能基准">性能基准</a> •
  <a href="#快速开始">快速开始</a> •
  <a href="#核心特性">核心特性</a> •
  <a href="#分层架构">分层架构</a> •
  <a href="#消费者接线">接入指南</a> •
  <a href="README.md">English</a>
</p>

</div>

---

## 为什么选择 zent？

传统类型安全 ORM 往往需要在两条路之间妥协：要么维护**沉重的外部代码生成管线**（`go generate` / `prisma generate`，生成物淹没每次 `git diff`），要么依赖**运行时反射**把错误拖到线上才暴露。

**zent** 直接基于 Zig 的 `comptime` 元编程，将纯 Zig 编写的 Schema 定义在编译期直接合成强类型实体、链式查询/变更构造器、图关联遍历和差异式迁移引擎 —— **零外部代码生成、零 GC、显式内存所有权**。

| 核心支柱 | 你将获得 |
|---|---|
| **纯 `comptime`，零代码生成** | 用 Zig 直接定义实体、字段、边、索引与 Mixin；Client、谓词与 Builder 在编译期即时生成，无需 CLI、无过时生成文件。 |
| **纳秒级热路径** | PG/MySQL 参数栈上绑定、SoA 预编译语句缓存（**27 ns** 命中）、列映射计划缓存（100 行无分配仅 **20 ns**）、Arena 整页分配（`AllIn` / `ScanIn`）。 |
| **三方言生产级对齐** | SQLite（一等支持）、PostgreSQL（含 `pgvector`、`JSONB`、`UUID`、读写分离副本及 HeliosDB Nano 等 PG-wire 服务端）、MySQL / MariaDB，均由 CI 真库容器持续门禁。 |
| **默认安全与零泄漏** | 内置多租户 `Interceptors`、Fail-Closed 隐私策略 + `DataScopeFilter`、`zent.scope` 原生 SQL 护栏、`checkStatement` 仅预编译静态校验，以及全路径 OOM 零泄漏验证。 |

---

## 性能基准

通过 `zig build benchmark` 实测（`ReleaseFast`，基线文件 [`scripts/benchmark-baseline.txt`](scripts/benchmark-baseline.txt)）。每次提交在 CI 中还会自动执行同机 A/B 性能防退化门禁（`Benchmark regression canary`）。

| 模块 | 基准项 | 耗时 | 说明 |
|---|---|---:|---|
| **语句缓存** | `cache/take_return` | **25 ns** | 借出并归还预编译语句槽位 |
| | `cache/hit` | **27 ns** | SoA 哈希查找命中 |
| | `cache/evict_churn` | **98 ns** | 高频淘汰与换入 |
| **SQL 构建** | `builder/simple_select` | **70 ns** | 参数化简单 `SELECT` 拼接 |
| | `builder/complex_where` | **183 ns** | 复杂多条件 `WHERE` 组装 |
| **行扫描** | `scan/batch_100_no_alloc` | **20 ns** | 缓存列计划 100 行无堆分配扫描 |
| | `scan/single_entity` | **60 ns** | 单实体完整扫描 |
| | `scan/batch_100` | **3.34 µs** | 100 行批量扫描含容器分配（~33 ns/行） |
| **连接池** | `pool/borrow_release_no_health` | **112 ns** | 无健康检查借还 |
| | `pool/borrow_release` | **646 ns** | 含健康检查借还 |
| **端到端** | `upsert/save_or_update` | **9.48 µs** | SQLite 单次 Upsert 往返 |
| | `eager/with_edge_o2m` | **141.5 µs** | SQLite O2M 关联预加载完整查询 |

---

## 快速开始

### 环境要求

- **Zig `0.17.1`（正式版）** 或更新 —— CI 与 `build.zig.zon` 的 `minimum_zig_version` 均已锁定（可用 `zig env` 检查）。
- SQLite3 开发库（使用 PostgreSQL / MySQL 时可选安装 `libpq` / `libmariadb-dev`）。

### 1. 用代码定义 Schema

```zig
const zent = @import("zent");
const field = zent.core.field;
const edge = zent.core.edge;
const Schema = zent.core.schema.Schema;

const UserSettings = struct {
    theme: []const u8,
    notifications: bool,
};

const User = Schema("User", .{
    .fields = &.{
        field.Int("age").Positive(),
        field.String("name").Default("unknown"),
        field.Enum("status", &.{ "active", "inactive" }),
        field.JSON("settings", UserSettings),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

const Car = Schema("Car", .{
    .fields = &.{
        field.String("model"),
        field.Time("registered_at"),
    },
});

pub const UserWithEdges = struct {
    pub const schema_name = User.schema_name;
    pub const fields = User.fields;
    pub const edges = &.{edge.To("cars", Car)};
    pub const indexes = User.indexes;
};
```

### 2. 20 行完成建表、写入与类型安全查询

```zig
const std = @import("std");
const zent = @import("zent");

pub fn main() !void {
    const allocator = std.heap.page_allocator;

    // 1. 打开数据库并构建编译期 Schema 图
    var drv = try zent.sql_sqlite.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const graph = comptime zent.codegen.graph.buildGraph(&.{ UserWithEdges, Car });
    try zent.migrate.migrateSchema(allocator, drv.asDriver(), graph.types);

    // 2. 生成强类型 Client 并写入实体
    var client = zent.codegen.client.makeClient(graph.types, allocator, drv.asDriver());

    var create = try client.user.Create();
    defer create.deinit();
    _ = try create.setFieldValue("name", "Alice");
    _ = try create.setFieldValue("age", 30);
    _ = try create.setFieldValue("status", "active");
    _ = try create.setFieldValue("settings", UserSettings{ .theme = "dark", .notifications = true });
    var saved = try create.Save();
    defer client.user.deinitRow(&saved);

    // 3. 链式查询 + 一键释放（也支持 `AllIn(&arena)` 整页零逐行释放）
    var q = client.user.Query();
    defer q.deinit();
    _ = try q.Where(.{client.user.predicates.ageEQ(.{ .int = 30 })});
    var users = try q.AllOwned();
    defer users.deinit();
}
```

### 3. 业务极简 Helper 与 Schema 工具链

```zig
// 单行 CRUD 与分页助手
var u = try zent.crud_helpers.get(client.user, 100);
if (try zent.crud_helpers.exists(client.user, .{ preds.emailEQ("alice@example.com") })) { ... }
var page = try zent.crud_helpers.paginated(client.category, .{ preds.statusEQ(1) }, 1, 20);

// 直接从编译期 Schema 图导出 Mermaid ER 图
const diagram = try zent.graph.mermaid.toMermaid(allocator, graph.types);
defer allocator.free(diagram);

// 一键生成 Markdown 数据字典
const doc = try zent.graph.doc_exporter.toMarkdownDoc(allocator, graph.types, .{ .title = "数据库数据字典" });
defer allocator.free(doc);
```

### 运行内置示例与测试

```bash
git clone https://github.com/chy3xyz/zent.git && cd zent

zig build test            # 820+ 单元测试（强制零泄漏）
zig build test -Dtest-filter=pool  # 按测试名子串过滤（可重复）
zig build run-start       # Schema 内省 + CRUD 冒烟测试
zig build run-complex     # 电商高级 SQL 演示
zig build run-pool        # 连接池演示
zig build run-interceptor # 多租户透明查询改写演示
zig build run-check-sql   # 原始 SQL 静态预编译检查 CLI
zig build run-gen-schema  # SQL DDL / 线上库 → Zig Schema 反向生成 CLI
zig build benchmark       # ReleaseFast 微基准测试
```

---

## 核心特性

- **编译期 Schema 与代码生成**：字段、枚举、JSON、`pgvector`、软删除、乐观锁版本、Mixin、组合/部分索引、O2O / O2M / M2M / Through 边关系，全部在编译期静态校验。
- **Fluent 查询与报表 DTO**：关联预加载（`WithEdge`）、受控 `joinEdge`、`GroupBy` + `Aggregate`、ent 风格 `Query.Modify` + `Scan`/`ScanStrict`/`ScanIn`/`ScanInt`、多表 `Update.Modify` + `as`/`join`、`Update.setExpr`、`SaveOrUpdateOnWith`、`ForUpdateWith` 与 `EntQL` 表达式解析器。
- **生产级连接池与拓扑**：`ConnPool`（绝不持锁做握手/健康检查/回滚/关闭、预热、有界等待、Prometheus 指标桥接）、`ReadWritePool`（主从读写分离 + 粘性主库 + 副本熔断）、`ShardRouter` / `ShardSet`、事务性 `Outbox`。
- **安全差异式迁移引擎**：线上 Catalog 内省、漂移检测（`checkSchema`）、与真实迁移共用规划器的 `dryRun`、逐语句 Savepoint 防护、分布式咨询锁、视图与迁移历史表。
- **安全与多租户隔离**：运行时 `Hooks`、`Interceptors`（`(column, value)` 去重的透明租户注入）、Fail-Closed `Privacy Policy` + `DataScopeFilter`、原生 SQL 护栏 `zent.scope`，以及仅预编译不执行的 `checkStatement` 校验器。
- **清晰的显式内存所有权**：`AllOwned()` / `deinitRows()` / `deinitRow()`、Arena 整页分配（`AllIn`/`FirstIn`/`SaveIn`/`ScanIn`）、零拷贝借用视图 + `textDup`/`blobDup`，以及 `std.testing.checkAllAllocationFailures` 全链路 OOM 零泄漏验证。

---

## 分层架构

`zent` 采用严格的**无环 DAG 分层**——每层仅向下依赖，确保 `base` 与 `core` 保持零外部依赖：

```mermaid
flowchart TB
    root["root.zig（公共导出入口）"]
    services["services — crud · crud_helpers · outbox · shard · helpers"]
    migrate["migrate — ddl · introspect · drift · planner · history"]
    mid["sql · graph · runtime · privacy · entql"]
    codegen["codegen — 编译期图 IR · entity · client · query · mutations · scope"]
    core_ir["core（Schema/Field/Edge/Index/Mixin）& ir（TypeInfo IR）"]
    base["base — value · dialect · log · budget（仅依赖 std）"]

    root --> services --> migrate --> mid --> codegen --> core_ir --> base
```

完整分层说明与内存所有权契约请见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)。

---

## 与 `ent` (Go) 的对比

| 能力维度 | `ent` (Go) | `zent` (Zig) |
|---|---|---|
| Schema 即代码 | ✅ | ✅ |
| 静态类型 API | ✅ 外部 `go generate` | ✅ **零代码生成 `comptime`** |
| 运行时与内存模型 | GC 托管 | **零 GC · 显式 Allocator 与 Arena 整页** |
| 图遍历与关联预加载 | ✅ | ✅（`WithEdge` / `QueryEdge` / `joinEdge`） |
| 报表 DTO 与 `Modify` | ✅ | ✅（`Query.Modify` + `Scan`/`ScanStrict`、`Update.Modify`） |
| 自动迁移与漂移检测 | ✅（需 Atlas CLI） | ✅ **原生内置**差异规划、Savepoint 防护、漂移校验 |
| 隐私策略与多租户拦截 | ✅ | ✅ Fail-Closed Privacy + `DataScopeFilter` + `zent.scope` |
| 生产拓扑（池 / 读写分离 / 分片 / Outbox） | 需组合第三方库 | ✅ **开箱即用**（`ConnPool` / `ReadWritePool` / `ShardSet` / `Outbox`） |
| 支持数据库 | SQLite、PostgreSQL、MySQL | ✅ SQLite、PostgreSQL（`pgvector` / PG-wire）、MySQL / MariaDB |
| Schema 文档导出 | 外部工具 | ✅ 内置 Mermaid ER 图与 Markdown 数据字典 |

---

## 消费者接线

把 `zent` 作为依赖加入，并仅链接**你自己使用**的数据库驱动——库本身从不强制消费者链接 C 库：

```zig
// build.zig.zon
.zent = .{
    // 优先使用 git 依赖：GitHub tarball 归档可能跨 fetch 发生 hash 漂移，
    // 而锁定到 tag/commit ref 始终解析到完全一致的内容。
    .url = "git+https://github.com/chy3xyz/zent.git#v1.1.1",
    .hash = "…", // 运行 `zig fetch --save <url>` 自动填充
},

// build.zig
const zent_dep = b.dependency("zent", .{ .target = target, .optimize = optimize });
mod.addImport("zent", zent_dep.module("zent"));

// 使用 zent 内置的驱动发现与交叉编译规则链接驱动：
const zent_build = b.lazyImport(@This(), "zent").?;
zent_build.linkDrivers(b, mod, target, .{}); // 例如只链 SQLite：.{ .pg = false }
```

### 版本锁定策略

| Ref 类型 | 含义 | 适用场景 |
|---|---|---|
| `#vX.Y.Z`（**正式版**） | 含版本号（`zent.version`）、CHANGELOG 与 GitHub Release | 生产环境（升级前可阅读完整变更记录） |
| `#snap-YYYY-MM-DD`（**快照 tag**） | 指向 `main` 上通过全部 CI 的精确提交 | 提前获取未发版修复、问题二分、或锁定当日已验证主干 |

每次升级后刷新锁定 hash：

```bash
zig fetch --save git+https://github.com/chy3xyz/zent.git#v1.1.1
```

---

## 工程与运维深潜

<details>
<summary><strong>交叉编译（XCOMPILE_ROOT / sysroot / 单驱动覆盖）</strong></summary>

驱动发现始终面向**目标平台**而非构建机：`pg_config`、`pkg-config` 与 Homebrew 前缀仅在目标等于本机时查询，防止 Linux 交叉链接混入 macOS Mach-O 归档。指向目标 sysroot 即可：

```bash
XCOMPILE_ROOT=/path/to/sysroot zig build -Dtarget=aarch64-linux-gnu
```

- `XCOMPILE_ROOT`（或 `ZENT_XROOT`）会自动查找 `usr/include[/postgresql]`、`usr/include[/mariadb]` 与 `usr/lib/<multiarch>`、`lib/<multiarch>`、`usr/lib64`、`usr/lib`。
- 单驱动覆盖：`ZENT_PG_INCLUDE_DIR` / `ZENT_PG_LIB_DIR`、`ZENT_MYSQL_INCLUDE_DIR` / `ZENT_MYSQL_LIB_DIR`。
- 父包 `build.zig` 驱动构建时，可直接转发 `.xroot = root` 给 `b.dependency("zent", .{ ..., .xroot = root })` 及 `linkDrivers(..., .{ .root = root })`。
- MySQL 优先探测 `libmariadb` 再回退 `libmysqlclient`（Debian sysroot 需安装 `libmariadb-dev`）。

</details>

<details>
<summary><strong>构建成本与小内存机器优化</strong></summary>

消费者**首次**构建的主要开销是 C 驱动头文件的 `translate-c`（每个启用的驱动独立进程），而非 `zent` 的 comptime 代码生成（80 实体项目热缓存约 13 s / 384 MB，每实体线性增量仅约 +1.4 MB / +0.1 s）。

1. **只翻译你要链接的驱动**：

   ```zig
   const zent = b.dependency("zent", .{
       .target = target,
       .optimize = optimize,
       .sqlite = false, // 例如仅部署 PostgreSQL
       .mysql = false,
   });
   ```

2. **持久化 `ZIG_GLOBAL_CACHE_DIR`**，让头文件翻译从“每次构建”变为“每台机器一次”（一套驱动约 75 MB）。
3. **小内存 VM 限制并发**：使用 `zig build -j2`（或 `-j1`）。

</details>

---

## 文档导航

| 文档 | 说明 |
|---|---|
| [docs/BEST_PRACTICES.md](docs/BEST_PRACTICES.md) | 生产最佳实践、原生 SQL 作用域与跨方言避坑指南 |
| [docs/ONLINE_DDL.md](docs/ONLINE_DDL.md) | 在线 DDL、expand/contract 迁移与各数据库锁行为 |
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | 分层 DAG 架构图与内存所有权契约 |
| [docs/UPGRADING.md](docs/UPGRADING.md) | 跨版本升级指南 |
| [docs/RELEASING.md](docs/RELEASING.md) | 正式版与快照 tag 发版规范 |
| [CHANGELOG.md](CHANGELOG.md) | 完整变更历史（当前版本：**v1.1.1**） |

---

## 路线图

- [x] Comptime Schema、图 IR、实体与链式 Query / Mutation 代码生成
- [x] SQLite、PostgreSQL（`pgvector` / `JSONB` / `UUID` / PG-wire）与 MySQL / MariaDB 驱动
- [x] 差异式迁移引擎（增删改列、视图、漂移检测、Savepoint 防护）
- [x] Hooks、隐私策略、`DataScopeFilter` 与多租户 Interceptors
- [x] 生产级 `ConnPool`、`ReadWritePool`、`ShardSet` 与事务性 `Outbox`
- [x] 报表 DTO（`Query.Modify` + `Scan`、`Update.Modify`）与静态 SQL 检查器（`checkStatement`）
- [x] SQL DDL / 线上库 → Zig Schema 反向生成引擎与 CLI（`zent.migrate.reverse`、`gen_schema`）
- [x] PostgreSQL 二进制线协议（`resultFormat=1`）与 `COPY FROM STDIN` 批量流式写入（`PostgresDriver.copyFrom` / `beginCopyIn`）

---

## 参与贡献与许可证

- 欢迎提交 Issue 与 Pull Request！详见 [CONTRIBUTING.md](CONTRIBUTING.md)、[CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md) 与 [SECURITY.md](SECURITY.md)。
- 基于 [MIT License](LICENSE) 开源。
- 灵感致敬 Meta 开源的 Go 实体框架 [ent](https://entgo.io/)。

<div align="center">
  <sub>如果 zent 在 Zig 项目中帮到了你，欢迎点一颗 ⭐ 支持！</sub>
</div>
