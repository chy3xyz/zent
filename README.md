<div align="center">

<img src="assets/banner.svg" alt="zent — Zero-codegen, comptime-driven Entity Framework & Graph ORM for Zig" width="100%" />

<br />

<p>
  <strong>Zero-codegen, comptime-driven Entity Framework &amp; Graph ORM for Zig</strong><br />
  Inspired by Meta's <a href="https://entgo.io/">ent</a> — schema-as-code, compile-time type safety, nanosecond hot paths, and zero memory leaks.
</p>

<p>
  <a href="https://github.com/chy3xyz/zent/actions/workflows/ci.yml"><img src="https://github.com/chy3xyz/zent/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <a href="https://github.com/chy3xyz/zent/releases/tag/v1.1.1"><img src="https://img.shields.io/badge/release-v1.1.1-f7a41d?style=flat" alt="Release v1.1.1" /></a>
  <a href="https://ziglang.org/"><img src="https://img.shields.io/badge/zig-0.17.1-f7a41d?style=flat&logo=zig&logoColor=white" alt="Zig 0.17.1" /></a>
  <img src="https://img.shields.io/badge/databases-SQLite%20%7C%20PostgreSQL%20%7C%20MySQL%20%7C%20MariaDB-38bdf8?style=flat" alt="Databases" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-34d399?style=flat" alt="MIT License" /></a>
</p>

<p>
  <a href="#why-zent">Why zent</a> •
  <a href="#benchmarks">Benchmarks</a> •
  <a href="#quick-start">Quick Start</a> •
  <a href="#features">Features</a> •
  <a href="#architecture">Architecture</a> •
  <a href="#consumer-wiring">Install</a> •
  <a href="README_CN.md">简体中文</a>
</p>

</div>

---

## Why zent?

Most typed ORMs make you choose between **heavy external code-generation pipelines** (`go generate`, `prisma generate`, generated files cluttering every `git diff`) or **runtime reflection** that hides bugs until production.

**zent** uses Zig's `comptime` to turn plain Zig schema declarations directly into statically typed entities, fluent query/mutation builders, graph traversals, and diff-based migrations — with **zero external codegen**, **zero GC**, and **explicit memory ownership**.

| Pillar | What you get |
|---|---|
| **Pure `comptime`, Zero Codegen** | Define schemas, edges, indexes, and mixins in Zig. Clients, predicates, and builders are synthesized at compile time — no CLI step, no stale generated files. |
| **Nanosecond Hot Path** | Stack-backed PG/MySQL parameter binds, SoA prepared-statement cache (**27 ns** hit), cached column scan plans (**20 ns** / 100 rows no-alloc), and one-shot Arena pages (`AllIn` / `ScanIn`). |
| **True 3-Dialect Parity** | SQLite (first-class), PostgreSQL (with `pgvector`, `JSONB`, `UUID`, read replicas, and PG-wire servers like HeliosDB Nano), and MySQL / MariaDB — all gated by live CI containers. |
| **Security & Correctness by Default** | Multi-tenant `Interceptors`, fail-closed `Privacy Policy` + `DataScopeFilter`, `zent.scope` raw-SQL guardrails, `checkStatement` prepare-only SQL validator, and OOM-tested 0-leak guarantees. |

---

## Benchmarks

Measured with `zig build benchmark` (`ReleaseFast`, from [`scripts/benchmark-baseline.txt`](scripts/benchmark-baseline.txt)). Every commit is also gated in CI by an automated same-runner A/B regression canary (`Benchmark regression canary`).

| Area | Benchmark | Latency | Notes |
|---|---|---:|---|
| **Prepared Cache** | `cache/take_return` | **25 ns** | Borrow & return prepared statement slot |
| | `cache/hit` | **27 ns** | SoA hash lookup hit |
| | `cache/evict_churn` | **98 ns** | Cache eviction & re-insert under churn |
| **SQL Builder** | `builder/simple_select` | **70 ns** | Simple parameterized `SELECT` |
| | `builder/complex_where` | **183 ns** | Multi-predicate `WHERE` assembly |
| **Row Scanner** | `scan/batch_100_no_alloc` | **20 ns** | 100-row scan on cached column plan (no heap alloc) |
| | `scan/single_entity` | **60 ns** | Single entity scan |
| | `scan/batch_100` | **3.34 µs** | 100-row scan with result container (~33 ns/row) |
| **Connection Pool** | `pool/borrow_release_no_health` | **112 ns** | Mutex-backed borrow & release |
| | `pool/borrow_release` | **646 ns** | Borrow & release with health check |
| **End-to-End** | `upsert/save_or_update` | **9.48 µs** | Upsert round-trip on SQLite |
| | `eager/with_edge_o2m` | **141.5 µs** | O2M eager-loaded graph query on SQLite |

---

