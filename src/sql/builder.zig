const std = @import("std");
const dialect_mod = @import("../base/dialect.zig");
const Dialect = dialect_mod.Dialect;
const Step = @import("../base/step.zig").Step;
const value_mod = @import("../base/value.zig");
pub const Value = value_mod.Value;

pub const QueryResult = struct {
    sql: []const u8,
    args: []const Value,
};

/// An owned, self-managing query result. Use `Builder.takeQuery` / `Selector.takeQuery`
/// to obtain one, then call `deinit` (or use `defer`) to free the SQL buffer and args.
/// This is the variant that prevents the per-query leak in the codegen layer —
/// `QueryResult` borrows from the builder, while `OwnedQuery` transfers ownership.
pub const OwnedQuery = struct {
    sql: []u8,
    args: []Value,
    allocator: std.mem.Allocator,
    dialect: Dialect,

    pub fn deinit(self: *const OwnedQuery) void {
        self.allocator.free(self.sql);
        self.allocator.free(self.args);
    }
};

/// Base query builder. Tracks the SQL string and bound arguments.
pub const Builder = struct {
    allocator: std.mem.Allocator,
    buffer: std.array_list.Managed(u8),
    args: std.array_list.Managed(Value),
    dialect: Dialect,
    /// How many arguments were already bound by whatever this builder's output
    /// will be spliced into. `$N` numbering then starts after them, which is
    /// what a **fragment** needs: numbering from 1 while the statement around it
    /// already uses `$1` makes the database reuse one parameter for two
    /// predicates — a wrong query, not an error.
    ///
    /// A plain `?` dialect ignores this (its placeholders carry no number), and
    /// the default of 0 keeps every existing output byte-identical.
    arg_base: usize = 0,
    /// Outer table/alias qualifier for correlated EXISTS subqueries
    /// (`.has_neighbors_with`, `.exists_fn`, `.not_exists_fn`) when rendered
    /// under `appendQualifiedPred`. `null` correlates against `step.from_table`.
    parent_qual: ?[]const u8 = null,
    /// Monotonic counter for unique self-referencing subquery aliases
    /// (`__t`, `__t1`, `__t2`, ...), preventing alias collisions in nested self-refs.
    subquery_alias_seq: usize = 0,

    /// Allocate the next unique alias for a self-referencing subquery.
    /// Returns `"__t"` when `seq == 0` so single-level output stays unchanged,
    /// and `"__t1"`, `"__t2"`, ... for deeper or subsequent self-refs.
    pub fn nextSubqueryAlias(self: *Builder, buf: *[16]u8) []const u8 {
        const seq = self.subquery_alias_seq;
        self.subquery_alias_seq += 1;
        if (seq == 0) return "__t";
        return std.fmt.bufPrint(buf, "__t{d}", .{seq}) catch "__t";
    }

    /// Cannot fail: the two capacities below are an optimization, and a
    /// failure here falls back to empty lists whose first append reports the
    /// out-of-memory (every caller writes something before it reads). A
    /// previous version leaked the SQL buffer when the *second* preallocation
    /// failed — the struct literal had already taken ownership of the first —
    /// which `std.testing.checkAllAllocationFailures` in
    /// `src/test/allocation_failures.zig` now pins.
    pub fn init(allocator: std.mem.Allocator, dialect: Dialect) Builder {
        return initCapacity(allocator, 256, 8, dialect) catch Builder{
            .allocator = allocator,
            .buffer = std.array_list.Managed(u8).init(allocator),
            .args = std.array_list.Managed(Value).init(allocator),
            .dialect = dialect,
        };
    }

    /// Pre-allocate the buffer and args arrays to avoid repeated reallocs
    /// while the SQL string is being assembled item-by-item.
    pub fn initCapacity(allocator: std.mem.Allocator, sql_cap: usize, args_cap: usize, dialect: Dialect) !Builder {
        var buffer = try std.array_list.Managed(u8).initCapacity(allocator, sql_cap);
        // The args list is allocated second, so a failure there has to release
        // the buffer the first `try` already handed to this frame.
        errdefer buffer.deinit();
        return .{
            .allocator = allocator,
            .buffer = buffer,
            .args = try std.array_list.Managed(Value).initCapacity(allocator, args_cap),
            .dialect = dialect,
        };
    }

    pub fn deinit(b: *Builder) void {
        b.buffer.deinit();
        b.args.deinit();
    }

    pub fn query(b: *const Builder) QueryResult {
        return .{ .sql = b.buffer.items, .args = b.args.items };
    }

    /// Transfer ownership of the SQL buffer and args to the caller. After this
    /// call the Builder is in a valid but empty state; the caller MUST call
    /// `OwnedQuery.deinit` (typically via `defer`) to free the memory.
    ///
    /// The two conversions are ordered and guarded: `toOwnedSlice` **moves**
    /// the memory out of the list, so a failure of the second one has to free
    /// what the first already handed over (the list it came from no longer
    /// owns it, and the caller never received it). Measured by
    /// `checkAllAllocationFailures` in `src/test/allocation_failures.zig`.
    pub fn takeQuery(b: *Builder) !OwnedQuery {
        const sql = try b.buffer.toOwnedSlice();
        errdefer b.allocator.free(sql);
        return .{
            .sql = sql,
            .args = try b.args.toOwnedSlice(),
            .allocator = b.allocator,
            .dialect = b.dialect,
        };
    }

    pub fn writeString(b: *Builder, s: []const u8) !void {
        try b.buffer.appendSlice(s);
    }

    pub fn writeByte(b: *Builder, byte: u8) !void {
        try b.buffer.append(byte);
    }

    pub fn ident(b: *Builder, name: []const u8) !void {
        const quote: u8 = switch ((b.dialect).kind()) {
            .mysql => '`',
            // SQLite and PostgreSQL both quote with `"`; an unknown dialect
            // has always been treated the same way.
            .sqlite, .postgres, .unknown => '"',
        };

        if (std.mem.indexOfScalar(u8, name, quote) == null) {
            // Pre-allocate once for quote+name+quote to avoid three separate
            // capacity checks per identifier call.
            try b.buffer.ensureUnusedCapacity(name.len + 2);
            b.buffer.appendAssumeCapacity(quote);
            b.buffer.appendSliceAssumeCapacity(name);
            b.buffer.appendAssumeCapacity(quote);
            return;
        }

        // The SQL standard escapes a quote embedded in a quoted identifier by
        // doubling it (`"we""ird"`, `` `we``ird` ``). Without this, a name
        // carrying the quote would close the identifier early and let the
        // remainder parse as SQL — an injection vector when the name comes
        // from request input (e.g. an ORDER BY column).
        try b.buffer.ensureUnusedCapacity(2 * name.len + 2);
        b.buffer.appendAssumeCapacity(quote);
        for (name) |c| {
            b.buffer.appendAssumeCapacity(c);
            if (c == quote) b.buffer.appendAssumeCapacity(c);
        }
        b.buffer.appendAssumeCapacity(quote);
    }

    /// Render an identifier, honoring dotted forms like `qualifier.name` or
    /// `schema.table.column` by quoting each dot-separated segment individually
    /// (`"schema"."table"."column"`). Single-part names stay `"name"`.
    pub fn qualifiedIdent(b: *Builder, name: []const u8) !void {
        var it = std.mem.splitScalar(u8, name, '.');
        var first = true;
        while (it.next()) |part| {
            if (!first) try b.writeByte('.');
            first = false;
            try b.ident(part);
        }
    }

    pub fn arg(b: *Builder, value: Value) !void {
        try b.args.append(value);
        const idx = b.arg_base + b.args.items.len;
        var buf: [16]u8 = undefined;
        const ph = try b.dialect.placeholder(&buf, idx);
        try b.buffer.appendSlice(ph);
    }

    pub fn pad(b: *Builder) !void {
        if (b.buffer.items.len == 0) return;
        if (b.buffer.items[b.buffer.items.len - 1] != ' ') {
            try b.buffer.append(' ');
        }
    }

    pub fn wrap(b: *Builder, comptime f: fn (*Builder) anyerror!void) !void {
        try b.writeByte('(');
        try f(b);
        try b.writeByte(')');
    }

    pub fn join(b: *Builder, sep: []const u8, nodes: anytype) !void {
        const info = @typeInfo(@TypeOf(nodes));
        if (info != .@"struct" or !info.@"struct".is_tuple) {
            @compileError("join expects a tuple of nodes");
        }
        inline for (0..info.@"struct".field_names.len) |i| {
            if (i > 0) try b.writeString(sep);
            const node = nodes[i];
            try node.appendTo(b);
        }
    }

    pub fn joinComma(b: *Builder, nodes: anytype) !void {
        try b.join(", ", nodes);
    }
};

// ------------------------------------------------------------------
// Table / Column
// ------------------------------------------------------------------

pub const TableBuilder = struct {
    name: []const u8,
    schema: ?[]const u8 = null,
    /// SQL alias, rendered as `"name" alias` in FROM and JOIN alike. `null`
    /// keeps the emitted SQL byte-identical to the unaliased form. The alias
    /// is quoted through `Builder.ident`, so its case survives MySQL's
    /// identifier folding.
    alias: ?[]const u8 = null,

    pub fn c(self: TableBuilder, column: []const u8) ColumnRef {
        return .{ .table = self.alias orelse self.name, .name = column };
    }

    pub fn appendTo(self: TableBuilder, b: *Builder) !void {
        if (self.schema) |s| {
            try b.ident(s);
            try b.writeByte('.');
        }
        try b.ident(self.name);
        if (self.alias) |a| {
            try b.writeByte(' ');
            try b.ident(a);
        }
    }
};

pub fn Table(name: []const u8) TableBuilder {
    return .{ .name = name };
}

pub const ColumnRef = struct {
    table: ?[]const u8,
    name: []const u8,
    raw: bool = false,
    alias: ?[]const u8 = null,

    pub fn appendTo(self: ColumnRef, b: *Builder) !void {
        if (self.table) |t| {
            try b.ident(t);
            try b.writeByte('.');
        }
        if (self.raw) {
            try b.writeString(self.name);
        } else {
            try b.ident(self.name);
        }
        if (self.alias) |a| {
            try b.writeString(" AS ");
            try b.ident(a);
        }
    }
};

/// A raw SELECT expression with an optional alias, e.g.
/// `SelectExpr("UNIX_TIMESTAMP(created_at)", "created_ts")` renders
/// `UNIX_TIMESTAMP(created_at) AS "created_ts"`. The expression is emitted
/// verbatim — never interpolate user input into it.
pub fn SelectExpr(expr: []const u8, alias: ?[]const u8) ColumnRef {
    return .{ .table = null, .name = expr, .raw = true, .alias = alias };
}

// ------------------------------------------------------------------
// pgvector distance operators
// ------------------------------------------------------------------

/// Which distance a pgvector `<op>` computes. One variant per operator
/// pgvector defines, with the symbol it defines it under:
///
/// | variant | symbol | distance | nearest = |
/// |---|---|---|---|
/// | `.l2` | `<->` | Euclidean (L2) | smallest |
/// | `.cosine` | `<=>` | cosine distance, `1 - cos` | smallest |
/// | `.inner_product` | `<#>` | **negative** inner product | smallest |
/// | `.l1` | `<+>` | taxicab (L1) | smallest |
///
/// The symbols are pgvector's own, verified against the extension
/// (`SELECT '[1,2,3]'::vector <-> '[1,2,4]'::vector` and its three siblings).
/// `<#>` is the negative inner product, so "most similar" is still the
/// *smallest* value and an `ORDER BY … ASC` is the nearest-neighbour order for
/// all four — which is why `OrderByVectorDistance`'s `desc = false` is the
/// default-ish spelling for a similarity search.
///
/// **PostgreSQL with the `vector` extension only.** See
/// `Predicate.vector_distance` for why the builders do not gate on the
/// dialect.
pub const VectorDistance = enum {
    l2,
    cosine,
    inner_product,
    l1,

    pub fn symbol(self: VectorDistance) []const u8 {
        return switch (self) {
            .l2 => "<->",
            .cosine => "<=>",
            .inner_product => "<#>",
            .l1 => "<+>",
        };
    }
};

// ------------------------------------------------------------------
// Predicate
// ------------------------------------------------------------------

pub const Predicate = union(enum) {
    eq: BinOp,
    ne: BinOp,
    gt: BinOp,
    lt: BinOp,
    gte: BinOp,
    lte: BinOp,
    like: BinOp,
    in: InOp,
    not_in: InOp,
    /// Chunked `col IN (…) OR col IN (…)` — value semantics (no pointers),
    /// safe to store beyond the constructing scope.
    or_in: struct { column: []const u8, chunks: []const []const Value },
    eq_fold: BinOp,
    is_null: []const u8,
    is_not_null: []const u8,
    raw: []const u8,
    /// Raw SQL fragment with bound args spliced at each `?` marker, in order.
    raw_args: RawArgsOp,
    in_subquery: struct { column: []const u8, sql: []const u8 },
    /// `column IN (SELECT select_column FROM table WHERE preds)`, rendered
    /// against the enclosing builder so identifiers and placeholders follow
    /// the dialect and the subquery's bound args splice in SQL order
    /// (`$n` on PostgreSQL, `?` on SQLite/MySQL). `preds` is borrowed and must
    /// outlive the enclosing query build.
    in_select: struct {
        column: []const u8,
        table: []const u8,
        select_column: []const u8,
        preds: []const Predicate,
    },
    exists_subquery: []const u8,
    /// EXISTS subquery generated lazily via a function pointer.
    /// The function receives a Builder and appends the subquery body (without "EXISTS").
    exists_fn: *const fn (*Builder) anyerror!void,
    not_exists_fn: *const fn (*Builder) anyerror!void,
    /// EXISTS subquery with additional predicates on the neighbor side.
    /// The step describes the edge to traverse; preds are applied as AND
    /// conditions inside the subquery.
    ///
    /// `render` is the graph layer's own writer (`graph/neighbors.zig`'s
    /// `appendHasNeighborsWith`), supplied by whoever constructs the variant
    /// rather than imported here. Two reasons, one historical: the SQL builder
    /// must not depend on the graph package (that import pointed the wrong way
    /// and is what made the two packages a cycle), and keeping exactly *one*
    /// implementation is what fixed the soft-delete scope this prong used to
    /// drop when it carried its own inline copy.
    has_neighbors_with: struct {
        step: Step,
        preds: []const Predicate,
        soft_delete: bool = false,
        render: *const fn (*Builder, Step, []const Predicate, bool) anyerror!void,
    },
    /// EntQL `has(edge)` / `not_has(edge)` placeholders. Emission fails with
    /// `error.UnimplementedHasEdge` until schema-aware lowering resolves edge
    /// tables, foreign-key columns, and correlation semantics.
    has_edge: struct { edge_name: []const u8, fk_col: []const u8, pred: ?*const Predicate },
    not_has_edge: struct { edge_name: []const u8, fk_col: []const u8 },
    like_escaped: LikeEscapedOp,
    /// A pgvector distance threshold: `"col" <-> $n < $m`.
    ///
    /// **PostgreSQL with the `vector` extension only.** pgvector owns the four
    /// operator symbols and nothing on this side knows the dialect at
    /// construction time, so the predicate is built the same way everywhere and
    /// a MySQL/SQLite statement renders `<->` too — where the server rejects it
    /// (verified: SQLite answers `near "->": syntax error`, MySQL errno 1064).
    /// That is deliberate: the operators are `pg_operator` entries, not SQL
    /// syntax this library can emulate, and a construction-time gate would need
    /// a dialect the builders deliberately do not carry.
    ///
    /// The column is a plain column of the statement's own table, emitted **as
    /// written** — `Query.Where` takes a hand-built `sql.Predicate` verbatim,
    /// so pass the physical column (`StorageKey`) when it differs from the API
    /// field name, exactly as a hand-written `sql.EQ` already has to. The
    /// generated `preds.<field>…()` helpers are the spelling that carries the
    /// schema's own name mapping.
    ///
    /// The value and the threshold are both bound parameters, so PostgreSQL
    /// infers the vector type for the first one from the operator's left
    /// operand and the placeholder numbering stays in the order the fragment is
    /// written.
    vector_distance: VectorDistanceOp,
    and_: struct { left: *const Predicate, right: *const Predicate },
    or_: struct { left: *const Predicate, right: *const Predicate },
    not_: *const Predicate,

    pub const BinOp = struct { column: []const u8, value: Value };
    pub const InOp = struct { column: []const u8, values: []const Value };
    pub const LikeEscapedOp = struct {
        column: []const u8,
        needle: []const u8,
        escape: u8 = '\\',
        /// Where the wildcard sits: `%needle%` / `needle%` / `%needle`.
        mode: LikeMode = .contains,
        /// Wrap both sides in `LOWER(...)` for case-insensitive matching.
        /// Note this makes the predicate non-sargable (index unusable).
        fold: bool = false,
    };

    /// Wildcard placement for the escaped-LIKE family.
    pub const LikeMode = enum { contains, prefix, suffix };
    pub const RawArgsOp = struct { sql: []const u8, args: []const Value };

    /// A distance threshold on a pgvector column: which operator, the query
    /// vector, and the comparison against the threshold.
    ///
    /// Both `value` and `threshold` are **borrowed** `Value`s, like every other
    /// bound value in this file: the query vector is whatever the caller keeps
    /// alive for the build (see `VectorL2Distance` for the `[]const f32` →
    /// text step), and nothing here allocates or owns bytes.
    pub const VectorDistanceOp = struct {
        column: []const u8,
        op: VectorDistance,
        value: Value,
        cmp: VectorCmp,
        threshold: Value,
    };

    /// The comparison applied to the computed distance. `lt` is the usual
    /// "within a radius" query; `gt` is "farther than".
    pub const VectorCmp = enum {
        lt,
        lte,
        gt,
        gte,

        pub fn symbol(self: VectorCmp) []const u8 {
            return switch (self) {
                .lt => "<",
                .lte => "<=",
                .gt => ">",
                .gte => ">=",
            };
        }
    };

    /// `anyerror` on purpose: `.exists_fn` / `.not_exists_fn` carry a
    /// caller-supplied generator, so the set is not this module's to know. It is
    /// also what breaks the inference cycle with the graph helpers this calls
    /// back into (`appendHasNeighborsWith`), which would otherwise each be
    /// inferring the other's error set.
    pub fn appendTo(self: Predicate, b: *Builder) anyerror!void {
        return appendQualifiedPred(b, self, null);
    }
};

pub fn EQ(column: []const u8, value: Value) Predicate {
    return .{ .eq = .{ .column = column, .value = value } };
}

pub fn NE(column: []const u8, value: Value) Predicate {
    return .{ .ne = .{ .column = column, .value = value } };
}

pub fn GT(column: []const u8, value: Value) Predicate {
    return .{ .gt = .{ .column = column, .value = value } };
}

pub fn LT(column: []const u8, value: Value) Predicate {
    return .{ .lt = .{ .column = column, .value = value } };
}

pub fn GTE(column: []const u8, value: Value) Predicate {
    return .{ .gte = .{ .column = column, .value = value } };
}

pub fn LTE(column: []const u8, value: Value) Predicate {
    return .{ .lte = .{ .column = column, .value = value } };
}

/// The dedupe rule shared by `appendEqUnlessPresent` and its unmanaged twin:
/// is an identical EQ already in `items`?
///
/// Dedupe is deliberately on the **(column, value) pair**, never on the column
/// alone: skipping because the column is already constrained would let a
/// caller-supplied predicate suppress an interceptor-injected tenant value,
/// which would turn "add a predicate" into a way to escape tenant scoping.
fn eqUnlessPresent(items: []const Predicate, column: []const u8, value: Value) bool {
    for (items) |p| {
        switch (p) {
            .eq => |b| {
                if (std.mem.eql(u8, b.column, column) and value_mod.eql(b.value, value)) return true;
            },
            else => {},
        }
    }
    return false;
}

/// Append `column = value` unless an identical EQ is already present.
/// See `eqUnlessPresent` for the dedupe rule.
pub fn appendEqUnlessPresent(list: *std.array_list.Managed(Predicate), column: []const u8, value: Value) !void {
    if (eqUnlessPresent(list.items, column, value)) return;
    try list.append(EQ(column, value));
}

/// The unmanaged twin of `appendEqUnlessPresent`, for a caller that collects
/// predicates in a `std.ArrayListUnmanaged(Predicate)` and passes its allocator
/// explicitly (the edge-target interceptor sink). Both entry points share the
/// one dedupe rule in `eqUnlessPresent`, so no sink can drift into column-only
/// dedupe — the rule that guards tenant scoping.
pub fn appendEqUnlessPresentUnmanaged(
    list: *std.ArrayListUnmanaged(Predicate),
    allocator: std.mem.Allocator,
    column: []const u8,
    value: Value,
) !void {
    if (eqUnlessPresent(list.items, column, value)) return;
    try list.append(allocator, EQ(column, value));
}

/// Append `predicates` to `list`, accepting **every** shape a call site may
/// reasonably pass. This is the one place that defines what `Where` accepts,
/// because the previous five copies of this switch had already drifted from the
/// contract they were meant to enforce (the compile error listed four shapes
/// and omitted all the pointer forms).
///
/// Accepted, where `P` is `sql.Predicate`:
///
/// | Shape | Example |
/// |---|---|
/// | a predicate | `preds.idEQ(.{ .int = 1 })` |
/// | a pointer to one | `&preds.idEQ(…)` (or any `*P` / `*const P`) |
/// | a tuple | `.{ preds.aEQ(…), preds.bEQ(…) }` |
/// | a pointer to a tuple | `&.{ … }` |
/// | an array | `[2]P{ … }` |
/// | a pointer to an array | `&[_]P{ … }` / `&.{ … }` |
/// | a slice | `[]const P` or `&slice_literal` |
///
/// Note the boundary: a pointer *to* a slice (`&some_slice`) is **not**
/// accepted — it never was, in any of the five copies — because a `for` over
/// the pointer is not indexable. Pass the slice itself. This list is
/// deliberately narrower than "every shape that type-checks somewhere": it is
/// what the test in this file exercises, so the two cannot disagree.
///
/// Anything else is a compile error naming the function that asked for it
/// (`where` is passed in so the message points at the caller's API, not at
/// this helper).
pub fn appendPredicates(list: *std.array_list.Managed(Predicate), predicates: anytype, comptime where: []const u8) !void {
    switch (@typeInfo(@TypeOf(predicates))) {
        .@"union" => try list.append(predicates),
        .pointer => |ptr| {
            if (ptr.size == .one and @typeInfo(ptr.child) == .@"union") {
                try list.append(predicates.*);
            } else if (ptr.size == .one and @typeInfo(ptr.child) == .@"struct" and @typeInfo(ptr.child).@"struct".is_tuple) {
                inline for (predicates.*) |p| try list.append(p);
            } else {
                for (predicates) |p| try list.append(p);
            }
        },
        .array => for (predicates) |p| try list.append(p),
        .@"struct" => |st| {
            if (st.is_tuple) {
                inline for (predicates) |p| try list.append(p);
            } else {
                @compileError(where ++ ": expected a sql.Predicate, or a tuple/array/slice of them, by value or by pointer");
            }
        },
        else => @compileError(where ++ ": expected a sql.Predicate, or a tuple/array/slice of them, by value or by pointer"),
    }
}

