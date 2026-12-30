//! `check_sql` — a command line front end for
//! `zent.sql_statement.checkStatement`: is this raw SQL runnable, and if not,
//! what did the server say?
//!
//! This is the entry point the Z28 report asked for (`docs/ISSUES_FROM_ZAPI.md`):
//! read `.sql` files or `--sql` text, split it into statements, prepare each one
//! against the database named by `--dsn`, print one line per statement, and exit
//! non-zero if any of them failed. It **never executes** anything — the only
//! call into the database is `checkStatement`, which is prepare-and-discard
//! (`src/sql/statement.zig` documents what each dialect can see at that stage).
//!
//! This file is a consumer of the library, not part of it: it lives under
//! `examples/` and is deliberately absent from `src/root.zig`'s exports.
//!
//! # Statement splitting
//!
//! A `.sql` file usually holds more than one statement, and passing the whole
//! file to the driver would answer the wrong question: PostgreSQL rejects a
//! multi-statement string at prepare time (42601) and SQLite prepares only the
//! first statement of one, silently skipping the rest — which is exactly the
//! "it was fine when I ran it by hand" failure this tool exists to prevent. So
//! the input is split here, and every statement is checked on its own.
//!
//! The splitter tracks the constructs a semicolon can hide inside: `'strings'`
//! (with `''` doubling), `"quoted identifiers"`, `` `backtick identifiers` ``,
//! `--` line comments, `/* block comments */` nested the way PostgreSQL nests
//! them, and PostgreSQL's `$tag$ dollar-quoted $tag$` bodies. The limits it
//! does not pretend to cover are listed in `usage`; the important one is that
//! an unterminated quote or comment swallows the rest of the input into one
//! statement, which the database then reports as a syntax error instead of the
//! splitter silently dropping text.
//!
//! Each statement carries the 1-based line it starts on, so a report points
//! back at the file rather than at an offset into it.

const std = @import("std");

const zent = @import("zent");
const build_options = @import("build_options");

const sql_driver = zent.sql_driver;
const sql_statement = zent.sql_statement;
const Dialect = zent.sql_dialect.Dialect;
const Value = zent.sql.Value;
const SQLiteDriver = zent.sql_sqlite.SQLiteDriver;
// PG/MySQL are only referenced when their C bindings were discovered at build
// time (see build.zig); a `void` placeholder keeps the union uniform on
// machines without the headers, and every use is guarded by a comptime branch
// so the placeholder is never analyzed.
const PostgresDriver = if (build_options.have_pg) zent.sql_postgres.PostgresDriver else void;
const MySQLDriver = if (build_options.have_mysql) zent.sql_mysql.MySQLDriver else void;

/// Nothing failed: every statement prepared cleanly, or could not be judged.
pub const exit_ok: u8 = 0;
/// At least one statement did not prepare.
pub const exit_statements_failed: u8 = 1;
/// The run itself could not happen: bad options, an unreadable input, no
/// connection, a check that errored, or no statement found at all.
pub const exit_unusable: u8 = 2;

/// Default connection. SQLite in memory is enough for every statement that
/// names no table, and it cannot touch anything on disk.
const default_dsn = "sqlite::memory:";

/// Refuse a runaway input rather than allocating it.
const max_file_bytes: usize = 64 * 1024 * 1024;

/// What the run did, and the only thing the exit code is computed from.
pub const Stats = struct {
    /// Statements that reached the checker.
    statements: usize = 0,
    ok: usize = 0,
    failed: usize = 0,
    not_checkable: usize = 0,
    /// Statements whose *check* errored (a dead connection, out of memory) as
    /// opposed to statements that were judged and failed. The library reserves
    /// its error union for exactly this distinction.
    check_errors: usize = 0,
    /// Inputs that produced no statement at all (comments and whitespace only).
    empty_inputs: usize = 0,
};

/// The exit-code contract, in one place.
///
/// `not_checkable` is not a failure — it means this channel cannot judge the
/// statement (`docs/BEST_PRACTICES.md` §5) — so it does not move the code. A
/// run that judged nothing is an error rather than a pass: a glob that matched
/// only empty files must not look like a green build.
pub fn exitCodeFor(stats: Stats) u8 {
    if (stats.check_errors > 0) return exit_unusable;
    if (stats.failed > 0) return exit_statements_failed;
    if (stats.statements == 0) return exit_unusable;
    return exit_ok;
}

/// Run the tool. `argv` includes `argv[0]`, which is only used as "the program
/// name is over here". `env_dsn` is `$ZENT_DSN`, if the environment has one.
/// Returns the process exit code; the error union is for the run being
/// impossible to finish at all (out of memory, a write that failed).
pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    argv: []const []const u8,
    env_dsn: ?[]const u8,
) !u8 {
    var files = std.array_list.Managed([]const u8).init(gpa);
    defer files.deinit();
    var sqls = std.array_list.Managed([]const u8).init(gpa);
    defer sqls.deinit();
    var params = std.array_list.Managed(Value).init(gpa);
    defer params.deinit();

    var dsn: ?[]const u8 = null;
    var preview = false;

    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            try usage(out);
            return exit_ok;
        }
        if (std.mem.eql(u8, arg, "--preview")) {
            preview = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--dsn") or std.mem.eql(u8, arg, "-d")) {
            dsn = (try optionValue(argv, &i, arg, err)) orelse return exit_unusable;
            continue;
        }
        if (std.mem.eql(u8, arg, "--sql")) {
            try sqls.append((try optionValue(argv, &i, arg, err)) orelse return exit_unusable);
            continue;
        }
        if (std.mem.eql(u8, arg, "--param")) {
            const value = (try optionValue(argv, &i, arg, err)) orelse return exit_unusable;
            // A prepare-only check cannot observe a parameter's type, only how
            // many there are, so every value goes in as text. See `usage`.
            try params.append(.{ .string = value });
            continue;
        }
        if (arg.len > 1 and arg[0] == '-') {
            try err.print("check_sql: unknown option '{s}'\n", .{arg});
            try err.writeAll("check_sql: run 'check_sql --help' for usage\n");
            return exit_unusable;
        }
        try files.append(arg);
    }

    if (files.items.len == 0 and sqls.items.len == 0) {
        try err.writeAll("check_sql: no input: pass one or more .sql files, or --sql \"SELECT 1\"\n");
        try err.writeAll("check_sql: run 'check_sql --help' for usage\n");
        return exit_unusable;
    }

    var stats = Stats{};
    if (preview) {
        try out.print("check_sql: --preview: {d} input(s), no connection\n", .{files.items.len + sqls.items.len});
        if (try previewInputs(gpa, io, files.items, sqls.items, params.items, out, err, &stats) == .aborted) return exit_unusable;
        try out.print("check_sql: {d} statement(s): {d} ok, {d} failed\n", .{
            stats.statements, stats.ok, stats.failed,
        });
        return exitCodeFor(stats);
    }

    const connection_string = dsn orelse env_dsn orelse default_dsn;
    const display_dsn = try redactDsn(gpa, connection_string);
    defer gpa.free(display_dsn);
    var connection = connectFromDsn(gpa, connection_string) catch |e| {
        try err.print("check_sql: cannot connect to '{s}': {s}\n", .{ display_dsn, @errorName(e) });
        return exit_unusable;
    };
    defer connection.close();
    const drv = connection.asDriver();

    try out.print("check_sql: {d} input(s) against {s} ({s})\n", .{
        files.items.len + sqls.items.len,
        drv.dialect().name,
        display_dsn,
    });

    // Files first, each in the order given, then the `--sql` texts — the same
    // order the report prints in.
    for (files.items) |path| {
        const text = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_file_bytes)) catch |e| {
            try err.print("check_sql: cannot read '{s}': {s}\n", .{ path, @errorName(e) });
            return exit_unusable;
        };
        defer gpa.free(text);
        if (try checkText(gpa, drv, path, text, params.items, out, err, &stats) == .aborted) return exit_unusable;
    }
    for (sqls.items, 1..) |text, index| {
        const label = try gpa.print("--sql#{d}", .{index});
        defer gpa.free(label);
        if (try checkText(gpa, drv, label, text, params.items, out, err, &stats) == .aborted) return exit_unusable;
    }

    try out.print("check_sql: {d} statement(s): {d} ok, {d} failed, {d} not_checkable\n", .{
        stats.statements, stats.ok, stats.failed, stats.not_checkable,
    });
    if (stats.not_checkable > 0) {
        try err.print(
            "check_sql: {d} statement(s) could not be judged by this channel (not_checkable) — that is not a failure, and the exit code says so\n",
            .{stats.not_checkable},
        );
    }
    if (stats.statements == 0) {
        try err.writeAll("check_sql: no statement found in the input (nothing but comments and whitespace?) — an empty run is a mistake, not a pass\n");
    }
    return exitCodeFor(stats);
}

