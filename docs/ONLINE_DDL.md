# Online DDL and zero-downtime migrations

zent ships a migration engine, not an online schema-change service. It knows
which DDL a schema difference needs and runs it in a predictable order; it does
not decide whether a particular `ALTER TABLE` takes a lock for 50 ms or 50
minutes. This page is the boundary: what the migration helpers guarantee, what
they deliberately leave to you, and the expand/contract pattern that keeps an
application serving while the shape changes.

## What zent's migration layer guarantees

| Guarantee | Where it comes from |
|---|---|
| **One migration at a time across processes.** PostgreSQL takes `pg_try_advisory_lock` / `pg_try_advisory_xact_lock`; MySQL takes `GET_LOCK`; SQLite relies on its single-writer lock. Tune the wait with `MigrateOptions.lock_timeout_ms` (default 10 s, `0` disables; MySQL receives whole seconds). A timeout is `error.MigrationLockTimeout`. | `lockMigration` in `src/migrate.zig` |
| **A preview before touching anything.** `migrateSchemaWithOptions(…, .{ .dry_run = true })` and `FileMigrationOptions.dry_run` print the exact SQL or pending files; `planMigrateStatements` returns the statement list for a caller that wants to inspect or gate it. | `printMigrationPlan`, `planMigrateStatements` |
| **All-or-nothing on PostgreSQL and SQLite.** `migrateSchema` wraps the run in one transaction, with a per-statement savepoint so a rejected statement leaves the transaction usable and returns `error.MigrationStatementRejected` (or the driver's classified error, e.g. `ForeignKeyViolation`) while rolling the batch back. | `runPlannedStatement`, `migrateSchemaWithOptions` |
| **A history trail with checksums.** File migrations record the version and CRC-32 checksum in `zent_schema_migrations`; editing an already-applied `.up.sql` fails with `error.MigrationChecksumMismatch` before any DDL runs. | `verifyFileChecksums` |
| **Failure-safe defaults.** `migrateSchema` only adds missing tables, columns, indexes and views. Dropping columns (`drop_columns`), destructive type changes (`allow_data_loss`), nullability convergence (`allow_nullability_change`), adding missing foreign keys (`add_missing_foreign_keys`) and refusing cross-graph edges (`reject_cross_graph_edges`) are opt-in flags. | `MigrateOptions` |
| **A drift gate for deploys.** `checkSchema` / `assertSchema` compare the live database against the declared schema; `breaksReads()` and `Strictness.read_breaking_only` separate "this breaks reads now" from "this is a report". | `zent.sql_schema` |

## What it does not do

- **No online DDL syntax generation.** `migrateSchema` does not emit
  `CREATE INDEX CONCURRENTLY`, `ALTER TABLE … ALGORITHM=INSTANT`, `LOCK=NONE`,
  or a table-rebuild copy. Those statements are dialect- and version-specific;
  write them in a `.up.sql` file or run them outside the generated plan.
- **No expand/contract orchestration.** Adding a column, backfilling it,
  dual-writing in the application and dropping the old column is a sequence of
  application releases, not one migration call.
- **No cross-process lock around a caller-owned transaction.**
  `migrateSchemaInTx` takes and releases the advisory lock inside each call, so
  another process can start migrating between that call returning and your
  `commit()`. Hold your own lock if the whole unit must be exclusive.
- **No rollback of DDL on MySQL.** MySQL commits implicitly around DDL. If the
  second statement of a multi-statement `.up.sql` fails, the first has already
  landed and the version row is not recorded; the next run re-executes the file.
  Keep MySQL DDL idempotent or split it into one statement per file.
- **No automatic rewrite of unsafe type or nullability changes.** On MySQL,
  `allow_data_loss` fails closed with `error.MySQLTypeChangeUnsafe`, and
  `allow_nullability_change` with `error.MySQLNullabilityChangeUnsafe`, because
  `MODIFY COLUMN` replaces the whole column definition. Write the full `MODIFY`
  yourself (see `UPGRADING.md` §12).

## Expand / contract (the default recipe)

Use versioned `.up.sql` / `.down.sql` files for the phases whose SQL you need to
control, and keep the generated `migrateSchema` for additive shape changes.
Each phase must be deployable and revertible without the application ever
reading a shape it does not understand.

1. **Expand (backward compatible).** Add the new column (nullable, or `NOT NULL`
   with a default), new table, or new index. Old code ignores it; new code may
   start writing it. Keep the DDL short-lock on every dialect.
2. **Migrate the application.** Deploy code that reads the new column and
   writes both old and new fields (or reads whichever is present).
3. **Backfill in batches.** Update existing rows in bounded chunks with a
   `WHERE` predicate and a pause between batches, so replication lag and lock
   time stay bounded. Do this in application code or a job, not inside the
   migration transaction.
4. **Constrain.** Once the data is valid, add the constraint in a separate
   migration: on PostgreSQL `ALTER TABLE … ADD CONSTRAINT … NOT VALID` followed
   by `VALIDATE CONSTRAINT` (the validation takes a weaker lock than adding a
   validated constraint directly); on MySQL choose the algorithm explicitly and
   accept the table copy if the server cannot do it in place.
5. **Contract (after the old code is gone).** Drop the old column or index in a
   later release, once no running instance references it. `drop_columns` exists
   for this, but it is a data decision — an explicit statement is usually
   easier to review than a flag on a schema-wide migration.

Keep the **read** switch and the **write** switch separate. A common safe order
is: add column with default → deploy code that writes both → backfill → deploy
code that reads new → drop old column.

## Dialect notes

### PostgreSQL

- `CREATE INDEX CONCURRENTLY` **cannot run inside a transaction block**, and
  both `migrateFromFiles` and `migrateSchema` wrap their work in one. Run it on
  a dedicated connection (outside these helpers), or accept a brief write lock
  for a small table. The same applies to `ALTER TYPE … ADD VALUE` on older
  server versions.
- Since PostgreSQL 11, `ALTER TABLE … ADD COLUMN` with a constant default is
  metadata-only; volatile defaults rewrite the table. Add a constant, then
  backfill if the value is row-dependent.
- A DDL statement blocked behind a long query holds a lock queue: every new
  query then waits behind the DDL. Set a short `lock_timeout` on the migration
  connection (`SET lock_timeout = '2s'` on PostgreSQL / `lock_wait_timeout` on
  MySQL) and treat `error.LockTimeout` as retryable. A zent statement deadline
  is a *different* bound: it maps to the server's statement timeout
  (`statement_timeout` / `max_execution_time`) and surfaces as
  `error.QueryTimeout`, so use a lock timeout when you specifically want to
  give up on the lock wait. Either way, let the migration fail rather than
  pile up behind it.
- `ADD CONSTRAINT … NOT VALID` + `VALIDATE CONSTRAINT` is the two-step way to
  add a foreign key or check without blocking writes for the whole scan.
- `migrateSchemaInTx` takes its advisory lock per call and releases it before
  returning (see below); for a multi-call atomic unit hold the lock yourself.

### MySQL and MariaDB

- DDL commits implicitly, so a failed batch is **partially applied**. Make each
  file's statements idempotent (`CREATE TABLE IF NOT EXISTS`, check-then-alter
  in application code) or keep one DDL statement per migration file.