/// Append `pred`, qualifying bare columns with `qualifier` when non-null.
/// Used wherever a predicate is emitted into a statement that may join another
/// table owning the same column — an unqualified tenant, data-scope (`IN`),
/// soft-delete, or caller filter column would otherwise be rejected as
/// ambiguous by the database.
///
/// Every column-bearing predicate shape is qualified (`eq`, `ne`, `gt`, `lt`,
/// `gte`, `lte`, `like`, `like_escaped`, `vector_distance`, `in`, `not_in`,
/// `or_in`, `eq_fold`, `is_null`, `is_not_null`, `in_subquery`, `in_select`),
/// and compound trees (`and_`, `or_`, `not_`) recurse with the same qualifier.
/// Raw fragments (`raw`, `raw_args`) and subqueries carrying their own FROM
/// scope (`exists_*`, `has_neighbors_with`, and the inner WHERE of `in_select`)
/// are left untouched because rewriting arbitrary SQL text is unsafe.
/// Columns that already carry a qualifier (`t.col`) are left alone.
///
/// `qualifier == null` is the identity (`Predicate.appendTo`).
pub fn appendQualifiedPred(b: *Builder, pred: Predicate, qualifier: ?[]const u8) anyerror!void {
    switch (pred) {
        .eq => |p| {
            try writeColumn(b, qualifier, p.column);
            try b.writeString(" = ");
            try b.arg(p.value);
        },
        .ne => |p| {
            try writeColumn(b, qualifier, p.column);
            try b.writeString(" <> ");
            try b.arg(p.value);
        },
        .gt => |p| {
            try writeColumn(b, qualifier, p.column);
            try b.writeString(" > ");
            try b.arg(p.value);
        },
        .lt => |p| {
            try writeColumn(b, qualifier, p.column);
            try b.writeString(" < ");
            try b.arg(p.value);
        },
        .gte => |p| {
            try writeColumn(b, qualifier, p.column);
            try b.writeString(" >= ");
            try b.arg(p.value);
        },
        .lte => |p| {
            try writeColumn(b, qualifier, p.column);
            try b.writeString(" <= ");
            try b.arg(p.value);
        },
        .like => |p| {
            try writeColumn(b, qualifier, p.column);
            try b.writeString(" LIKE ");
            try b.arg(p.value);
        },
        .like_escaped => |p| {
            // Inline literal with full escaping of the escape char,
            // LIKE wildcards, quotes, and (on MySQL/MariaDB) backslashes.
            // MySQL/MariaDB default sql_mode (`NO_BACKSLASH_ESCAPES` off)
            // treats `\` as a string-literal escape character, so using `!`
            // as the LIKE escape without also doubling `\` let `\'` escape
            // the closing quote and break out of the literal.
            const is_mysql = b.dialect.kind() == .mysql;
            const escape: u8 = if (is_mysql)
                '!'
            else if (p.escape == '\'')
                '\\'
            else
                p.escape;
            if (p.fold) try b.writeString("LOWER(");
            try writeColumn(b, qualifier, p.column);
            if (p.fold) try b.writeByte(')');
            try b.writeString(" LIKE ");
            if (p.fold) try b.writeString("LOWER(");
            try b.writeByte('\'');
            if (p.mode == .contains or p.mode == .suffix) try b.writeByte('%');
            try writeLikeEscaped(b, p.needle, escape, is_mysql);
            if (p.mode == .contains or p.mode == .prefix) try b.writeByte('%');
            try b.writeByte('\'');
            if (p.fold) try b.writeByte(')');
            try b.writeString(" ESCAPE '");
            try b.writeByte(escape);
            try b.writeByte('\'');
        },
        // `"col" <-> $1 < $2`. No parentheses: PostgreSQL gives a
        // user-defined operator like `<->` higher precedence than a
        // comparison, so this parses as `(col <-> $1) < $2` — verified
        // against a real server rather than assumed, since the alternative
        // reading (`col <-> ($1 < $2)`) is a type error and would make the
        // parenthesis-free form fail loudly instead of silently.
        //
        // Deliberately ungated by dialect: see the union member's doc.
        .vector_distance => |p| {
            try writeColumn(b, qualifier, p.column);
            try b.writeByte(' ');
            try b.writeString(p.op.symbol());
            try b.writeByte(' ');
            try b.arg(p.value);
            try b.writeByte(' ');
            try b.writeString(p.cmp.symbol());
            try b.writeByte(' ');
            try b.arg(p.threshold);
        },
        .in => |p| {
            if (p.values.len == 0) {
                try b.writeString("1 = 0");
                return;
            }
            try writeColumn(b, qualifier, p.column);
            try b.writeString(" IN ");
            try b.writeByte('(');
            for (p.values, 0..) |v, i| {
                if (i > 0) try b.writeString(", ");
                try b.arg(v);
            }
            try b.writeByte(')');
        },
        .not_in => |p| {
            if (p.values.len == 0) {
                try b.writeString("1 = 1");
                return;
            }
            try writeColumn(b, qualifier, p.column);
            try b.writeString(" NOT IN ");
            try b.writeByte('(');
            for (p.values, 0..) |v, i| {
                if (i > 0) try b.writeString(", ");
                try b.arg(v);
            }
            try b.writeByte(')');
        },
        // Parenthesised when split into >1 chunk: WHERE clauses are joined
        // with `AND`, which binds tighter than `OR`. Without outer parens,
        // `col IN (c1) OR col IN (c2) AND tenant_id = ?` binds `AND` only to
        // the final chunk, bypassing tenant/privacy/soft-delete predicates
        // for every earlier chunk.
        .or_in => |p| {
            if (p.chunks.len == 0) {
                try b.writeString("1 = 0");
                return;
            }
            if (p.chunks.len > 1) try b.writeByte('(');
            for (p.chunks, 0..) |chunk, ci| {
                if (ci > 0) try b.writeString(" OR ");
                if (chunk.len == 0) {
                    try b.writeString("1 = 0");
                    continue;
                }
                try writeColumn(b, qualifier, p.column);
                try b.writeString(" IN (");
                for (chunk, 0..) |v, i| {
                    if (i > 0) try b.writeString(", ");
                    try b.arg(v);
                }
                try b.writeByte(')');
            }
            if (p.chunks.len > 1) try b.writeByte(')');
        },
        .eq_fold => |p| {
            try b.writeString("LOWER(");
            try writeColumn(b, qualifier, p.column);
            try b.writeString(") = LOWER(");
            try b.arg(p.value);
            try b.writeByte(')');
        },
        .is_null => |column| {
            try writeColumn(b, qualifier, column);
            try b.writeString(" IS NULL");
        },
        .is_not_null => |column| {
            try writeColumn(b, qualifier, column);
            try b.writeString(" IS NOT NULL");
        },
        // Parenthesised: a raw fragment may contain `OR`, and the WHERE list
        // is joined with a bare `" AND "`. Unparenthesised, `WHERE a = 1 OR
        // b = 2` plus an injected `AND app_id = ?` binds the `AND` to the
        // second operand only — the `a = 1` branch escapes the scope
        // predicate entirely, which is how an interceptor's tenant filter
        // gets bypassed by a raw predicate written in good faith.
        .raw => |sql_text| {
            try b.writeByte('(');
            try b.writeString(sql_text);
            try b.writeByte(')');
        },
        // Parenthesised for the same reason as `.raw` above.
        .raw_args => |p| {
            try b.writeByte('(');
            var rest = p.sql;
            var n: usize = 0;
            while (std.mem.indexOfScalar(u8, rest, '?')) |q| {
                if (n >= p.args.len) return error.RawArgCountMismatch;
                try b.writeString(rest[0..q]);
                try b.arg(p.args[n]);
                n += 1;
                rest = rest[q + 1 ..];
            }
            if (n != p.args.len) return error.RawArgCountMismatch;
            try b.writeString(rest);
            try b.writeByte(')');
        },
        .in_subquery => |p| {
            try writeColumn(b, qualifier, p.column);
            try b.writeString(" IN (");
            try b.writeString(p.sql);
            try b.writeByte(')');
        },
        .in_select => |p| {
            try writeColumn(b, qualifier, p.column);
            try b.writeString(" IN (SELECT ");
            try b.qualifiedIdent(p.select_column);
            try b.writeString(" FROM ");
            try b.ident(p.table);
            if (p.preds.len > 0) {
                try b.writeString(" WHERE ");
                for (p.preds, 0..) |inner, i| {
                    if (i > 0) try b.writeString(" AND ");
                    try inner.appendTo(b);
                }
            }
            try b.writeByte(')');
        },
        .exists_subquery => |sql_text| {
            try b.writeString("EXISTS (");
            try b.writeString(sql_text);
            try b.writeByte(')');
        },
        .exists_fn => |f| {
            const prev_qual = b.parent_qual;
            b.parent_qual = qualifier;
            defer b.parent_qual = prev_qual;
            try b.writeString("EXISTS (");
            try f(b);
            try b.writeByte(')');
        },
        .not_exists_fn => |f| {
            const prev_qual = b.parent_qual;
            b.parent_qual = qualifier;
            defer b.parent_qual = prev_qual;
            try b.writeString("NOT EXISTS (");
            try f(b);
            try b.writeByte(')');
        },
        .has_neighbors_with => |h| {
            const prev_qual = b.parent_qual;
            b.parent_qual = qualifier;
            defer b.parent_qual = prev_qual;
            try b.writeString("EXISTS (");
            try h.render(b, h.step, h.preds, h.soft_delete);
            try b.writeByte(')');
        },
        .has_edge, .not_has_edge => return error.UnimplementedHasEdge,
        .and_ => |p| {
            try b.writeByte('(');
            try appendQualifiedPred(b, p.left.*, qualifier);
            try b.writeString(" AND ");
            try appendQualifiedPred(b, p.right.*, qualifier);
            try b.writeByte(')');
        },
        .or_ => |p| {
            try b.writeByte('(');
            try appendQualifiedPred(b, p.left.*, qualifier);
            try b.writeString(" OR ");
            try appendQualifiedPred(b, p.right.*, qualifier);
            try b.writeByte(')');
        },
        .not_ => |p| {
            try b.writeString("NOT ");
            try appendQualifiedPred(b, p.*, qualifier);
        },
    }
}

fn writeColumn(b: *Builder, qualifier: ?[]const u8, column: []const u8) !void {
    if (qualifier) |q| {
        try writeQualifiedColumn(b, q, column);
    } else {
        try b.qualifiedIdent(column);
    }
}

fn writeQualifiedColumn(b: *Builder, qualifier: []const u8, column: []const u8) !void {
    if (std.mem.indexOfScalar(u8, column, '.') == null) {
        try b.ident(qualifier);
        try b.writeByte('.');
    }
    try b.qualifiedIdent(column);
}

/// A predicate paired with the table (or alias) its bare columns qualify as
/// at render time — `sql.appendQualifiedPred` applied by the renderer, not by
/// the caller. This is how a joined statement scopes the joined table: the
/// qualifier is a fact about the *statement*, so it cannot be baked into the
/// predicate value without forking the predicate vocabulary.
pub const QualPred = struct {
    pred: Predicate,
    qualifier: ?[]const u8,
};

pub fn Like(column: []const u8, value: Value) Predicate {
    return .{ .like = .{ .column = column, .value = value } };
}

/// Contains with `%`/`_`/escape/quote escaped at render time — user input
/// stays literal. Backward compatible: `Like`/`Contains` are unchanged.
pub fn ContainsEscaped(column: []const u8, needle: []const u8) Predicate {
    return .{ .like_escaped = .{ .column = column, .needle = needle } };
}

/// `col LIKE 'needle%' ESCAPE …` with the needle escaped like
/// `ContainsEscaped` (user input stays literal).
pub fn HasPrefixEscaped(column: []const u8, needle: []const u8) Predicate {
    return .{ .like_escaped = .{ .column = column, .needle = needle, .mode = .prefix } };
}

/// `col LIKE '%needle' ESCAPE …`, escaping as in `ContainsEscaped`.
pub fn HasSuffixEscaped(column: []const u8, needle: []const u8) Predicate {
    return .{ .like_escaped = .{ .column = column, .needle = needle, .mode = .suffix } };
}

/// Case-insensitive contains: `LOWER(col) LIKE LOWER('%needle%') ESCAPE …`.
/// Non-sargable by construction (the LOWER() wrapper defeats a plain index).
pub fn ContainsFoldEscaped(column: []const u8, needle: []const u8) Predicate {
    return .{ .like_escaped = .{ .column = column, .needle = needle, .fold = true } };
}

fn writeLikeEscaped(b: *Builder, needle: []const u8, escape: u8, escape_backslash: bool) !void {
    for (needle) |c| {
        if (c == '\'') {
            // SQL string literals escape quotes by doubling, not backslash.
            try b.writeByte('\'');
            try b.writeByte('\'');
        } else if (escape_backslash and c == '\\') {
            // MySQL/MariaDB default sql_mode interprets `\` inside string
            // literals; doubling prevents `\'` from escaping the closing quote.
            try b.writeByte('\\');
            try b.writeByte('\\');
        } else if (c == escape or c == '%' or c == '_') {
            try b.writeByte(escape);
            try b.writeByte(c);
        } else {
            try b.writeByte(c);
        }
    }
}

test "ContainsEscaped renders LIKE with escaped wildcards and quotes" {
    const allocator = std.testing.allocator;
    var s = try Select(allocator, Dialect.sqlite, &.{.{ .table = null, .name = "id" }});
    defer s.deinit();
    _ = s.from(Table("users"));
    _ = try s.where(ContainsEscaped("name", "a%b_c\\d'e"));
    const q = try s.query();
    try std.testing.expectEqualStrings("SELECT \"id\" FROM \"users\" WHERE \"name\" LIKE '%a\\%b\\_c\\\\d''e%' ESCAPE '\\'", q.sql);
    try std.testing.expectEqual(@as(usize, 0), q.args.len);
}

test "ContainsEscaped renders MySQL-safe LIKE with ! escape" {
    const allocator = std.testing.allocator;
    var s = try Select(allocator, Dialect.mysql, &.{.{ .table = null, .name = "id" }});
    defer s.deinit();
    _ = s.from(Table("users"));
    _ = try s.where(ContainsEscaped("name", "a%b_c!d'e"));
    const q = try s.query();
    try std.testing.expectEqualStrings("SELECT `id` FROM `users` WHERE `name` LIKE '%a!%b!_c!!d''e%' ESCAPE '!'", q.sql);
    try std.testing.expectEqual(@as(usize, 0), q.args.len);
}

pub fn In(column: []const u8, values: []const Value) Predicate {
    return .{ .in = .{ .column = column, .values = values } };
}

/// Split a large IN list into chunked `col IN (…)` predicates (drivers cap
/// parameter counts, e.g. SQLite 999). Caller frees the returned slice.
pub fn InChunked(
    allocator: std.mem.Allocator,
    column: []const u8,
    values: []const Value,
    chunk_size: usize,
) ![]Predicate {
    if (chunk_size == 0) return error.InvalidChunkSize;
    if (values.len == 0) return error.EmptyInValues;
    const count = (values.len + chunk_size - 1) / chunk_size;
    const out = try allocator.alloc(Predicate, count);
    var start: usize = 0;
    var i: usize = 0;
    while (start < values.len) : (start += chunk_size) {
        const end = @min(start + chunk_size, values.len);
        out[i] = In(column, values[start..end]);
        i += 1;
    }
    return out;
}

/// Build a single value-semantics predicate for a large IN list split into
/// chunks (`col IN (…) OR col IN (…)`). `chunks` is owned by the caller and
/// must outlive the predicate (like `In` values).
pub fn OrIn(column: []const u8, chunks: []const []const Value) Predicate {
    return .{ .or_in = .{ .column = column, .chunks = chunks } };
}

pub fn IsNull(column: []const u8) Predicate {
    return .{ .is_null = column };
}

pub fn IsNotNull(column: []const u8) Predicate {
    return .{ .is_not_null = column };
}

pub fn And(left: *const Predicate, right: *const Predicate) Predicate {
    return .{ .and_ = .{ .left = left, .right = right } };
}

pub fn Or(left: *const Predicate, right: *const Predicate) Predicate {
    return .{ .or_ = .{ .left = left, .right = right } };
}

pub fn Not(pred: *const Predicate) Predicate {
    return .{ .not_ = pred };
}

pub fn Raw(sql_text: []const u8) Predicate {
    return .{ .raw = sql_text };
}

/// Raw SQL fragment with bound parameters: each `?` marker is replaced by a
/// bound arg (dialect placeholder), in order. Prefer this over interpolating
/// values into `Raw` text. The `?` marker must not appear inside string
/// literals or operators within the fragment.
pub fn RawArgs(sql_text: []const u8, args: []const Value) Predicate {
    return .{ .raw_args = .{ .sql = sql_text, .args = args } };
}

pub fn InSubquery(column: []const u8, sql_text: []const u8) Predicate {
    return .{ .in_subquery = .{ .column = column, .sql = sql_text } };
}

/// `column IN (SELECT select_column FROM table WHERE preds)`. Predicates are
/// rendered through the enclosing builder, so dialect placeholders and bound
/// args stay aligned with the outer statement. `preds` is borrowed.
pub fn InSelect(column: []const u8, table: []const u8, select_column: []const u8, preds: []const Predicate) Predicate {
    return .{ .in_select = .{
        .column = column,
        .table = table,
        .select_column = select_column,
        .preds = preds,
    } };
}

pub fn ExistsSubquery(sql_text: []const u8) Predicate {
    return .{ .exists_subquery = sql_text };
}

pub fn NotIn(column: []const u8, values: []const Value) Predicate {
    return .{ .not_in = .{ .column = column, .values = values } };
}

pub fn EQFold(column: []const u8, value: Value) Predicate {
    return .{ .eq_fold = .{ .column = column, .value = value } };
}

/// Construct a schema-unaware edge predicate value for intermediate lowering.
/// Calling `appendTo` on this value returns `error.UnimplementedHasEdge` until
/// codegen resolves it against concrete schema metadata.
pub fn HasEdge(edge_name: []const u8, fk_col: []const u8) Predicate {
    return .{ .has_edge = .{ .edge_name = edge_name, .fk_col = fk_col, .pred = null } };
}

pub fn HasEdgePred(edge_name: []const u8, fk_col: []const u8, pred: *const Predicate) Predicate {
    return .{ .has_edge = .{ .edge_name = edge_name, .fk_col = fk_col, .pred = pred } };
}

pub fn NotHasEdge(edge_name: []const u8, fk_col: []const u8) Predicate {
    return .{ .not_has_edge = .{ .edge_name = edge_name, .fk_col = fk_col } };
}

// ------------------------------------------------------------------
// pgvector distance predicates — PostgreSQL + pgvector only
// ------------------------------------------------------------------
//
// The four constructors below differ only in the distance operator, so they
// all funnel into `VectorDistancePred`'s struct; the union's rendering is one
// arm, one place. Each returns a *boolean* condition — a WHERE needs one, so
// the comparison and its threshold are part of the predicate rather than
// something the caller bolts on afterwards (nothing in this builder can wrap
// an expression in `LT(...)`: `BinOp.column` is a name, not a fragment).
//
// The **value shape** is `sql.Value`, the same shape every other constructor
// here accepts. Both the query vector and the threshold are bound parameters,
// so the vector travels in pgvector's text form and PostgreSQL infers its type
// from the operator's left operand:
//
//     const text = try zent.core.field.encodeVector(allocator, &query_vec);
//     defer allocator.free(text);
//     _ = try q.Where(&.{sql.VectorCosineDistance("embedding", .{ .string = text }, .lt, .{ .float = 0.2 })});
//
// A `[]const f32` parameter was deliberately not taken: a `Predicate` is
// copied by value all over the codebase (`appendPredicates`, the selector and
// builder lists, the interceptor sinks) and owns no memory — `entql`'s
// `deinitPred` frees exactly the four allocating members and nothing else — so
// an encoding done here would have to be owned somewhere, and every existing
// copy path would then need an owner added to it. Encoding at the call site
// keeps the borrow semantics every other `Value` in this file already has.
//
// The **column** is emitted as written, like every other hand-built `sql.*`
// value: `Query.Where` does not rewrite column names, so pass the physical
// column (`StorageKey`) when the API field name differs from it. The generated
// per-field predicates (`preds.<field>EQ()`) are the spelling that carries the
// schema's own mapping.

/// `"<column>" <op> <value> <cmp> <threshold>` against a pgvector column —
/// the generic spelling, for a caller that has the operator as data.
pub fn VectorDistancePred(
    column: []const u8,
    op: VectorDistance,
    value: Value,
    cmp: Predicate.VectorCmp,
    threshold: Value,
) Predicate {
    return .{ .vector_distance = .{
        .column = column,
        .op = op,
        .value = value,
        .cmp = cmp,
        .threshold = threshold,
    } };
}

/// `"<column>" <-> $n < $m` — rows within an L2 (Euclidean) distance of the
/// query vector. **PostgreSQL with pgvector only.**
pub fn VectorL2Distance(column: []const u8, value: Value, cmp: Predicate.VectorCmp, threshold: Value) Predicate {
    return VectorDistancePred(column, .l2, value, cmp, threshold);
}

/// `"<column>" <=> $n < $m` — rows within a cosine distance (`1 - cos`) of the
/// query vector: the same order as cosine *similarity*, reversed. **PostgreSQL
/// with pgvector only.**
pub fn VectorCosineDistance(column: []const u8, value: Value, cmp: Predicate.VectorCmp, threshold: Value) Predicate {
    return VectorDistancePred(column, .cosine, value, cmp, threshold);
}

/// `"<column>" <#> $n < $m` — pgvector's `<#>` is the **negative** inner
/// product, so a threshold here is a bound on `-dot`, not on the similarity
/// itself. **PostgreSQL with pgvector only.**
pub fn VectorInnerProduct(column: []const u8, value: Value, cmp: Predicate.VectorCmp, threshold: Value) Predicate {
    return VectorDistancePred(column, .inner_product, value, cmp, threshold);
}