const Outcome = enum { done, aborted };

/// Check every statement of one input, printing one conclusion line each.
/// `.aborted` means a check errored (the connection is gone), which stops the
/// run: the remaining statements cannot be judged either.
fn checkText(
    gpa: std.mem.Allocator,
    drv: sql_driver.Driver,
    label: []const u8,
    text: []const u8,
    params: []const Value,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    stats: *Stats,
) !Outcome {
    const statements = try splitStatements(gpa, text);
    defer gpa.free(statements);

    if (statements.len == 0) {
        stats.empty_inputs += 1;
        try err.print("check_sql: {s}: no statements (comments and whitespace only)\n", .{label});
        return .done;
    }

    for (statements) |statement| {
        var diagnosis = sql_statement.checkStatement(gpa, drv, statement.text, params) catch |e| {
            // The check failed; the statement was not judged. Counted apart
            // from `failed` so the report cannot be read as a verdict.
            stats.check_errors += 1;
            try err.print("check_sql: {s}:{d}: the check could not run: {s}\n", .{ label, statement.line, @errorName(e) });
            return .aborted;
        };
        defer sql_statement.freeStatementDiagnosis(gpa, &diagnosis);

        try writeConclusion(out, label, statement, diagnosis);
        stats.statements += 1;
        switch (diagnosis.status()) {
            .ok => stats.ok += 1,
            .failed => stats.failed += 1,
            .not_checkable => stats.not_checkable += 1,
        }
    }
    return .done;
}

/// Offline preview: render each statement for every built-in dialect without
/// opening a database connection. The template uses `?` placeholders; the
/// PostgreSQL line shows the `$1, $2, …` spelling the driver expects, and the
/// placeholder count is checked against `--param` before anything is printed.
fn previewInputs(
    gpa: std.mem.Allocator,
    io: std.Io,
    files: []const []const u8,
    sqls: []const []const u8,
    params: []const Value,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    stats: *Stats,
) !Outcome {
    for (files) |path| {
        const text = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_file_bytes)) catch |e| {
            try err.print("check_sql: cannot read '{s}': {s}\n", .{ path, @errorName(e) });
            return .aborted;
        };
        defer gpa.free(text);
        if (try previewText(gpa, path, text, params, out, err, stats) == .aborted) return .aborted;
    }
    for (sqls, 1..) |text, index| {
        const label = try gpa.print("--sql#{d}", .{index});
        defer gpa.free(label);
        if (try previewText(gpa, label, text, params, out, err, stats) == .aborted) return .aborted;
    }
    return .done;
}

fn previewText(
    gpa: std.mem.Allocator,
    label: []const u8,
    text: []const u8,
    params: []const Value,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    stats: *Stats,
) !Outcome {
    const statements = try splitStatements(gpa, text);
    defer gpa.free(statements);
    if (statements.len == 0) {
        stats.empty_inputs += 1;
        try err.print("check_sql: {s}: no statements (comments and whitespace only)\n", .{label});
        return .done;
    }
    for (statements) |statement| {
        if (try previewStatement(gpa, label, statement, params.len, out, err, stats) == .aborted) return .aborted;
    }
    return .done;
}

pub fn previewStatement(
    gpa: std.mem.Allocator,
    label: []const u8,
    statement: Statement,
    param_count: usize,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    stats: *Stats,
) !Outcome {
    const translated = zent.sql_dialect.translatePlaceholdersWithCountAlloc(Dialect.postgres, gpa, statement.text) catch |e| {
        stats.check_errors += 1;
        try err.print("check_sql: {s}:{d}: the preview could not run: {s}\n", .{ label, statement.line, @errorName(e) });
        return .aborted;
    };
    defer gpa.free(translated.sql);
    stats.statements += 1;
    if (translated.placeholders > 0 and translated.numbered > 0) {
        stats.failed += 1;
        try err.print("check_sql: {s}:{d}: failed problem=mixed_placeholders question={d} numbered={d}\n", .{
            label, statement.line, translated.placeholders, translated.numbered,
        });
        return .done;
    }
    if (translated.placeholders != param_count) {
        stats.failed += 1;
        try err.print("check_sql: {s}:{d}: failed problem=parameter_mismatch params={d} expected={d}\n", .{
            label, statement.line, param_count, translated.placeholders,
        });
        return .done;
    }

    // Placeholder count and style were already validated on PostgreSQL above;
    // render the other dialects directly from their own lexer so PG-only
    // dollar-quoted bodies cannot trip a spurious SQLite/MySQL count mismatch.
    for ([_]Dialect{ Dialect.sqlite, Dialect.mysql, Dialect.postgres }) |d| {
        const rendered = zent.sql_dialect.translatePlaceholdersWithCountAlloc(d, gpa, statement.text) catch |e| {
            stats.check_errors += 1;
            try err.print("check_sql: {s}:{d}: the preview could not run: {s}\n", .{ label, statement.line, @errorName(e) });
            return .aborted;
        };
        defer gpa.free(rendered.sql);
        try out.print("{s}:{d}: {s}: {s} params={d}\n", .{
            label, statement.line, d.name, rendered.sql, param_count,
        });
    }
    stats.ok += 1;
    return .done;
}