## Quick Start

### Prerequisites

- **Zig `0.17.1` (stable)** or newer — pinned in CI and `build.zig.zon`'s `minimum_zig_version` (check with `zig env`).
- SQLite3 development libraries (plus optional `libpq` / `libmariadb-dev` when targeting PostgreSQL / MySQL).

### 1. Define Your Schema as Code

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

### 2. Migrate & Query in 20 Lines

```zig
const std = @import("std");
const zent = @import("zent");

pub fn main() !void {
    const allocator = std.heap.page_allocator;

    // 1. Open database & build comptime schema graph
    var drv = try zent.sql_sqlite.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const graph = comptime zent.codegen.graph.buildGraph(&.{ UserWithEdges, Car });
    try zent.migrate.migrateSchema(allocator, drv.asDriver(), graph.types);

    // 2. Create typed client & insert an entity
    var client = zent.codegen.client.makeClient(graph.types, allocator, drv.asDriver());

    var create = try client.user.Create();
    defer create.deinit();
    _ = try create.setFieldValue("name", "Alice");
    _ = try create.setFieldValue("age", 30);
    _ = try create.setFieldValue("status", "active");
    _ = try create.setFieldValue("settings", UserSettings{ .theme = "dark", .notifications = true });
    var saved = try create.Save();
    defer client.user.deinitRow(&saved);

    // 3. Fluent query with one-call owned cleanup (or use `AllIn(&arena)` for zero per-row frees)
    var q = client.user.Query();
    defer q.deinit();
    _ = try q.Where(.{client.user.predicates.ageEQ(.{ .int = 30 })});
    var users = try q.AllOwned();
    defer users.deinit();
}
```

### 3. Ergonomic Helpers & Schema Tooling

```zig
// One-line CRUD & pagination helpers
var u = try zent.crud_helpers.get(client.user, 100);
if (try zent.crud_helpers.exists(client.user, .{ preds.emailEQ("alice@example.com") })) { ... }
var page = try zent.crud_helpers.paginated(client.category, .{ preds.statusEQ(1) }, 1, 20);

// Export Mermaid ER diagram directly from your comptime graph
const diagram = try zent.graph.mermaid.toMermaid(allocator, graph.types);
defer allocator.free(diagram);

// Export Markdown Data Dictionary
const doc = try zent.graph.doc_exporter.toMarkdownDoc(allocator, graph.types, .{ .title = "DB Schema" });
defer allocator.free(doc);
```

### Try the Built-in Examples & Suites

```bash
git clone https://github.com/chy3xyz/zent.git && cd zent

zig build test            # 820+ unit tests (0 leaks enforced)
zig build test -Dtest-filter=pool  # narrow by test-name substring (repeatable)
zig build run-start       # Schema introspection + CRUD smoke test
zig build run-complex     # E-commerce demo with advanced SQL
zig build run-pool        # Connection-pool demo
zig build run-interceptor # Multi-tenant query-rewriting demo
zig build run-check-sql   # Static raw-SQL validator CLI
zig build run-gen-schema  # SQL DDL / live DB -> Zig schema reverse generator CLI
zig build benchmark       # ReleaseFast micro-benchmarks
```

---

## Features

- **Comptime Schema & Codegen**: Fields, enums, JSON, `pgvector`, soft-delete, optimistic-lock version, mixins, composite/partial indexes, O2O / O2M / M2M / Through edges — all checked at compile time.
- **Fluent Queries & Report DTOs**: Eager edge loading (`WithEdge`), controlled `joinEdge`, `GroupBy` + `Aggregate`, ent-style `Query.Modify` + `Scan` / `ScanStrict` / `ScanIn` / `ScanInt`, `Update.Modify` + `as`/`join`, `Update.setExpr`, `SaveOrUpdateOnWith`, `ForUpdateWith`, and `EntQL` expression parser.
- **Production Pool & Topology**: `ConnPool` (no lock held across connect/ping/rollback/close, warmup, wait budgets, Prometheus metrics bridge), `ReadWritePool` (primary + read replicas with sticky-primary & replica circuit breaker), `ShardRouter` / `ShardSet`, and transactional `Outbox`.
- **Safe Diff-Based Migrations**: Live catalog introspection, drift checks (`checkSchema`), dry-run plans sharing one planner, per-statement savepoint guards, advisory locks, views, and migration history tables.
- **Security & Multi-Tenancy**: Runtime `Hooks`, `Interceptors` (transparent tenant rewriting with `(column, value)` dedupe), fail-closed `Privacy Policy` + `DataScopeFilter`, `zent.scope` for raw SQL, and `checkStatement` prepare-only SQL validation.
- **Explicit Memory Ownership**: `AllOwned()` / `deinitRows()` / `deinitRow()`, one-shot Arena pages (`AllIn`, `FirstIn`, `SaveIn`, `ScanIn`), borrowed row views with `textDup`/`blobDup`, and exhaustive OOM testing via `std.testing.checkAllAllocationFailures`.