/// `"<column>" <+> $n < $m` — rows within an L1 (taxicab) distance of the
/// query vector. **PostgreSQL with pgvector only.**
pub fn VectorL1Distance(column: []const u8, value: Value, cmp: Predicate.VectorCmp, threshold: Value) Predicate {
    return VectorDistancePred(column, .l1, value, cmp, threshold);
}

// ------------------------------------------------------------------
// Order
// ------------------------------------------------------------------

pub const Order = union(enum) {
    /// Order by a simple column.
    column: struct { name: []const u8, desc: bool = false },
    /// Order by an arbitrary expression.
    expr: struct {
        gen: *const fn (*Builder) anyerror!void,
        desc: bool = false,
    },
    /// Order by a raw SQL snippet, emitted verbatim. Never interpolate
    /// user input into it.
    raw: struct { sql: []const u8, desc: bool = false },
    /// Nearest-neighbour order by a pgvector distance: `ORDER BY "col" <-> $n`.
    ///
    /// **PostgreSQL with the `vector` extension only** — see
    /// `Predicate.vector_distance` for why the builders do not gate on the
    /// dialect.
    ///
    /// A variant of its own rather than `.expr`, because `.expr.gen` is a
    /// **comptime function pointer**: it captures nothing, so it cannot carry
    /// the query vector, which is a runtime value. `.raw` cannot either — its
    /// SQL is emitted verbatim, with no binding site. So this is the one Order
    /// shape that owns a `Value` (borrowed, like every other bound value) and
    /// binds it through `Builder.arg`, which is what keeps the `$n` numbering
    /// aligned with the WHERE clause written before it.
    vector_distance: struct {
        column: []const u8,
        op: VectorDistance,
        value: Value,
        /// `false` (the default) is `ASC` — nearest first, for all four
        /// operators, since `<#>` is already the negative inner product.
        desc: bool = false,
    },

    pub fn appendTo(self: Order, b: *Builder) !void {
        switch (self) {
            .column => |o| {
                try b.qualifiedIdent(o.name);
                if (o.desc) try b.writeString(" DESC");
            },
            .expr => |o| {
                try o.gen(b);
                if (o.desc) try b.writeString(" DESC");
            },
            .raw => |o| {
                try b.writeString(o.sql);
                if (o.desc) try b.writeString(" DESC");
            },
            // `"col" <-> $1`, one bound value and nothing else — an ORDER BY
            // expression has no comparison, so there is no precedence question
            // here (unlike the predicate's threshold form).
            .vector_distance => |o| {
                try b.qualifiedIdent(o.column);
                try b.writeByte(' ');
                try b.writeString(o.op.symbol());
                try b.writeByte(' ');
                try b.arg(o.value);
                if (o.desc) try b.writeString(" DESC");
            },
        }
    }
};

pub fn OrderAsc(column: []const u8) Order {
    return .{ .column = .{ .name = column, .desc = false } };
}

pub fn OrderDesc(column: []const u8) Order {
    return .{ .column = .{ .name = column, .desc = true } };
}

pub fn OrderExpr(comptime gen: anytype, desc: bool) Order {
    return .{ .expr = .{ .gen = &gen, .desc = desc } };
}

/// Order by a raw SQL expression string, e.g.
/// `OrderExprSql("UNIX_TIMESTAMP(created_at)", true)`. Emitted verbatim —
/// never interpolate user input into it.
pub fn OrderExprSql(sql: []const u8, desc: bool) Order {
    return .{ .raw = .{ .sql = sql, .desc = desc } };
}

/// Nearest-neighbour order by a pgvector distance:
/// `ORDER BY "embedding" <=> $1` (`desc = false`, the usual similarity
/// search) or `… DESC`.
///
/// The value is a `sql.Value` for the same reason the distance predicates take
/// one; a `[]const f32` goes through `zent.core.field.encodeVector` first:
///
///     const text = try zent.core.field.encodeVector(allocator, &query_vec);
///     defer allocator.free(text);
///     _ = try q.OrderBy(&.{sql.OrderByVectorDistance("embedding", .cosine, .{ .string = text }, false)});
///
/// **PostgreSQL with pgvector only** — the operator is pgvector's, and on
/// MySQL/SQLite the statement renders the same text and the server rejects it.
/// All four operators order nearest-first with `desc = false` (see
/// `VectorDistance`).
///
/// `column` is emitted **as written**, like every other hand-built `sql.*`
/// value. That is not quite `OrderAsc`'s contract: `Query.OrderBy` rewrites a
/// `.column` term through `columnName` (API field name → physical column), and
/// this term is not rewritten — so pass the physical column (`StorageKey`)
/// when the two differ, exactly as a hand-written `sql.EQ` in `Query.Where`
/// already has to.
pub fn OrderByVectorDistance(column: []const u8, op: VectorDistance, value: Value, desc: bool) Order {
    return .{ .vector_distance = .{
        .column = column,
        .op = op,
        .value = value,
        .desc = desc,
    } };
}

// ------------------------------------------------------------------
// Join
// ------------------------------------------------------------------

pub const JoinKind = enum {
    inner,
    left,
    right,
    full,
};

/// `left = right` over two column identifiers — the ON-clause equality of a
/// controlled JOIN (`Join.on_columns`). Each side renders through
/// `Builder.qualifiedIdent`, so it may be dotted, and a `qualifier` field
/// qualifies a bare column without pre-concatenating strings; identifiers
/// come from graph metadata (comptime TypeInfo), so there is no injection
/// surface and no bound argument.
///
/// Deliberately a `Join`-level shape rather than a `Predicate` union member:
/// the union is switched over exhaustively in modules this file must not
/// reach into (`predicate.zig`'s `hasWithPredOffender`, `entql`'s
/// `deinitPred`), and an ON-only equality is not part of a WHERE vocabulary —
/// it cannot be composed into a caller's predicate tree anyway.
pub const ColumnEQ = struct {
    left: []const u8,
    right: []const u8,
    left_qualifier: ?[]const u8 = null,
    right_qualifier: ?[]const u8 = null,
};

pub const Join = struct {
    kind: JoinKind,
    table: TableBuilder,
    /// WHERE-shaped predicate for the ON clause. `null` when the ON is
    /// carried by `on_columns` instead. Existing literals passing `.on = …`
    /// compile unchanged (the value coerces into the optional).
    on: ?Predicate = null,
    /// `left = right` column equality — the controlled-JOIN ON. Rendered
    /// through `qualifiedIdent` per side; cannot carry bound arguments, which
    /// is the point: the identifiers are schema constants.
    on_columns: ?ColumnEQ = null,
    /// Extra ON-clause predicates, each qualified at render time. This is
    /// where a LEFT JOIN's target-scope predicates belong (see the R2 note in
    /// `codegen/query.zig`'s join assembly): in WHERE they would turn the
    /// left join into an inner one.
    on_qualified: []const QualPred = &.{},

    pub fn appendTo(self: Join, b: *Builder) !void {
        switch (self.kind) {
            .inner => try b.writeString("INNER JOIN "),
            .left => try b.writeString("LEFT JOIN "),
            .right => try b.writeString("RIGHT JOIN "),
            .full => try b.writeString("FULL JOIN "),
        }
        try self.table.appendTo(b);
        if (joinHasOn(self)) {
            try b.writeString(" ON ");
            try appendJoinOn(b, self);
        }
    }
};

fn joinHasOn(j: Join) bool {
    return j.on_columns != null or j.on != null or j.on_qualified.len > 0;
}

fn writeUpdateSetColumn(b: *Builder, column: []const u8) !void {
    // MySQL multi-table UPDATE allows `SET o.status = …`. PostgreSQL rejects
    // a qualified SET target (`SET target columns cannot be qualified with
    // the relation name`); SQLite's UPDATE…FROM rejects it too (`near "."`).
    // Strip the qualifier on those two; bare names stay unchanged.
    switch (b.dialect.kind()) {
        .sqlite, .postgres => {
            if (std.mem.lastIndexOfScalar(u8, column, '.')) |dot| {
                try b.ident(column[dot + 1 ..]);
                return;
            }
        },
        else => {},
    }
    try b.qualifiedIdent(column);
}

/// Emit a JOIN's ON clause body (no `ON` keyword) for `Join.appendTo` and for
/// folding into UPDATE…FROM WHERE on PostgreSQL/SQLite.
fn appendJoinOn(b: *Builder, j: Join) !void {
    var first = true;
    if (j.on_columns) |pair| {
        if (pair.left_qualifier) |q| {
            try writeQualifiedColumn(b, q, pair.left);
        } else {
            try b.qualifiedIdent(pair.left);
        }
        try b.writeString(" = ");
        if (pair.right_qualifier) |q| {
            try writeQualifiedColumn(b, q, pair.right);
        } else {
            try b.qualifiedIdent(pair.right);
        }
        first = false;
    }
    if (j.on) |pred| {
        if (!first) try b.writeString(" AND ");
        try pred.appendTo(b);
        first = false;
    }
    for (j.on_qualified) |qp| {
        if (!first) try b.writeString(" AND ");
        first = false;
        try appendQualifiedPred(b, qp.pred, qp.qualifier);
    }
}

// ------------------------------------------------------------------
// SELECT
// ------------------------------------------------------------------

pub const CTE = struct {
    name: []const u8,
    columns: ?[]const []const u8 = null,
    query: OwnedQuery,
    materialized: ?bool = null,
};

fn isSqlIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$';
}

/// If `sql[start..]` begins a valid PostgreSQL dollar-quote delimiter (`$$` or
/// `$tag$` where `tag` starts with `[A-Za-z_]` and continues with
/// `[A-Za-z0-9_]`), returns the closing index exclusive of the delimiter.
fn matchDollarQuoteTag(sql: []const u8, start: usize) ?usize {
    if (start >= sql.len or sql[start] != '$') return null;
    if (start + 1 < sql.len and sql[start + 1] == '$') return start + 2;
    if (start + 1 >= sql.len) return null;
    const first = sql[start + 1];
    if (!(std.ascii.isAlphabetic(first) or first == '_')) return null;
    var j = start + 2;
    while (j < sql.len and (std.ascii.isAlphanumeric(sql[j]) or sql[j] == '_')) : (j += 1) {}
    if (j < sql.len and sql[j] == '$') return j + 1;
    return null;
}

/// Append a SQL string, rebasing PostgreSQL $N placeholders by `offset`.
/// Skips single-quoted string literals (`'...'`), double-quoted identifiers
/// (`"..."`), dollar-quoted strings (`$tag$...$tag$`), line comments (`--...`),
/// and nested block comments (`/* ... */`) so literal `$1` text is never
/// rewritten, ignores `$0` and `$N` embedded in identifiers, and parses
/// placeholder indices with overflow protection.
/// For non-PostgreSQL dialects or offset == 0, this is a direct copy.
pub fn appendRebasedSql(b: *Builder, sql: []const u8, offset: usize) !void {
    if ((b.dialect).kind() != .postgres or offset == 0) {
        return b.writeString(sql);
    }
    var i: usize = 0;
    while (i < sql.len) {
        const ch = sql[i];
        if (ch == '\'' or ch == '"') {
            const quote = ch;
            const pg_escape = quote == '\'' and i > 0 and (sql[i - 1] == 'E' or sql[i - 1] == 'e') and
                (i == 1 or !isSqlIdentChar(sql[i - 2]));
            try b.writeByte(ch);
            i += 1;
            while (i < sql.len) {
                const c = sql[i];
                try b.writeByte(c);
                i += 1;
                if (pg_escape and c == '\\' and i < sql.len) {
                    try b.writeByte(sql[i]);
                    i += 1;
                    continue;
                }
                if (c == quote) {
                    if (i < sql.len and sql[i] == quote) {
                        try b.writeByte(sql[i]);
                        i += 1;
                    } else {
                        break;
                    }
                }
            }
            continue;
        }
        // Line comment: `-- ... \n`
        if (ch == '-' and i + 1 < sql.len and sql[i + 1] == '-') {
            const start = i;
            i += 2;
            while (i < sql.len and sql[i] != '\n') : (i += 1) {}
            if (i < sql.len) i += 1;
            try b.writeString(sql[start..i]);
            continue;
        }
        // Block comment (PostgreSQL supports nesting): `/* ... */`
        if (ch == '/' and i + 1 < sql.len and sql[i + 1] == '*') {
            const start = i;
            i += 2;
            var depth: usize = 1;
            while (i < sql.len and depth > 0) {
                if (sql[i] == '/' and i + 1 < sql.len and sql[i + 1] == '*') {
                    depth += 1;
                    i += 2;
                } else if (sql[i] == '*' and i + 1 < sql.len and sql[i + 1] == '/') {
                    depth -= 1;
                    i += 2;
                } else {
                    i += 1;
                }
            }
            try b.writeString(sql[start..i]);
            continue;
        }
        if (ch == '$') {
            const prev_is_ident = i > 0 and isSqlIdentChar(sql[i - 1]);
            // Dollar-quoted string: `$$...$$` or `$tag$...$tag$`
            if (!prev_is_ident) {
                if (matchDollarQuoteTag(sql, i)) |tag_end| {
                    const tag = sql[i..tag_end];
                    const start = i;
                    if (std.mem.indexOfPos(u8, sql, tag_end, tag)) |close_pos| {
                        i = close_pos + tag.len;
                    } else {
                        i = sql.len;
                    }
                    try b.writeString(sql[start..i]);
                    continue;
                }
            }
            // Positional placeholder: `$1`, `$2`, ... (not `$0`, not inside an ident)
            const j = i + 1;
            if (!prev_is_ident and j < sql.len and std.ascii.isDigit(sql[j])) {
                var k = j;
                while (k < sql.len and std.ascii.isDigit(sql[k])) : (k += 1) {}
                const next_is_ident = k < sql.len and isSqlIdentChar(sql[k]);
                if (!next_is_ident) {
                    if (std.fmt.parseInt(usize, sql[j..k], 10)) |num| {
                        if (num > 0) {
                            const sum = std.math.add(usize, num, offset) catch {
                                try b.writeString(sql[i..k]);
                                i = k;
                                continue;
                            };
                            var buf: [32]u8 = undefined;
                            const rebased = try std.fmt.bufPrint(&buf, "${d}", .{sum});
                            try b.writeString(rebased);
                            i = k;
                            continue;
                        }
                    } else |_| {}
                }
                try b.writeString(sql[i..k]);
                i = k;
                continue;
            }
        }
        try b.writeByte(ch);
        i += 1;
    }
}

pub const Selector = struct {
    b: Builder,
    columns: std.array_list.Managed(ColumnRef),
    table: ?TableBuilder,
    joins: std.array_list.Managed(Join),
    predicates: std.array_list.Managed(Predicate),
    /// Predicates qualified at render time (see `QualPred`). Rendered after
    /// `predicates`, AND-joined, so an empty list keeps the WHERE clause
    /// byte-identical to the pre-qualified form.
    qualified_preds: std.array_list.Managed(QualPred),
    group_cols: std.array_list.Managed([]const u8),
    having_pred: ?Predicate,
    order_terms: std.array_list.Managed(Order),
    limit_val: ?usize,
    offset_val: ?usize,
    distinct: bool,
    for_update: bool,
    for_share: bool,
    for_update_of: ?[]const u8 = null,
    skip_locked: bool = false,
    nowait: bool = false,
    ctes: std.array_list.Managed(CTE),
    cte_dialect: ?Dialect = null,

    pub fn init(allocator: std.mem.Allocator, dialect: Dialect, columns: []const ColumnRef) !Selector {
        // The two allocations that can fail are made inside a block whose
        // errdefers cover exactly the window where neither is owned by a
        // `Selector` yet. Written as a struct literal they leaked: `.b` is
        // evaluated first, so a failure of `.columns` left the builder's two
        // buffers unreachable (`checkAllAllocationFailures` in
        // `src/test/allocation_failures.zig` pins this).
        var b: Builder = undefined;
        var columns_buf: std.array_list.Managed(ColumnRef) = undefined;
        {
            b = try Builder.initCapacity(allocator, 512, 16, dialect);
            errdefer b.deinit();
            columns_buf = try std.array_list.Managed(ColumnRef).initCapacity(allocator, columns.len);
            errdefer columns_buf.deinit();
        }
        var s = Selector{
            .b = b,
            .columns = columns_buf,
            .table = null,
            .joins = std.array_list.Managed(Join).init(allocator),
            .predicates = std.array_list.Managed(Predicate).init(allocator),
            .qualified_preds = std.array_list.Managed(QualPred).init(allocator),
            .group_cols = std.array_list.Managed([]const u8).init(allocator),
            .having_pred = null,
            .order_terms = std.array_list.Managed(Order).init(allocator),
            .limit_val = null,
            .offset_val = null,
            .distinct = false,
            .for_update = false,
            .for_share = false,
            .ctes = std.array_list.Managed(CTE).init(allocator),
            .cte_dialect = null,
        };
        errdefer s.deinit();
        try s.columns.appendSlice(columns);
        return s;
    }

    pub fn deinit(s: *Selector) void {
        s.b.deinit();
        s.columns.deinit();
        s.joins.deinit();
        s.predicates.deinit();
        s.qualified_preds.deinit();
        s.group_cols.deinit();
        s.order_terms.deinit();
        for (s.ctes.items) |*cte| cte.query.deinit();
        s.ctes.deinit();
    }

    pub fn from(s: *Selector, table: TableBuilder) *Selector {
        s.table = table;
        return s;
    }

    /// Append an extra column (or raw expression via `SelectExpr`) to the
    /// SELECT list after construction.
    pub fn addColumn(s: *Selector, col: ColumnRef) !*Selector {
        try s.columns.append(col);
        return s;
    }

    /// Append a raw expression under `alias` (ent `AppendSelectAs`). Prefer
    /// this inside `Query.Modify` when the extra column should land in the
    /// entity's `select_values` bag and be read with `selectValue(&e, alias)`.
    pub fn appendSelectAs(s: *Selector, expr: []const u8, alias: []const u8) !*Selector {
        return s.addColumn(SelectExpr(expr, alias));
    }

    /// Replace the SELECT list (ent `Selector.Select(...)`). Used by
    /// `QueryBuilder.Modify` for report projections; does not touch FROM /
    /// WHERE / JOIN already assembled by the builder.
    pub fn setColumns(s: *Selector, columns: []const ColumnRef) !*Selector {
        s.columns.clearRetainingCapacity();
        try s.columns.appendSlice(columns);
        return s;
    }

    pub fn join(s: *Selector, j: Join) !*Selector {
        try s.joins.append(j);
        return s;
    }

    pub fn where(s: *Selector, pred: Predicate) !*Selector {
        try s.predicates.append(pred);
        return s;
    }

    /// Append a predicate whose bare columns qualify as `qualifier` at render
    /// time (`sql.appendQualifiedPred`). The joined-statement counterpart of
    /// `where`: the qualifier is a fact about the statement, so it stays out
    /// of the predicate value.
    pub fn whereQualified(s: *Selector, pred: Predicate, qualifier: ?[]const u8) !*Selector {
        try s.qualified_preds.append(.{ .pred = pred, .qualifier = qualifier });
        return s;
    }

    pub fn groupBy(s: *Selector, columns: []const []const u8) !*Selector {
        try s.group_cols.appendSlice(columns);
        return s;
    }

    pub fn having(s: *Selector, pred: Predicate) *Selector {
        s.having_pred = pred;
        return s;
    }

    pub fn orderBy(s: *Selector, o: Order) !*Selector {
        try s.order_terms.append(o);
        return s;
    }

    pub fn limit(s: *Selector, n: usize) *Selector {
        s.limit_val = n;
        return s;
    }

    pub fn offset(s: *Selector, n: usize) *Selector {
        s.offset_val = n;
        return s;
    }

    pub fn setDistinct(s: *Selector, d: bool) *Selector {
        s.distinct = d;
        return s;
    }

    pub fn forUpdate(s: *Selector) *Selector {
        s.for_update = true;
        s.for_share = false;
        return s;
    }

    pub fn forShare(s: *Selector) *Selector {
        s.for_share = true;
        s.for_update = false;
        s.for_update_of = null;
        s.skip_locked = false;
        s.nowait = false;
        return s;
    }

    /// Row-lock options: `of` limits the lock to one table (PostgreSQL only),
    /// `skip_locked` / `nowait` avoid blocking (PostgreSQL 9.5+, MySQL 8+).
    /// Ignored on SQLite, which has no row locks.
    pub const LockOpts = struct {
        of: ?[]const u8 = null,
        skip_locked: bool = false,
        nowait: bool = false,
    };

    pub fn forUpdateWith(s: *Selector, opts: LockOpts) *Selector {
        s.for_update = true;
        s.for_share = false;
        s.for_update_of = opts.of;
        s.skip_locked = opts.skip_locked;
        s.nowait = opts.nowait;
        return s;
    }

    fn writeLockSuffix(s: *Selector) !void {
        if (s.skip_locked and s.nowait) return error.ConflictingLockOptions;
        if (s.for_update) {
            try s.b.writeString(" FOR UPDATE");
        } else if (s.for_share) {
            try s.b.writeString(" FOR SHARE");
        } else {
            return;
        }
        if (s.for_update_of) |of| {
            if ((s.b.dialect).kind() == .postgres) {
                try s.b.writeString(" OF ");
                try s.b.ident(of);
            }
        }
        if ((s.b.dialect).kind() != .sqlite) {
            if (s.skip_locked) try s.b.writeString(" SKIP LOCKED");
            if (s.nowait) try s.b.writeString(" NOWAIT");
        }
    }

    /// Add a Common Table Expression (CTE) to the SELECT.
    /// The subquery is an OwnedQuery; its SQL and args will be merged into
    /// the main query at build time. Caller transfers ownership of the subquery.
    /// Rejects mixed-dialect CTE composition.
    pub fn with(s: *Selector, name: []const u8, subquery: OwnedQuery) !void {
        if (subquery.dialect.kind() != s.b.dialect.kind()) {
            return error.DialectMismatch;
        }
        if (s.cte_dialect != null and !std.mem.eql(u8, subquery.dialect.name, s.cte_dialect.?.name)) {
            return error.DialectMismatch;
        }
        try s.ctes.append(.{ .name = name, .columns = null, .query = subquery });
        s.cte_dialect = subquery.dialect;
    }

    /// Shared WHERE writer for `query` / `takeQuery`: plain predicates first,
    /// then the render-time-qualified ones, all AND-joined in append order.
    /// One implementation on purpose — the two callers had already drifted
    /// once in this file's history.
    fn writeWhereClause(s: *Selector) !void {
        if (s.predicates.items.len == 0 and s.qualified_preds.items.len == 0) return;
        try s.b.writeString(" WHERE ");
        var first = true;
        for (s.predicates.items) |pred| {
            if (!first) try s.b.writeString(" AND ");
            first = false;
            try pred.appendTo(&s.b);
        }
        for (s.qualified_preds.items) |qp| {
            if (!first) try s.b.writeString(" AND ");
            first = false;
            try appendQualifiedPred(&s.b, qp.pred, qp.qualifier);
        }
    }

    /// Shared body of `query` / `takeQuery`. Keeping the render in one place
    /// is the point — the two copies here had drifted into "the same SQL,
    /// twice", so a clause added to one of them would have missed the other.
    fn writeStatement(s: *Selector) !void {
        s.b.buffer.clearRetainingCapacity();
        s.b.args.clearRetainingCapacity();
        s.b.subquery_alias_seq = 0;
        if (s.ctes.items.len > 0) {
            try s.b.writeString("WITH ");
            for (s.ctes.items, 0..) |cte, i| {
                if (i > 0) try s.b.writeString(", ");
                try s.b.ident(cte.name);
                if (cte.columns) |cols| {
                    if (cols.len > 0) {
                        try s.b.writeString(" (");
                        for (cols, 0..) |col, ci| {
                            if (ci > 0) try s.b.writeString(", ");
                            try s.b.ident(col);
                        }
                        try s.b.writeByte(')');
                    }
                }
                try s.b.writeString(" AS ");
                if (cte.materialized) |mat| {
                    if (s.b.dialect.kind() != .mysql) {
                        try s.b.writeString(if (mat) "MATERIALIZED " else "NOT MATERIALIZED ");
                    }
                }
                try s.b.writeByte('(');
                // Merge the subquery's args first so placeholders align,
                // then rebase PostgreSQL $N placeholders in the CTE SQL.
                const arg_offset = s.b.arg_base + s.b.args.items.len;
                try s.b.args.appendSlice(cte.query.args);
                try appendRebasedSql(&s.b, cte.query.sql, arg_offset);
                try s.b.writeByte(')');
            }
            try s.b.writeByte(' ');
        }
        try s.b.writeString("SELECT ");
        if (s.distinct) try s.b.writeString("DISTINCT ");
        for (s.columns.items, 0..) |col, i| {
            if (i > 0) try s.b.writeString(", ");
            try col.appendTo(&s.b);
        }
        if (s.table) |t| {
            try s.b.writeString(" FROM ");
            try t.appendTo(&s.b);
        }
        for (s.joins.items) |j| {
            try s.b.writeByte(' ');
            try j.appendTo(&s.b);
        }
        try s.writeWhereClause();
        if (s.group_cols.items.len > 0) {
            try s.b.writeString(" GROUP BY ");
            for (s.group_cols.items, 0..) |col, i| {
                if (i > 0) try s.b.writeString(", ");
                // Dotted names from Modify (`customer.id`) must split into
                // `"customer"."id"`, not one identifier `"customer.id"`.
                try s.b.qualifiedIdent(col);
            }
        }
        if (s.having_pred) |pred| {
            try s.b.writeString(" HAVING ");
            try pred.appendTo(&s.b);
        }
        if (s.order_terms.items.len > 0) {
            try s.b.writeString(" ORDER BY ");
            for (s.order_terms.items, 0..) |o, i| {
                if (i > 0) try s.b.writeString(", ");
                try o.appendTo(&s.b);
            }
        }
        if (s.limit_val) |n| {
            try s.b.writeString(" LIMIT ");
            var num_buf: [32]u8 = undefined;
            const num_str = try std.fmt.bufPrint(&num_buf, "{d}", .{n});
            try s.b.writeString(num_str);
        } else if (s.offset_val != null) {
            // SQLite and MySQL/MariaDB reject a bare `OFFSET` without `LIMIT`.
            switch (s.b.dialect.kind()) {
                .sqlite => try s.b.writeString(" LIMIT -1"),
                .mysql => try s.b.writeString(" LIMIT 18446744073709551615"),
                .postgres, .unknown => {},
            }
        }
        if (s.offset_val) |n| {
            try s.b.writeString(" OFFSET ");
            var num_buf: [32]u8 = undefined;
            const num_str = try std.fmt.bufPrint(&num_buf, "{d}", .{n});
            try s.b.writeString(num_str);
        }
        try s.writeLockSuffix();
    }

    pub fn query(s: *Selector) !QueryResult {
        try s.writeStatement();
        const bq = s.b.query();
        return .{ .sql = bq.sql, .args = bq.args };
    }

    /// Take ownership of the SELECT's SQL buffer and args. After this call
    /// the Selector is in an empty-but-valid state; its auxiliary arrays are
    /// released so the caller does not need to call `deinit`.
    pub fn takeQuery(s: *Selector) !OwnedQuery {
        // No `errdefer s.deinit()` here: `s` is the caller's selector, and the
        // caller's own `defer sel.deinit()` runs right after a failed
        // `takeQuery` too — freeing the lists here turns that into a double
        // free (the allocation-failure sweep aborts on it). The error path
        // leaks nothing the caller's deinit does not release.
        try s.writeStatement();
        const result = try s.b.takeQuery();
        s.columns.deinit();
        s.columns = std.array_list.Managed(ColumnRef).init(s.b.allocator);
        s.joins.deinit();
        s.joins = std.array_list.Managed(Join).init(s.b.allocator);
        s.predicates.deinit();
        s.predicates = std.array_list.Managed(Predicate).init(s.b.allocator);
        s.qualified_preds.deinit();
        s.qualified_preds = std.array_list.Managed(QualPred).init(s.b.allocator);
        s.group_cols.deinit();
        s.group_cols = std.array_list.Managed([]const u8).init(s.b.allocator);
        s.order_terms.deinit();
        s.order_terms = std.array_list.Managed(Order).init(s.b.allocator);
        for (s.ctes.items) |*cte| cte.query.deinit();
        s.ctes.deinit();
        s.ctes = std.array_list.Managed(CTE).init(s.b.allocator);
        return result;
    }
};