/// `<input>:<line>: <status> problem=<p> [params=N] [native_code=N]
/// [sqlstate=...] [heuristic] [message="..."]` — one line, whatever the driver
/// put in the message.
fn writeConclusion(
    out: *std.Io.Writer,
    label: []const u8,
    statement: Statement,
    diagnosis: sql_statement.StatementDiagnosis,
) !void {
    try out.print("{s}:{d}: {s} problem={s}", .{
        label,
        statement.line,
        @tagName(diagnosis.status()),
        @tagName(diagnosis.problem),
    });
    if (diagnosis.param_count) |count| try out.print(" params={d}", .{count});
    if (diagnosis.native_code != 0) try out.print(" native_code={d}", .{diagnosis.native_code});
    if (diagnosis.sqlstate) |state| try out.print(" sqlstate={s}", .{state});
    // SQLite reports every prepare failure under one code, so its label is read
    // out of the message; the line says so instead of dressing it up.
    if (diagnosis.problem_heuristic) try out.writeAll(" heuristic");
    if (diagnosis.message) |message| {
        try out.writeAll(" message=");
        try writeQuoted(out, message);
    }
    try out.writeAll("\n");
}

/// Render text as a quoted one-liner: PostgreSQL's messages carry their own
/// trailing newlines, and a report line per statement is the contract.
fn writeQuoted(out: *std.Io.Writer, text: []const u8) !void {
    try out.writeByte('"');
    for (text) |byte| switch (byte) {
        '"' => try out.writeAll("\\\""),
        '\\' => try out.writeAll("\\\\"),
        '\n' => try out.writeAll("\\n"),
        '\r' => try out.writeAll("\\r"),
        '\t' => try out.writeAll("\\t"),
        else => {
            if (byte < 0x20 or byte == 0x7f) {
                try out.print("\\x{x:0>2}", .{byte});
            } else {
                try out.writeByte(byte);
            }
        },
    };
    try out.writeByte('"');
}

fn optionValue(argv: []const []const u8, index: *usize, option: []const u8, err: *std.Io.Writer) !?[]const u8 {
    if (index.* + 1 >= argv.len) {
        try err.print("check_sql: {s} needs a value\n", .{option});
        try err.writeAll("check_sql: run 'check_sql --help' for usage\n");
        return null;
    }
    index.* += 1;
    return argv[index.*];
}

// ------------------------------------------------------------------
// Statement splitting
// ------------------------------------------------------------------

/// One statement, with where it came from. `text` borrows from the input it
/// was split out of.
pub const Statement = struct {
    text: []const u8,
    /// 1-based line of the input where the statement's first token sits.
    line: usize,
};

/// Split `source` into statements at the semicolons that are really statement
/// terminators. The returned slice owns nothing but itself: every `text` points
/// into `source`, which the caller must keep alive. Free it with
/// `allocator.free`.
///
/// A trailing statement without a semicolon is returned too (a one-statement
/// file usually has no need for one), and whitespace, comments and empty
/// statements produce nothing at all.
pub fn splitStatements(allocator: std.mem.Allocator, source: []const u8) ![]Statement {
    var list = std.array_list.Managed(Statement).init(allocator);
    errdefer list.deinit();

    var i: usize = 0;
    var line: usize = 1;
    // Index of the first token of the statement being collected, if any.
    var start: ?usize = null;
    var start_line: usize = 1;

    while (i < source.len) {
        const byte = source[i];

        if (byte == '\n') {
            line += 1;
            i += 1;
            continue;
        }
        if (byte == ' ' or byte == '\t' or byte == '\r') {
            i += 1;
            continue;
        }
        // Comments: skipped, and never part of a statement's first token, so
        // the reported line is the statement's own.
        if (byte == '-' and i + 1 < source.len and source[i + 1] == '-') {
            i = skipLineComment(source, i);
            continue;
        }
        if (byte == '/' and i + 1 < source.len and source[i + 1] == '*') {
            const from = i;
            const res = skipBlockComment(source, i);
            if (!res.terminated and start == null) {
                // Keep unterminated block comments (and any trailing SQL) as a
                // statement so the driver reports a syntax error instead of the
                // splitter silently dropping them and returning exit 0.
                start = from;
                start_line = line;
            }
            i = res.end;
            line += newlinesIn(source[from..i]);
            continue;
        }
        if (byte == '\'' or byte == '"' or byte == '`') {
            if (start == null) {
                start = i;
                start_line = line;
            }
            const from = i;
            i = skipQuoted(source, i, byte);
            line += newlinesIn(source[from..i]);
            continue;
        }
        if (byte == '$') {
            if (skipDollarQuoted(source, i)) |end| {
                if (start == null) {
                    start = i;
                    start_line = line;
                }
                line += newlinesIn(source[i..end]);
                i = end;
                continue;
            }
        }
        if (byte == ';') {
            if (start) |from| {
                const text = std.mem.trim(u8, source[from..i], " \t\r\n");
                if (text.len > 0) try list.append(.{ .text = text, .line = start_line });
            }
            start = null;
            i += 1;
            continue;
        }
        if (start == null) {
            start = i;
            start_line = line;
        }
        i += 1;
    }

    // The last statement of a file needs no semicolon.
    if (start) |from| {
        const text = std.mem.trim(u8, source[from..], " \t\r\n");
        if (text.len > 0) try list.append(.{ .text = text, .line = start_line });
    }

    return list.toOwnedSlice();
}

/// End of a `-- comment`: the newline that ends it stays for the caller to
/// consume, since it moves the line counter.
fn skipLineComment(source: []const u8, start: usize) usize {
    return std.mem.indexOfScalarPos(u8, source, start, '\n') orelse source.len;
}

const BlockCommentResult = struct {
    end: usize,
    terminated: bool,
};

/// End of a `/* comment */`, past the closing delimiter. Nesting is honoured
/// the way PostgreSQL honours it: SQLite and MySQL do not nest, and a nested
/// comment is a syntax error for them either way, so reading it as one comment
/// keeps the statement intact for the engine that allows it.
fn skipBlockComment(source: []const u8, start: usize) BlockCommentResult {
    var depth: usize = 0;
    var i = start;
    while (i + 1 < source.len) {
        if (source[i] == '/' and source[i + 1] == '*') {
            depth += 1;
            i += 2;
            continue;
        }
        if (source[i] == '*' and source[i + 1] == '/') {
            depth -= 1;
            i += 2;
            if (depth == 0) return .{ .end = i, .terminated = true };
            continue;
        }
        i += 1;
    }
    return .{ .end = source.len, .terminated = false };
}