- Specify the algorithm when the default could silently be a table copy:
  `ALTER TABLE t ADD COLUMN c INT, ALGORITHM=INSTANT` (MySQL 8.0.12+; MariaDB
  10.3+ has instant `ADD COLUMN`), or `ALGORITHM=INPLACE, LOCK=NONE` for
  secondary indexes where supported. If the server rejects the requested
  algorithm it fails rather than falling back to a blocking copy (unless you
  omit the clause and let it choose).
- Metadata locks queue the same way they do on PostgreSQL: a long-running
  transaction blocks `ALTER TABLE`, and queries started after the `ALTER`
  queue behind it. Keep migration statements short and set
  `lock_wait_timeout`; for large table rebuilds use an external tool
  (`pt-online-schema-change`, `gh-ost`) and let zent manage only additive drift.
- `GET_LOCK` timeouts are whole seconds; a sub-second `lock_timeout_ms` is
  rounded up to one second.
- `allow_nullability_change` / destructive type changes fail closed on MySQL —
  write the full `MODIFY COLUMN …` yourself with every attribute restated
  (`DEFAULT`, `AUTO_INCREMENT`, `ON UPDATE`, charset/collation, comment).
- `add_missing_foreign_keys` emits `ALTER TABLE … ADD CONSTRAINT`; on InnoDB
  with `foreign_key_checks = 1` the server validates existing rows and fails if
  any orphan row is present. Clean the data first.

### SQLite

- DDL is transactional: a failed run rolls back cleanly. There is no external
  advisory lock; the database file's write lock serializes writers.
- SQLite has no `ALTER COLUMN` and incomplete `ALTER TABLE` support. Changing a
  column type, nullability or a constraint means the table-rebuild pattern:
  create the new table, copy rows in batches, drop the old table, rename the
  new one, recreate indexes and triggers — all inside one transaction while no
  other writer holds the database. zent's `migrateSchema` intentionally reports
  these drifts (`type_mismatch`, `nullability`) instead of rewriting the table.
- WAL mode lets readers continue while a migration writes a new schema version,
  but the rebuild still needs a window without other writers; run migrations
  before starting the application instances that serve traffic against the file.

## Gating a deploy

Before promoting an instance, run the schema gate on the database it will use:

```zig
// Red-breaking drift only: missing tables/columns, a column that became nullable
// under a non-optional field, missing views/junctions.
try zent.sql_schema.assertSchema(alloc, drv.asDriver(), infos, .read_breaking_only);
```

Run `migrateSchemaWithOptions(…, .{ .dry_run = true })` against production-like
data in CI and review every emitted statement that takes a table lock. If the
migration is applied in chunks or across graphs, set
`reject_cross_graph_edges = true` when every edge target is expected in the
same slice, so a silently omitted foreign key fails the deploy instead of
leaving the constraint out.

For a caller-owned all-or-nothing multi-graph unit:

```zig
var tx = try drv.beginTx();
defer tx.deinit();
try zent.sql_schema.migrateSchemaInTx(alloc, tx, graph_a_infos, .{});
try zent.sql_schema.migrateSchemaInTx(alloc, tx, graph_b_infos, .{});
try tx.commit();
```

Remember the boundary above: the advisory lock is per call, so another process
can enter between `migrateSchemaInTx` returning and `commit()` if you need
cross-process exclusion for the whole unit.

## Checklist

- [ ] Migration is additive first; destructive steps ship in a later release.
- [ ] Every DDL statement reviewed for its lock on the target server version.
- [ ] `dry_run` output checked against a production-sized copy.
- [ ] MySQL files are idempotent or single-statement.
- [ ] `lock_timeout_ms` / `lock_wait_timeout` bounded so a migration fails fast
      instead of queueing the application behind it.
- [ ] `assertSchema(…, .read_breaking_only)` passes before and after the deploy.
- [ ] A rollback path exists: a `.down.sql` for reversible file migrations, or a
      tested forward fix for MySQL where DDL cannot be rolled back.