---

## Architecture

`zent` is structured as a strict **acyclic DAG** — every layer imports strictly downward, keeping `base` and `core` dependency-free:

```mermaid
flowchart TB
    root["root.zig (Public API)"]
    services["services — crud · crud_helpers · outbox · shard · helpers"]
    migrate["migrate — ddl · introspect · drift · planner · history"]
    mid["sql · graph · runtime · privacy · entql"]
    codegen["codegen — comptime graph · entity · client · query · mutations · scope"]
    core_ir["core (Schema/Field/Edge/Index/Mixin) & ir (TypeInfo IR)"]
    base["base — value · dialect · log · budget (std only)"]

    root --> services --> migrate --> mid --> codegen --> core_ir --> base
```

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the full layer map and memory ownership contract.

---

## Comparison with `ent` (Go)

| Capability | `ent` (Go) | `zent` (Zig) |
|---|---|---|
| Schema as Code | ✅ | ✅ |
| Statically Typed API | ✅ External `go generate` | ✅ **Zero-codegen `comptime`** |
| Runtime & Memory | Garbage-collected | **Zero GC · explicit allocators & Arena pages** |
| Graph Traversal & Eager Loading | ✅ | ✅ (`WithEdge`, `QueryEdge`, `joinEdge`) |
| Report DTOs & `Modify` | ✅ | ✅ (`Query.Modify` + `Scan`/`ScanStrict`, `Update.Modify`) |
| Migrations & Drift Detection | ✅ (Atlas CLI) | ✅ **Built-in** diff planner, savepoint guards, drift checks |
| Privacy & Multi-Tenant Interceptors | ✅ | ✅ Fail-closed Privacy + `DataScopeFilter` + `zent.scope` |
| Topology (Pool / Replicas / Sharding / Outbox) | External libraries | ✅ **Batteries included** (`ConnPool`, `ReadWritePool`, `ShardSet`, `Outbox`) |
| Databases | SQLite, PostgreSQL, MySQL | ✅ SQLite, PostgreSQL (`pgvector`, PG-wire), MySQL / MariaDB |
| Schema Docs Export | External tools | ✅ Built-in Mermaid ER & Markdown Data Dictionary |

---

## Consumer Wiring

Add `zent` as a dependency and link only the driver **you** use — the library never forces C linkage on consumers:

```zig
// build.zig.zon
.zent = .{
    // Prefer the git dependency: GitHub tarball archives can hash-churn across
    // fetches, while a pinned tag/commit ref always resolves identically.
    .url = "git+https://github.com/chy3xyz/zent.git#v1.1.1",
    .hash = "…", // run `zig fetch --save <url>` to fill this in
},

// build.zig
const zent_dep = b.dependency("zent", .{ .target = target, .optimize = optimize });
mod.addImport("zent", zent_dep.module("zent"));

// Link the same drivers zent translated, including cross-compile rules:
const zent_build = b.lazyImport(@This(), "zent").?;
zent_build.linkDrivers(b, mod, target, .{}); // e.g. `.{ .pg = false }` to narrow
```

### Which Ref to Pin

| Ref | What it is | When to pin it |
|---|---|---|
| `#vX.Y.Z` (**release**) | Versioned (`zent.version`), CHANGELOG section, GitHub Release | Production — read the changelog before upgrading |
| `#snap-YYYY-MM-DD` (**snapshot**) | Exact CI-green commit on `main`, no version bump | Need an unreleased fix, bisecting, or pinning today's verified `main` |

Refresh your locked hash after upgrading:

```bash
zig fetch --save git+https://github.com/chy3xyz/zent.git#v1.1.1
```

---

## Operational Deep-Dives

<details>
<summary><strong>Cross-Compiling (XCOMPILE_ROOT / sysroot / per-driver overrides)</strong></summary>

Driver discovery asks **the target**, never the build machine. `pg_config`, `pkg-config`, and Homebrew prefixes are consulted only when the target *is* the host, so a Linux link line never receives a macOS Mach-O archive. Point a cross build at the target's sysroot:

```bash
XCOMPILE_ROOT=/path/to/sysroot zig build -Dtarget=aarch64-linux-gnu
```

- `XCOMPILE_ROOT` (or `ZENT_XROOT`) is searched for `usr/include[/postgresql]`, `usr/include[/mariadb]`, and libraries under `usr/lib/<multiarch>`, `lib/<multiarch>`, `usr/lib64`, or `usr/lib`.
- Per-driver overrides: `ZENT_PG_INCLUDE_DIR` / `ZENT_PG_LIB_DIR` and `ZENT_MYSQL_INCLUDE_DIR` / `ZENT_MYSQL_LIB_DIR`.
- When driven by a parent `build.zig`, forward `.xroot = root` to `b.dependency("zent", .{ .target = target, .optimize = optimize, .xroot = root })` and `.{ .root = root }` to `linkDrivers(...)`.
- MySQL probes `libmariadb` before `libmysqlclient` (so a Debian sysroot needs `libmariadb-dev`).