/// End of a quoted run: a string literal, or an identifier quoted with `"` or a
/// backtick. A doubled quote is an escaped one, not the end. An unterminated
/// quote runs to the end of the input, which the database then reports as a
/// syntax error rather than the splitter quietly dropping the text.
fn skipQuoted(source: []const u8, start: usize, quote: u8) usize {
    var i = start + 1;
    while (i < source.len) {
        if (source[i] == quote) {
            if (i + 1 < source.len and source[i + 1] == quote) {
                i += 2;
                continue;
            }
            return i + 1;
        }
        i += 1;
    }
    return source.len;
}

/// End of a PostgreSQL `$tag$ ... $tag$` body, or null when the `$` opens no
/// such body (`$1`, a `$` inside an identifier). Like the quotes, an
/// unterminated body runs to the end of the input.
///
/// The caller does not know the dialect yet — the splitter runs before the
/// connection exists — so dollar-quoting is honoured everywhere. Outside
/// PostgreSQL it only fires on text that would not be valid SQL anyway.
fn skipDollarQuoted(source: []const u8, start: usize) ?usize {
    // A `$` embedded inside an identifier (e.g. `foo$bar$baz`) never opens a
    // dollar-quoted string.
    if (start > 0 and (std.ascii.isAlphanumeric(source[start - 1]) or source[start - 1] == '_' or source[start - 1] == '$')) {
        return null;
    }
    var i = start + 1;
    while (i < source.len and (std.ascii.isAlphanumeric(source[i]) or source[i] == '_')) : (i += 1) {}
    if (i >= source.len or source[i] != '$') return null;
    // `$1` is a parameter, not the start of a body: a tag may not start with a
    // digit, and PostgreSQL's lexer reads digits as the parameter number.
    if (i > start + 1 and std.ascii.isDigit(source[start + 1])) return null;

    const delimiter = source[start .. i + 1];
    const body_end = std.mem.indexOfPos(u8, source, i + 1, delimiter) orelse return source.len;
    return body_end + delimiter.len;
}

fn newlinesIn(text: []const u8) usize {
    return std.mem.count(u8, text, "\n");
}

// ------------------------------------------------------------------
// Connection
// ------------------------------------------------------------------

/// Same DSN shape the migrate example takes: `sqlite:<path>`, `postgres://…`,
/// `mysql://…`.
const AnyDriver = union(enum) {
    sqlite: SQLiteDriver,
    postgres: PostgresDriver,
    mysql: MySQLDriver,

    fn asDriver(self: *AnyDriver) sql_driver.Driver {
        switch (self.*) {
            .sqlite => |*drv| return drv.asDriver(),
            .postgres => |*drv| {
                if (comptime build_options.have_pg) return drv.asDriver();
                unreachable;
            },
            .mysql => |*drv| {
                if (comptime build_options.have_mysql) return drv.asDriver();
                unreachable;
            },
        }
    }

    fn close(self: *AnyDriver) void {
        switch (self.*) {
            .sqlite => |*drv| drv.close(),
            .postgres => |*drv| {
                if (comptime build_options.have_pg) drv.close();
            },
            .mysql => |*drv| {
                if (comptime build_options.have_mysql) drv.close();
            },
        }
    }
};

fn connectFromDsn(allocator: std.mem.Allocator, dsn: []const u8) !AnyDriver {
    if (std.mem.startsWith(u8, dsn, "sqlite:")) {
        const path = dsn[7..];
        return .{ .sqlite = try SQLiteDriver.open(allocator, path) };
    }

    if (std.mem.startsWith(u8, dsn, "postgres://") or std.mem.startsWith(u8, dsn, "postgresql://")) {
        if (comptime build_options.have_pg) {
            return .{ .postgres = try PostgresDriver.connect(allocator, dsn) };
        }
        return error.UnsupportedDriver;
    }

    if (std.mem.startsWith(u8, dsn, "mysql://")) {
        if (comptime build_options.have_mysql) {
            return .{ .mysql = try connectMysql(allocator, dsn[8..]) };
        }
        return error.UnsupportedDriver;
    }

    // libpq takes its own keyword/value conninfo (`host=… dbname=… user=…`), not
    // only a URI, and that is the shape `PG_DSN` has in CI. The migrate example
    // stops at the URI, which would make this tool unusable with the DSN a
    // project already has in its environment.
    if (comptime build_options.have_pg) {
        if (isPgKeywordConninfo(dsn)) {
            return .{ .postgres = try PostgresDriver.connect(allocator, dsn) };
        }
    }

    return error.UnsupportedDriver;
}

/// `host=… dbname=…`: a keyword/value conninfo rather than a URI or a path.
fn isPgKeywordConninfo(dsn: []const u8) bool {
    const equals = std.mem.indexOfScalar(u8, dsn, '=') orelse return false;
    const colon = std.mem.indexOfScalar(u8, dsn, ':');
    return colon == null or colon.? > equals;
}

pub const MysqlDsn = struct {
    user: []const u8,
    pass: []const u8,
    host: []const u8,
    port: u32,
    db: []const u8,
};

fn isAsciiDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

fn isValidPort(s: []const u8) bool {
    return s.len >= 1 and s.len <= 5 and isAsciiDigits(s);
}

fn isValidHostChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == '_' or c == '%';
}

/// Returns true when `s` is a non-empty RFC 3986 host[:port] (`hostname[:digits]`
/// or `[ipv6][:digits]`). Rejects whitespace, `=`, `&`, `#`, `@`, `/`, `?`, and
/// non-numeric ports.
fn isValidSingleHostPort(s: []const u8) bool {
    if (s.len == 0) return false;
    if (s[0] == '[') {
        const close = std.mem.indexOfScalar(u8, s, ']') orelse return false;
        const inner = s[1..close];
        if (inner.len == 0) return false;
        for (inner) |c| {
            if (!(std.ascii.isAlphanumeric(c) or c == ':' or c == '.' or c == '%')) return false;
        }
        const after = s[close + 1 ..];
        if (after.len == 0) return true;
        if (after[0] != ':') return false;
        return isValidPort(after[1..]);
    }
    if (std.mem.indexOfScalar(u8, s, ':')) |colon| {
        if (std.mem.indexOfScalarPos(u8, s, colon + 1, ':') != null) return false;
        const host = s[0..colon];
        const port = s[colon + 1 ..];
        if (host.len == 0) return false;
        for (host) |c| {
            if (!isValidHostChar(c)) return false;
        }
        return isValidPort(port);
    }
    for (s) |c| {
        if (!isValidHostChar(c)) return false;
    }
    return true;
}