pub fn Select(allocator: std.mem.Allocator, dialect: Dialect, columns: []const ColumnRef) !Selector {
    return try Selector.init(allocator, dialect, columns);
}

// ------------------------------------------------------------------
// INSERT
// ------------------------------------------------------------------

/// One item in an `INSERT … SELECT` select list: a source column reference or
/// a bound value.
pub const SelectItem = union(enum) {
    column: []const u8,
    value: Value,
};

pub const InsertBuilder = struct {
    b: Builder,
    table: []const u8,
    col_names: std.array_list.Managed([]const u8),
    rows: std.array_list.Managed(std.array_list.Managed(Value)),
    or_replace: bool,
    or_ignore: bool,
    /// When set, the statement is `INSERT … SELECT` instead of `VALUES`.
    select_from: ?[]const u8 = null,
    select_items: []const SelectItem = &.{},
    select_preds: []const Predicate = &.{},

    /// Cannot fail: a failed preallocation is swallowed by `Builder.init`
    /// (see there), which leaves an empty builder whose first append reports
    /// the out-of-memory. Reach for `initCapacity` — the fallible twin with
    /// the same capacities — when the failure has to reach the caller.
    pub fn init(allocator: std.mem.Allocator, dialect: Dialect, table: []const u8) InsertBuilder {
        return .{
            .b = Builder.init(allocator, dialect),
            .table = table,
            .col_names = std.array_list.Managed([]const u8).init(allocator),
            .rows = std.array_list.Managed(std.array_list.Managed(Value)).init(allocator),
            .or_replace = false,
            .or_ignore = false,
        };
    }

    /// The fallible twin of `init`: the same builder with the same
    /// capacities (`Builder.initCapacity(…, 256, 8, …)`, the defaults
    /// `Builder.init` preallocates), except that a failed preallocation is
    /// returned instead of being swallowed. The three lists start empty and
    /// do not allocate, so the builder is the only failure point.
    pub fn initCapacity(allocator: std.mem.Allocator, dialect: Dialect, table: []const u8) !InsertBuilder {
        return .{
            .b = try Builder.initCapacity(allocator, 256, 8, dialect),
            .table = table,
            .col_names = std.array_list.Managed([]const u8).init(allocator),
            .rows = std.array_list.Managed(std.array_list.Managed(Value)).init(allocator),
            .or_replace = false,
            .or_ignore = false,
        };
    }

    pub fn deinit(i: *InsertBuilder) void {
        i.b.deinit();
        i.col_names.deinit();
        for (i.rows.items) |*row| row.deinit();
        i.rows.deinit();
    }

    pub fn columns(i: *InsertBuilder, cols: []const []const u8) !*InsertBuilder {
        try i.col_names.appendSlice(cols);
        return i;
    }

    pub fn values(i: *InsertBuilder, row: []const Value) !*InsertBuilder {
        var list = std.array_list.Managed(Value).init(i.b.allocator);
        errdefer list.deinit();
        try list.appendSlice(row);
        try i.rows.append(list);
        return i;
    }

    /// Turn the statement into `INSERT [OR IGNORE] INTO table (cols) SELECT
    /// items FROM from_table [WHERE preds]` instead of a VALUES list. The
    /// select list and predicates render in SQL order, so bound args (and
    /// `$n` numbering on PostgreSQL) stay aligned. `items` and `preds` are
    /// borrowed until the query is built.
    pub fn fromSelect(
        i: *InsertBuilder,
        from_table: []const u8,
        items: []const SelectItem,
        preds: []const Predicate,
    ) !*InsertBuilder {
        i.select_from = from_table;
        i.select_items = items;
        i.select_preds = preds;
        return i;
    }

    fn writeStatement(i: *InsertBuilder) !void {
        i.b.buffer.clearRetainingCapacity();
        i.b.args.clearRetainingCapacity();
        if (i.or_replace) {
            try i.b.writeString(switch ((i.b.dialect).kind()) {
                .sqlite => "INSERT OR REPLACE INTO ",
                .mysql => "REPLACE INTO ",
                .postgres, .unknown => return error.UnsupportedDialect,
            });
        } else if (i.or_ignore) {
            try i.b.writeString(switch ((i.b.dialect).kind()) {
                .mysql => "INSERT IGNORE INTO ",
                .sqlite => "INSERT OR IGNORE INTO ",
                // PostgreSQL and an unknown dialect both have no IGNORE
                // clause here and fall back to a plain INSERT.
                .postgres, .unknown => "INSERT INTO ",
            });
        } else {
            try i.b.writeString("INSERT INTO ");
        }
        try i.b.ident(i.table);
        if (i.col_names.items.len > 0) {
            try i.b.writeString(" (");
            for (i.col_names.items, 0..) |col, idx| {
                if (idx > 0) try i.b.writeString(", ");
                try i.b.ident(col);
            }
            try i.b.writeByte(')');
        }
        if (i.select_from) |from_table| {
            try i.b.writeString(" SELECT ");
            for (i.select_items, 0..) |item, idx| {
                if (idx > 0) try i.b.writeString(", ");
                switch (item) {
                    .column => |col| try i.b.ident(col),
                    .value => |val| try i.b.arg(val),
                }
            }
            try i.b.writeString(" FROM ");
            try i.b.ident(from_table);
            if (i.select_preds.len > 0) {
                try i.b.writeString(" WHERE ");
                for (i.select_preds, 0..) |pred, idx| {
                    if (idx > 0) try i.b.writeString(" AND ");
                    try pred.appendTo(&i.b);
                }
            }
            return;
        }
        try i.b.writeString(" VALUES ");
        for (i.rows.items, 0..) |row, ri| {
            if (ri > 0) try i.b.writeString(", ");
            try i.b.writeByte('(');
            for (row.items, 0..) |val, ci| {
                if (ci > 0) try i.b.writeString(", ");
                try i.b.arg(val);
            }
            try i.b.writeByte(')');
        }
    }

    pub fn query(i: *InsertBuilder) !QueryResult {
        try i.writeStatement();
        return i.b.query();
    }

    /// Same as `query` but transfers ownership of the SQL buffer and args.
    /// Caller MUST call `deinit` (typically via `defer`).
    pub fn takeQuery(i: *InsertBuilder) !OwnedQuery {
        try i.writeStatement();
        return i.b.takeQuery();
    }
};

/// Swallows a failed preallocation (see `InsertBuilder.init`); call
/// `InsertBuilder.initCapacity` when that failure has to reach the caller.
pub fn Insert(allocator: std.mem.Allocator, dialect: Dialect, table: []const u8) InsertBuilder {
    return InsertBuilder.init(allocator, dialect, table);
}

/// Swallows a failed preallocation (see `InsertBuilder.init`); call
/// `InsertBuilder.initCapacity` when that failure has to reach the caller.
pub fn InsertOrReplace(allocator: std.mem.Allocator, dialect: Dialect, table: []const u8) InsertBuilder {
    var builder = InsertBuilder.init(allocator, dialect, table);
    builder.or_replace = true;
    return builder;
}

/// Swallows a failed preallocation (see `InsertBuilder.init`); call
/// `InsertBuilder.initCapacity` when that failure has to reach the caller.
pub fn InsertOrIgnore(allocator: std.mem.Allocator, dialect: Dialect, table: []const u8) InsertBuilder {
    var builder = InsertBuilder.init(allocator, dialect, table);
    builder.or_ignore = true;
    return builder;
}

/// Build a multi-row INSERT in a single call.
/// `values` is a flat slice: [row1col1, row1col2, ..., row2col1, row2col2, ...]
/// Returns an OwnedQuery with SQL like:
///   INSERT INTO "t" ("c1","c2") VALUES ($1,$2),($3,$4),...
///
/// The slice is read as `row_count` rows of `columns.len` values each, so it
/// must carry exactly that many — that is the caller's blob of values, split
/// positionally below. It is *not* checked against the rows it encodes: a
/// batch whose rows disagree on their fields reads as a well-sized buffer
/// too, and the only layer that has the rows as rows is the insert layer
/// (`codegen/create.zig`), which rejects such a batch before any statement
/// runs (v0.69.0). A length assertion here would look like that check and
/// prove nothing about it.
pub fn MultiInsert(allocator: std.mem.Allocator, dialect: Dialect, table: []const u8, columns: []const []const u8, row_count: usize, values: []const Value) !OwnedQuery {
    std.debug.assert(columns.len > 0);
    std.debug.assert(row_count > 0);
    var ib = try InsertBuilder.initCapacity(allocator, dialect, table);
    defer ib.deinit();
    _ = try ib.columns(columns);
    const cols_per_row = columns.len;
    for (0..row_count) |ri| {
        const start = ri * cols_per_row;
        _ = try ib.values(values[start..][0..cols_per_row]);
    }
    return ib.takeQuery();
}

// ------------------------------------------------------------------
// UPDATE
// ------------------------------------------------------------------

pub const UpdateSetExprArgs = struct {
    expr: []u8,
    args: []Value,
};

pub const UpdateSetValue = union(enum) {
    value: Value,
    expr: []const u8,
    expr_args: UpdateSetExprArgs,
    /// Set the column to a scalar subquery `(SELECT select_column FROM table
    /// WHERE preds)`, rendered through the enclosing builder so dialect
    /// placeholders and bound args stay aligned. `preds` is borrowed.
    subquery: struct {
        table: []const u8,
        select_column: []const u8,
        preds: []const Predicate,
    },
};

pub const UpdateSet = struct {
    column: []const u8,
    set_value: UpdateSetValue,
};

/// Render one UPDATE SET value into the builder: a bound literal, a raw
/// expression, an expression with `?` placeholders, or a scalar subquery.
pub fn appendSetValue(b: *Builder, sv: UpdateSetValue) !void {
    switch (sv) {
        .value => |v| try b.arg(v),
        .expr => |e| try b.writeString(e),
        .expr_args => |e| try appendExprWithArgs(b, e.expr, e.args),
        .subquery => |sq| {
            try b.writeString("(SELECT ");
            try b.ident(sq.select_column);
            try b.writeString(" FROM ");
            try b.ident(sq.table);
            if (sq.preds.len > 0) {
                try b.writeString(" WHERE ");
                for (sq.preds, 0..) |pred, i| {
                    if (i > 0) try b.writeString(" AND ");
                    try pred.appendTo(b);
                }
            }
            try b.writeByte(')');
        },
    }
}

pub const UpdateBuilder = struct {
    b: Builder,
    table: []const u8,
    /// Optional alias for the target table (`UPDATE t AS "o" …`). Needed when
    /// a multi-table UPDATE qualifies SET/WHERE columns against the target.
    alias: ?[]const u8 = null,
    /// Extra tables for a multi-table UPDATE. MySQL renders them as
    /// `UPDATE t JOIN … SET …`; PostgreSQL/SQLite render `UPDATE t SET … FROM …`
    /// and fold each JOIN's ON into WHERE (SQL-standard UPDATE…FROM).
    joins: std.array_list.Managed(Join),
    sets: std.array_list.Managed(UpdateSet),
    wheres: std.array_list.Managed(Predicate),
    /// Predicates qualified at render time — multi-table UPDATE twin of
    /// `Selector.qualified_preds` (joined-neighbour soft-delete / tenant).
    qualified_wheres: std.array_list.Managed(QualPred),

    /// Cannot fail: a failed preallocation is swallowed by `Builder.init`
    /// (see there). Use `initCapacity` when the failure must reach the
    /// caller.
    pub fn init(allocator: std.mem.Allocator, dialect: Dialect, table: []const u8) UpdateBuilder {
        return .{
            .b = Builder.init(allocator, dialect),
            .table = table,
            .joins = std.array_list.Managed(Join).init(allocator),
            .sets = std.array_list.Managed(UpdateSet).init(allocator),
            .wheres = std.array_list.Managed(Predicate).init(allocator),
            .qualified_wheres = std.array_list.Managed(QualPred).init(allocator),
        };
    }

    /// The fallible twin of `init`, with the capacities `Builder.init`
    /// preallocates (`256, 8`) and its out-of-memory reported instead of
    /// swallowed. The two lists start empty and do not allocate, so the
    /// builder is the only failure point.
    pub fn initCapacity(allocator: std.mem.Allocator, dialect: Dialect, table: []const u8) !UpdateBuilder {
        return .{
            .b = try Builder.initCapacity(allocator, 256, 8, dialect),
            .table = table,
            .joins = std.array_list.Managed(Join).init(allocator),
            .sets = std.array_list.Managed(UpdateSet).init(allocator),
            .wheres = std.array_list.Managed(Predicate).init(allocator),
            .qualified_wheres = std.array_list.Managed(QualPred).init(allocator),
        };
    }

    pub fn deinit(u: *UpdateBuilder) void {
        for (u.sets.items) |s| {
            switch (s.set_value) {
                .expr => |e| u.b.allocator.free(e),
                .expr_args => |e| {
                    u.b.allocator.free(e.expr);
                    u.b.allocator.free(e.args);
                },
                .value, .subquery => {},
            }
        }
        u.b.deinit();
        u.joins.deinit();
        u.sets.deinit();
        u.wheres.deinit();
        u.qualified_wheres.deinit();
    }

    /// Alias the target table (`UPDATE "order" AS "o"`). No-op on the SQL when
    /// left unset; required for multi-table UPDATEs that qualify columns.
    pub fn as(u: *UpdateBuilder, alias: []const u8) *UpdateBuilder {
        u.alias = alias;
        return u;
    }

    /// Add a joined table for a multi-table UPDATE. Prefer calling from
    /// `Update.Modify` after the fluent SET/WHERE are assembled. See
    /// `writeStatement` for the MySQL JOIN vs PostgreSQL/SQLite FROM split.
    pub fn join(u: *UpdateBuilder, j: Join) !*UpdateBuilder {
        try u.joins.append(j);
        return u;
    }

    pub fn set(u: *UpdateBuilder, column: []const u8, value: Value) !*UpdateBuilder {
        try u.sets.append(.{ .column = column, .set_value = .{ .value = value } });
        return u;
    }

    pub fn setExpr(u: *UpdateBuilder, column: []const u8, expr: []const u8) !*UpdateBuilder {
        const copy = try u.b.allocator.dupe(u8, expr);
        errdefer u.b.allocator.free(copy);
        try u.sets.append(.{ .column = column, .set_value = .{ .expr = copy } });
        return u;
    }

    /// Set a column to an expression with bound parameters, e.g. atomic
    /// stock decrement: `setExprArgs("stock", "stock - ?", &.{.{ .int = n }})`.
    /// Placeholders in `expr` are filled from `args` in order (SET args come
    /// before WHERE args in the final query).
    pub fn setExprArgs(u: *UpdateBuilder, column: []const u8, expr: []const u8, args: []const Value) !*UpdateBuilder {
        const expr_copy = try u.b.allocator.dupe(u8, expr);
        errdefer u.b.allocator.free(expr_copy);
        const args_copy = try u.b.allocator.dupe(Value, args);
        errdefer u.b.allocator.free(args_copy);
        try u.sets.append(.{ .column = column, .set_value = .{ .expr_args = .{
            .expr = expr_copy,
            .args = args_copy,
        } } });
        return u;
    }

    /// Set a column to a scalar subquery: `col = (SELECT select_column FROM
    /// table WHERE preds)`. `preds` is borrowed until the query is built.
    pub fn setSubquery(
        u: *UpdateBuilder,
        column: []const u8,
        table: []const u8,
        select_column: []const u8,
        preds: []const Predicate,
    ) !*UpdateBuilder {
        try u.sets.append(.{ .column = column, .set_value = .{ .subquery = .{
            .table = table,
            .select_column = select_column,
            .preds = preds,
        } } });
        return u;
    }

    pub fn where(u: *UpdateBuilder, pred: Predicate) !*UpdateBuilder {
        try u.wheres.append(pred);
        return u;
    }

    /// WHERE predicate whose bare columns qualify at render time — the
    /// multi-table UPDATE counterpart of `Selector.whereQualified`. Used by
    /// `zent.scope.appendToUpdate` for a joined neighbour's soft-delete /
    /// privacy / interceptor contract.
    pub fn whereQualified(u: *UpdateBuilder, pred: Predicate, qualifier: ?[]const u8) !*UpdateBuilder {
        try u.qualified_wheres.append(.{ .pred = pred, .qualifier = qualifier });
        return u;
    }

    /// Shared body of `query` / `takeQuery` — see `Selector.writeStatement`.
    ///
    /// Multi-table shape (when `joins` is non-empty):
    /// - **MySQL**: `UPDATE t [AS a] JOIN … ON … SET … WHERE …`
    /// - **PostgreSQL / SQLite**: `UPDATE t [AS a] SET … FROM other [AS o], …
    ///   WHERE <join ONs> AND <wheres>` (SQLite needs 3.33+)
    fn writeStatement(u: *UpdateBuilder) !void {
        u.b.buffer.clearRetainingCapacity();
        u.b.args.clearRetainingCapacity();
        u.b.subquery_alias_seq = 0;
        const mysql_join = u.b.dialect.kind() == .mysql;
        if (!mysql_join) {
            // PostgreSQL and SQLite render joined UPDATE via `FROM ... WHERE ...`,
            // which only has INNER JOIN semantics; reject outer joins explicitly
            // instead of silently narrowing them to INNER JOIN.
            for (u.joins.items) |j| {
                if (j.kind != .inner) return error.UnsupportedJoinKind;
            }
        }

        try u.b.writeString("UPDATE ");
        try u.b.ident(u.table);
        if (u.alias) |a| {
            // SQLite rejects `UPDATE t "a"` (near alias); `AS` is required there
            // and accepted on PostgreSQL/MySQL, so emit it on every dialect.
            try u.b.writeString(" AS ");
            try u.b.ident(a);
        }

        if (mysql_join) {
            for (u.joins.items) |j| {
                try u.b.writeByte(' ');
                try j.appendTo(&u.b);
            }
        }

        try u.b.writeString(" SET ");
        for (u.sets.items, 0..) |s, i| {
            if (i > 0) try u.b.writeString(", ");
            // Dotted names (`o.status`): MySQL keeps the qualifier; PG/SQLite
            // strip it (see `writeUpdateSetColumn`).
            try writeUpdateSetColumn(&u.b, s.column);
            try u.b.writeString(" = ");
            try appendSetValue(&u.b, s.set_value);
        }

        if (!mysql_join and u.joins.items.len > 0) {
            try u.b.writeString(" FROM ");
            for (u.joins.items, 0..) |j, i| {
                if (i > 0) try u.b.writeString(", ");
                try j.table.appendTo(&u.b);
            }
        }

        const fold_ons = !mysql_join and u.joins.items.len > 0;
        var on_count: usize = 0;
        if (fold_ons) {
            for (u.joins.items) |j| {
                if (joinHasOn(j)) on_count += 1;
            }
        }
        if (u.wheres.items.len == 0 and u.qualified_wheres.items.len == 0 and on_count == 0) return;

        try u.b.writeString(" WHERE ");
        var first = true;
        if (fold_ons) {
            for (u.joins.items) |j| {
                if (!joinHasOn(j)) continue;
                if (!first) try u.b.writeString(" AND ");
                first = false;
                try appendJoinOn(&u.b, j);
            }
        }
        for (u.wheres.items) |pred| {
            if (!first) try u.b.writeString(" AND ");
            first = false;
            try pred.appendTo(&u.b);
        }
        for (u.qualified_wheres.items) |qp| {
            if (!first) try u.b.writeString(" AND ");
            first = false;
            try appendQualifiedPred(&u.b, qp.pred, qp.qualifier);
        }
    }

    pub fn query(u: *UpdateBuilder) !QueryResult {
        try u.writeStatement();
        return u.b.query();
    }

    pub fn takeQuery(u: *UpdateBuilder) !OwnedQuery {
        try u.writeStatement();
        return u.b.takeQuery();
    }
};

