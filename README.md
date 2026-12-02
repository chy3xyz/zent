# zent

A Zig language implementation of an Entity Framework, inspired by [ent](https://entgo.io/).

[中文版本](README_CN.md)

Current release: **v0.97.6** (package version synced to tags; see `scripts/release.sh`).

## Features

- **Schema as Code**: Define entities, fields, edges, and indexes directly in Zig code
- **Full Static Type Safety**: All query and mutation builders are type-safe at compile time
- **Comptime Driven**: Leverages Zig's comptime meta-programming capabilities, no external code generation tools needed
- **SQL First**: SQLite (first-class), PostgreSQL and MySQL drivers also supported
- **Graph Traversal Queries**: Elegant abstraction for relational database relationship queries
- **Fluent API**: Chainable calls, clean and easy to use
- **Hooks System**: Runtime hooks for before/after operations
- **Privacy Policy**: Flexible policy framework for access control
- **Connection Pool**: Mutex-backed pool with warmup and on-borrow health checks
- **Advanced SQL Toolkit**: Parameterized raw predicates (`sql.RawArgs`), aggregate helpers (`SumOrZero`/`AggregateOne`/`AggregateText`/`AggregateBy`), ent-style `Query.Modify` + `Scan`/`ScanStrict`/`ScanOne`/`ScanIn`/`ScanOneIn`/`ScanInt`/`ScanIntIn` and `GroupBy`+`Aggregate` report DTOs, entity `selectValue` / `appendSelectAs` (see `BEST_PRACTICES` §5e), multi-table `Update.Modify` + `as`/`join`, `Update.setExpr`, upsert update expressions (`SaveOrUpdateOnWith`), row-lock variants (`ForUpdateWith`), and raw-query DTO scanning (`sql_scan.queryAll`/`queryOne`)

## Quick Start

### Prerequisites

- Zig `0.17.1` (stable) or newer — the release CI pins, and the one
  `build.zig.zon`'s `minimum_zig_version` names, so an older build is
  refused with a clear message instead of failing somewhere inside the build.
  Dev snapshots before the 0.17.0 release are not ABI-stable: bump the pin
  (CI, this line, `minimum_zig_version`) in one commit, and check yours
  with `zig env`.
- SQLite3 development libraries

### Installation

```bash
git clone https://github.com/chy3xyz/zent.git
cd zent
```

### Run Examples

```bash
zig build run-start    # schema introspection + CRUD smoke test
zig build run-complex  # e-commerce demo with advanced SQL
zig build run-pool     # connection-pool usage demo
zig build benchmark    # micro-benchmarks
```

### Run Tests

```bash
zig build test
```

## Documentation

- [docs/BEST_PRACTICES.md](docs/BEST_PRACTICES.md) — best-practice patterns and pitfalls
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — layer map + memory contract
- [docs/UPGRADING.md](docs/UPGRADING.md) — version upgrades

## Usage Example

### Define Schema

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

// Define relationships
pub const UserWithEdges = struct {
    pub const schema_name = User.schema_name;
    pub const fields = User.fields;
    pub const edges = &.{edge.To("cars", Car)};
    pub const indexes = User.indexes;
};
```

### Using Client

```zig
const std = @import("std");
const zent = @import("zent");

pub fn main() !void {
    const allocator = std.heap.page_allocator;

    // Open database connection
    var drv = try zent.sql_sqlite.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    // Build Schema graph
    const graph = comptime zent.codegen.graph.buildGraph(&.{ UserWithEdges, Car });
    
    // Create tables
    try zent.sql_schema.migrateSchema(allocator, drv.asDriver(), graph.types);

    // Create Client
    var client = zent.codegen.client.makeClient(graph.types, allocator, drv.asDriver());

    // Create user
    var create_builder = try client.user.Create();
    defer create_builder.deinit();
    _ = try create_builder.setFieldValue("name", "Alice");
    _ = try create_builder.setFieldValue("age", 30);
    _ = try create_builder.setFieldValue("status", "active");
    _ = try create_builder.setFieldValue("settings", UserSettings{ .theme = "dark", .notifications = true });
    _ = try create_builder.Save();

    // Query users
    var qbuilder = client.user.Query();
    defer qbuilder.deinit();
    _ = try qbuilder.Where(.{client.user.predicates.ageEQ(.{ .int = 30 })});
    var users = try qbuilder.All();
    defer {
        // Each entity owns its string fields; release them per row, then
        // the slice. `graph.types[0]` is the UserWithEdges TypeInfo.
        for (users.items) |*u| zent.codegen.deinitEntity(graph.types, graph.types[0], u, allocator);
        users.deinit();
    }
}
```

### Ergonomic Helpers & Schema Tooling

```zig
// 1. One-line CRUD Helpers
var u = try zent.crud_helpers.get(client.user, 100);
if (try zent.crud_helpers.exists(client.user, .{ preds.emailEQ("alice@example.com") })) { ... }
var p1 = try zent.crud_helpers.paginated(client.category, .{ preds.statusEQ(1) }, 1, 20);

// 2. Export Mermaid ER Diagram
const diagram = try zent.graph.mermaid.toMermaid(allocator, graph.types);
defer allocator.free(diagram);

// 3. Export Markdown Data Dictionary
const doc = try zent.graph.doc_exporter.toMarkdownDoc(allocator, graph.types, .{ .title = "DB Schema" });
defer allocator.free(doc);
```

## Project Structure

```
zent/
├── src/
│   ├── core/           # Schema definition API
│   │   ├── schema.zig
│   │   ├── field.zig
│   │   ├── edge.zig
│   │   └── ...
│   ├── codegen/        # Comptime code generation
│   │   ├── graph.zig
│   │   ├── entity.zig
│   │   ├── client.zig
│   │   └── ...
│   ├── sql/            # SQL builder and driver
│   │   ├── builder.zig
│   │   ├── driver.zig
│   │   ├── sqlite.zig
│   │   ├── postgres.zig
│   │   ├── mysql.zig
│   │   └── ...
│   ├── runtime/        # Runtime support
│   │   └── hook.zig
│   ├── privacy/        # Privacy policy framework
│   │   └── policy.zig
│   └── root.zig        # Module entry point
├── examples/
│   └── start/          # Getting started example
├── build.zig           # Zig build file
└── README.md
```

## Roadmap

- [x] Phase 0: SQL builder and basic driver abstraction
- [x] Phase 1: Comptime Schema parsing
- [x] Phase 2: Code generation - entities and builders
- [x] Phase 3: SQLGraph and graph traversal
- [x] Phase 4: Migration engine (diff-based: add/drop column, opt-in alter type)
- [x] PostgreSQL driver
- [x] MySQL driver
- [x] Hooks system framework
- [x] Privacy Policy framework
- [x] Cross-dialect mutation parity (RETURNING / UPSERT / savepoints on SQLite + PostgreSQL + MySQL)
- [x] Interceptors (query interception / transparent query rewriting)
- [ ] CLI tool for SQL→Zig schema generation
- [ ] More advanced features

## Comparison with ent

| Feature | ent (Go) | zent (Zig) |
|---------|-----------|------------|
| Schema As Code | ✅ | ✅ |
| Statically typed API | ✅ code generation | ✅ comptime generation |
| SQL Builder | ✅ | ✅ |
| SQLGraph | ✅ | ✅ |
| Auto migration | ✅ (Atlas) | ✅ Diff-based (add/drop column, opt-in alter type, history table) |
| SQLite | ✅ | ✅ |
| PostgreSQL/MySQL | ✅ | ✅ |

## Consumer wiring

Add zent as a dependency and link the driver **you** use — the library never
forces C linkage on consumers:

```zig
// build.zig.zon
.zent = .{
    // Prefer the git dependency: GitHub tarball archives are not stable
    // across fetches on zig 0.17-dev (hash churn), while a pinned commit
    // ref always resolves to the same content.
    .url = "git+https://github.com/chy3xyz/zent.git#v0.97.6",
    .hash = "…", // run `zig fetch --save <url>` to fill this in
},

// build.zig
const zent_dep = b.dependency("zent", .{ .target = target, .optimize = optimize });
mod.addImport("zent", zent_dep.module("zent"));

// Link the same drivers zent translated, through zent's own discovery —
// including the cross-compile rules below, so a consumer's build script never
// has to re-implement them (a mirrored copy of that logic is what once put a
// macOS archive on a Linux link line):
const zent_build = b.lazyImport(@This(), "zent").?;
zent_build.linkDrivers(b, mod, target, .{}); // .{ .pg = false } to narrow
```

### Which ref to pin

Two kinds of ref exist, and picking the wrong one is the only way to be
surprised (see `docs/RELEASING.md`):

| ref | what it is | when to pin it |
|---|---|---|
| `#vX.Y.Z` (a **release**) | a version: `zent.version`, a CHANGELOG section, a published GitHub Release | production — it is the thing whose changelog you read before upgrading |
| `#snap-YYYY-MM-DD` (a **snapshot tag**) | that exact commit, no version bump, no changelog entry | you need a fix that is on `main` but not in a release yet; a bisect; handing a colleague the tree you verified |

Both pin by content hash, so both are immutable once fetched. Releases are
published roughly weekly; snapshot tags are cut whenever a downstream project
needs one sooner (the annotation of a snapshot tag lists what landed since the
previous tag).

After every zent release the pinned hash must be refreshed:

```bash
zig fetch --save git+https://github.com/chy3xyz/zent.git#vX.Y.Z
```

The same command works for a snapshot tag (`#snap-2026-10-16`).

### Cross-compiling

Driver discovery asks **the target**, never the build machine. `pg_config`,
`pkg-config` and the Homebrew prefixes are consulted only when the target *is*
the host, because `-L /opt/homebrew/…` on a Linux link line is a Mach-O archive
handed to `ld` (one wrong path is a few hundred `ld` errors). Point a cross
build at the target's own root:

```bash
XCOMPILE_ROOT=/path/to/sysroot zig build -Dtarget=aarch64-linux-gnu
```

`XCOMPILE_ROOT` (or `ZENT_XROOT`) is searched for the headers
`usr/include[/postgresql]`, `usr/include[/mariadb]`, and the libraries under
`usr/lib/<multiarch>` (`aarch64-linux-gnu`, `x86_64-linux-gnu`, …),
`lib/<multiarch>`, `usr/lib64` or `usr/lib`. One driver at a time can be
overridden with `ZENT_PG_INCLUDE_DIR` / `ZENT_PG_LIB_DIR` and
`ZENT_MYSQL_INCLUDE_DIR` / `ZENT_MYSQL_LIB_DIR`. A root reaches zent either
through the environment (`XCOMPILE_ROOT`, `ZENT_XROOT`) or as an option the
parent build script forwards —
`b.dependency("zent", .{ .target = target, .optimize = optimize, .xroot = root })`;
a CLI `-D` cannot carry it, because it is validated against the **root** package
and a dependency only sees what its parent passes (before this, forwarding one
answered `invalid option`). `linkDrivers` takes the same root as
`.{ .root = … }`. The MySQL
library name is probed in the resolved lib dir — `libmariadb` before
`libmysqlclient` — so a Debian sysroot needs `libmariadb-dev` rather than its
`mysqlclient` compat package.

A cross build with neither a root nor an override warns once that host discovery
was skipped, and each driver that discovery could not find warns again with its
own name, the paths it searched and the module the consumer will fail to import
(`no module named 'mysql_c'` at first use) — that line is the actionable one.

Both channels work, and they are not equally robust. The environment is read
from the process `zig build` itself runs in (`b.graph.environ_map`, which on Zig
0.17.x carries custom variables — verified, not assumed), so
`XCOMPILE_ROOT=/root zig build -Dtarget=…` does take effect; a value exported
inside a wrapper that spawns another tool, or a variable that never reached the
build process, does not. When a **parent build script** drives the build —
the normal case for a consumer — forward the option instead
(`b.dependency("zent", .{ .xroot = root })`, or `linkDrivers(… .{ .root = root })`):
it is a declared input, so it is part of what the configure step is keyed on.

### Which database: PostgreSQL-wire servers

zent speaks PostgreSQL **through the wire protocol**, so it does not matter which
server answers it — anything that speaks v3 and carries the catalogs below works
through the same `PostgresDriver`. That is worth knowing on a small VPS, where
one more service to install and tune is the thing that decides whether the
project fits:

```bash
# HeliosDB Nano: one ~37 MB static binary, Apache-2.0, no pgvector to install
# (it has a native `vector` type), plus its own MySQL wire listener.
curl -LO https://github.com/HeliosDatabase/HeliosDB-Nano/releases/download/v4.41.1/heliosdb-nano-v4.41.1-$(uname -m)-linux.tar.gz
tar xzf heliosdb-nano-*.tar.gz && ./heliosdb-nano start --port 5432 --listen 127.0.0.1
```

```zig
const conninfo = "host=127.0.0.1 port=5432 dbname=postgres user=postgres";
var drv = try zent.sql.PostgresDriver.connect(allocator, conninfo);
```

Link the same `libpq` you would for PostgreSQL (`linkDrivers`); the server is not
libpq's business. `SELECT version()` answers
`PostgreSQL 16.0 (HeliosDB Nano 4.41.1)`.

**Raw SQL written with `?` has to be translated first.** A statement you build
through the fluent API is dialect-correct by construction (`Builder.arg` writes
the dialect's own placeholder), but `driver.exec` / `driver.query` take the
statement **as written**: `$1, $2, …` on PostgreSQL, `?` on SQLite and MySQL. A
`?`-style raw statement handed to a PostgreSQL driver is sent verbatim and the
server answers `syntax error at or near "AND"` — there is no translation layer
to forget, so the driver's doc comment states it, and the rewrite is one call:

```zig
const translated = try zent.sql_dialect.translatePlaceholdersAlloc(
    .postgres,
    allocator,
    "SELECT * FROM orders WHERE status = ? AND paid_at < ?",
); // → "… WHERE status = $1 AND paid_at < $2"
defer allocator.free(translated);
```

It numbers only the `?` that is a placeholder: quoted strings and identifiers,
`--` and `/* … */` comments, and PostgreSQL dollar-quoted bodies are copied
verbatim, so a `'?'` in a literal stays a literal. A portable alternative is to
write the statement through `zent.scope`, which composes the read-side scope and
renders placeholders per dialect for you.

**What works.** Measured against HeliosDB Nano 4.41.1 with this repository's own
PostgreSQL integration suite: **229 passed / 3 skipped / 28 failed** (the same
binary against PostgreSQL 17.10: 257 / 3 / 0). CRUD, fluent and eager-loaded
queries, transactions with savepoints, `FOR UPDATE`, `RETURNING`, migrations
(including the history table and the dry-run plan), `jsonb`, `uuid`, `numeric`,
arrays and the **native `vector` type** all pass. The 28 failures are the
suite's own PostgreSQL assumptions plus the three degradations below, not a
wrong answer from a path that ran — each failure is a query the server itself
rejected, and the error text names it.

That split is a **gate, not a note**: `scripts/check-pg-wire.sh` runs the
integration suite against a wire-compatible server and compares the *set* of
failing test names with `tests/integration/pg_wire_baseline.txt` — a new name
fails the build, and a baselined name that starts passing is reported so the
list shrinks. CI runs it on a fresh in-memory HeliosDB Nano instance
(`.github/workflows/ci.yml`, job `pg-wire`), because the comparison needs a
server with no history: some tests create and re-create `SERIAL` tables, and a
server that keeps sequences across `DROP TABLE` answers different ids on the
second run.

**What degrades, and says so.** Three reads are gated on catalogs a
wire-compatible server may not carry. Each is a warning plus a skipped
comparison, never a rejected statement — a rejected statement would leave the
caller's transaction unusable, which is a much larger failure than an unknown
capability:

| read | gate | what you get instead |
|---|---|---|
| index comparison | `pg_am` | indexes are matched **by name and uniqueness**; their key columns are reported as not comparable, so `index_columns` drift is not reported for them |
| foreign-key comparison | `pg_proc` (where `generate_subscripts` would live) | declared keys are **left alone**; `missing_foreign_key` is never reported and no `ADD CONSTRAINT` is planned |
| extension check | `pg_extension` | the declared types go to the server as declared (HeliosDB provides `vector` natively, so there is nothing to verify) |

A migration that asks for something the server does not implement — `ALTER
COLUMN … SET NOT NULL`, `ALTER COLUMN … TYPE`, `COMMENT ON` — is stopped
**before** it can poison the transaction: each planned statement runs under a
savepoint, so the refusal undoes that statement, names it in one warning, and
returns `error.MigrationStatementRejected` (a classified driver error, such as
`ForeignKeyViolation` from a `VALIDATE CONSTRAINT` over orphan rows, is returned
unchanged — it says more than "some statement was rejected"). The batch is still
all-or-nothing; what changes is that the transaction survives long enough to run
the diagnosis you probably want next, instead of every later statement failing
with `current transaction is aborted`.

`checkStatement`'s SQLSTATE classification also degrades to `.kind = .ok` rather
than a specific kind where the server reports no SQLSTATE — the statement-level
errors still surface, but not pre-classified. Two things the feedback we received
listed as broken are **not** broken on HeliosDB Nano 4.41.1, measured: SQL
comments (`-- …` and `/* … */`) parse fine, and both spellings of
`SET bytea_output = 'hex'`/`'escape'` are accepted.

**What the server does not implement** (each is its own error message, and each
is a reason to keep a PostgreSQL instance for the features you need): the
set-returning functions `generate_subscripts` and `encode`, `pg_sleep`,
`pg_terminate_backend`, `SET bytea_output`, `DEALLOCATE` (so zent's prepared
statement cache cannot evict server-side), `ALTER COLUMN ... SET NOT NULL`, and
`IN (subquery)` inside a locking statement. Its
`information_schema.columns.data_type` also spells types its own way (`Uuid`,
`Array(Int4)`), which zent's type normalization lowercases and canonicalizes, so
drift comparison is unaffected — but a consumer reading `data_type` directly
will see the server's spelling.

Re-run the comparison on your own build:

```bash
zig build test-integration
B=$(ls -t .zig-cache/o/*/test | head -1)
$B                                            # PostgreSQL, from $PG_DSN or localhost
PG_DSN="host=127.0.0.1 port=5432 dbname=postgres user=postgres" $B   # any PG-wire server
```

### Build cost, and how to cut it on a small machine

Most of a consumer's **first** build is not zent's codegen — it is `translate-c`
over the driver headers, one process per driver, and zent translates one for
every driver whose headers are installed on the machine. Measured with a
consumer-style project (80 entities, macOS/arm64, empty `ZIG_GLOBAL_CACHE_DIR`):

| Step | Wall | Peak RSS |
|---|---|---|
| `translate-c`, one driver (sqlite3, libpq or mariadb-connector-c) | ~26 s | ~590 MB |
| the consumer's own compile — zent codegen for 80 entities | ~4 s | ~440 MB |

With a warm global cache the same build is ~13 s / ~384 MB, and the codegen half
grows roughly linearly: ~+1.4 MB and ~+0.1 s per entity (20 / 40 / 80 entities
measured at 7.8 s / 298 MB, 9.0 s / 319 MB, 12.6 s / 384 MB). So a
memory-constrained build host is usually fighting the header translation, not
the comptime work.

Three knobs, in the order they pay off:

1. **Translate only the drivers you link.** Each enabled driver is one
   `translate-c` process and they run concurrently, so a box with all three sets
   of headers installed pays that peak three times over at once. Forward the
   options through the dependency:

   ```zig
   const zent = b.dependency("zent", .{
       .target = target,
       .optimize = optimize,
       .sqlite = false, // a PostgreSQL-only deployment
       .mysql = false,
   });
   ```

   The defaults are unchanged — a driver whose headers are present is
   translated — and turning off a driver you *do* link fails with
   `no module named 'pg_c'` (or `sqlite3_c` / `mysql_c`) at its first use, which
   names the mistake.

2. **Keep the global cache.** `ZIG_GLOBAL_CACHE_DIR` on a persistent volume makes
   the translation a one-off per machine instead of per build — ~75 MB for one
   driver set — and a cache-less build also recompiles the build runner, which
   was ~60 s of the 87 s first build above.

3. **Cap the concurrency**: `zig build -j2` (or `-j1`) on a memory-tight host.
   The peak above is per process, so what a small VM runs out of is the sum.
   Slower, but it fits.

Unrelated but worth knowing: `zig build test` in the zent repository itself peaks
around 1 GB, because it compiles every test root at once. Run that in CI, not on
the machine that ships the service.

## Contributing

Contributions are welcome! Please see [CONTRIBUTING.md](CONTRIBUTING.md) for details.

## License

MIT License - see the [LICENSE](LICENSE) file for details.

## Acknowledgments

- Inspired by [ent](https://entgo.io/) - Facebook/Meta's open source Go entity framework