/// Returns true when `host_port` is a valid URI host[:port] (including libpq
/// comma-separated multi-host lists), or empty for PostgreSQL Unix-socket URIs
/// when followed by end-of-string, `/`, or `?`.
fn isValidHostPort(host_port: []const u8, next_ch: ?u8) bool {
    if (host_port.len == 0) {
        return next_ch == null or next_ch.? == '/' or next_ch.? == '?';
    }
    var it = std.mem.splitScalar(u8, host_port, ',');
    while (it.next()) |part| {
        if (!isValidSingleHostPort(part)) return false;
    }
    return true;
}

fn hasExplicitPort(host_port: []const u8) bool {
    if (host_port.len == 0) return false;
    var it = std.mem.splitScalar(u8, host_port, ',');
    while (it.next()) |part| {
        if (part.len == 0) continue;
        if (part[0] == '[') {
            if (std.mem.indexOfScalar(u8, part, ']')) |close| {
                if (close + 1 < part.len and part[close + 1] == ':') return true;
            }
        } else if (std.mem.indexOfScalar(u8, part, ':') != null) {
            return true;
        }
    }
    return false;
}

/// True when `cand` sits inside a `?key=val` query parameter after `anchor`
/// and has no subsequent `/` path delimiter (e.g. `?application_name=ops@prod`).
fn isInQueryAfter(rest: []const u8, anchor: usize, cand: usize) bool {
    if (anchor + 1 >= cand) return false;
    const between = rest[anchor + 1 .. cand];
    const q_rel = std.mem.lastIndexOfScalar(u8, between, '?') orelse return false;
    if (std.mem.indexOfScalar(u8, between[q_rel + 1 ..], '=') == null) return false;
    return std.mem.indexOfScalarPos(u8, rest, cand + 1, '/') == null;
}

/// Scan `rest[start_pos..]` for an `@` followed by a valid `host[:port]`.
/// Prefers candidates with a strong host (`host:port` or `[ipv6]`). When
/// `require_strong_host` is true, bare hostnames without a port are ignored.
/// When `reject_query_after_slash_at` is non-null, candidates sitting inside
/// `?key=val` after that `/` position (with no trailing `/`) are skipped.
fn findLaterAuthorityAt(
    rest: []const u8,
    start_pos: usize,
    require_strong_host: bool,
    reject_query_after_slash_at: ?usize,
) ?usize {
    var best_strong: ?usize = null;
    var best_weak: ?usize = null;
    var pos: usize = start_pos;
    while (pos < rest.len) {
        const cand = std.mem.indexOfScalarPos(u8, rest, pos, '@') orelse break;
        pos = cand + 1;

        if (reject_query_after_slash_at) |slash_pos| {
            if (isInQueryAfter(rest, slash_pos, cand)) continue;
        }

        const cand_end = std.mem.indexOfAnyPos(u8, rest, cand + 1, "/?#") orelse rest.len;
        const cand_host = rest[cand + 1 .. cand_end];
        const cand_next: ?u8 = if (cand_end < rest.len) rest[cand_end] else null;
        if (!isValidHostPort(cand_host, cand_next)) continue;

        const strong = hasExplicitPort(cand_host) or
            (cand_host.len > 0 and cand_host[0] == '[');
        if (strong) {
            if (best_strong) |prev| {
                if (!isInQueryAfter(rest, prev, cand)) best_strong = cand;
            } else {
                best_strong = cand;
            }
        } else if (!require_strong_host and best_strong == null) {
            if (best_weak) |prev| {
                if (!isInQueryAfter(rest, prev, cand)) best_weak = cand;
            } else {
                best_weak = cand;
            }
        }
    }
    return best_strong orelse best_weak;
}

/// Locate the `@` separating userinfo from host[:port] in `rest` (the slice
/// immediately following `scheme://`), or `null` when the URI has no credentials.
fn findAuthorityAt(rest: []const u8) ?usize {
    const first_delim = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const auth = rest[0..first_delim];
    const auth_next: ?u8 = if (first_delim < rest.len) rest[first_delim] else null;

    // Pass 1: standard RFC 3986 authority (`@` appears before first `/`, `?`, `#`).
    if (std.mem.lastIndexOfScalar(u8, auth, '@')) |at_in_auth| {
        const userinfo = auth[0..at_in_auth];
        const host_part = auth[at_in_auth + 1 ..];
        const host_valid = isValidHostPort(host_part, auth_next);

        if (host_valid and std.mem.indexOfScalar(u8, userinfo, ':') == null) {
            // `scheme://user@host[:port]...` — valid authority without password.
            return at_in_auth;
        }

        if (host_valid) {
            const strong_auth_host = hasExplicitPort(host_part) or
                (host_part.len > 0 and host_part[0] == '[') or
                host_part.len == 0;
            if (strong_auth_host) return at_in_auth;

            // `host_part` is a bare hostname (no port): it may be either a real
            // portless host (`user:pw@host/db/dir@v2`) or the fragment after an
            // `@` inside a password that also contains `/` or `?`
            // (`user:p@ss/word@host:5432`). Only override when a later `@` is
            // followed by a strong host (`host:port` or `[ipv6]`).
            if (first_delim < rest.len) {
                if (findLaterAuthorityAt(rest, first_delim + 1, true, null)) |later_at| {
                    return later_at;
                }
            }
            return at_in_auth;
        }

        // `host_part` after `at_in_auth` is not a valid host (e.g. password
        // contains `@` plus non-host chars before `/` or `?`). Scan further.
        if (first_delim < rest.len) {
            if (findLaterAuthorityAt(rest, first_delim + 1, false, null)) |later_at| {
                return later_at;
            }
        }
        return null;
    }

    // Pass 2: no `@` before the first `/`, `?`, or `#`.
    // Without `:` in `auth` there is no password to redact (`scheme://host/path@x`).
    if (std.mem.indexOfScalar(u8, auth, ':') == null) return null;
    if (first_delim >= rest.len) return null;

    if (isValidSingleHostPort(auth)) {
        // `auth` itself is a valid `host:port` or `[ipv6][:port]`.
        // Bracketed IPv6 is never a username.
        if (auth[0] == '[') return null;
        // Distinguish credential-less `db.internal:5432/app/ops@prod` from an
        // all-digit password prefix containing `/` or `?` (`user:1234/56@host:5432`):
        // require a strong host (`host:port` or `[ipv6]`) after the later `@` and
        // ignore `@` inside `?key=val` after a `/` path delimiter.
        const slash_pos: ?usize = if (rest[first_delim] == '/') first_delim else null;
        return findLaterAuthorityAt(rest, first_delim + 1, true, slash_pos);
    }

    // `auth` contains `:` and is NOT a valid `host:port` (e.g. `user:p` in
    // `user:p?a=1@db.example.com:5432` or `user:a` in `user:a/b?c=1@host:5432/db`),
    // so it must be `user:pass...`.
    return findLaterAuthorityAt(rest, first_delim + 1, false, null);
}