</details>

<details>
<summary><strong>PostgreSQL-Wire Compatible Servers (e.g. HeliosDB Nano)</strong></summary>

`zent` speaks PostgreSQL v3 wire protocol through `PostgresDriver`, so any wire-compatible server works out of the box (continuously gated in CI by `scripts/check-pg-wire.sh` against **HeliosDB Nano**):

```bash
curl -LO https://github.com/HeliosDatabase/HeliosDB-Nano/releases/download/v4.41.1/heliosdb-nano-v4.41.1-$(uname -m)-linux.tar.gz
tar xzf heliosdb-nano-*.tar.gz && ./heliosdb-nano start --port 5432 --listen 127.0.0.1
```

- **Raw `?` SQL translation**: Fluent builders render `$1, $2, …` automatically; for raw SQL written with `?`, translate in one call:

  ```zig
  const translated = try zent.sql_dialect.translatePlaceholdersAlloc(
      .postgres, allocator, "SELECT * FROM orders WHERE status = ? AND paid_at < ?",
  );
  defer allocator.free(translated);
  ```

- **Graceful catalog degradation**: Missing `pg_am` (index key columns), `pg_proc` (FK comparison), or `pg_extension` (extension precheck) degrade with a warning rather than aborting the transaction; unsupported DDL statements run under per-statement savepoints and return `error.MigrationStatementRejected`.

</details>

<details>
<summary><strong>Build Cost & Tuning on Small Build Hosts</strong></summary>

Most of a consumer's **first** build is `translate-c` over C driver headers (one process per enabled driver), not `zent`'s comptime codegen (~+1.4 MB and ~+0.1 s per entity on an 80-entity project, warm cache ~13 s / ~384 MB).

1. **Translate only the drivers you link**:

   ```zig
   const zent = b.dependency("zent", .{
       .target = target,
       .optimize = optimize,
       .sqlite = false, // e.g. PostgreSQL-only deployment
       .mysql = false,
   });
   ```

2. **Persist `ZIG_GLOBAL_CACHE_DIR`** so header translation happens once per machine (~75 MB per driver set).
3. **Cap parallelism** on memory-tight VMs with `zig build -j2` (or `-j1`).

</details>

---

## Documentation

| Guide | Description |
|---|---|
| [docs/BEST_PRACTICES.md](docs/BEST_PRACTICES.md) | Production patterns, raw-SQL scoping, multi-dialect pitfalls |
| [docs/ONLINE_DDL.md](docs/ONLINE_DDL.md) | Online DDL, expand/contract migrations, dialect lock caveats |
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | Layer DAG map and memory ownership contract |
| [docs/UPGRADING.md](docs/UPGRADING.md) | Version-by-version migration guide |
| [docs/RELEASING.md](docs/RELEASING.md) | Release vs. snapshot tag workflow |
| [CHANGELOG.md](CHANGELOG.md) | Full release history (current: **v1.1.1**) |

---

## Roadmap

- [x] Comptime Schema, Graph IR, Entity & Fluent Query/Mutation Codegen
- [x] SQLite, PostgreSQL (`pgvector`, `JSONB`, `UUID`, PG-wire), and MySQL / MariaDB Drivers
- [x] Diff-based Migration Engine (add/drop/alter columns, views, drift checks, savepoint guards)
- [x] Hooks, Privacy Policies, DataScopeFilter & Multi-Tenant Interceptors
- [x] Production `ConnPool`, `ReadWritePool`, `ShardSet`, and Transactional `Outbox`
- [x] Report DTOs (`Query.Modify` + `Scan`, `Update.Modify`) & Static SQL Checker (`checkStatement`)
- [x] CLI tool & library API for SQL DDL / live DB → Zig schema reverse generation (`zent.migrate.reverse`, `gen_schema`)
- [x] PostgreSQL binary wire protocol (`resultFormat=1`) & `COPY FROM STDIN` bulk ingestion (`PostgresDriver.copyFrom` / `beginCopyIn`)

---

## Contributing & License

- Contributions are welcome! See [CONTRIBUTING.md](CONTRIBUTING.md), [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md), and [SECURITY.md](SECURITY.md).
- Released under the [MIT License](LICENSE).
- Inspired by [ent](https://entgo.io/) — Meta's open-source Go entity framework.

<div align="center">
  <sub>If zent saves you time in Zig, consider giving it a ⭐ on GitHub!</sub>
</div>