/// Render an expression with `?` placeholders, replacing each unquoted `?`
/// with the dialect placeholder and binding the matching arg (SET args come
/// before WHERE args, matching SQL order).
///
/// Scans lexically so `?` inside string/identifier quotes (`'...'` with `''`,
/// plus `\'` on MySQL or PostgreSQL `E'...'`, `"..."`, `` `...` ``), line
/// comments (`--...\n`, and `#...\n` on MySQL), block comments (`/* ... */`,
/// nested on PostgreSQL), and PostgreSQL dollar-quoted strings
/// (`$$...$$`, `$tag$...$tag$`) is copied verbatim and never treated as a
/// parameter placeholder.
pub fn appendExprWithArgs(b: *Builder, expr: []const u8, args: []const Value) !void {
    const dk = b.dialect.kind();
    var arg_idx: usize = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i < expr.len) {
        const ch = expr[i];
        switch (ch) {
            '?' => {
                try b.writeString(expr[start..i]);
                if (arg_idx >= args.len) return error.ExprArgMismatch;
                try b.arg(args[arg_idx]);
                arg_idx += 1;
                i += 1;
                start = i;
            },
            '\'', '"', '`' => {
                const quote = ch;
                const allow_backslash = quote == '\'' and (dk == .mysql or
                    (dk == .postgres and i > 0 and (expr[i - 1] == 'E' or expr[i - 1] == 'e') and
                        (i == 1 or !isSqlIdentChar(expr[i - 2]))));
                i += 1;
                while (i < expr.len) {
                    const c = expr[i];
                    i += 1;
                    if (allow_backslash and c == '\\' and i < expr.len) {
                        i += 1;
                        continue;
                    }
                    if (c == quote) {
                        if (i < expr.len and expr[i] == quote) {
                            i += 1;
                        } else {
                            break;
                        }
                    }
                }
            },
            '-' => {
                if (i + 1 < expr.len and expr[i + 1] == '-') {
                    i += 2;
                    while (i < expr.len and expr[i] != '\n') : (i += 1) {}
                    if (i < expr.len) i += 1;
                } else {
                    i += 1;
                }
            },
            '#' => {
                if (dk == .mysql) {
                    i += 1;
                    while (i < expr.len and expr[i] != '\n') : (i += 1) {}
                    if (i < expr.len) i += 1;
                } else {
                    i += 1;
                }
            },
            '/' => {
                if (i + 1 < expr.len and expr[i + 1] == '*') {
                    i += 2;
                    var depth: usize = 1;
                    while (i < expr.len and depth > 0) {
                        if (dk == .postgres and expr[i] == '/' and i + 1 < expr.len and expr[i + 1] == '*') {
                            depth += 1;
                            i += 2;
                        } else if (expr[i] == '*' and i + 1 < expr.len and expr[i + 1] == '/') {
                            depth -= 1;
                            i += 2;
                        } else {
                            i += 1;
                        }
                    }
                } else {
                    i += 1;
                }
            },
            '$' => {
                if (dk == .postgres and (i == 0 or !isSqlIdentChar(expr[i - 1]))) {
                    if (matchDollarQuoteTag(expr, i)) |tag_end| {
                        const tag = expr[i..tag_end];
                        if (std.mem.indexOfPos(u8, expr, tag_end, tag)) |close_pos| {
                            i = close_pos + tag.len;
                        } else {
                            i = expr.len;
                        }
                        continue;
                    }
                }
                i += 1;
            },
            else => {
                i += 1;
            },
        }
    }
    try b.writeString(expr[start..]);
    if (arg_idx != args.len) return error.ExprArgMismatch;
}

/// Swallows a failed preallocation (see `UpdateBuilder.init`); call
/// `UpdateBuilder.initCapacity` when that failure has to reach the caller.
pub fn Update(allocator: std.mem.Allocator, dialect: Dialect, table: []const u8) UpdateBuilder {
    return UpdateBuilder.init(allocator, dialect, table);
}

// ------------------------------------------------------------------
// DELETE
// ------------------------------------------------------------------

pub const DeleteBuilder = struct {
    b: Builder,
    table: []const u8,
    wheres: std.array_list.Managed(Predicate),

    /// Cannot fail: a failed preallocation is swallowed by `Builder.init`
    /// (see there). Use `initCapacity` when the failure must reach the
    /// caller.
    pub fn init(allocator: std.mem.Allocator, dialect: Dialect, table: []const u8) DeleteBuilder {
        return .{
            .b = Builder.init(allocator, dialect),
            .table = table,
            .wheres = std.array_list.Managed(Predicate).init(allocator),
        };
    }

    /// The fallible twin of `init`, with the capacities `Builder.init`
    /// preallocates (`256, 8`) and its out-of-memory reported instead of
    /// swallowed. The predicate list starts empty and does not allocate, so
    /// the builder is the only failure point.
    pub fn initCapacity(allocator: std.mem.Allocator, dialect: Dialect, table: []const u8) !DeleteBuilder {
        return .{
            .b = try Builder.initCapacity(allocator, 256, 8, dialect),
            .table = table,
            .wheres = std.array_list.Managed(Predicate).init(allocator),
        };
    }

    pub fn deinit(d: *DeleteBuilder) void {
        d.b.deinit();
        d.wheres.deinit();
    }

    pub fn where(d: *DeleteBuilder, pred: Predicate) !*DeleteBuilder {
        try d.wheres.append(pred);
        return d;
    }

    /// Shared body of `query` / `takeQuery` — see `Selector.writeStatement`.
    fn writeStatement(d: *DeleteBuilder) !void {
        d.b.buffer.clearRetainingCapacity();
        d.b.args.clearRetainingCapacity();
        d.b.subquery_alias_seq = 0;
        try d.b.writeString("DELETE FROM ");
        try d.b.ident(d.table);
        if (d.wheres.items.len > 0) {
            try d.b.writeString(" WHERE ");
            for (d.wheres.items, 0..) |pred, i| {
                if (i > 0) try d.b.writeString(" AND ");
                try pred.appendTo(&d.b);
            }
        }
    }

    pub fn query(d: *DeleteBuilder) !QueryResult {
        try d.writeStatement();
        return d.b.query();
    }

    pub fn takeQuery(d: *DeleteBuilder) !OwnedQuery {
        try d.writeStatement();
        return d.b.takeQuery();
    }
};

/// Swallows a failed preallocation (see `DeleteBuilder.init`); call
/// `DeleteBuilder.initCapacity` when that failure has to reach the caller.
pub fn Delete(allocator: std.mem.Allocator, dialect: Dialect, table: []const u8) DeleteBuilder {
    return DeleteBuilder.init(allocator, dialect, table);
}

// ------------------------------------------------------------------
// BULK UPDATE
// ------------------------------------------------------------------

pub const BulkUpdateSet = struct {
    column: []const u8,
    value: Value,
};

pub const BulkUpdateRow = struct {
    id: i64,
    sets: std.array_list.Managed(BulkUpdateSet),
};

pub const BulkUpdateBuilder = struct {
    b: Builder,
    table: []const u8,
    id_column: []const u8,
    rows: std.array_list.Managed(BulkUpdateRow),
    predicates: std.array_list.Managed(Predicate),

    /// Cannot fail: a failed preallocation is swallowed by `Builder.init`
    /// (see there). Use `initCapacity` when the failure must reach the
    /// caller.
    pub fn init(allocator: std.mem.Allocator, dialect: Dialect, table: []const u8) BulkUpdateBuilder {
        return .{
            .b = Builder.init(allocator, dialect),
            .table = table,
            .id_column = "id",
            .rows = std.array_list.Managed(BulkUpdateRow).init(allocator),
            .predicates = std.array_list.Managed(Predicate).init(allocator),
        };
    }

    /// The fallible twin of `init`, with the capacities `Builder.init`
    /// preallocates (`256, 8`) and its out-of-memory reported instead of
    /// swallowed. The two lists start empty and do not allocate, so the
    /// builder is the only failure point.
    pub fn initCapacity(allocator: std.mem.Allocator, dialect: Dialect, table: []const u8) !BulkUpdateBuilder {
        return .{
            .b = try Builder.initCapacity(allocator, 256, 8, dialect),
            .table = table,
            .id_column = "id",
            .rows = std.array_list.Managed(BulkUpdateRow).init(allocator),
            .predicates = std.array_list.Managed(Predicate).init(allocator),
        };
    }

    pub fn deinit(u: *BulkUpdateBuilder) void {
        u.b.deinit();
        for (u.rows.items) |*r| r.sets.deinit();
        u.rows.deinit();
        u.predicates.deinit();
    }

    /// Add a global WHERE predicate that ANDs with the generated `id IN (...)` clause.
    pub fn where(u: *BulkUpdateBuilder, pred: Predicate) !*BulkUpdateBuilder {
        try u.predicates.append(pred);
        return u;
    }

    pub fn row(u: *BulkUpdateBuilder, id: i64) !*BulkUpdateBuilder {
        try u.rows.append(.{
            .id = id,
            .sets = std.array_list.Managed(BulkUpdateSet).init(u.b.allocator),
        });
        return u;
    }

    pub fn set(u: *BulkUpdateBuilder, column: []const u8, value: Value) !*BulkUpdateBuilder {
        if (u.rows.items.len == 0) return error.NoFieldsToUpdate;
        var current = &u.rows.items[u.rows.items.len - 1];
        for (current.sets.items) |*s| {
            if (std.mem.eql(u8, s.column, column)) {
                s.value = value;
                return u;
            }
        }
        try current.sets.append(.{ .column = column, .value = value });
        return u;
    }

    /// Shared body of `query` / `takeQuery` — see `Selector.writeStatement`.
    /// An empty row list writes nothing (the caller still gets an empty
    /// `Builder` query), matching the previous behaviour of both arms.
    fn writeStatement(u: *BulkUpdateBuilder) !void {
        u.b.buffer.clearRetainingCapacity();
        u.b.args.clearRetainingCapacity();
        u.b.subquery_alias_seq = 0;
        if (u.rows.items.len == 0) return;

        var columns = std.array_list.Managed([]const u8).init(u.b.allocator);
        defer columns.deinit();
        for (u.rows.items) |r| {
            for (r.sets.items) |s| {
                var found = false;
                for (columns.items) |c| {
                    if (std.mem.eql(u8, c, s.column)) {
                        found = true;
                        break;
                    }
                }
                if (!found) try columns.append(s.column);
            }
        }
        if (columns.items.len == 0) return error.NoFieldsToUpdate;

        try u.b.writeString("UPDATE ");
        try u.b.ident(u.table);
        try u.b.writeString(" SET ");

        for (columns.items, 0..) |col, ci| {
            if (ci > 0) try u.b.writeString(", ");
            try u.b.ident(col);
            try u.b.writeString(" = CASE ");
            try u.b.ident(u.id_column);
            for (u.rows.items) |r| {
                for (r.sets.items) |s| {
                    if (std.mem.eql(u8, s.column, col)) {
                        try u.b.writeString(" WHEN ");
                        try u.b.arg(.{ .int = r.id });
                        try u.b.writeString(" THEN ");
                        try u.b.arg(s.value);
                        break;
                    }
                }
            }
            try u.b.writeString(" ELSE ");
            try u.b.ident(col);
            try u.b.writeString(" END");
        }

        try u.b.writeString(" WHERE ");
        for (u.predicates.items, 0..) |pred, pi| {
            if (pi > 0) try u.b.writeString(" AND ");
            try pred.appendTo(&u.b);
        }
        if (u.predicates.items.len > 0) try u.b.writeString(" AND ");
        try u.b.ident(u.id_column);
        try u.b.writeString(" IN (");
        for (u.rows.items, 0..) |r, i| {
            if (i > 0) try u.b.writeString(", ");
            try u.b.arg(.{ .int = r.id });
        }
        try u.b.writeByte(')');
    }

    pub fn query(u: *BulkUpdateBuilder) !QueryResult {
        try u.writeStatement();
        return u.b.query();
    }

    pub fn takeQuery(u: *BulkUpdateBuilder) !OwnedQuery {
        try u.writeStatement();
        return u.b.takeQuery();
    }
};

// ------------------------------------------------------------------
// BULK DELETE
// ------------------------------------------------------------------

pub const BulkDeleteBuilder = struct {
    b: Builder,
    table: []const u8,
    groups: std.array_list.Managed(std.array_list.Managed(Predicate)),

    pub fn init(allocator: std.mem.Allocator, dialect: Dialect, table: []const u8) !BulkDeleteBuilder {
        var self = BulkDeleteBuilder{
            .b = try Builder.initCapacity(allocator, 256, 8, dialect),
            .table = table,
            .groups = std.array_list.Managed(std.array_list.Managed(Predicate)).init(allocator),
        };
        // `b` already owns its two preallocated buffers here, so a failure of
        // the append below has to release them.
        errdefer self.b.deinit();
        try self.groups.append(std.array_list.Managed(Predicate).init(allocator));
        return self;
    }

    pub fn deinit(d: *BulkDeleteBuilder) void {
        d.b.deinit();
        for (d.groups.items) |*g| g.deinit();
        d.groups.deinit();
    }

    pub fn next(d: *BulkDeleteBuilder) !*BulkDeleteBuilder {
        try d.groups.append(std.array_list.Managed(Predicate).init(d.b.allocator));
        return d;
    }

    pub fn where(d: *BulkDeleteBuilder, pred: Predicate) !*BulkDeleteBuilder {
        var current = &d.groups.items[d.groups.items.len - 1];
        try current.append(pred);
        return d;
    }

    /// Fails with `error.NoPredicate` unless at least one group carries a
    /// predicate. `init` always installs one (empty) group and `next` adds more,
    /// so "the group list is non-empty" says nothing about whether the statement
    /// constrains anything: every reader has to ask *this* question instead.
    ///
    /// The codegen soft-delete path needs it too — it renders its own
    /// `UPDATE … SET deleted_at` instead of calling `query`, so the check cannot
    /// live inside `query` alone without the two paths disagreeing again.
    pub fn requirePredicate(d: *const BulkDeleteBuilder) error{NoPredicate}!void {
        for (d.groups.items) |g| {
            if (g.items.len > 0) return;
        }
        return error.NoPredicate;
    }

    /// Shared body of `query` and `takeQuery`: `DELETE FROM <table>` plus one
    /// `WHERE` clause over the predicate groups (groups ORed, predicates inside
    /// a group ANDed). Keeping it in one place is the point — the two copies
    /// here had drifted into "the same SQL, twice", so a rule added to one of
    /// them (this one) would have missed the other.
    ///
    /// A group with no predicate constrains nothing, so it is skipped rather
    /// than rendered as a dangling `OR`; the codegen soft-delete path skips such
    /// a group too, which is what keeps both paths deleting the same rows.
    ///
    /// The check runs before a single byte is written, so a builder that fails
    /// here is still empty and can be inspected.
    fn writeStatement(d: *BulkDeleteBuilder) !void {
        try d.requirePredicate();
        d.b.buffer.clearRetainingCapacity();
        d.b.args.clearRetainingCapacity();
        d.b.subquery_alias_seq = 0;

        try d.b.writeString("DELETE FROM ");
        try d.b.ident(d.table);

        while (d.groups.items.len > 0 and d.groups.items[d.groups.items.len - 1].items.len == 0) {
            var last = d.groups.pop().?;
            last.deinit();
        }

        try d.b.writeString(" WHERE ");
        var first = true;
        for (d.groups.items) |group| {
            if (group.items.len == 0) continue;
            if (!first) try d.b.writeString(" OR ");
            first = false;
            if (group.items.len > 1) try d.b.writeByte('(');
            for (group.items, 0..) |pred, pi| {
                if (pi > 0) try d.b.writeString(" AND ");
                try pred.appendTo(&d.b);
            }
            if (group.items.len > 1) try d.b.writeByte(')');
        }
    }

    /// `DELETE FROM <table> WHERE …` over the predicate groups.
    ///
    /// Fails with `error.NoPredicate` when no group carries a predicate. The
    /// alternative that used to happen — `DELETE FROM <table>` with no `WHERE` —
    /// deletes every row on a hard-deleting entity while the identical call on a
    /// soft-deleting one silently deleted nothing, so the row set the caller got
    /// depended on the schema rather than on the call. Neither reading was
    /// something the call site could see, so the shape is refused by name; a
    /// caller who really means "every row" asks for it explicitly, with a
    /// predicate that says so (e.g. `sql.Raw("1 = 1")`) or raw SQL.
    pub fn query(d: *BulkDeleteBuilder) !QueryResult {
        try d.writeStatement();
        return d.b.query();
    }

    /// `OwnedQuery` variant of `query`; same predicate requirement.
    pub fn takeQuery(d: *BulkDeleteBuilder) !OwnedQuery {
        try d.writeStatement();
        return d.b.takeQuery();
    }
};

// ------------------------------------------------------------------
// Tests
// ------------------------------------------------------------------

test "basic SELECT with WHERE" {
    const allocator = std.testing.allocator;
    var s = try Select(allocator, Dialect.sqlite, &.{
        .{ .table = null, .name = "id" },
        .{ .table = null, .name = "name" },
    });
    defer s.deinit();
    _ = s.from(Table("users"));
    _ = try s.where(EQ("age", .{ .int = 30 }));
    const q = try s.query();
    try std.testing.expectEqualStrings("SELECT \"id\", \"name\" FROM \"users\" WHERE \"age\" = ?", q.sql);
    try std.testing.expectEqual(@as(usize, 1), q.args.len);
    try std.testing.expectEqual(@as(i64, 30), q.args[0].int);
}

test "SELECT with JOIN, ORDER BY, LIMIT, OFFSET" {
    const allocator = std.testing.allocator;
    var s = try Select(allocator, Dialect.sqlite, &.{
        .{ .table = null, .name = "id" },
        .{ .table = null, .name = "name" },
    });
    defer s.deinit();
    _ = s.from(Table("users"));
    _ = try s.join(.{ .kind = .inner, .table = Table("groups"), .on = EQ("id", .{ .int = 1 }) });
    _ = try s.where(EQ("active", .{ .bool = true }));
    _ = try s.orderBy(.{ .column = .{ .name = "id", .desc = true } });
    _ = s.limit(10).offset(20);
    const q = try s.query();
    try std.testing.expectEqualStrings(
        "SELECT \"id\", \"name\" FROM \"users\" INNER JOIN \"groups\" ON \"id\" = ? WHERE \"active\" = ? ORDER BY \"id\" DESC LIMIT 10 OFFSET 20",
        q.sql,
    );
    try std.testing.expectEqual(@as(usize, 2), q.args.len);
}

test "SELECT with expression columns and raw order by" {
    const allocator = std.testing.allocator;
    var s = try Select(allocator, Dialect.sqlite, &.{
        .{ .table = null, .name = "id" },
        SelectExpr("COUNT(*)", "total"),
    });
    defer s.deinit();
    _ = s.from(Table("users"));
    _ = try s.addColumn(SelectExpr("strftime('%Y', created_at)", null));
    _ = try s.orderBy(OrderExprSql("COUNT(*)", true));
    _ = try s.orderBy(OrderAsc("id"));
    const q = try s.query();
    try std.testing.expectEqualStrings(
        "SELECT \"id\", COUNT(*) AS \"total\", strftime('%Y', created_at) FROM \"users\" ORDER BY COUNT(*) DESC, \"id\"",
        q.sql,
    );
}