/// Redact credentials from a DSN before logging it to stdout/stderr.
/// Handles URI form (`scheme://user:secret@host/db`, including passwords
/// containing `@`, `/`, `?`, or `=`, plus `?password=...` query parameters) and
/// PostgreSQL keyword/value form (`password=secret`, `password = 'secret'`).
/// DSNs without passwords (e.g. `sqlite::memory:`, `sqlite:app.db`) are returned verbatim.
pub fn redactDsn(allocator: std.mem.Allocator, dsn: []const u8) ![]u8 {
    // 1. URI form: scheme://userinfo@authority/path?query
    if (std.mem.indexOf(u8, dsn, "://")) |scheme_end| {
        const after_scheme = scheme_end + 3;
        var out = std.array_list.Managed(u8).init(allocator);
        errdefer out.deinit();

        const at_opt: ?usize = if (findAuthorityAt(dsn[after_scheme..])) |rel_at|
            after_scheme + rel_at
        else
            null;

        var rest_start: usize = after_scheme;
        if (at_opt) |at| {
            if (std.mem.indexOfScalar(u8, dsn[after_scheme..at], ':')) |rel_colon| {
                const colon = after_scheme + rel_colon;
                try out.appendSlice(dsn[0..colon]);
                try out.appendSlice(":***");
                rest_start = at;
            } else {
                try out.appendSlice(dsn[0..at]);
                rest_start = at;
            }
        } else {
            try out.appendSlice(dsn[0..after_scheme]);
        }

        // Redact `?password=...` / `&password=...` query parameters in the tail.
        const tail = dsn[rest_start..];
        if (std.mem.indexOfScalar(u8, tail, '?')) |q_rel| {
            try out.appendSlice(tail[0 .. q_rel + 1]);
            var qi: usize = q_rel + 1;
            while (qi < tail.len) {
                const at_param_start = (qi == q_rel + 1 or tail[qi - 1] == '&');
                const key = "password=";
                if (at_param_start and qi + key.len <= tail.len and std.ascii.eqlIgnoreCase(tail[qi .. qi + key.len], key)) {
                    try out.appendSlice(tail[qi .. qi + key.len]);
                    try out.appendSlice("***");
                    qi += key.len;
                    while (qi < tail.len and tail[qi] != '&' and tail[qi] != '#') : (qi += 1) {}
                    continue;
                }
                try out.append(tail[qi]);
                qi += 1;
            }
        } else {
            try out.appendSlice(tail);
        }
        return out.toOwnedSlice();
    }

    // 2. libpq keyword/value conninfo: redact `password = ...` (unquoted or `'...'`).
    var out = std.array_list.Managed(u8).init(allocator);
    errdefer out.deinit();
    var i: usize = 0;
    while (i < dsn.len) {
        const at_word_start = (i == 0 or std.ascii.isWhitespace(dsn[i - 1]));
        const key = "password";
        if (at_word_start and i + key.len <= dsn.len and std.ascii.eqlIgnoreCase(dsn[i .. i + key.len], key)) {
            var j = i + key.len;
            while (j < dsn.len and std.ascii.isWhitespace(dsn[j])) : (j += 1) {}
            if (j < dsn.len and dsn[j] == '=') {
                j += 1;
                while (j < dsn.len and std.ascii.isWhitespace(dsn[j])) : (j += 1) {}
                try out.appendSlice(dsn[i..j]);
                try out.appendSlice("***");
                i = j;
                if (i < dsn.len and dsn[i] == '\'') {
                    i += 1;
                    while (i < dsn.len) {
                        if (dsn[i] == '\\' and i + 1 < dsn.len) {
                            i += 2;
                            continue;
                        }
                        if (dsn[i] == '\'') {
                            i += 1;
                            break;
                        }
                        i += 1;
                    }
                } else {
                    while (i < dsn.len and !std.ascii.isWhitespace(dsn[i])) : (i += 1) {}
                }
                continue;
            }
        }
        try out.append(dsn[i]);
        i += 1;
    }
    return out.toOwnedSlice();
}

/// The MariaDB client copies the strings it is handed while connecting, so the
/// parsing scratch and the sentinels live in an arena that ends with this call.
/// (examples/migrate/main.zig connects the same way.)
fn connectMysql(allocator: std.mem.Allocator, rest: []const u8) !MySQLDriver {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();

    const parsed = try parseMysqlDsn(arena, rest);
    return MySQLDriver.connect(
        allocator,
        try arena.dupeSentinel(u8, parsed.host, 0),
        parsed.port,
        try arena.dupeSentinel(u8, parsed.user, 0),
        try arena.dupeSentinel(u8, parsed.pass, 0),
        try arena.dupeSentinel(u8, parsed.db, 0),
    );
}

pub fn parseMysqlDsn(allocator: std.mem.Allocator, s: []const u8) !MysqlDsn {
    // Expected: user[:pass]@host[:port]/db[?query]
    // Use the LAST '@' before the path so passwords containing '@' do not split early.
    const authority_end = std.mem.indexOfAny(u8, s, "/?") orelse s.len;
    const at = std.mem.lastIndexOfScalar(u8, s[0..authority_end], '@') orelse return error.InvalidDsn;
    const creds = s[0..at];
    const host_port_db = s[at + 1 ..];

    const colon = std.mem.indexOfScalar(u8, creds, ':');
    const user = if (colon) |c| creds[0..c] else creds;
    const pass = if (colon) |c| creds[c + 1 ..] else "";

    const slash = std.mem.indexOfScalar(u8, host_port_db, '/') orelse return error.InvalidDsn;
    const host_port = host_port_db[0..slash];
    const raw_db = host_port_db[slash + 1 ..];
    const db = if (std.mem.indexOfScalar(u8, raw_db, '?')) |q| raw_db[0..q] else raw_db;

    var host: []const u8 = host_port;
    var port: u32 = 3306;
    if (host_port.len > 0 and host_port[0] == '[') {
        const close = std.mem.indexOfScalar(u8, host_port, ']') orelse return error.InvalidDsn;
        host = host_port[1..close];
        if (close + 1 < host_port.len) {
            if (host_port[close + 1] != ':') return error.InvalidDsn;
            port = try std.fmt.parseInt(u32, host_port[close + 2 ..], 10);
        }
    } else if (std.mem.lastIndexOfScalar(u8, host_port, ':')) |c| {
        host = host_port[0..c];
        port = try std.fmt.parseInt(u32, host_port[c + 1 ..], 10);
    }

    const user_copy = try allocator.dupe(u8, user);
    errdefer allocator.free(user_copy);
    const pass_copy = try allocator.dupe(u8, pass);
    errdefer allocator.free(pass_copy);
    const host_copy = try allocator.dupe(u8, host);
    errdefer allocator.free(host_copy);
    const db_copy = try allocator.dupe(u8, db);

    return MysqlDsn{
        .user = user_copy,
        .pass = pass_copy,
        .host = host_copy,
        .port = port,
        .db = db_copy,
    };
}

// ------------------------------------------------------------------
// Help
// ------------------------------------------------------------------

pub fn usage(out: *std.Io.Writer) !void {
    try out.writeAll(help_text);
}

const help_text =
    \\check_sql — check raw SQL against a database without running it
    \\            (zent.sql_statement.checkStatement)
    \\
    \\Usage:
    \\  check_sql [options] file.sql [file2.sql ...]
    \\  check_sql [options] --sql "SELECT * FROM t WHERE id = 1"
    \\
    \\Every statement of the input is prepared with the driver and discarded:
    \\tables, columns, parameter counts and syntax are checked, and nothing is
    \\executed — a checked INSERT inserts nothing. One line per statement, then
    \\a summary line.
    \\
    \\Options:
    \\  -h, --help        Print this help and exit 0.
    \\      --preview     Offline: render each statement for SQLite, MySQL and
    \\                    PostgreSQL without connecting to any database, and
    \\                    check that `?` placeholder count matches --param.
    \\                    Template uses `?` placeholders; PostgreSQL output
    \\                    numbers them $1, $2, ...
    \\  -d, --dsn <dsn>   What to check against. Default: $ZENT_DSN, else
    \\                    "sqlite::memory:".
    \\                      sqlite:<path>                    sqlite:app.db
    \\                      sqlite::memory:
    \\                      postgres://user:pw@host:port/db
    \\                      mysql://user:pw@host:port/db
    \\                    A PostgreSQL keyword/value conninfo works too, since
    \\                    that is the shape PG_DSN usually has:
    \\                      "host=localhost dbname=zent_test user=postgres"
    \\      --sql <text>  Check <text> instead of a file. Repeatable. Files are
    \\                    checked first, each list in the order given.
    \\      --param <val> Parameter passed to every statement checked
    \\                    (repeatable). The values exist so the parameter
    \\                    *count* can match: a prepare-only check never binds
    \\                    them to anything it runs, and cannot see a parameter's
    \\                    type, so every value is passed as text.
    \\
    \\Statement splitting:
    \\  A semicolon ends a statement only outside of 'strings', "quoted
    \\  identifiers", `backtick identifiers`, -- line comments, /* block
    \\  comments */ (nested, the way PostgreSQL nests them) and $tag$ dollar
    \\  quoted $tag$ bodies. Semicolons inside those do not split, and the last
    \\  statement of an input needs no trailing semicolon.
    \\  Known limits: '#' does not start a comment (MySQL only), a backslash
    \\  does not escape a quote inside a string (MySQL without
    \\  NO_BACKSLASH_ESCAPES), and an unterminated quote or comment swallows the
    \\  rest of the input into one statement — the database then reports it as a
    \\  syntax error rather than the splitter dropping text in silence.
    \\
    \\What "failed" means per dialect — prepare is not the same question
    \\everywhere:
    \\  sqlite    SQLite resolves tables and columns while preparing, so unknown
    \\            relations, unknown columns, arity mistakes and parse errors all
    \\            surface here. Every one arrives as SQLITE_ERROR with the reason
    \\            only in the message, so the label is read from the text and the
    \\            line says `heuristic` when it is. Constraints (NOT NULL,
    \\            CHECK, UNIQUE, foreign keys) are evaluated while stepping —
    \\            this never steps, so they are not detected.
    \\  postgres  Parses and plans, so syntax errors, unknown relations and
    \\            columns, and parameter typing are caught; `sqlstate` carries
    \\            the class (42601 syntax, 42P01 unknown table, 42703 unknown
    \\            column). 25P02 (a statement attempted in an aborted
    \\            transaction) and 0A000 come back `not_checkable`: they are
    \\            about the situation, not about the SQL.
    \\  mysql     The same class of failures from mysql_stmt_prepare, with errno
    \\            as a structured code (1064 syntax, 1146/1109 unknown table,
    \\            1054 unknown column). Two boundaries: constraints are invisible
    \\            until execution, and statements the prepared-statement protocol
    \\            refuses although they are valid SQL (BEGIN, LOCK TABLES, ... —
    \\            errno 1295) come back `not_checkable`.
    \\  On every dialect a `not_checkable` statement is not a failure: it means
    \\  this channel cannot judge it, and it does not change the exit code. The
    \\  summary counts such statements separately for that reason.
    \\
    \\Exit codes:
    \\  0  every statement prepared cleanly, or could not be judged
    \\     (not_checkable)
    \\  1  at least one statement failed to prepare
    \\  2  the run itself could not happen: bad options, an unreadable file, no
    \\     connection, a check that errored — or no statement found at all
    \\
;