test "Selector.setColumns replaces the SELECT list" {
    const allocator = std.testing.allocator;
    var s = try Select(allocator, .sqlite, &.{
        .{ .table = null, .name = "id" },
        .{ .table = null, .name = "name" },
    });
    defer s.deinit();
    _ = s.from(Table("users"));
    _ = try s.setColumns(&.{
        .{ .table = null, .name = "status", .raw = false },
        SelectExpr("COUNT(*)", "n"),
    });
    _ = try s.groupBy(&.{"status"});
    const q = try s.takeQuery();
    defer q.deinit();
    try std.testing.expectEqualStrings(
        "SELECT \"status\", COUNT(*) AS \"n\" FROM \"users\" GROUP BY \"status\"",
        q.sql,
    );
}

test "Selector.groupBy splits dotted qualifiers" {
    const allocator = std.testing.allocator;
    var s = try Select(allocator, .sqlite, &.{
        .{ .table = "customer", .name = "id" },
        SelectExpr("COUNT(o.id)", "n"),
    });
    defer s.deinit();
    _ = s.from(Table("customer"));
    _ = try s.groupBy(&.{"customer.id"});
    const q = try s.takeQuery();
    defer q.deinit();
    try std.testing.expectEqualStrings(
        "SELECT \"customer\".\"id\", COUNT(o.id) AS \"n\" FROM \"customer\" GROUP BY \"customer\".\"id\"",
        q.sql,
    );
}

test "SelectExpr and OrderExprSql on Postgres quote only the alias" {
    const allocator = std.testing.allocator;
    var s = try Select(allocator, Dialect.postgres, &.{
        SelectExpr("EXTRACT(EPOCH FROM created_at)", "created_ts"),
    });
    defer s.deinit();
    _ = s.from(Table("users"));
    _ = try s.orderBy(OrderExprSql("EXTRACT(EPOCH FROM created_at)", false));
    const q = try s.query();
    try std.testing.expectEqualStrings(
        "SELECT EXTRACT(EPOCH FROM created_at) AS \"created_ts\" FROM \"users\" ORDER BY EXTRACT(EPOCH FROM created_at)",
        q.sql,
    );
}

test "INSERT" {
    const allocator = std.testing.allocator;
    var i = Insert(allocator, Dialect.sqlite, "users");
    defer i.deinit();
    _ = try i.columns(&.{ "name", "age" });
    _ = try i.values(&.{ .{ .string = "alice" }, .{ .int = 30 } });
    const q = try i.query();
    try std.testing.expectEqualStrings("INSERT INTO \"users\" (\"name\", \"age\") VALUES (?, ?)", q.sql);
    try std.testing.expectEqual(@as(usize, 2), q.args.len);
}

test "INSERT OR REPLACE" {
    const allocator = std.testing.allocator;
    var i = InsertOrReplace(allocator, Dialect.sqlite, "users");
    defer i.deinit();
    _ = try i.columns(&.{ "id", "name" });
    _ = try i.values(&.{ .{ .int = 1 }, .{ .string = "alice" } });
    const q = try i.query();
    try std.testing.expectEqualStrings("INSERT OR REPLACE INTO \"users\" (\"id\", \"name\") VALUES (?, ?)", q.sql);
    try std.testing.expectEqual(@as(usize, 2), q.args.len);
}

test "INSERT OR IGNORE per dialect" {
    const allocator = std.testing.allocator;

    var sqlite = InsertOrIgnore(allocator, Dialect.sqlite, "users");
    defer sqlite.deinit();
    _ = try sqlite.columns(&.{ "id", "name" });
    _ = try sqlite.values(&.{ .{ .int = 1 }, .{ .string = "alice" } });
    const sqlite_q = try sqlite.query();
    try std.testing.expectEqualStrings("INSERT OR IGNORE INTO \"users\" (\"id\", \"name\") VALUES (?, ?)", sqlite_q.sql);

    var mysql = InsertOrIgnore(allocator, Dialect.mysql, "users");
    defer mysql.deinit();
    _ = try mysql.columns(&.{ "id", "name" });
    _ = try mysql.values(&.{ .{ .int = 1 }, .{ .string = "alice" } });
    const mysql_q = try mysql.query();
    try std.testing.expectEqualStrings("INSERT IGNORE INTO `users` (`id`, `name`) VALUES (?, ?)", mysql_q.sql);

    var pg = InsertOrIgnore(allocator, Dialect.postgres, "users");
    defer pg.deinit();
    _ = try pg.columns(&.{ "id", "name" });
    _ = try pg.values(&.{ .{ .int = 1 }, .{ .string = "alice" } });
    const pg_q = try pg.query();
    try std.testing.expectEqualStrings("INSERT INTO \"users\" (\"id\", \"name\") VALUES ($1, $2)", pg_q.sql);
}

test "MultiInsert single row" {
    const allocator = std.testing.allocator;
    const q = try MultiInsert(allocator, Dialect.sqlite, "users", &.{ "name", "age" }, 1, &.{
        .{ .string = "alice" }, .{ .int = 30 },
    });
    defer q.deinit();
    try std.testing.expectEqualStrings("INSERT INTO \"users\" (\"name\", \"age\") VALUES (?, ?)", q.sql);
    try std.testing.expectEqual(@as(usize, 2), q.args.len);
}

test "MultiInsert three rows" {
    const allocator = std.testing.allocator;
    const q = try MultiInsert(allocator, Dialect.sqlite, "users", &.{ "name", "age" }, 3, &.{
        .{ .string = "alice" }, .{ .int = 30 },
        .{ .string = "bob" },   .{ .int = 25 },
        .{ .string = "carol" }, .{ .int = 28 },
    });
    defer q.deinit();
    try std.testing.expectEqualStrings(
        "INSERT INTO \"users\" (\"name\", \"age\") VALUES (?, ?), (?, ?), (?, ?)",
        q.sql,
    );
    try std.testing.expectEqual(@as(usize, 6), q.args.len);
}

test "MultiInsert Postgres placeholders" {
    const allocator = std.testing.allocator;
    const q = try MultiInsert(allocator, Dialect.postgres, "users", &.{ "name", "age" }, 2, &.{
        .{ .string = "alice" }, .{ .int = 30 },
        .{ .string = "bob" },   .{ .int = 25 },
    });
    defer q.deinit();
    try std.testing.expectEqualStrings(
        "INSERT INTO \"users\" (\"name\", \"age\") VALUES ($1, $2), ($3, $4)",
        q.sql,
    );
    try std.testing.expectEqual(@as(usize, 4), q.args.len);
}

test "UPDATE" {
    const allocator = std.testing.allocator;
    var u = Update(allocator, Dialect.sqlite, "users");
    defer u.deinit();
    _ = try u.set("name", .{ .string = "bob" });
    _ = try u.where(EQ("id", .{ .int = 1 }));
    const q = try u.query();
    try std.testing.expectEqualStrings("UPDATE \"users\" SET \"name\" = ? WHERE \"id\" = ?", q.sql);
    try std.testing.expectEqual(@as(usize, 2), q.args.len);
}

test "UPDATE with expression" {
    const allocator = std.testing.allocator;
    var u = Update(allocator, Dialect.sqlite, "users");
    defer u.deinit();
    _ = try u.set("name", .{ .string = "bob" });
    _ = try u.setExpr("version", "version + 1");
    _ = try u.where(EQ("id", .{ .int = 1 }));
    const q = try u.query();
    try std.testing.expectEqualStrings("UPDATE \"users\" SET \"name\" = ?, \"version\" = version + 1 WHERE \"id\" = ?", q.sql);
    try std.testing.expectEqual(@as(usize, 2), q.args.len);
}

test "UPDATE with expression args keeps arg order (SET before WHERE)" {
    const allocator = std.testing.allocator;
    var u = Update(allocator, Dialect.sqlite, "inventory");
    defer u.deinit();
    _ = try u.setExprArgs("stock", "stock - ?", &.{.{ .int = 3 }});
    _ = try u.where(EQ("id", .{ .int = 7 }));
    _ = try u.where(GTE("stock", .{ .int = 3 }));
    const q = try u.query();
    try std.testing.expectEqualStrings(
        "UPDATE \"inventory\" SET \"stock\" = stock - ? WHERE \"id\" = ? AND \"stock\" >= ?",
        q.sql,
    );
    try std.testing.expectEqual(@as(usize, 3), q.args.len);
    try std.testing.expectEqual(@as(i64, 3), q.args[0].int);
    try std.testing.expectEqual(@as(i64, 7), q.args[1].int);
    try std.testing.expectEqual(@as(i64, 3), q.args[2].int);
}

test "DELETE" {
    const allocator = std.testing.allocator;
    var d = Delete(allocator, Dialect.sqlite, "users");
    defer d.deinit();
    _ = try d.where(EQ("id", .{ .int = 1 }));
    const q = try d.query();
    try std.testing.expectEqualStrings("DELETE FROM \"users\" WHERE \"id\" = ?", q.sql);
    try std.testing.expectEqual(@as(usize, 1), q.args.len);
}

test "predicate AND/OR/NOT" {
    const allocator = std.testing.allocator;
    const p1 = EQ("age", .{ .int = 18 });
    const p2 = GT("score", .{ .int = 100 });
    const combined = And(&p1, &p2);

    var s = try Select(allocator, Dialect.sqlite, &.{.{ .table = null, .name = "id" }});
    defer s.deinit();
    _ = s.from(Table("users"));
    _ = try s.where(combined);
    const q = try s.query();
    try std.testing.expectEqualStrings("SELECT \"id\" FROM \"users\" WHERE (\"age\" = ? AND \"score\" > ?)", q.sql);
    try std.testing.expectEqual(@as(usize, 2), q.args.len);
}

test "Postgres placeholders" {
    const allocator = std.testing.allocator;
    var s = try Select(allocator, Dialect.postgres, &.{.{ .table = null, .name = "id" }});
    defer s.deinit();
    _ = s.from(Table("users"));
    _ = try s.where(EQ("age", .{ .int = 30 }));
    const q = try s.query();
    try std.testing.expectEqualStrings("SELECT \"id\" FROM \"users\" WHERE \"age\" = $1", q.sql);
}

test "MySQL identifiers" {
    const allocator = std.testing.allocator;
    var s = try Select(allocator, Dialect.mysql, &.{.{ .table = null, .name = "id" }});
    defer s.deinit();
    _ = s.from(Table("users"));
    const q = try s.query();
    try std.testing.expectEqualStrings("SELECT `id` FROM `users`", q.sql);
}

test "ident doubles embedded quote character" {
    const allocator = std.testing.allocator;

    // SQLite and PostgreSQL both use `"` quoting.
    inline for (.{ Dialect.sqlite, Dialect.postgres }) |dialect| {
        var b = Builder.init(allocator, dialect);
        defer b.deinit();
        try b.ident("we\"ird");
        try std.testing.expectEqualStrings("\"we\"\"ird\"", b.buffer.items);
    }

    // MySQL quotes with a backtick, so a backtick in the name is doubled.
    var b_mysql = Builder.init(allocator, Dialect.mysql);
    defer b_mysql.deinit();
    try b_mysql.ident("we`ird");
    try std.testing.expectEqualStrings("`we``ird`", b_mysql.buffer.items);
}

test "plain identifiers are unchanged" {
    const allocator = std.testing.allocator;
    var b = Builder.init(allocator, Dialect.sqlite);
    defer b.deinit();
    try b.ident("users");
    try std.testing.expectEqualStrings("\"users\"", b.buffer.items);
}

test "OrderBy column escapes an injected quote" {
    const allocator = std.testing.allocator;
    var s = try Select(allocator, Dialect.sqlite, &.{.{ .table = null, .name = "id" }});
    defer s.deinit();
    _ = s.from(Table("users"));
    _ = try s.orderBy(OrderAsc("name\"; DROP TABLE users; --"));
    const q = try s.query();
    try std.testing.expectEqualStrings(
        "SELECT \"id\" FROM \"users\" ORDER BY \"name\"\"; DROP TABLE users; --\"",
        q.sql,
    );
}

test "pgvector distance predicates render all four operators with bound args" {
    const allocator = std.testing.allocator;
    const vec = Value{ .string = "[1,2,3]" };
    const threshold = Value{ .float = 0.5 };

    const cases = .{
        .{ VectorL2Distance("embedding", vec, .lt, threshold), "<->" },
        .{ VectorCosineDistance("embedding", vec, .lt, threshold), "<=>" },
        .{ VectorInnerProduct("embedding", vec, .lt, threshold), "<#>" },
        .{ VectorL1Distance("embedding", vec, .lt, threshold), "<+>" },
    };

    inline for (cases) |c| {
        var s = try Select(allocator, Dialect.postgres, &.{.{ .table = null, .name = "id" }});
        defer s.deinit();
        _ = s.from(Table("docs"));
        _ = try s.where(c[0]);
        const q = try s.query();
        const expected = try allocator.print(
            "SELECT \"id\" FROM \"docs\" WHERE \"embedding\" {s} $1 < $2",
            .{c[1]},
        );
        defer allocator.free(expected);
        try std.testing.expectEqualStrings(expected, q.sql);
        // Both operands are bound, in written order: the vector, then the
        // threshold. Nothing is inlined, so the text form never reaches the
        // parser as SQL.
        try std.testing.expectEqual(@as(usize, 2), q.args.len);
        try std.testing.expectEqualStrings("[1,2,3]", q.args[0].string);
        try std.testing.expectEqual(@as(f64, 0.5), q.args[1].float);
    }
}

test "pgvector distance predicate compares with each comparison operator" {
    const allocator = std.testing.allocator;
    const vec = Value{ .string = "[1,2,3]" };

    const cases = .{
        .{ Predicate.VectorCmp.lt, "<" },
        .{ Predicate.VectorCmp.lte, "<=" },
        .{ Predicate.VectorCmp.gt, ">" },
        .{ Predicate.VectorCmp.gte, ">=" },
    };

    inline for (cases) |c| {
        var s = try Select(allocator, Dialect.postgres, &.{.{ .table = null, .name = "id" }});
        defer s.deinit();
        _ = s.from(Table("docs"));
        _ = try s.where(VectorDistancePred("embedding", .l2, vec, c[0], .{ .int = 1 }));
        const q = try s.query();
        const expected = try allocator.print(
            "SELECT \"id\" FROM \"docs\" WHERE \"embedding\" <-> $1 {s} $2",
            .{c[1]},
        );
        defer allocator.free(expected);
        try std.testing.expectEqualStrings(expected, q.sql);
    }
}

test "OrderByVectorDistance renders ASC and DESC" {
    const allocator = std.testing.allocator;
    const vec = Value{ .string = "[1,2,3]" };

    // `desc = false` is the nearest-first order and the one a similarity
    // search wants; `<#>` is already the negative inner product, so the same
    // ASC spelling is nearest-first for all four operators.
    {
        var s = try Select(allocator, Dialect.postgres, &.{.{ .table = null, .name = "id" }});
        defer s.deinit();
        _ = s.from(Table("docs"));
        _ = try s.orderBy(OrderByVectorDistance("embedding", .cosine, vec, false));
        const q = try s.query();
        try std.testing.expectEqualStrings("SELECT \"id\" FROM \"docs\" ORDER BY \"embedding\" <=> $1", q.sql);
        try std.testing.expectEqual(@as(usize, 1), q.args.len);
        try std.testing.expectEqualStrings("[1,2,3]", q.args[0].string);
    }
    {
        var s = try Select(allocator, Dialect.postgres, &.{.{ .table = null, .name = "id" }});
        defer s.deinit();
        _ = s.from(Table("docs"));
        _ = try s.orderBy(OrderByVectorDistance("embedding", .cosine, vec, true));
        const q = try s.query();
        try std.testing.expectEqualStrings("SELECT \"id\" FROM \"docs\" ORDER BY \"embedding\" <=> $1 DESC", q.sql);
    }
}

test "pgvector WHERE and ORDER BY keep PostgreSQL placeholder numbering in written order" {
    const allocator = std.testing.allocator;
    var s = try Select(allocator, Dialect.postgres, &.{.{ .table = null, .name = "id" }});
    defer s.deinit();
    _ = s.from(Table("docs"));
    // The WHERE clause is written first, so its two args are `$1`/`$2` and the
    // ORDER BY's query vector is `$3` — the order the args travel in, and the
    // thing a hand-rolled `$n` would get wrong.
    _ = try s.where(EQ("tenant_id", .{ .int = 7 }));
    _ = try s.where(VectorL2Distance("embedding", .{ .string = "[1,2,3]" }, .lt, .{ .float = 0.9 }));
    _ = try s.orderBy(OrderByVectorDistance("embedding", .l2, .{ .string = "[9,9,9]" }, false));
    const q = try s.query();
    try std.testing.expectEqualStrings(
        "SELECT \"id\" FROM \"docs\" WHERE \"tenant_id\" = $1 AND \"embedding\" <-> $2 < $3 ORDER BY \"embedding\" <-> $4",
        q.sql,
    );
    try std.testing.expectEqual(@as(usize, 4), q.args.len);
    try std.testing.expectEqual(@as(i64, 7), q.args[0].int);
    try std.testing.expectEqualStrings("[1,2,3]", q.args[1].string);
    try std.testing.expectEqual(@as(f64, 0.9), q.args[2].float);
    try std.testing.expectEqualStrings("[9,9,9]", q.args[3].string);
}

test "pgvector distance predicate composes inside AND" {
    const allocator = std.testing.allocator;
    const tenant = EQ("tenant_id", .{ .int = 7 });
    const near = VectorCosineDistance("embedding", .{ .string = "[1,2,3]" }, .lt, .{ .float = 0.2 });

    var s = try Select(allocator, Dialect.postgres, &.{.{ .table = null, .name = "id" }});
    defer s.deinit();
    _ = s.from(Table("docs"));
    _ = try s.where(And(&tenant, &near));
    const q = try s.query();
    // The distance fragment needs no parentheses of its own: PostgreSQL binds
    // `<->` tighter than `<`, so `("tenant_id" = $1 AND "embedding" <=> $2 < $3)`
    // is the only reading.
    try std.testing.expectEqualStrings(
        "SELECT \"id\" FROM \"docs\" WHERE (\"tenant_id\" = $1 AND \"embedding\" <=> $2 < $3)",
        q.sql,
    );
    try std.testing.expectEqual(@as(usize, 3), q.args.len);
}

test "pgvector distance SQL is dialect-blind: MySQL and SQLite render the same operators" {
    // The operators are pgvector's, and only PostgreSQL has pgvector. The
    // builders carry no dialect at construction time, so the same statement is
    // built for every dialect and the *server* is what rejects it — SQLite
    // with a token error, MySQL with a syntax error. That is deliberate (see
    // `Predicate.vector_distance`); this test pins that no dialect silently
    // rewrites the operator into something else, and that the placeholder
    // style is still the dialect's.
    const allocator = std.testing.allocator;
    const vec = Value{ .string = "[1,2,3]" };

    {
        var s = try Select(allocator, Dialect.sqlite, &.{.{ .table = null, .name = "id" }});
        defer s.deinit();
        _ = s.from(Table("docs"));
        _ = try s.where(VectorL2Distance("embedding", vec, .lt, .{ .float = 0.5 }));
        _ = try s.orderBy(OrderByVectorDistance("embedding", .l2, vec, false));
        const q = try s.query();
        try std.testing.expectEqualStrings(
            "SELECT \"id\" FROM \"docs\" WHERE \"embedding\" <-> ? < ? ORDER BY \"embedding\" <-> ?",
            q.sql,
        );
    }
    {
        var s = try Select(allocator, Dialect.mysql, &.{.{ .table = null, .name = "id" }});
        defer s.deinit();
        _ = s.from(Table("docs"));
        _ = try s.where(VectorL2Distance("embedding", vec, .lt, .{ .float = 0.5 }));
        _ = try s.orderBy(OrderByVectorDistance("embedding", .l2, vec, false));
        const q = try s.query();
        try std.testing.expectEqualStrings(
            "SELECT `id` FROM `docs` WHERE `embedding` <-> ? < ? ORDER BY `embedding` <-> ?",
            q.sql,
        );
    }
}

test "pgvector distance column is quoted, never interpolated" {
    const allocator = std.testing.allocator;
    var s = try Select(allocator, Dialect.postgres, &.{.{ .table = null, .name = "id" }});
    defer s.deinit();
    _ = s.from(Table("docs"));
    _ = try s.where(VectorL2Distance(
        "embedding\"; DROP TABLE docs; --",
        .{ .string = "[1]" },
        .lt,
        .{ .float = 0.5 },
    ));
    _ = try s.orderBy(OrderByVectorDistance("embedding\"; DROP TABLE docs; --", .l1, .{ .string = "[1]" }, false));
    const q = try s.query();
    try std.testing.expectEqualStrings(
        "SELECT \"id\" FROM \"docs\" WHERE \"embedding\"\"; DROP TABLE docs; --\" <-> $1 < $2 " ++
            "ORDER BY \"embedding\"\"; DROP TABLE docs; --\" <+> $3",
        q.sql,
    );
}

test "Raw predicate" {
    const allocator = std.testing.allocator;
    var s = try Select(allocator, Dialect.sqlite, &.{.{ .table = null, .name = "id" }});
    defer s.deinit();
    _ = s.from(Table("users"));
    _ = try s.where(Raw("age > 20"));
    const q = try s.query();
    // Parenthesised so an injected `AND …` cannot bind to one operand of a raw
    // `OR` (see the appendTo comment).
    try std.testing.expectEqualStrings("SELECT \"id\" FROM \"users\" WHERE (age > 20)", q.sql);
    try std.testing.expectEqual(@as(usize, 0), q.args.len);
}

test "RawArgs predicate splices bound args" {
    const allocator = std.testing.allocator;
    var s = try Select(allocator, Dialect.postgres, &.{.{ .table = null, .name = "id" }});
    defer s.deinit();
    _ = s.from(Table("coupon"));
    _ = try s.where(RawArgs("(total_num <= 0 OR receive_num < ?)", &.{.{ .int = 5 }}));
    _ = try s.where(EQ("app_id", .{ .int = 9 }));
    const q = try s.query();
    // The fragment carries its own parentheses here; the rendered pair is
    // redundant and harmless. What matters is that the injected `AND app_id = …`
    // is joined to the *whole* fragment, not to its last operand.
    try std.testing.expectEqualStrings("SELECT \"id\" FROM \"coupon\" WHERE ((total_num <= 0 OR receive_num < $1)) AND \"app_id\" = $2", q.sql);
    try std.testing.expectEqual(@as(usize, 2), q.args.len);
    try std.testing.expectEqual(@as(i64, 5), q.args[0].int);
    try std.testing.expectEqual(@as(i64, 9), q.args[1].int);
}

test "RawArgs predicate rejects marker/arg count mismatch" {
    const allocator = std.testing.allocator;
    var s = try Select(allocator, Dialect.sqlite, &.{.{ .table = null, .name = "id" }});
    defer s.deinit();
    _ = s.from(Table("users"));
    _ = try s.where(RawArgs("age > ? AND score < ?", &.{.{ .int = 1 }}));
    try std.testing.expectError(error.RawArgCountMismatch, s.query());
}

test "Subquery predicates" {
    const allocator = std.testing.allocator;

    // IN subquery
    var s1 = try Select(allocator, Dialect.sqlite, &.{.{ .table = null, .name = "id" }});
    defer s1.deinit();
    _ = s1.from(Table("users"));
    _ = try s1.where(InSubquery("id", "SELECT user_id FROM orders"));
    const q1 = try s1.query();
    try std.testing.expectEqualStrings("SELECT \"id\" FROM \"users\" WHERE \"id\" IN (SELECT user_id FROM orders)", q1.sql);

    // EXISTS subquery
    var s2 = try Select(allocator, Dialect.sqlite, &.{.{ .table = null, .name = "id" }});
    defer s2.deinit();
    _ = s2.from(Table("users"));
    _ = try s2.where(ExistsSubquery("SELECT 1 FROM orders WHERE orders.user_id = users.id"));
    const q2 = try s2.query();
    try std.testing.expectEqualStrings("SELECT \"id\" FROM \"users\" WHERE EXISTS (SELECT 1 FROM orders WHERE orders.user_id = users.id)", q2.sql);
}

test "FOR UPDATE and FOR SHARE" {
    const allocator = std.testing.allocator;

    var s1 = try Select(allocator, Dialect.sqlite, &.{.{ .table = null, .name = "id" }});
    defer s1.deinit();
    _ = s1.from(Table("users")).forUpdate();
    const q1 = try s1.query();
    try std.testing.expectEqualStrings("SELECT \"id\" FROM \"users\" FOR UPDATE", q1.sql);

    var s2 = try Select(allocator, Dialect.postgres, &.{.{ .table = null, .name = "id" }});
    defer s2.deinit();
    _ = s2.from(Table("users")).forShare();
    const q2 = try s2.query();
    try std.testing.expectEqualStrings("SELECT \"id\" FROM \"users\" FOR SHARE", q2.sql);
}

test "forUpdateWith row-lock variants" {
    const allocator = std.testing.allocator;

    // PostgreSQL: OF table + SKIP LOCKED.
    var s1 = try Select(allocator, Dialect.postgres, &.{.{ .table = null, .name = "id" }});
    defer s1.deinit();
    _ = s1.from(Table("users")).forUpdateWith(.{ .of = "users", .skip_locked = true });
    const q1 = try s1.query();
    try std.testing.expectEqualStrings("SELECT \"id\" FROM \"users\" FOR UPDATE OF \"users\" SKIP LOCKED", q1.sql);

    // MySQL 8+: NOWAIT, OF ignored (not supported by MySQL).
    var s2 = try Select(allocator, Dialect.mysql, &.{.{ .table = null, .name = "id" }});
    defer s2.deinit();
    _ = s2.from(Table("users")).forUpdateWith(.{ .of = "users", .nowait = true });
    const q2 = try s2.query();
    try std.testing.expectEqualStrings("SELECT `id` FROM `users` FOR UPDATE NOWAIT", q2.sql);

    // SQLite: no row locks — suffix collapses to plain FOR UPDATE.
    var s3 = try Select(allocator, Dialect.sqlite, &.{.{ .table = null, .name = "id" }});
    defer s3.deinit();
    _ = s3.from(Table("users")).forUpdateWith(.{ .of = "users", .skip_locked = true });
    const q3 = try s3.query();
    try std.testing.expectEqualStrings("SELECT \"id\" FROM \"users\" FOR UPDATE", q3.sql);
}

test "BulkUpdate SQL generation" {
    const allocator = std.testing.allocator;
    var u = BulkUpdateBuilder.init(allocator, Dialect.sqlite, "users");
    defer u.deinit();

    _ = try u.row(1);
    _ = try u.set("name", .{ .string = "alice" });
    _ = try u.set("age", .{ .int = 31 });
    _ = try u.row(2);
    _ = try u.set("name", .{ .string = "bob" });

    const q = try u.query();
    try std.testing.expectEqualStrings(
        "UPDATE \"users\" SET \"name\" = CASE \"id\" WHEN ? THEN ? WHEN ? THEN ? ELSE \"name\" END, \"age\" = CASE \"id\" WHEN ? THEN ? ELSE \"age\" END WHERE \"id\" IN (?, ?)",
        q.sql,
    );
    try std.testing.expectEqual(@as(usize, 8), q.args.len);
}

test "BulkDelete SQL generation" {
    const allocator = std.testing.allocator;
    var d = try BulkDeleteBuilder.init(allocator, Dialect.sqlite, "users");
    defer d.deinit();

    _ = try d.where(EQ("id", .{ .int = 1 }));
    _ = try d.next();
    _ = try d.where(EQ("id", .{ .int = 2 }));

    const q = try d.query();
    try std.testing.expectEqualStrings("DELETE FROM \"users\" WHERE \"id\" = ? OR \"id\" = ?", q.sql);
    try std.testing.expectEqual(@as(usize, 2), q.args.len);
}

test "BulkDelete with predicate groups" {
    const allocator = std.testing.allocator;
    var d = try BulkDeleteBuilder.init(allocator, Dialect.sqlite, "users");
    defer d.deinit();

    _ = try d.where(EQ("status", .{ .string = "inactive" }));
    _ = try d.where(GT("age", .{ .int = 30 }));
    _ = try d.next();
    _ = try d.where(EQ("status", .{ .string = "banned" }));

    const q = try d.query();
    try std.testing.expectEqualStrings("DELETE FROM \"users\" WHERE (\"status\" = ? AND \"age\" > ?) OR \"status\" = ?", q.sql);
    try std.testing.expectEqual(@as(usize, 3), q.args.len);
}

test "BulkDelete with no predicate is a named error, not a full-table DELETE" {
    const allocator = std.testing.allocator;

    // `init` installs one empty group. This shape may not render
    // `DELETE FROM "users"` with no WHERE.
    var d = try BulkDeleteBuilder.init(allocator, Dialect.sqlite, "users");
    defer d.deinit();

    try std.testing.expectError(error.NoPredicate, d.query());
    // The refusal happens before a byte is written, so the builder is still
    // empty: no half-statement is left behind for a later call to append to.
    try std.testing.expectEqualStrings("", d.b.query().sql);
    try std.testing.expectEqual(@as(usize, 0), d.b.query().args.len);
    // `takeQuery` shares the body, so it refuses the same shape the same way —
    // and hands out no owned statement either.
    try std.testing.expectError(error.NoPredicate, d.takeQuery());
    try std.testing.expectEqualStrings("", d.b.query().sql);

    // More groups with no predicates in them are the same shape: `next` grows
    // the group list without adding a constraint, so the group *list* being
    // non-empty must not read as "the statement constrains something".
    _ = try d.next();
    _ = try d.next();
    try std.testing.expectEqual(@as(usize, 3), d.groups.items.len);
    try std.testing.expectError(error.NoPredicate, d.query());
    try std.testing.expectError(error.NoPredicate, d.takeQuery());
    try std.testing.expectEqualStrings("", d.b.query().sql);
}

test "BulkDelete keeps a trailing empty group from swallowing the WHERE" {
    const allocator = std.testing.allocator;

    // Trailing empty groups are released and the predicate before them still
    // renders (this is the pre-existing behaviour, pinned because the empty-group
    // handling is now shared by `query` and `takeQuery`).
    {
        var d = try BulkDeleteBuilder.init(allocator, Dialect.sqlite, "users");
        defer d.deinit();
        _ = try d.where(EQ("id", .{ .int = 1 }));
        _ = try d.next();
        _ = try d.next();
        const q = try d.query();
        try std.testing.expectEqualStrings("DELETE FROM \"users\" WHERE \"id\" = ?", q.sql);
        try std.testing.expectEqual(@as(usize, 1), d.groups.items.len);
    }

    // The same through `takeQuery`, which used to carry its own copy of this.
    {
        var d = try BulkDeleteBuilder.init(allocator, Dialect.sqlite, "users");
        defer d.deinit();
        _ = try d.where(EQ("status", .{ .string = "gone" }));
        _ = try d.where(GT("age", .{ .int = 30 }));
        _ = try d.next();
        var q = try d.takeQuery();
        defer q.deinit();
        try std.testing.expectEqualStrings("DELETE FROM \"users\" WHERE (\"status\" = ? AND \"age\" > ?)", q.sql);
        try std.testing.expectEqual(@as(usize, 2), q.args.len);
    }

    // A `Next()` before the first `Where` leaves an empty group *in front of* a
    // populated one, which `Next()`-then-`Where()` in a loop produces naturally.
    // That is a populated delete, not a predicate-less one — and the empty group
    // contributes nothing, rather than rendering as `WHERE  OR …` (which is not
    // SQL at all).
    {
        var d = try BulkDeleteBuilder.init(allocator, Dialect.sqlite, "users");
        defer d.deinit();
        _ = try d.next();
        _ = try d.where(EQ("id", .{ .int = 7 }));
        _ = try d.next();
        _ = try d.next();
        _ = try d.where(EQ("id", .{ .int = 8 }));
        const q = try d.query();
        try std.testing.expectEqualStrings("DELETE FROM \"users\" WHERE \"id\" = ? OR \"id\" = ?", q.sql);
        try std.testing.expectEqual(@as(usize, 2), q.args.len);
    }

    // An explicitly asked-for "every row" predicate still renders, which is the
    // escape hatch the refusal message points at: the caller says it, not the
    // schema.
    {
        var d = try BulkDeleteBuilder.init(allocator, Dialect.sqlite, "users");
        defer d.deinit();
        _ = try d.where(Raw("1 = 1"));
        const q = try d.query();
        try std.testing.expectEqualStrings("DELETE FROM \"users\" WHERE (1 = 1)", q.sql);
    }
}

test "CTE WITH clause" {
    const allocator = std.testing.allocator;

    // Build a subquery to use as CTE
    var inner = try Select(allocator, Dialect.sqlite, &.{
        .{ .table = null, .name = "id" },
        .{ .table = null, .name = "name" },
    });
    defer inner.deinit();
    _ = inner.from(Table("users"));
    _ = try inner.where(GT("age", .{ .int = 18 }));
    const inner_query = try inner.takeQuery();

    // Build main query with CTE
    var s = try Select(allocator, Dialect.sqlite, &.{
        .{ .table = null, .name = "id" },
        .{ .table = null, .name = "name" },
    });
    defer s.deinit();
    try s.with("adults", inner_query);
    _ = s.from(Table("adults"));
    _ = try s.where(EQ("name", .{ .string = "alice" }));

    const q = try s.query();
    try std.testing.expectEqualStrings(
        "WITH \"adults\" AS (SELECT \"id\", \"name\" FROM \"users\" WHERE \"age\" > ?) SELECT \"id\", \"name\" FROM \"adults\" WHERE \"name\" = ?",
        q.sql,
    );
    // 2 args: 1 from CTE subquery (age > 18) + 1 from main (name = alice)
    try std.testing.expectEqual(@as(usize, 2), q.args.len);
    try std.testing.expectEqual(@as(i64, 18), q.args[0].int);
    try std.testing.expectEqualStrings("alice", q.args[1].string);
}

test "InChunked splits large IN lists" {
    const allocator = std.testing.allocator;
    var values: [1200]Value = undefined;
    for (&values, 0..) |*v, i| v.* = .{ .int = @intCast(i) };
    const preds = try InChunked(allocator, "id", &values, 500);
    defer allocator.free(preds);
    try std.testing.expectEqual(@as(usize, 3), preds.len);

    var b = Builder.init(allocator, Dialect.sqlite);
    defer b.deinit();
    for (preds, 0..) |p, i| {
        if (i > 0) try b.writeString(" OR ");
        try p.appendTo(&b);
    }
    const q = b.query();
    try std.testing.expectEqual(@as(usize, 1200), q.args.len);
    try std.testing.expect(std.mem.indexOf(u8, q.sql, "OR") != null);
}

test "appendEqUnlessPresent dedupes the pair, never the column alone" {
    const allocator = std.testing.allocator;
    var list = std.array_list.Managed(Predicate).init(allocator);
    defer list.deinit();

    try appendEqUnlessPresent(&list, "app_id", .{ .int = 1 });
    try std.testing.expectEqual(@as(usize, 1), list.items.len);

    // Identical pair: idempotent, so running an interceptor twice (or an
    // explicit predicate plus an injected one with the same value) does not
    // duplicate the parameter.
    try appendEqUnlessPresent(&list, "app_id", .{ .int = 1 });
    try std.testing.expectEqual(@as(usize, 1), list.items.len);

    // Same column, different value: MUST be kept. Dropping it would let a
    // caller predicate suppress an interceptor-injected tenant value, turning
    // a query predicate into a way to escape tenant scoping.
    try appendEqUnlessPresent(&list, "app_id", .{ .int = 2 });
    try std.testing.expectEqual(@as(usize, 2), list.items.len);

    // Different column, and string payloads compared by content.
    try appendEqUnlessPresent(&list, "tenant_id", .{ .int = 1 });
    try std.testing.expectEqual(@as(usize, 3), list.items.len);
    try appendEqUnlessPresent(&list, "region", .{ .string = "eu" });
    try appendEqUnlessPresent(&list, "region", .{ .string = "eu" });
    try std.testing.expectEqual(@as(usize, 4), list.items.len);
    try appendEqUnlessPresent(&list, "region", .{ .string = "us" });
    try std.testing.expectEqual(@as(usize, 5), list.items.len);
}

test "TableBuilder alias renders in FROM and JOIN; null alias stays byte-identical" {
    const allocator = std.testing.allocator;

    // Aliased FROM and JOIN: the alias is quoted (`"order" "o"`), matching how
    // the qualifier appears in column references and how `zent.scope` renders
    // one — an unquoted alias would fold differently on MySQL.
    var s = try Select(allocator, Dialect.sqlite, &.{
        .{ .table = "o", .name = "id" },
        .{ .table = "c", .name = "id", .alias = "c__id" },
    });
    defer s.deinit();
    _ = s.from(.{ .name = "order", .alias = "o" });
    _ = try s.join(.{
        .kind = .left,
        .table = .{ .name = "customer", .alias = "c" },
        .on_columns = .{
            .left = "id",
            .left_qualifier = "c",
            .right = "customer_id",
            .right_qualifier = "o",
        },
    });
    const q = try s.query();
    try std.testing.expectEqualStrings(
        "SELECT \"o\".\"id\", \"c\".\"id\" AS \"c__id\" FROM \"order\" \"o\" LEFT JOIN \"customer\" \"c\" ON \"c\".\"id\" = \"o\".\"customer_id\"",
        q.sql,
    );

    // The pre-alias form is unchanged: the alias column is new, the old
    // shape renders exactly the bytes it always did.
    var plain = try Select(allocator, Dialect.sqlite, &.{.{ .table = null, .name = "id" }});
    defer plain.deinit();
    _ = plain.from(Table("users"));
    const pq = try plain.query();
    try std.testing.expectEqualStrings("SELECT \"id\" FROM \"users\"", pq.sql);
}

test "ColumnEQ falls back to unqualified dotted identifiers" {
    const allocator = std.testing.allocator;
    var s = try Select(allocator, Dialect.mysql, &.{.{ .table = "o", .name = "id" }});
    defer s.deinit();
    _ = s.from(Table("orders"));
    _ = try s.join(.{
        .kind = .inner,
        .table = .{ .name = "customer", .alias = "buyer" },
        .on_columns = .{ .left = "buyer.id", .right = "o.customer_id" },
    });
    const q = try s.query();
    // A dotted side carries its own qualifier (qualifiedIdent); the other
    // renders with the MySQL quote character.
    try std.testing.expectEqualStrings(
        "SELECT `o`.`id` FROM `orders` INNER JOIN `customer` `buyer` ON `buyer`.`id` = `o`.`customer_id`",
        q.sql,
    );
}

test "qualified WHERE predicates render with their qualifier" {
    const allocator = std.testing.allocator;
    var s = try Select(allocator, Dialect.sqlite, &.{.{ .table = "o", .name = "id" }});
    defer s.deinit();
    _ = s.from(Table("orders"));
    _ = try s.where(EQ("amount", .{ .int = 3 }));
    // Render-time qualification: the plain predicate renders bare, the
    // qualified one with its alias, both AND-joined in append order.
    _ = try s.whereQualified(IsNull("deleted_at"), "c");
    _ = try s.whereQualified(EQ("app_id", .{ .int = 9 }), "c");
    const q = try s.query();
    try std.testing.expectEqualStrings(
        "SELECT \"o\".\"id\" FROM \"orders\" WHERE \"amount\" = ? AND \"c\".\"deleted_at\" IS NULL AND \"c\".\"app_id\" = ?",
        q.sql,
    );
    try std.testing.expectEqual(@as(usize, 2), q.args.len);

    // PostgreSQL: plain predicates render first and take the earlier
    // placeholders; the qualified ones follow, so placeholder numbering stays
    // in SQL order end to end regardless of the order the caller appended.
    var pg = try Select(allocator, Dialect.postgres, &.{.{ .table = "o", .name = "id" }});
    defer pg.deinit();
    _ = pg.from(Table("orders"));
    _ = try pg.whereQualified(IsNull("deleted_at"), "c");
    _ = try pg.where(EQ("amount", .{ .int = 3 }));
    const pgq = try pg.query();
    try std.testing.expectEqualStrings(
        "SELECT \"o\".\"id\" FROM \"orders\" WHERE \"amount\" = $1 AND \"c\".\"deleted_at\" IS NULL",
        pgq.sql,
    );
    try std.testing.expectEqual(@as(usize, 1), pgq.args.len);
}

test "UpdateBuilder.join renders UPDATE…FROM on SQLite/PostgreSQL and JOIN on MySQL" {
    const allocator = std.testing.allocator;
    const join_spec = Join{
        .kind = .inner,
        .table = .{ .name = "customer", .alias = "c" },
        .on_columns = .{
            .left = "buyer_id",
            .left_qualifier = "o",
            .right = "id",
            .right_qualifier = "c",
        },
    };

    {
        var u = Update(allocator, Dialect.sqlite, "orders");
        defer u.deinit();
        _ = u.as("o");
        _ = try u.join(join_spec);
        _ = try u.set("o.status", .{ .string = "done" });
        _ = try u.where(EQ("c.name", .{ .string = "alice" }));
        const q = try u.query();
        try std.testing.expectEqualStrings(
            "UPDATE \"orders\" AS \"o\" SET \"status\" = ? FROM \"customer\" \"c\" WHERE \"o\".\"buyer_id\" = \"c\".\"id\" AND \"c\".\"name\" = ?",
            q.sql,
        );
        try std.testing.expectEqual(@as(usize, 2), q.args.len);
    }

    {
        var u = Update(allocator, Dialect.postgres, "orders");
        defer u.deinit();
        _ = u.as("o");
        _ = try u.join(join_spec);
        _ = try u.set("o.status", .{ .string = "done" });
        _ = try u.where(EQ("c.name", .{ .string = "alice" }));
        const q = try u.query();
        try std.testing.expectEqualStrings(
            "UPDATE \"orders\" AS \"o\" SET \"status\" = $1 FROM \"customer\" \"c\" WHERE \"o\".\"buyer_id\" = \"c\".\"id\" AND \"c\".\"name\" = $2",
            q.sql,
        );
    }

    {
        var u = Update(allocator, Dialect.mysql, "orders");
        defer u.deinit();
        _ = u.as("o");
        _ = try u.join(join_spec);
        _ = try u.set("o.status", .{ .string = "done" });
        _ = try u.where(EQ("c.name", .{ .string = "alice" }));
        const q = try u.query();
        try std.testing.expectEqualStrings(
            "UPDATE `orders` AS `o` INNER JOIN `customer` `c` ON `o`.`buyer_id` = `c`.`id` SET `o`.`status` = ? WHERE `c`.`name` = ?",
            q.sql,
        );
    }

    // Single-table path stays byte-identical (no alias, no joins).
    {
        var u = Update(allocator, Dialect.sqlite, "orders");
        defer u.deinit();
        _ = try u.set("status", .{ .string = "done" });
        _ = try u.where(EQ("id", .{ .int = 1 }));
        const q = try u.query();
        try std.testing.expectEqualStrings(
            "UPDATE \"orders\" SET \"status\" = ? WHERE \"id\" = ?",
            q.sql,
        );
    }

    // whereQualified appends after plain wheres / folded ONs.
    {
        var u = Update(allocator, Dialect.sqlite, "orders");
        defer u.deinit();
        _ = u.as("o");
        _ = try u.join(join_spec);
        _ = try u.set("o.status", .{ .string = "done" });
        _ = try u.whereQualified(IsNull("deleted_at"), "c");
        const q = try u.query();
        try std.testing.expectEqualStrings(
            "UPDATE \"orders\" AS \"o\" SET \"status\" = ? FROM \"customer\" \"c\" WHERE \"o\".\"buyer_id\" = \"c\".\"id\" AND \"c\".\"deleted_at\" IS NULL",
            q.sql,
        );
    }
}