test "redactDsn handles PG Unix-socket empty host and @ in query or path" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        // PG Unix-socket empty host forms
        .{
            .input = "postgresql://admin:s3cr3t@/mydb?host=/var/run/postgresql",
            .expected = "postgresql://admin:***@/mydb?host=/var/run/postgresql",
        },
        .{
            .input = "postgres://admin:s3cr3t@/mydb",
            .expected = "postgres://admin:***@/mydb",
        },
        .{
            .input = "postgresql://admin:s3cr3t@?host=/tmp&dbname=mydb",
            .expected = "postgresql://admin:***@?host=/tmp&dbname=mydb",
        },
        // `@` inside query params must not hijack userinfo parsing
        .{
            .input = "postgres://admin@db.example.com:5432/prod?application_name=ops@prod",
            .expected = "postgres://admin@db.example.com:5432/prod?application_name=ops@prod",
        },
        .{
            .input = "postgres://admin:secret@db.example.com:5432/prod?application_name=ops@prod",
            .expected = "postgres://admin:***@db.example.com:5432/prod?application_name=ops@prod",
        },
        .{
            .input = "postgres://admin:secret@db.example.com:5432/prod?application_name=ops@prod&sslmode=require",
            .expected = "postgres://admin:***@db.example.com:5432/prod?application_name=ops@prod&sslmode=require",
        },
        // `@` inside path must not corrupt host:port
        .{
            .input = "postgres://admin@db.example.com:5432/prod/user@domain",
            .expected = "postgres://admin@db.example.com:5432/prod/user@domain",
        },
        .{
            .input = "postgres://admin:secret@db.example.com:5432/prod/user@domain",
            .expected = "postgres://admin:***@db.example.com:5432/prod/user@domain",
        },
        // Unencoded password containing `@`, `/`, and `?`
        .{
            .input = "postgres://admin:p@ss/w?rd@db.example.com:5432/prod",
            .expected = "postgres://admin:***@db.example.com:5432/prod",
        },
        // Query `?password=...` still redacted when userinfo has no password
        .{
            .input = "postgres://admin@db.example.com:5432/prod?application_name=ops@prod&password=secret",
            .expected = "postgres://admin@db.example.com:5432/prod?application_name=ops@prod&password=***",
        },
        // Unencoded password with `?` and `=`, with or without `/db`
        .{
            .input = "postgresql://user:p?a=1@db.example.com:5432",
            .expected = "postgresql://user:***@db.example.com:5432",
        },
        .{
            .input = "postgresql://user:a/b?c=1@db.example.com:5432/mydb",
            .expected = "postgresql://user:***@db.example.com:5432/mydb",
        },
        // Unencoded password with `@` and `/` without trailing `/db`
        .{
            .input = "postgresql://user:p@ss/word@host:5432",
            .expected = "postgresql://user:***@host:5432",
        },
        // Credential-less DSN with `:port` and `@` in path or query must stay unchanged
        .{
            .input = "postgresql://db.internal:5432/app/ops@prod",
            .expected = "postgresql://db.internal:5432/app/ops@prod",
        },
        .{
            .input = "postgresql://db.internal:5432/app?redirect=user@host:8080",
            .expected = "postgresql://db.internal:5432/app?redirect=user@host:8080",
        },
        .{
            .input = "postgresql://[::1]:5432/app/ops@prod",
            .expected = "postgresql://[::1]:5432/app/ops@prod",
        },
        // Password + `@` inside nested path segments
        .{
            .input = "postgresql://user:s3cr3t@host:5432/db/dir@v2/sub",
            .expected = "postgresql://user:***@host:5432/db/dir@v2/sub",
        },
        // Bracketed IPv6 host with password
        .{
            .input = "postgresql://user:pass@[::1]:5432/db",
            .expected = "postgresql://user:***@[::1]:5432/db",
        },
        // Portless host with password containing `?`/`=` or `/`
        .{
            .input = "postgresql://user:p?a=1@localhost",
            .expected = "postgresql://user:***@localhost",
        },
        .{
            .input = "postgresql://user:a/b?c=1@db.example.com:5432/mydb?application_name=ops@prod",
            .expected = "postgresql://user:***@db.example.com:5432/mydb?application_name=ops@prod",
        },
        // All-digit password prefix containing `/`
        .{
            .input = "postgresql://user:1234/56@host:5432/db",
            .expected = "postgresql://user:***@host:5432/db",
        },
    };

    for (cases) |c| {
        const actual = try redactDsn(allocator, c.input);
        defer allocator.free(actual);
        try std.testing.expectEqualStrings(c.expected, actual);
    }
}

test "previewStatement renders all three dialects offline and fails on a param mismatch" {
    const allocator = std.testing.allocator;
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    var err_out = std.Io.Writer.Allocating.init(allocator);
    defer err_out.deinit();
    var stats = Stats{};

    const statement = Statement{
        .text = "SELECT id FROM t WHERE tenant_id = ? AND note = 'why?' AND status = ?",
        .line = 1,
    };
    try std.testing.expectEqual(.done, try previewStatement(allocator, "q.sql", statement, 2, &out.writer, &err_out.writer, &stats));
    const text = out.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "sqlite3: SELECT id FROM t WHERE tenant_id = ? AND note = 'why?' AND status = ? params=2") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "postgres: SELECT id FROM t WHERE tenant_id = $1 AND note = 'why?' AND status = $2 params=2") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "mysql: ") != null);
    try std.testing.expectEqual(@as(usize, 1), stats.ok);
    try std.testing.expectEqual(@as(usize, 0), stats.failed);

    var out2 = std.Io.Writer.Allocating.init(allocator);
    defer out2.deinit();
    var stats2 = Stats{};
    try std.testing.expectEqual(.done, try previewStatement(allocator, "q.sql", statement, 1, &out2.writer, &err_out.writer, &stats2));
    try std.testing.expectEqual(@as(usize, 1), stats2.failed);
    try std.testing.expectEqual(@as(usize, 0), out2.written().len);
    try std.testing.expect(std.mem.indexOf(u8, err_out.written(), "problem=parameter_mismatch params=1 expected=2") != null);

    var err_mixed = std.Io.Writer.Allocating.init(allocator);
    defer err_mixed.deinit();
    var stats3 = Stats{};
    const mixed = Statement{ .text = "SELECT '$1' WHERE a = $1 AND b = ?", .line = 3 };
    try std.testing.expectEqual(.done, try previewStatement(allocator, "m.sql", mixed, 1, &out2.writer, &err_mixed.writer, &stats3));
    try std.testing.expectEqual(@as(usize, 1), stats3.failed);
    try std.testing.expect(std.mem.indexOf(u8, err_mixed.written(), "problem=mixed_placeholders question=1 numbered=1") != null);

    // A PostgreSQL dollar-quoted body carrying `?` as data is skipped by the
    // PG lexer; preview must not abort on a spurious SQLite/MySQL count check.
    var out_dollar = std.Io.Writer.Allocating.init(allocator);
    defer out_dollar.deinit();
    var stats4 = Stats{};
    const dollar = Statement{ .text = "DO $body$ PERFORM ?; $body$; SELECT ?", .line = 1 };
    try std.testing.expectEqual(.done, try previewStatement(allocator, "d.sql", dollar, 1, &out_dollar.writer, &err_mixed.writer, &stats4));
    try std.testing.expectEqual(@as(usize, 1), stats4.ok);
    try std.testing.expectEqual(@as(usize, 0), stats4.check_errors);

    // `$` inside an identifier is text, not a native placeholder.
    var out_ident = std.Io.Writer.Allocating.init(allocator);
    defer out_ident.deinit();
    var stats5 = Stats{};
    const ident = Statement{ .text = "SELECT col$1 FROM t WHERE a = ?", .line = 1 };
    try std.testing.expectEqual(.done, try previewStatement(allocator, "i.sql", ident, 1, &out_ident.writer, &err_mixed.writer, &stats5));
    try std.testing.expectEqual(@as(usize, 1), stats5.ok);
    try std.testing.expect(std.mem.indexOf(u8, out_ident.written(), "postgres: SELECT col$1 FROM t WHERE a = $1 params=1") != null);
}