test "MySQL like_escaped doubles backslashes and escapes quote escape char" {
    const allocator = std.testing.allocator;

    // MySQL default NO_BACKSLASH_ESCAPES=OFF interprets `\` inside string
    // literals, so a payload with `\'` or a trailing `\` must double every
    // backslash in the pattern (MySQL uses `!` as the LIKE ESCAPE char).
    {
        var b = Builder.init(allocator, Dialect.mysql);
        defer b.deinit();
        try ContainsEscaped("name", "\\' OR 1=1 -- ").appendTo(&b);
        try std.testing.expectEqualStrings(
            "`name` LIKE '%\\\\'' OR 1=1 -- %' ESCAPE '!'",
            b.query().sql,
        );
    }
    // Trailing backslash suffix must not escape the closing quote on MySQL.
    {
        var b = Builder.init(allocator, Dialect.mysql);
        defer b.deinit();
        try HasSuffixEscaped("name", "\\").appendTo(&b);
        try std.testing.expectEqualStrings(
            "`name` LIKE '%\\\\' ESCAPE '!'",
            b.query().sql,
        );
    }
    // Single-quote as custom escape char on non-MySQL falls back to `\` so
    // `ESCAPE '...'` cannot terminate early.
    for ([_]Dialect{ Dialect.sqlite, Dialect.postgres }) |d| {
        var b = Builder.init(allocator, d);
        defer b.deinit();
        const p: Predicate = .{ .like_escaped = .{
            .column = "name",
            .needle = "a%b",
            .escape = '\'',
            .mode = .contains,
        } };
        try p.appendTo(&b);
        try std.testing.expectEqualStrings(
            "\"name\" LIKE '%a\\%b%' ESCAPE '\\'",
            b.query().sql,
        );
    }
    // SQLite & PostgreSQL follow standard_conforming_strings (no `\` doubling
    // beyond LIKE-escaping the escape char itself).
    for ([_]Dialect{ Dialect.sqlite, Dialect.postgres }) |d| {
        var b = Builder.init(allocator, d);
        defer b.deinit();
        try ContainsEscaped("name", "\\'").appendTo(&b);
        try std.testing.expectEqualStrings(
            "\"name\" LIKE '%\\\\''%' ESCAPE '\\'",
            b.query().sql,
        );
    }
}

test "OrIn parenthesizes multi-chunk OR chains and empty In/NotIn/OrIn emit valid SQL" {
    const allocator = std.testing.allocator;

    // 1. Multi-chunk OrIn combined with AND tenant_id = ? MUST wrap the OR
    //    chunks in parens so earlier chunks cannot bypass tenant scoping.
    var s = try Select(allocator, Dialect.sqlite, &.{.{ .table = null, .name = "id" }});
    defer s.deinit();
    _ = s.from(Table("orders"));
    const c1 = [_]Value{ .{ .int = 1 }, .{ .int = 2 } };
    const c2 = [_]Value{ .{ .int = 3 }, .{ .int = 4 } };
    const chunks = [_][]const Value{ &c1, &c2 };
    _ = try s.where(OrIn("id", &chunks));
    _ = try s.where(EQ("tenant_id", .{ .int = 99 }));
    const q = try s.query();
    try std.testing.expectEqualStrings(
        "SELECT \"id\" FROM \"orders\" WHERE (\"id\" IN (?, ?) OR \"id\" IN (?, ?)) AND \"tenant_id\" = ?",
        q.sql,
    );
    try std.testing.expectEqual(@as(usize, 5), q.args.len);

    // 2. Empty In / NotIn / OrIn emit valid portable boolean constants (never `IN ()`).
    {
        var b = Builder.init(allocator, Dialect.postgres);
        defer b.deinit();
        try In("id", &.{}).appendTo(&b);
        try std.testing.expectEqualStrings("1 = 0", b.query().sql);
    }
    {
        var b = Builder.init(allocator, Dialect.mysql);
        defer b.deinit();
        try NotIn("id", &.{}).appendTo(&b);
        try std.testing.expectEqualStrings("1 = 1", b.query().sql);
    }
    {
        var b = Builder.init(allocator, Dialect.postgres);
        defer b.deinit();
        try OrIn("id", &.{}).appendTo(&b);
        try std.testing.expectEqualStrings("1 = 0", b.query().sql);
    }
}

test "appendQualifiedPred qualifies IN, comparisons, LIKE, vector distance, and compound trees" {
    const allocator = std.testing.allocator;

    // DataScopeFilter (.dept_custom / .dept_and_child) emits `.in`, which
    // must qualify on joins so tables sharing `dept_id` do not collide.
    {
        var b = Builder.init(allocator, Dialect.postgres);
        defer b.deinit();
        const vals = [_]Value{ .{ .int = 3 }, .{ .int = 4 } };
        try appendQualifiedPred(&b, In("dept_id", &vals), "d");
        try std.testing.expectEqualStrings("\"d\".\"dept_id\" IN ($1, $2)", b.query().sql);
    }

    // Compound AND / OR / NOT and comparison / LIKE / EQFold shapes recurse.
    {
        var b = Builder.init(allocator, Dialect.sqlite);
        defer b.deinit();
        const lhs = GT("age", .{ .int = 18 });
        const rhs = ContainsEscaped("name", "ali");
        const neg = NE("status", .{ .string = "banned" });
        const not_neg = Not(&neg);
        const or_node = Or(&lhs, &rhs);
        const combined = And(&or_node, &not_neg);
        try appendQualifiedPred(&b, combined, "t");
        try std.testing.expectEqualStrings(
            "((\"t\".\"age\" > ? OR \"t\".\"name\" LIKE '%ali%' ESCAPE '\\') AND NOT \"t\".\"status\" <> ?)",
            b.query().sql,
        );
    }

    // Already-qualified columns stay untouched, and `in_select` qualifies only
    // the outer column while keeping inner subquery predicates on the inner table.
    {
        var b = Builder.init(allocator, Dialect.postgres);
        defer b.deinit();
        const inner_preds = [_]Predicate{EQ("active", .{ .bool = true })};
        try appendQualifiedPred(&b, InSelect("org_id", "orgs", "id", &inner_preds), "o");
        try std.testing.expectEqualStrings(
            "\"o\".\"org_id\" IN (SELECT \"id\" FROM \"orgs\" WHERE \"active\" = $1)",
            b.query().sql,
        );
    }
}

test "Selector.with rejects outer dialect mismatch and appendRebasedSql skips quoted $N literals" {
    const allocator = std.testing.allocator;

    // 1. Mismatched CTE dialect vs outer Selector dialect is rejected.
    {
        var inner = try Select(allocator, Dialect.sqlite, &.{.{ .table = null, .name = "id" }});
        defer inner.deinit();
        _ = inner.from(Table("users"));
        const inner_q = try inner.takeQuery();
        errdefer inner_q.deinit();

        var outer = try Select(allocator, Dialect.postgres, &.{.{ .table = null, .name = "id" }});
        defer outer.deinit();
        try std.testing.expectError(error.DialectMismatch, outer.with("u", inner_q));
        inner_q.deinit();
    }

    // 2. Two PostgreSQL CTEs where the second contains `$1` inside a quoted
    //    string literal (`ContainsEscaped`) alongside a real `$1` parameter.
    {
        var c1 = try Select(allocator, Dialect.postgres, &.{.{ .table = null, .name = "id" }});
        defer c1.deinit();
        _ = c1.from(Table("a"));
        _ = try c1.where(EQ("x", .{ .int = 10 }));
        const q1 = try c1.takeQuery();

        var c2 = try Select(allocator, Dialect.postgres, &.{.{ .table = null, .name = "id" }});
        defer c2.deinit();
        _ = c2.from(Table("b"));
        _ = try c2.where(ContainsEscaped("note", "costs $10"));
        _ = try c2.where(EQ("y", .{ .int = 20 }));
        const q2 = try c2.takeQuery();

        var outer = try Select(allocator, Dialect.postgres, &.{.{ .table = null, .name = "id" }});
        defer outer.deinit();
        try outer.with("c1", q1);
        try outer.with("c2", q2);
        _ = outer.from(Table("c2"));
        const full = try outer.query();

        // Real `$1` in c2 rebases to `$2`; literal `'$10'` inside LIKE stays untouched.
        try std.testing.expect(std.mem.indexOf(u8, full.sql, "'%costs $10%'") != null);
        try std.testing.expect(std.mem.indexOf(u8, full.sql, "\"y\" = $2") != null);
        try std.testing.expectEqual(@as(usize, 2), full.args.len);
    }
}

test "Pass 24 builder regressions: Table.c alias, Join ON, Order qualified, idempotent query, InsertOrReplace, InChunked, Update outer join, CTE rebase" {
    const allocator = std.testing.allocator;

    // 1. TableBuilder.c uses alias when present
    const aliased = TableBuilder{ .name = "users", .alias = "u" };
    try std.testing.expectEqualStrings("u", aliased.c("id").table.?);

    // 2. Join.appendTo handles on_qualified-only and on_columns + on together
    {
        var sel = try Select(allocator, Dialect.sqlite, &.{.{ .table = "u", .name = "id" }});
        defer sel.deinit();
        _ = sel.from(aliased);
        const qp = [_]QualPred{.{ .pred = EQ("active", .{ .bool = true }), .qualifier = "p" }};
        try sel.joins.append(.{
            .kind = .inner,
            .table = .{ .name = "profiles", .alias = "p" },
            .on_qualified = &qp,
        });
        const q = try sel.query();
        try std.testing.expect(std.mem.indexOf(u8, q.sql, "ON  AND") == null);
        try std.testing.expect(std.mem.indexOf(u8, q.sql, "ON \"p\".\"active\" = ?") != null);
        // Idempotent second call produces identical SQL and arg count.
        const q2 = try sel.query();
        try std.testing.expectEqualStrings(q.sql, q2.sql);
        try std.testing.expectEqual(q.args.len, q2.args.len);
    }
    {
        var sel = try Select(allocator, Dialect.sqlite, &.{.{ .table = "u", .name = "id" }});
        defer sel.deinit();
        _ = sel.from(aliased);
        try sel.joins.append(.{
            .kind = .left,
            .table = .{ .name = "posts", .alias = "p" },
            .on_columns = .{ .left = "u.id", .right = "p.user_id" },
            .on = EQ("p.published", .{ .bool = true }),
        });
        const q = try sel.query();
        try std.testing.expect(std.mem.indexOf(u8, q.sql, "\"u\".\"id\" = \"p\".\"user_id\" AND \"p\".\"published\" = ?") != null);
    }

    // 3. Order.appendTo splits qualified column names
    {
        var sel = try Select(allocator, Dialect.sqlite, &.{.{ .table = "u", .name = "id" }});
        defer sel.deinit();
        _ = sel.from(aliased);
        _ = try sel.orderBy(.{ .column = .{ .name = "u.created_at", .desc = true } });
        const q = try sel.query();
        try std.testing.expect(std.mem.indexOf(u8, q.sql, "ORDER BY \"u\".\"created_at\" DESC") != null);
    }

    // 4. InsertOrReplace dialect dispatch
    {
        var ins_my = InsertOrReplace(allocator, Dialect.mysql, "users");
        defer ins_my.deinit();
        _ = try ins_my.columns(&.{"name"});
        _ = try ins_my.values(&.{.{ .string = "a" }});
        const q_my = try ins_my.query();
        try std.testing.expect(std.mem.startsWith(u8, q_my.sql, "REPLACE INTO "));

        var ins_pg = InsertOrReplace(allocator, Dialect.postgres, "users");
        defer ins_pg.deinit();
        _ = try ins_pg.columns(&.{"name"});
        _ = try ins_pg.values(&.{.{ .string = "a" }});
        try std.testing.expectError(error.UnsupportedDialect, ins_pg.query());
    }

    // 5. UpdateBuilder rejects non-inner joins on PG/SQLite
    {
        var ub = Update(allocator, Dialect.postgres, "orders");
        defer ub.deinit();
        _ = try ub.set("status", .{ .string = "done" });
        try ub.joins.append(.{
            .kind = .left,
            .table = Table("customers"),
            .on_columns = .{ .left = "orders.customer_id", .right = "customers.id" },
        });
        try std.testing.expectError(error.UnsupportedJoinKind, ub.query());
    }

    // 6. InChunked rejects chunk_size == 0
    {
        const vals = [_]Value{.{ .int = 1 }};
        try std.testing.expectError(error.InvalidChunkSize, InChunked(allocator, "id", &vals, 0));
    }

    // 7. appendRebasedSql skips comments, dollar quotes, $0, and ident-attached $1; CTE honors arg_base
    {
        var b = Builder.init(allocator, Dialect.postgres);
        defer b.deinit();
        try appendRebasedSql(&b, "SELECT $1, $0, col$1, $$ $1 $$, /* $1 /* $2 */ */ -- $1\n $2", 5);
        try std.testing.expectEqualStrings(
            "SELECT $6, $0, col$1, $$ $1 $$, /* $1 /* $2 */ */ -- $1\n $7",
            b.buffer.items,
        );
    }
    {
        var c1 = try Select(allocator, Dialect.postgres, &.{.{ .table = null, .name = "id" }});
        defer c1.deinit();
        _ = c1.from(Table("a"));
        _ = try c1.where(EQ("x", .{ .int = 1 }));
        const q1 = try c1.takeQuery();

        var outer = try Select(allocator, Dialect.postgres, &.{.{ .table = null, .name = "id" }});
        defer outer.deinit();
        outer.b.arg_base = 3;
        try outer.with("c1", q1);
        _ = outer.from(Table("c1"));
        const full = try outer.query();
        try std.testing.expect(std.mem.indexOf(u8, full.sql, "\"x\" = $4") != null);
    }
}

test "appendExprWithArgs skips quotes, comments, and PG dollar-quotes" {
    const allocator = std.testing.allocator;

    // 1. Single-quoted literal containing `?` + doubled quote escape + real arg.
    {
        var b = Builder.init(allocator, Dialect.postgres);
        defer b.deinit();
        try appendExprWithArgs(&b, "coalesce(note, 'missing?', 'it''s ?') = ?", &.{.{ .string = "ok" }});
        try std.testing.expectEqualStrings("coalesce(note, 'missing?', 'it''s ?') = $1", b.query().sql);
        try std.testing.expectEqual(@as(usize, 1), b.query().args.len);
    }

    // 2. PostgreSQL E'...' backslash-escaped quote + dollar-quoted strings + JSONB/quoted `?` literals + #> operator.
    {
        var b = Builder.init(allocator, Dialect.postgres);
        defer b.deinit();
        try appendExprWithArgs(
            &b,
            "E'it\\'s ?' || $$?$$ || $tag$still ?$tag$ || (meta #> '{a}') ->> '?' = ?",
            &.{.{ .string = "v" }},
        );
        try std.testing.expectEqualStrings(
            "E'it\\'s ?' || $$?$$ || $tag$still ?$tag$ || (meta #> '{a}') ->> '?' = $1",
            b.query().sql,
        );
        try std.testing.expectEqual(@as(usize, 1), b.query().args.len);
    }

    // 3. Comments: `-- ?\n`, `/* ? */`, and PG nested `/* /* ? */ ? */`.
    {
        var b = Builder.init(allocator, Dialect.postgres);
        defer b.deinit();
        try appendExprWithArgs(&b, "-- ?\n/* ? /* ? */ ? */ \"col?\" = ?", &.{.{ .int = 9 }});
        try std.testing.expectEqualStrings("-- ?\n/* ? /* ? */ ? */ \"col?\" = $1", b.query().sql);
        try std.testing.expectEqual(@as(usize, 1), b.query().args.len);
    }

    // 4. MySQL backslash escape in '...', backtick identifier, and `# ?\n` comment.
    {
        var b = Builder.init(allocator, Dialect.mysql);
        defer b.deinit();
        try appendExprWithArgs(&b, "# ?\n`col?` = CONCAT('it\\'s ?', ?)", &.{.{ .string = "!" }});
        try std.testing.expectEqualStrings("# ?\n`col?` = CONCAT('it\\'s ?', ?)", b.query().sql);
        try std.testing.expectEqual(@as(usize, 1), b.query().args.len);
    }

    // 5. Quoted `?` is not a placeholder, so supplying an arg returns ExprArgMismatch.
    {
        var b = Builder.init(allocator, Dialect.sqlite);
        defer b.deinit();
        try std.testing.expectError(error.ExprArgMismatch, appendExprWithArgs(&b, "note = 'missing?'", &.{.{ .int = 1 }}));
    }
}

test "Builder.qualifiedIdent quotes every dot-separated segment across dialects" {
    const allocator = std.testing.allocator;

    const cases = [_]struct { dialect: Dialect, expected: []const u8 }{
        .{ .dialect = Dialect.sqlite, .expected = "\"analytics\".\"orders\".\"id\"" },
        .{ .dialect = Dialect.postgres, .expected = "\"analytics\".\"orders\".\"id\"" },
        .{ .dialect = Dialect.mysql, .expected = "`analytics`.`orders`.`id`" },
    };
    for (cases) |tc| {
        var b = Builder.init(allocator, tc.dialect);
        defer b.deinit();
        try b.qualifiedIdent("analytics.orders.id");
        try std.testing.expectEqualStrings(tc.expected, b.query().sql);
    }
}

test "Selector CTE emits columns and materialized clauses" {
    const allocator = std.testing.allocator;

    // PostgreSQL: columns + MATERIALIZED + NOT MATERIALIZED.
    {
        var sub1 = try Select(allocator, Dialect.postgres, &.{.{ .table = null, .name = "id" }});
        defer sub1.deinit();
        _ = sub1.from(Table("orders"));
        const q1 = try sub1.takeQuery();

        var sub2 = try Select(allocator, Dialect.postgres, &.{.{ .table = null, .name = "id" }});
        defer sub2.deinit();
        _ = sub2.from(Table("users"));
        const q2 = try sub2.takeQuery();

        var outer = try Select(allocator, Dialect.postgres, &.{.{ .table = null, .name = "oid" }});
        defer outer.deinit();
        try outer.ctes.append(.{
            .name = "recent",
            .columns = &.{ "oid", "uid" },
            .query = q1,
            .materialized = true,
        });
        try outer.ctes.append(.{
            .name = "active",
            .columns = &.{},
            .query = q2,
            .materialized = false,
        });
        _ = outer.from(Table("recent"));
        const full = try outer.query();
        try std.testing.expectEqualStrings(
            "WITH \"recent\" (\"oid\", \"uid\") AS MATERIALIZED (SELECT \"id\" FROM \"orders\"), \"active\" AS NOT MATERIALIZED (SELECT \"id\" FROM \"users\") SELECT \"oid\" FROM \"recent\"",
            full.sql,
        );
    }

    // SQLite: supports MATERIALIZED / NOT MATERIALIZED too.
    {
        var sub = try Select(allocator, Dialect.sqlite, &.{.{ .table = null, .name = "id" }});
        defer sub.deinit();
        _ = sub.from(Table("orders"));
        const q = try sub.takeQuery();

        var outer = try Select(allocator, Dialect.sqlite, &.{.{ .table = null, .name = "oid" }});
        defer outer.deinit();
        try outer.ctes.append(.{
            .name = "recent",
            .columns = &.{"oid"},
            .query = q,
            .materialized = true,
        });
        _ = outer.from(Table("recent"));
        try std.testing.expectEqualStrings(
            "WITH \"recent\" (\"oid\") AS MATERIALIZED (SELECT \"id\" FROM \"orders\") SELECT \"oid\" FROM \"recent\"",
            (try outer.query()).sql,
        );
    }

    // MySQL: emits columns, omits MATERIALIZED keyword (unsupported on MySQL).
    {
        var sub = try Select(allocator, Dialect.mysql, &.{.{ .table = null, .name = "id" }});
        defer sub.deinit();
        _ = sub.from(Table("orders"));
        const q = try sub.takeQuery();

        var outer = try Select(allocator, Dialect.mysql, &.{.{ .table = null, .name = "oid" }});
        defer outer.deinit();
        try outer.ctes.append(.{
            .name = "recent",
            .columns = &.{"oid"},
            .query = q,
            .materialized = true,
        });
        _ = outer.from(Table("recent"));
        try std.testing.expectEqualStrings(
            "WITH `recent` (`oid`) AS (SELECT `id` FROM `orders`) SELECT `oid` FROM `recent`",
            (try outer.query()).sql,
        );
    }
}

test "BulkUpdateBuilder.set overwrites duplicate column on same row (last-write-wins)" {
    const allocator = std.testing.allocator;
    var u = BulkUpdateBuilder.init(allocator, Dialect.sqlite, "users");
    defer u.deinit();

    _ = try u.row(1);
    _ = try u.set("name", .{ .string = "first" });
    _ = try u.set("age", .{ .int = 20 });
    _ = try u.set("name", .{ .string = "second" });
    _ = try u.row(2);
    _ = try u.set("name", .{ .string = "bob" });

    const q = try u.query();
    try std.testing.expectEqualStrings(
        "UPDATE \"users\" SET \"name\" = CASE \"id\" WHEN ? THEN ? WHEN ? THEN ? ELSE \"name\" END, \"age\" = CASE \"id\" WHEN ? THEN ? ELSE \"age\" END WHERE \"id\" IN (?, ?)",
        q.sql,
    );
    try std.testing.expectEqual(@as(usize, 8), q.args.len);
    try std.testing.expectEqualStrings("second", q.args[1].string);
    try std.testing.expectEqualStrings("bob", q.args[3].string);
    try std.testing.expectEqual(@as(i64, 20), q.args[5].int);
}

test "Selector lock options reject SKIP LOCKED + NOWAIT and switch cleanly between forUpdate/forShare" {
    const allocator = std.testing.allocator;

    // SKIP LOCKED + NOWAIT together is a conflict on every dialect.
    for ([_]Dialect{ Dialect.postgres, Dialect.mysql, Dialect.sqlite }) |d| {
        var s = try Select(allocator, d, &.{.{ .table = null, .name = "id" }});
        defer s.deinit();
        _ = s.from(Table("users")).forUpdateWith(.{ .skip_locked = true, .nowait = true });
        try std.testing.expectError(error.ConflictingLockOptions, s.query());
    }

    // forShare() after forUpdateWith(...) clears for_update and all lock modifiers.
    {
        var s = try Select(allocator, Dialect.postgres, &.{.{ .table = null, .name = "id" }});
        defer s.deinit();
        _ = s.from(Table("users"))
            .forUpdateWith(.{ .of = "users", .skip_locked = true })
            .forShare();
        try std.testing.expectEqualStrings("SELECT \"id\" FROM \"users\" FOR SHARE", (try s.query()).sql);
    }

    // forUpdate() and forUpdateWith() after forShare() clear for_share.
    {
        var s1 = try Select(allocator, Dialect.postgres, &.{.{ .table = null, .name = "id" }});
        defer s1.deinit();
        _ = s1.from(Table("users")).forShare().forUpdate();
        try std.testing.expectEqualStrings("SELECT \"id\" FROM \"users\" FOR UPDATE", (try s1.query()).sql);
        try std.testing.expect(!s1.for_share);

        var s2 = try Select(allocator, Dialect.postgres, &.{.{ .table = null, .name = "id" }});
        defer s2.deinit();
        _ = s2.from(Table("users")).forShare().forUpdateWith(.{ .nowait = true });
        try std.testing.expectEqualStrings("SELECT \"id\" FROM \"users\" FOR UPDATE NOWAIT", (try s2.query()).sql);
        try std.testing.expect(!s2.for_share);
    }
}
