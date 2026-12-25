const std = @import("std");
/// The IR types themselves live in `src/ir.zig` — declared there so the two
/// consumers (`codegen`, `graph`) can both import them without importing each
/// other. Re-exported here because `buildGraph` is what fills them in and every
/// existing `@import("codegen/graph.zig").TypeInfo` keeps working.
pub const FieldInfo = @import("../ir.zig").FieldInfo;
pub const EdgeInfo = @import("../ir.zig").EdgeInfo;
pub const IndexInfo = @import("../ir.zig").IndexInfo;
pub const TypeInfo = @import("../ir.zig").TypeInfo;

const budget = @import("../base/budget.zig");
const field_mod = @import("../core/field.zig");
const edge_mod = @import("../core/edge.zig");
const index_mod = @import("../core/index.zig");
const Dialect = @import("../base/dialect.zig").Dialect;
const Policy = @import("../privacy/policy.zig").Policy;
const Annotation = @import("../core/schema.zig").Annotation;
const graph_step = @import("../base/step.zig");
const value = @import("../base/value.zig");

/// Resolve a user-supplied field name to its SQL column name. Falls back to
/// `field_name` unchanged when no field matches, so raw column names keep
/// working. Use this wherever a field-name argument is about to be emitted as
/// a SQL identifier.
pub fn columnName(comptime info: TypeInfo, field_name: []const u8) []const u8 {
    inline for (info.fields) |f| {
        if (std.mem.eql(u8, f.name, field_name)) return f.column_name;
    }
    return field_name;
}

/// SQL column backing the primary key (honors `StorageKey` on the PK field).
pub fn pkColumn(comptime info: TypeInfo) []const u8 {
    return columnName(info, info.pk_field);
}

/// SQL column backing soft-delete (`deleted_at`, honoring `StorageKey`).
pub fn softDeleteColumn(comptime info: TypeInfo) []const u8 {
    return columnName(info, "deleted_at");
}

/// Resolve an edge's target inside this graph, or fail with a message that
/// names the edge, the source type and the target type.
///
/// The plain `TypeInfo not found: Payment` that a missing target used to
/// produce left the caller to work out *which* edge was at fault and why the
/// type was not in scope. A cross-graph edge is the common cause and it is a
/// hard wall, not an oversight: an entity whose edge leaves its graph cannot
/// even build its client. See `docs/BEST_PRACTICES.md` §8a for the supported
/// shapes and `docs/ISSUES_FROM_ZAPI.md` Z16 for the deliberate limitation.
pub fn edgeTargetInfo(comptime infos: []const TypeInfo, comptime source: TypeInfo, comptime edge: EdgeInfo) TypeInfo {
    for (infos) |ti| {
        if (std.mem.eql(u8, ti.name, edge.target_name)) return ti;
    }
    @compileError("zent: edge '" ++ edge.name ++ "' on '" ++ source.name ++ "' targets '" ++ edge.target_name ++
        "', which is not in this graph. Edges resolve only within a single graph (see docs/BEST_PRACTICES.md 8a):" ++
        " add the target schema to the graph you pass to buildGraph, or read it through the raw driver with" ++
        " zent.scope. If '" ++ edge.target_name ++ "' is declared in another buildGraph call of your app," ++
        " that is exactly the cross-graph limitation tracked as Z16 in docs/ISSUES_FROM_ZAPI.md:" ++
        " move the schema into this graph, or drop the edge and read the other graph through its own client.");
}

/// Build a TypeInfo from a schema type at comptime.
/// Build a TypeInfo from a schema type at comptime with the default (SQLite) dialect.
pub fn fromSchema(comptime S: type) TypeInfo {
    return fromSchemaDialect(S, Dialect.sqlite);
}

/// Build a TypeInfo from a schema type at comptime, using the given dialect
/// to produce dialect-correct `sql_type` values on FieldInfo entries.
pub fn fromSchemaDialect(comptime S: type, comptime dialect: Dialect) TypeInfo {
    comptime {
        @setEvalBranchQuota(budget.flat);
        const schema_fields = S.fields;
        const schema_edges = S.edges;
        const schema_indexes = S.indexes;
        const schema_policy = if (@hasDecl(S, "policy")) S.policy else null;
        const schema_is_view = if (@hasDecl(S, "is_view")) S.is_view else false;
        const schema_view_sql = if (@hasDecl(S, "view_sql")) S.view_sql else null;
        const schema_soft_delete = if (@hasDecl(S, "soft_delete")) S.soft_delete else false;
        const schema_annotations = if (@hasDecl(S, "annotations")) S.annotations else &.{};
        const name = S.schema_name;

        // Physical table name: explicit override wins, else snake_case of the
        // schema name (compat with schemas built without `Schema()`).
        const table_name = if (@hasDecl(S, "table_name")) (if (S.table_name) |t| t else toSnakeCase(name)) else toSnakeCase(name);

        // Primary-key field: explicit override wins, else `id`.
        // A view schema may declare `.pk = ""` to opt out of auto-injecting a
        // synthetic `id` column (e.g. aggregate / summary views without an `id`).
        const explicit_pk: ?[]const u8 = if (@hasDecl(S, "pk")) S.pk else null;
        const keyless_view = schema_is_view and explicit_pk != null and explicit_pk.?.len == 0;
        const pk_field = if (keyless_view)
            (if (schema_fields.len > 0) schema_fields[0].name else "")
        else if (explicit_pk) |p|
            p
        else
            "id";
        const has_id = hasFieldNamed(schema_fields, "id");

        // Auto-inject ID only when the PK is the default `id` and no `id`
        // field is declared. Custom-PK schemas must declare the PK field.
        const has_pk = hasFieldNamed(schema_fields, pk_field);
        const id_field = if (keyless_view)
            &[_]field_mod.Field{}
        else if (!has_id and std.mem.eql(u8, pk_field, "id"))
            &[_]field_mod.Field{field_mod.Int("id")}
        else if (!has_pk)
            @compileError("schema '" ++ name ++ "' declares pk='" ++ pk_field ++ "' but no such field exists")
        else
            &[_]field_mod.Field{};
        const all_schema_fields = id_field ++ schema_fields;

        const id_match_name = if (keyless_view) "" else pk_field;
        var fields: []const FieldInfo = &.{};
        for (all_schema_fields) |f| {
            fields = fields ++ &[_]FieldInfo{toFieldInfoDialect(f, dialect, id_match_name)};
        }

        var edges: []const EdgeInfo = &.{};
        for (schema_edges) |e| {
            edges = edges ++ &[_]EdgeInfo{toEdgeInfo(e, name)};
        }

        var indexes: []const IndexInfo = &.{};
        for (schema_indexes) |i| {
            indexes = indexes ++ &[_]IndexInfo{toIndexInfo(i, name, all_schema_fields)};
        }

        return TypeInfo{
            .name = name,
            .table_name = table_name,
            .pk_field = pk_field,
            .fields = fields,
            .edges = edges,
            .indexes = indexes,
            .policy = schema_policy,
            .is_view = schema_is_view,
            .view_sql = schema_view_sql,
            .soft_delete = schema_soft_delete,
            .annotations = schema_annotations,
        };
    }
}

fn hasFieldNamed(comptime fields: []const field_mod.Field, name: []const u8) bool {
    inline for (fields) |f| {
        if (std.mem.eql(u8, f.name, name)) return true;
    }
    return false;
}

fn toFieldInfo(comptime f: field_mod.Field) FieldInfo {
    return toFieldInfoDialect(f, Dialect.sqlite, "id");
}

fn toFieldInfoDialect(comptime f: field_mod.Field, comptime dialect: Dialect, comptime pk_field: []const u8) FieldInfo {
    comptime {
        @setEvalBranchQuota(budget.flat);
        const is_id = std.mem.eql(u8, f.name, pk_field);
        return FieldInfo{
            .name = f.name,
            .column_name = f.storage_key orelse f.name,
            .field_type = f.field_type,
            .zig_type = field_mod.zigType(f.field_type, f.zig_type),
            .sql_type = field_mod.sqlTypeResolved(f.field_type, f.max_length, f.vector_dims, f.sql_type, dialect),
            .sql_type_override = f.sql_type,
            .optional = f.optional,
            .nillable = f.nillable,
            .unique = f.unique,
            .immutable = f.immutable,
            .default = f.default,
            .validators = f.validators,
            .enum_values = f.enum_values,
            .is_id = is_id,
            .is_version = f.is_version,
            .sensitive = f.sensitive,
            .max_length = f.max_length,
            .vector_dims = f.vector_dims,
        };
    }
}

/// Junction table name for an edge declared `Through(schema)`: the through
/// schema's declared `table_name` when it declares one, else the snake_case
/// of its schema name — the same rule `fromSchema` applies to the schema's
/// own TypeInfo, so the table the migration side creates and checks (the
/// through entity is built as an ordinary entity) is the one every junction
/// statement aims at.
///
/// v0.87.0 known-shape residue, fixed here: `toEdgeInfo` derived
/// `toSnakeCase(schema_name)` alone, so a through schema declaring
/// `table_name` got its DDL under the declared name while the m2m write
/// (create.zig) and the adjacency reads (buildEdgeStep) targeted the short
/// name — the first junction write answered `no such table`, and checkSchema
/// reported no drift because the through entity is checked under its own
/// declared name.
pub fn throughTableName(comptime t: type) []const u8 {
    comptime {
        @setEvalBranchQuota(budget.flat);
        if (@hasDecl(t, "table_name")) {
            if (t.table_name) |tn| return tn;
        }
        return toSnakeCase(t.schema_name);
    }
}

fn toEdgeInfo(comptime e: edge_mod.Edge, comptime source_name: []const u8) EdgeInfo {
    comptime {
        @setEvalBranchQuota(budget.flat);
        var relation: edge_mod.Relation = .m2m;
        var inverse_name: ?[]const u8 = null;

        if (e.kind == .from) {
            // From edge: look up the target's edge that we reference.
            if (e.ref) |ref_name| {
                const target_edges = e.target.edges;
                const inverse = findEdge(target_edges, ref_name);
                if (inverse) |inv| {
                    relation = edge_mod.resolveRelation(e, inv);
                    inverse_name = inv.name;
                } else {
                    relation = edge_mod.resolveRelation(e, null);
                }
            } else {
                relation = edge_mod.resolveRelation(e, null);
            }
        } else if (e.through != null) {
            // Explicit `.Through(EdgeSchema)` on a `To` edge is always an M2M
            // join through the edge schema, even when declared one-sided.
            relation = .m2m;
        } else {
            // To edge: look for a From edge in the target that references us.
            const target_edges = e.target.edges;
            if (findInverse(target_edges, e.name, source_name)) |inv| {
                relation = edge_mod.resolveRelation(e, inv);
                inverse_name = inv.name;
            } else {
                relation = edge_mod.resolveRelation(e, null);
            }
        }

        const through_name: ?[]const u8 = if (e.through) |t| throughTableName(t) else null;

        return EdgeInfo{
            .name = e.name,
            .target = e.target,
            .target_name = e.target.schema_name,
            .kind = e.kind,
            .relation = relation,
            .unique = e.unique,
            .required = e.required,
            .immutable = e.immutable,
            .ref = e.ref,
            .field_name = e.field_name,
            .inverse_name = inverse_name,
            .through = e.through,
            .through_name = through_name,
            .order_by = e.order_by,
            .desc = e.desc,
            .limit = e.limit,
            .filter = e.filter,
        };
    }
}

fn findEdge(comptime edges: []const edge_mod.Edge, name: []const u8) ?edge_mod.Edge {
    inline for (edges) |e| {
        if (std.mem.eql(u8, e.name, name)) return e;
    }
    return null;
}

fn findInverse(comptime edges: []const edge_mod.Edge, edge_name: []const u8, source_name: []const u8) ?edge_mod.Edge {
    inline for (edges) |e| {
        if (e.kind == .from and std.mem.eql(u8, e.target.schema_name, source_name)) {
            if (e.ref) |ref| {
                if (std.mem.eql(u8, ref, edge_name)) return e;
            }
        }
    }
    return null;
}

/// Resolve a field's `StorageKey` from the raw schema field list, falling
/// back to the given name when no field matches (e.g. an already-physical
/// column name).
fn storageKeyOf(comptime fields: []const field_mod.Field, comptime name: []const u8) []const u8 {
    inline for (fields) |f| {
        if (std.mem.eql(u8, f.name, name)) return f.storage_key orelse f.name;
    }
    return name;
}

fn toIndexInfo(comptime i: index_mod.Index, comptime type_name: []const u8, comptime schema_fields: []const field_mod.Field) IndexInfo {
    comptime {
        @setEvalBranchQuota(budget.flat);
        // Index columns are declared with field names; DDL must reference the
        // physical column names (the generated index name follows suit).
        var mapped: []const []const u8 = &.{};
        for (i.columns) |col| {
            mapped = mapped ++ &[_][]const u8{storageKeyOf(schema_fields, col)};
        }
        const name = i.name orelse generateIndexName(type_name, mapped);
        return IndexInfo{
            .name = name,
            .columns = mapped,
            .unique = i.unique,
            .method = i.method,
            .opclass = i.opclass,
        };
    }
}

fn generateIndexName(comptime type_name: []const u8, comptime columns: []const []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(budget.flat);
        // Fixed-buffer write instead of the per-column `++` accumulation:
        // byte-identical output (pinned against the concat reference in the
        // tests below) without the O(n²) comptime string building.
        var total: usize = type_name.len;
        for (columns) |col| total += 1 + col.len;
        var buf: [total]u8 = undefined;
        @memcpy(buf[0..type_name.len], type_name);
        var len: usize = type_name.len;
        for (columns) |col| {
            buf[len] = '_';
            len += 1;
            @memcpy(buf[len .. len + col.len], col);
            len += col.len;
        }
        // Const copy so the escaped slice is comptime constant data, not a
        // reference to comptime var storage (same as toSnakeCase above).
        const out = buf;
        return out[0..len];
    }
}

/// `OrderProduct` → `order_product`: the derivation this library uses for a
/// table or column name it has to invent.
///
/// The single definition, deliberately. Four layers derive names from schema
/// names — the graph metadata, the codegen, the DDL layer and the client — and
/// they must agree: the From-edge defect of v0.78.1 was a derived name in the
/// DDL disagreeing with the declared one the queries used. Copies of this
/// function in three files were byte-identical, which only meant nobody had
/// edited one of them yet.
pub fn toSnakeCase(name: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(budget.flat);
        // Fixed-buffer write instead of the per-character `++` accumulation:
        // worst case grows one `_` per interior capital, so `name.len * 2`
        // always fits. Byte-identical output (pinned against the concat
        // reference in the tests below) without the O(n²) comptime string
        // building.
        var buf: [name.len * 2]u8 = undefined;
        var len: usize = 0;
        for (name, 0..) |c, i| {
            if (std.ascii.isUpper(c) and i > 0) {
                buf[len] = '_';
                len += 1;
            }
            buf[len] = std.ascii.toLower(c);
            len += 1;
        }
        // The const copy is what makes the result a comptime constant: a
        // slice into a comptime *var* may not reach runtime, and callers do
        // embed the derived name into runtime SQL strings.
        const out = buf;
        return out[0..len];
    }
}

/// Helper to create a minimal Edge for resolveRelation calls.
/// resolveRelation only reads edge.kind and edge.unique.
fn makeEdgeForResolve(kind: edge_mod.EdgeKind, unique: bool) edge_mod.Edge {
    const Dummy = struct {};
    return .{
        .name = "",
        .target = Dummy,
        .kind = kind,
        .unique = unique,
        .required = false,
        .immutable = false,
        .ref = null,
        .field_name = null,
    };
}

/// Re-resolve edge relations using the full graph of TypeInfos.
/// This fixes cases where Base types (used to break circular dependencies)
/// don't have edges defined, causing inverse edge lookup to fail in fromSchema.
pub fn resolveGraphEdges(comptime infos: []const TypeInfo) []const TypeInfo {
    comptime {
        @setEvalBranchQuota(budget.flat);
        // Both accumulators below used `list = list ++ &[_]T{item}` per item
        // — O(n²) copying over the whole edge-resolution walk. The lengths
        // are comptime-known, so write by index instead.
        var result: [infos.len]TypeInfo = undefined;
        for (infos, 0..) |info, i| {
            var resolved_edges: [info.edges.len]EdgeInfo = undefined;
            for (info.edges, 0..) |e, j| {
                var re = e;
                // Find target info by name
                for (infos) |target_info| {
                    if (!std.mem.eql(u8, target_info.name, e.target_name)) continue;

                    if (e.kind == .to) {
                        if (e.through != null) {
                            // Explicit `.Through(EdgeSchema)` on a `To` edge is
                            // always M2M, even when declared one-sided.
                            re.relation = .m2m;
                            // Still link `inverse_name` when the target declares
                            // a matching `To` edge through the same schema.
                            for (target_info.edges) |target_edge| {
                                if (target_edge.kind == .to and
                                    std.mem.eql(u8, target_edge.target_name, info.name) and
                                    !(std.mem.eql(u8, target_info.name, info.name) and std.mem.eql(u8, target_edge.name, e.name)))
                                {
                                    if (target_edge.through_name) |t_tn| {
                                        if (e.through_name) |e_tn| {
                                            if (std.mem.eql(u8, t_tn, e_tn)) {
                                                re.inverse_name = target_edge.name;
                                                break;
                                            }
                                        }
                                    }
                                }
                            }
                            continue;
                        }
                        // Look for inverse From edge in target pointing back to us
                        var found_from_inverse = false;
                        for (target_info.edges) |target_edge| {
                            if (target_edge.kind == .from and std.mem.eql(u8, target_edge.target_name, info.name)) {
                                if (target_edge.ref) |ref| {
                                    if (std.mem.eql(u8, ref, e.name)) {
                                        const edge_dummy = makeEdgeForResolve(e.kind, e.unique);
                                        const inv_dummy = makeEdgeForResolve(target_edge.kind, target_edge.unique);
                                        re.relation = edge_mod.resolveRelation(edge_dummy, inv_dummy);
                                        re.inverse_name = target_edge.name;
                                        found_from_inverse = true;
                                    }
                                }
                            }
                        }
                        // Detect implicit M2M: only when this To edge is
                        // non-unique, has no explicit From inverse, has no
                        // explicit FK `.Field(...)`, is NOT self-referencing
                        // (two self-ref To edges without `.Through` are distinct
                        // O2M hierarchies, never an implicit M2M), and the
                        // target has a non-unique To edge pointing back to us
                        // without `.Through`, without `.Field(...)`, and without
                        // a From inverse on us.
                        if (!found_from_inverse and !e.unique and e.field_name == null and
                            !std.mem.eql(u8, target_info.name, info.name))
                        {
                            for (target_info.edges) |target_edge| {
                                if (target_edge.kind == .to and !target_edge.unique and
                                    target_edge.through == null and target_edge.field_name == null and
                                    std.mem.eql(u8, target_edge.target_name, info.name))
                                {
                                    var target_has_from_inverse = false;
                                    for (info.edges) |my_edge| {
                                        if (my_edge.kind == .from and
                                            std.mem.eql(u8, my_edge.target_name, target_info.name) and
                                            my_edge.ref != null and
                                            std.mem.eql(u8, my_edge.ref.?, target_edge.name))
                                        {
                                            target_has_from_inverse = true;
                                            break;
                                        }
                                    }
                                    if (!target_has_from_inverse) {
                                        re.relation = .m2m;
                                        re.inverse_name = target_edge.name;
                                    }
                                }
                            }
                        }
                    } else {
                        // From edge: look for inverse To edge in target matching our ref
                        if (e.ref) |ref_name| {
                            for (target_info.edges) |target_edge| {
                                if (target_edge.kind == .to and std.mem.eql(u8, target_edge.name, ref_name)) {
                                    const edge_dummy = makeEdgeForResolve(e.kind, e.unique);
                                    const inv_dummy = makeEdgeForResolve(target_edge.kind, target_edge.unique);
                                    re.relation = edge_mod.resolveRelation(edge_dummy, inv_dummy);
                                    re.inverse_name = target_edge.name;
                                }
                            }
                        }
                    }
                }
                resolved_edges[j] = re;
            }
            // Const copies lift the arrays into comptime constant storage —
            // a slice into comptime *var* memory may not reach runtime, and
            // TypeInfo slices do (drivers iterate `info.fields`/`.edges`).
            const edges_const = resolved_edges;
            result[i] = TypeInfo{
                .name = info.name,
                .table_name = info.table_name,
                .pk_field = info.pk_field,
                .fields = info.fields,
                .edges = &edges_const,
                .indexes = info.indexes,
                .policy = info.policy,
                .is_view = info.is_view,
                .view_sql = info.view_sql,
                .soft_delete = info.soft_delete,
                .annotations = info.annotations,
            };
        }
        const result_const = result;
        return &result_const;
    }
}

/// Add virtual FieldInfo entries for edge foreign-key columns.
/// This ensures generated entity structs include FK fields so that
/// setFieldValue works for edge columns like "owner_id".
/// A To edge (from `source`) whose target is the entity being processed.
const IncomingEdge = struct { source: TypeInfo, edge: EdgeInfo };

/// Precompute, for every entity, the list of To edges pointing at it. This
/// turns addEdgeFields' per-entity `for (all_infos)` scan into a table
/// lookup — overall comptime cost drops from O(n²·e·(e+f)) to
/// O(n²·e + T·(e+f)) where T = total To-edge count (large win for sparse
/// edge sets; 30-table stress schema goes from ~900 to ~30 inner steps).
fn buildIncomingTable(comptime infos: []const TypeInfo) [infos.len][]const IncomingEdge {
    comptime {
        // Two passes per entity over every entity's edges: O(n²·edges) by
        // design (see the comment on the struct) — 400 entities already
        // pass 1M branches, so this carries its own large quota instead of
        // inheriting the caller's.
        @setEvalBranchQuota(budget.flat);
        var table: [infos.len][]const IncomingEdge = undefined;
        for (infos, 0..) |info, i| {
            // Two passes (count, then fill) size the exact array instead of
            // the former `list = list ++ …` accumulation — O(n²) comptime
            // copying per entity. The count is comptime-known, so the second
            // pass is cheap.
            var count: usize = 0;
            for (infos) |other| {
                for (other.edges) |e| {
                    if (e.kind == .to and std.mem.eql(u8, e.target_name, info.name)) count += 1;
                }
            }
            var list: [count]IncomingEdge = undefined;
            var n: usize = 0;
            for (infos) |other| {
                for (other.edges) |e| {
                    if (e.kind == .to and std.mem.eql(u8, e.target_name, info.name)) {
                        list[n] = .{ .source = other, .edge = e };
                        n += 1;
                    }
                }
            }
            // Const copy lifts the array into comptime constant storage (a
            // slice into comptime var memory may not reach runtime).
            const list_const = list;
            table[i] = &list_const;
        }
        return table;
    }
}

fn pkFieldOf(comptime info: TypeInfo) ?FieldInfo {
    comptime {
        for (info.fields) |f| {
            if (std.mem.eql(u8, f.name, info.pk_field)) return f;
        }
        return null;
    }
}

fn findTargetPkField(comptime all_infos: []const TypeInfo, comptime target_name: []const u8) ?FieldInfo {
    comptime {
        for (all_infos) |ti| {
            if (std.mem.eql(u8, ti.name, target_name)) return pkFieldOf(ti);
        }
        return null;
    }
}

fn addEdgeFields(comptime all_infos: []const TypeInfo, comptime info: TypeInfo, comptime incoming: []const IncomingEdge) TypeInfo {
    comptime {
        // A hub entity (every other entity To-edges it) runs the incoming loop
        // once per incoming edge over a field list that grows with each
        // injection — O(incoming²/2) duplicate-FK scans plus the `fields ++`
        // appends. That sits just over 1M branches for a 300-node hub (the
        // 300 hub-and-spoke stress test below failed at 1M), so this subtree
        // carries its own larger quota instead of relying on the caller's.
        @setEvalBranchQuota(budget.flat);
        // Views are read-only projections, not physical tables: never inject
        // synthesized foreign-key fields onto a view entity.
        if (info.is_view) return info;
        var fields: []const FieldInfo = info.fields;

        // Own From edges generate FK columns in this table.
        for (info.edges) |e| {
            if (e.kind == .from and (e.relation == .m2o or e.relation == .o2o)) {
                const fk_col_name = e.field_name orelse e.name ++ "_id";
                // Schema 已声明该 FK 列（按字段名或映射后的列名）→ 不重复注入
                // （避免重复字段/谓词）。
                var exists = false;
                for (fields) |f| {
                    if (std.mem.eql(u8, f.name, fk_col_name) or std.mem.eql(u8, f.column_name, fk_col_name)) {
                        exists = true;
                        break;
                    }
                }
                if (exists) continue;
                const ref_pk = findTargetPkField(all_infos, e.target_name);
                fields = fields ++ &[_]FieldInfo{FieldInfo{
                    .name = fk_col_name,
                    .column_name = fk_col_name,
                    .field_type = if (ref_pk) |pk| pk.field_type else .int,
                    .zig_type = if (ref_pk) |pk| pk.zig_type else i64,
                    .sql_type = if (ref_pk) |pk| pk.sql_type else "INTEGER",
                    .max_length = if (ref_pk) |pk| pk.max_length else null,
                    .sql_type_override = if (ref_pk) |pk| pk.sql_type_override else null,
                    .optional = !e.required,
                    .nillable = false,
                    .unique = e.relation == .o2o,
                    .immutable = e.immutable,
                    .default = .none,
                    .validators = &.{},
                    .enum_values = &.{},
                    .is_id = false,
                    .is_version = false,
                    .sensitive = false,
                }};
            }
        }

        // Cross-referenced To edges: if another entity has a To edge pointing
        // here with O2M relation and we do NOT have a corresponding From
        // edge, add the FK column to this entity's fields. `incoming` is the
        // precomputed table of such edges (see buildIncomingTable).
        for (incoming) |inc| {
            const other_info = inc.source;
            // A view cannot own a referenced table for a synthesized FK column.
            if (other_info.is_view) continue;
            const e = inc.edge;
            var has_from_inverse = false;
            for (info.edges) |my_edge| {
                if (my_edge.kind == .from and
                    std.mem.eql(u8, my_edge.target_name, other_info.name) and
                    my_edge.ref != null and
                    std.mem.eql(u8, my_edge.ref.?, e.name))
                {
                    has_from_inverse = true;
                    break;
                }
            }
            if (has_from_inverse) continue;

            if ((e.relation == .o2m or e.relation == .o2o) and e.through == null) {
                const fk_col_name = e.field_name orelse toSnakeCase(other_info.name) ++ "_id";
                var exists = false;
                for (fields) |f| {
                    if (std.mem.eql(u8, f.name, fk_col_name) or std.mem.eql(u8, f.column_name, fk_col_name)) {
                        exists = true;
                        break;
                    }
                }
                if (!exists) {
                    const ref_pk = pkFieldOf(other_info);
                    // Self-referencing O2M/O2O without an explicit From edge must
                    // synthesize an optional/nullable FK so root rows can be
                    // inserted and ClearEdge/SetEdgeIDs work without NOT NULL errors.
                    const is_self_ref = std.mem.eql(u8, other_info.name, info.name);
                    fields = fields ++ &[_]FieldInfo{FieldInfo{
                        .name = fk_col_name,
                        .column_name = fk_col_name,
                        .field_type = if (ref_pk) |pk| pk.field_type else .int,
                        .zig_type = if (ref_pk) |pk| pk.zig_type else i64,
                        .sql_type = if (ref_pk) |pk| pk.sql_type else "INTEGER",
                        .max_length = if (ref_pk) |pk| pk.max_length else null,
                        .sql_type_override = if (ref_pk) |pk| pk.sql_type_override else null,
                        .optional = is_self_ref,
                        .nillable = false,
                        .unique = e.relation == .o2o,
                        .immutable = e.immutable,
                        .default = .none,
                        .validators = &.{},
                        .enum_values = &.{},
                        .is_id = false,
                        .is_version = false,
                        .sensitive = false,
                    }};
                }
            }
        }

        return TypeInfo{
            .name = info.name,
            .table_name = info.table_name,
            .pk_field = info.pk_field,
            .fields = fields,
            .edges = info.edges,
            .indexes = info.indexes,
            .policy = info.policy,
            .is_view = info.is_view,
            .view_sql = info.view_sql,
            .soft_delete = info.soft_delete,
            .annotations = info.annotations,
        };
    }
}

fn addEdgeFieldsToAll(comptime infos: []const TypeInfo) []const TypeInfo {
    comptime {
        @setEvalBranchQuota(budget.flat);
        const incoming = buildIncomingTable(infos);
        var result: [infos.len]TypeInfo = undefined;
        for (infos, 0..) |info, i| {
            result[i] = addEdgeFields(infos, info, incoming[i]);
        }
        const result_const = result;
        return &result_const;
    }
}

/// Resolve the foreign-key column name for a non-M2M edge.
fn getEdgeFKColumn(comptime edge: EdgeInfo, comptime source_info: TypeInfo, comptime target_info: TypeInfo) []const u8 {
    comptime {
        @setEvalBranchQuota(budget.flat);
        if (edge.field_name) |fn_| {
            // Resolve through `columnName` on the FK-owning table so a field
            // carrying `.StorageKey(...)` maps to its physical SQL column.
            return if (edge.kind == .to) columnName(target_info, fn_) else columnName(source_info, fn_);
        }
        if (edge.kind == .to) {
            for (target_info.edges) |target_edge| {
                if (target_edge.kind == .from and std.mem.eql(u8, target_edge.target_name, source_info.name)) {
                    if (target_edge.ref) |ref| {
                        if (std.mem.eql(u8, ref, edge.name)) {
                            const fk = target_edge.field_name orelse (target_edge.name ++ "_id");
                            return columnName(target_info, fk);
                        }
                    }
                }
            }
            return columnName(target_info, toSnakeCase(source_info.name) ++ "_id");
        } else {
            return columnName(source_info, edge.name ++ "_id");
        }
    }
}

fn getJunctionTable(comptime edge: EdgeInfo, comptime source_table: []const u8, comptime target_table: []const u8) []const u8 {
    if (edge.through_name) |tn| return tn;
    if (std.mem.lessThan(u8, source_table, target_table))
        return source_table ++ "_" ++ target_table;
    return target_table ++ "_" ++ source_table;
}

/// Build a graph Step from edge/source/target metadata at comptime.
/// The target's data columns in field order — what the positional scan of an
/// eager-load result set expects, and what `Step.to_columns` carries. Mirrors
/// `QueryBuilder`'s own `all_cols` (query.zig), so the two column lists cannot
/// drift.
fn fieldColumns(comptime info: TypeInfo) []const []const u8 {
    comptime {
        @setEvalBranchQuota(budget.flat);
        var cols: []const []const u8 = &.{};
        for (info.fields) |f| cols = cols ++ &[_][]const u8{f.column_name};
        return cols;
    }
}

/// Resolve `(source_col, target_col)` on a `.Through(EdgeSchema)` junction table.
///
/// Looks up `through_info` in `all_infos` matching `edge.through_name.?` (by
/// `name` or `table_name`), falling back to `fromSchema(edge.through.?)` when
/// `all_infos` does not include it (for example inside `buildEdgeStep`).
/// Inspects `through_info`'s `From` edges — honoring both `.Field(...)` and
/// `.StorageKey(...)` — and falls back to `<table>_id`. Fails at comptime if
/// both ends resolve to the same column name.
pub fn resolveThroughColumns(
    comptime edge: EdgeInfo,
    comptime source_info: TypeInfo,
    comptime target_info: TypeInfo,
    comptime all_infos: []const TypeInfo,
) struct { source_col: []const u8, target_col: []const u8 } {
    comptime {
        @setEvalBranchQuota(budget.graph(all_infos.len));
        const through_info: ?TypeInfo = blk: {
            if (edge.through_name) |tn| {
                for (all_infos) |ti| {
                    if (std.mem.eql(u8, ti.name, tn) or std.mem.eql(u8, ti.table_name, tn)) {
                        break :blk ti;
                    }
                }
            }
            if (edge.through) |T| {
                break :blk fromSchema(T);
            }
            break :blk null;
        };

        var source_col: ?[]const u8 = null;
        var target_col: ?[]const u8 = null;

        if (through_info) |ti| {
            const is_self = std.mem.eql(u8, source_info.name, target_info.name);
            if (!is_self) {
                for (ti.edges) |fe| {
                    if (fe.kind != .from) continue;
                    if (source_col == null and std.mem.eql(u8, fe.target_name, source_info.name)) {
                        source_col = getEdgeFKColumn(fe, ti, source_info);
                    } else if (target_col == null and std.mem.eql(u8, fe.target_name, target_info.name)) {
                        target_col = getEdgeFKColumn(fe, ti, target_info);
                    }
                }
            } else {
                var self_count: usize = 0;
                for (ti.edges) |fe| {
                    if (fe.kind == .from and std.mem.eql(u8, fe.target_name, source_info.name)) {
                        self_count += 1;
                    }
                }
                var self_edges: [self_count]EdgeInfo = undefined;
                var idx: usize = 0;
                for (ti.edges) |fe| {
                    if (fe.kind == .from and std.mem.eql(u8, fe.target_name, source_info.name)) {
                        self_edges[idx] = fe;
                        idx += 1;
                    }
                }

                if (self_count >= 2) {
                    var matched_idx: ?usize = null;
                    for (self_edges, 0..) |fe, i| {
                        const ref_matches_edge_ref = edge.ref != null and fe.ref != null and std.mem.eql(u8, fe.ref.?, edge.ref.?);
                        const name_matches_edge_ref = edge.ref != null and std.mem.eql(u8, fe.name, edge.ref.?);
                        const ref_matches_edge_name = fe.ref != null and std.mem.eql(u8, fe.ref.?, edge.name);
                        const name_matches_edge_name = std.mem.eql(u8, fe.name, edge.name);
                        if (ref_matches_edge_ref or name_matches_edge_ref or ref_matches_edge_name or name_matches_edge_name) {
                            matched_idx = i;
                            break;
                        }
                    }

                    if (matched_idx) |mi| {
                        target_col = getEdgeFKColumn(self_edges[mi], ti, target_info);
                        for (self_edges, 0..) |fe, i| {
                            if (i == mi) continue;
                            const candidate = getEdgeFKColumn(fe, ti, source_info);
                            if (!std.mem.eql(u8, candidate, target_col.?)) {
                                source_col = candidate;
                                break;
                            }
                        }
                        if (source_col == null) {
                            const other_i: usize = if (mi == 0) 1 else 0;
                            source_col = getEdgeFKColumn(self_edges[other_i], ti, source_info);
                        }
                    } else {
                        source_col = getEdgeFKColumn(self_edges[0], ti, source_info);
                        for (self_edges[1..]) |fe| {
                            const candidate = getEdgeFKColumn(fe, ti, target_info);
                            if (!std.mem.eql(u8, candidate, source_col.?)) {
                                target_col = candidate;
                                break;
                            }
                        }
                        if (target_col == null) {
                            target_col = getEdgeFKColumn(self_edges[1], ti, target_info);
                        }
                    }
                } else if (self_count == 1) {
                    source_col = getEdgeFKColumn(self_edges[0], ti, source_info);
                }
            }
        }

        const resolved_source = source_col orelse if (through_info) |ti|
            columnName(ti, source_info.table_name ++ "_id")
        else
            source_info.table_name ++ "_id";
        const resolved_target = target_col orelse if (through_info) |ti|
            columnName(ti, target_info.table_name ++ "_id")
        else
            target_info.table_name ++ "_id";

        if (std.mem.eql(u8, resolved_source, resolved_target)) {
            @compileError("Through edge '" ++ edge.name ++ "' resolved identical source and target columns '" ++ resolved_source ++ "'; declare distinct From edges/fields on the Through schema");
        }

        return .{
            .source_col = resolved_source,
            .target_col = resolved_target,
        };
    }
}

pub fn buildEdgeStep(comptime edge: EdgeInfo, comptime source_info: TypeInfo, comptime target_info: TypeInfo) graph_step.Step {
    comptime {
        // Called both from quota-raised contexts (buildGraph, makePredicates)
        // and bare (predicate lowerHasEdge, DDL): the per-edge concatenations
        // below must not depend on the caller's quota.
        @setEvalBranchQuota(budget.flat);
        const source_table = source_info.table_name;
        const target_table = target_info.table_name;

        if (edge.relation == .m2m) {
            const junction = getJunctionTable(edge, source_table, target_table);
            const cols = if (edge.through != null)
                resolveThroughColumns(edge, source_info, target_info, &.{})
            else
                .{ .source_col = source_table ++ "_id", .target_col = target_table ++ "_id" };
            const source_col = cols.source_col;
            const target_col = cols.target_col;
            return graph_step.Step{
                .from_table = source_table,
                .from_column = pkColumn(source_info),
                .to_table = target_table,
                .to_column = pkColumn(target_info),
                .to_columns = fieldColumns(target_info),
                .edge_rel = .m2m,
                .edge_table = junction,
                .edge_columns = &[_][]const u8{ target_col, source_col },
                .inverse = edge.kind == .from,
                .order_by = if (edge.order_by) |col| columnName(target_info, col) else null,
                .desc = edge.desc,
                .limit = edge.limit,
                .filter = edge.filter,
                .soft_delete_column = softDeleteColumn(target_info),
            };
        } else {
            const fk_col = getEdgeFKColumn(edge, source_info, target_info);
            const is_to = edge.kind == .to;
            return graph_step.Step{
                .from_table = source_table,
                .from_column = pkColumn(source_info),
                .to_table = target_table,
                .to_column = pkColumn(target_info),
                .to_columns = fieldColumns(target_info),
                .edge_rel = if (is_to) .o2m else .m2o,
                .edge_table = if (is_to) target_table else source_table,
                .edge_columns = &[_][]const u8{fk_col},
                .inverse = !is_to,
                .order_by = if (edge.order_by) |col| columnName(target_info, col) else null,
                .desc = edge.desc,
                .limit = edge.limit,
                .filter = edge.filter,
                .soft_delete_column = softDeleteColumn(target_info),
            };
        }
    }
}

/// A Graph holds multiple TypeInfos.
pub const Graph = struct {
    types: []const TypeInfo,
};

pub fn buildGraph(comptime schemas: []const type) Graph {
    comptime {
        @setEvalBranchQuota(budget.flat);
        // Exact-size array + index write: `types = types ++ …` per schema was
        // O(n²) comptime copying on top of fromSchema's own work.
        var types: [schemas.len]TypeInfo = undefined;
        for (schemas, 0..) |S, i| {
            types[i] = fromSchema(S);
        }
        const resolved = resolveGraphEdges(&types);
        const with_fields = addEdgeFieldsToAll(resolved);
        return Graph{ .types = with_fields };
    }
}

// ------------------------------------------------------------------
// Tests
// ------------------------------------------------------------------

test "Graph from schemas" {
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const schema = @import("../core/schema.zig").Schema;

    const Car = schema("Car", .{
        .fields = &.{
            field.String("model"),
            field.Time("registered_at"),
        },
    });

    const User = schema("User", .{
        .fields = &.{
            field.Int("age").Positive(),
            field.String("name").Default("unknown"),
        },
        .edges = &.{
            edge.To("cars", Car),
        },
    });

    // Add inverse edge to Car for full relation resolution
    const CarWithInverse = schema("Car", .{
        .fields = &.{
            field.String("model"),
            field.Time("registered_at"),
        },
        .edges = &.{
            edge.From("owner", User).Ref("cars").Unique(),
        },
    });

    const User2 = schema("User", .{
        .fields = &.{
            field.Int("age").Positive(),
            field.String("name").Default("unknown"),
        },
        .edges = &.{
            edge.To("cars", CarWithInverse),
        },
    });

    const user_info = comptime fromSchema(User2);
    try std.testing.expectEqualStrings("User", user_info.name);
    try std.testing.expectEqualStrings("user", user_info.table_name);
    try std.testing.expectEqual(@as(usize, 3), user_info.fields.len); // id + age + name

    try std.testing.expectEqual(@as(usize, 1), user_info.edges.len);
    const car_edge = user_info.edges[0];
    try std.testing.expectEqualStrings("cars", car_edge.name);
    try std.testing.expectEqual(edge_mod.Relation.o2m, car_edge.relation);
    try std.testing.expectEqualStrings("owner", car_edge.inverse_name.?);
}

test "explicit table_name override wins over snake_case" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;

    const LegacyTag = schema("Tag", .{
        .fields = &.{field.String("name")},
        .table_name = "zigshop_tag",
    });

    const info = comptime fromSchema(LegacyTag);
    try std.testing.expectEqualStrings("Tag", info.name);
    try std.testing.expectEqualStrings("zigshop_tag", info.table_name);
    try std.testing.expectEqualStrings("id", info.pk_field);
}

test "custom pk field is honored and not auto-injected" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;

    const HomePush = schema("HomePush", .{
        .fields = &.{
            field.Int("push_id"),
            field.String("title"),
        },
        .pk = "push_id",
    });

    const info = comptime fromSchema(HomePush);
    try std.testing.expectEqualStrings("HomePush", info.name);
    try std.testing.expectEqualStrings("push_id", info.pk_field);
    // Exactly the declared fields: no auto-injected `id`.
    try std.testing.expectEqual(@as(usize, 2), info.fields.len);
    try std.testing.expectEqualStrings("push_id", info.fields[0].name);
    try std.testing.expect(info.fields[0].is_id);
    try std.testing.expect(!info.fields[1].is_id);
}

test "Auto-injected ID" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;

    const Simple = schema("Simple", .{
        .fields = &.{field.String("name")},
    });

    const info = comptime fromSchema(Simple);
    try std.testing.expectEqual(@as(usize, 2), info.fields.len);
    try std.testing.expectEqualStrings("id", info.fields[0].name);
    try std.testing.expect(info.fields[0].is_id);
    try std.testing.expectEqualStrings("name", info.fields[1].name);
}

test "Version field is marked as is_version" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;

    const User = schema("User", .{
        .fields = &.{
            field.Int("id"),
            field.Version("version"),
        },
    });
    const info = comptime fromSchema(User);
    try std.testing.expect(info.fields[1].is_version);
}

test "VarChar carries the declared length into FieldInfo and its DDL types" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;

    const Profile = schema("Profile", .{
        .fields = &.{
            field.String("bio").VarChar(120),
            field.String("nick"),
        },
    });

    // MySQL build: the declared width reaches sql_type; the undeclared
    // field keeps the default VARCHAR(255).
    const mysql_info = comptime fromSchemaDialect(Profile, Dialect{ .name = "mysql" });
    try std.testing.expectEqual(@as(?usize, 120), mysql_info.fields[1].max_length);
    try std.testing.expectEqualStrings("VARCHAR(120)", mysql_info.fields[1].sql_type);
    try std.testing.expectEqualStrings("VARCHAR(120)", mysql_info.fields[1].sqlType(Dialect{ .name = "mysql" }));
    try std.testing.expectEqual(@as(?usize, null), mysql_info.fields[2].max_length);
    try std.testing.expectEqualStrings("VARCHAR(255)", mysql_info.fields[2].sql_type);

    // SQLite build (the fromSchema default): sql_type keeps the TEXT split,
    // while the dialect-resolving method follows each field's declaration.
    const info = comptime fromSchema(Profile);
    try std.testing.expectEqual(@as(?usize, 120), info.fields[1].max_length);
    try std.testing.expectEqualStrings("TEXT", info.fields[1].sql_type);
    try std.testing.expectEqualStrings("VARCHAR(120)", info.fields[1].sqlType(Dialect{ .name = "mysql" }));
    try std.testing.expectEqualStrings("VARCHAR(255)", info.fields[2].sqlType(Dialect{ .name = "mysql" }));
}

test "Other/SqlType carries the declaration beside sql_type, and resolves per dialect" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;

    const Doc = schema("Doc", .{
        .fields = &.{
            field.Other("embedding", "vector(1536)"),
            field.Other("tags", "integer[]"),
            field.Text("handle").SqlType("citext"),
            field.Text("body"),
        },
    });

    // A PostgreSQL build resolves the declaration into both `sql_type` and
    // `sql_type_override` — the field the migration layer needs, because it runs
    // against a driver whose dialect need not be the one the graph was built
    // with.
    const pg_info = comptime fromSchemaDialect(Doc, Dialect.postgres);
    try std.testing.expectEqualStrings("vector(1536)", pg_info.fields[1].sql_type);
    try std.testing.expectEqualStrings("vector(1536)", pg_info.fields[1].sql_type_override.?);
    try std.testing.expectEqualStrings("integer[]", pg_info.fields[2].sql_type);
    try std.testing.expectEqualStrings("citext", pg_info.fields[3].sql_type);
    try std.testing.expectEqual(@as(?[]const u8, null), pg_info.fields[4].sql_type_override);
    // The Zig type is the string family on every dialect, for `.other` and
    // `.text` alike.
    try std.testing.expectEqual([]const u8, pg_info.fields[1].zig_type);

    // A SQLite build: the kind's mapping in `sql_type` (so a `doc_export`
    // reading that field stays truthful about the dialect it was built for) and
    // the declaration still carried — `sqlType(pg)` resolves it.
    const sqlite_info = comptime fromSchema(Doc);
    try std.testing.expectEqualStrings("TEXT", sqlite_info.fields[1].sql_type);
    try std.testing.expectEqualStrings("vector(1536)", sqlite_info.fields[1].sql_type_override.?);
    try std.testing.expectEqualStrings("vector(1536)", sqlite_info.fields[1].sqlType(Dialect.postgres));
    try std.testing.expectEqualStrings("TEXT", sqlite_info.fields[1].sqlType(Dialect.sqlite));
    try std.testing.expectEqualStrings("TEXT", sqlite_info.fields[1].sqlType(Dialect.mysql));
    try std.testing.expectEqualStrings("TEXT", sqlite_info.fields[4].sqlType(Dialect.postgres));
}

test "field.Vector carries its dimension into FieldInfo and resolves per dialect" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;

    const Doc = schema("Doc", .{
        .fields = &.{
            field.Vector("embedding", 1536),
            field.Vector("thumb", 3).Optional(),
            field.Vector("overridden", 3).SqlType("halfvec(3)"),
            field.Bytes("payload"),
        },
    });

    // A PostgreSQL build resolves the dimension into the DDL type.
    const pg_info = comptime fromSchemaDialect(Doc, Dialect.postgres);
    try std.testing.expectEqual(@as(?usize, 1536), pg_info.fields[1].vector_dims);
    try std.testing.expectEqualStrings("vector(1536)", pg_info.fields[1].sql_type);
    try std.testing.expectEqual(@as(?[]const u8, null), pg_info.fields[1].sql_type_override);
    try std.testing.expectEqual(@as(?usize, 3), pg_info.fields[2].vector_dims);
    try std.testing.expectEqualStrings("vector(3)", pg_info.fields[2].sql_type);
    // The Zig type is the owned slice, on every dialect — the anchor the write
    // path's `accepts` and the scan's dispatch both key off.
    try std.testing.expectEqual([]const f32, pg_info.fields[1].zig_type);
    // `.SqlType` still wins over the declared dimension on PostgreSQL.
    try std.testing.expectEqualStrings("halfvec(3)", pg_info.fields[3].sql_type);
    // A `.bytes` neighbour is unchanged: the vector work does not move the byte
    // column's type or its Zig type.
    try std.testing.expectEqualStrings("BYTEA", pg_info.fields[4].sql_type);
    try std.testing.expectEqual([]const u8, pg_info.fields[4].zig_type);
    try std.testing.expectEqual(@as(?usize, null), pg_info.fields[4].vector_dims);

    // A SQLite build (the `fromSchema` default) gets the text-form mapping in
    // `sql_type`, and the dimension is still carried so `sqlType(pg)` resolves
    // it — the migration layer runs against a driver whose dialect need not be
    // the one the graph was built with.
    const sqlite_info = comptime fromSchema(Doc);
    try std.testing.expectEqualStrings("TEXT", sqlite_info.fields[1].sql_type);
    try std.testing.expectEqualStrings("vector(1536)", sqlite_info.fields[1].sqlType(Dialect.postgres));
    try std.testing.expectEqualStrings("TEXT", sqlite_info.fields[1].sqlType(Dialect.sqlite));
    try std.testing.expectEqualStrings("TEXT", sqlite_info.fields[1].sqlType(Dialect.mysql));
    // MySQL and SQLite never see the declared dimension — not even through an
    // explicit override, which is PostgreSQL-only.
    try std.testing.expectEqualStrings("TEXT", sqlite_info.fields[3].sqlType(Dialect.mysql));
    try std.testing.expectEqualStrings("halfvec(3)", sqlite_info.fields[3].sqlType(Dialect.postgres));
}

test "From edge with explicit FK field does not duplicate declared columns" {
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const schema = @import("../core/schema.zig").Schema;

    // 目标表 PK 非 id（如 upload_file.file_id）。
    const File = schema("File", .{
        .pk = "file_id",
        .fields = &.{ field.Int("file_id"), field.String("file_url") },
    });

    // From 边显式指定 FK 列 card_id/photo_id，该列已由 schema 声明。
    const Record = schema("Record", .{
        .pk = "order_id",
        .fields = &.{ field.Int("order_id"), field.Int("photo_id") },
        .edges = &.{edge.From("photo", File).Field("photo_id")},
    });

    const record_info = comptime fromSchema(Record);
    // 回归：FK 列已声明 → 不重复注入，fields 保持 2 个。
    try std.testing.expectEqual(@as(usize, 2), record_info.fields.len);

    const file_info = comptime fromSchema(File);
    // 回归：buildEdgeStep 使用真实 PK（非硬编码 id）。
    const step = comptime buildEdgeStep(record_info.edges[0], record_info, file_info);
    try std.testing.expectEqualStrings("order_id", step.from_column);
    try std.testing.expectEqualStrings("file_id", step.to_column);
    try std.testing.expectEqualStrings("photo_id", step.edge_columns[0]);
}

test "Through edge resolves the junction to the through schema's declared table_name" {
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const schema = @import("../core/schema.zig").Schema;

    const TagBase = schema("Tag", .{ .fields = &.{field.String("label")} });
    const MemberBase = schema("Member", .{ .fields = &.{field.String("name")} });
    const Link = schema("MemberTag", .{
        .fields = &.{ field.Int("member_id"), field.Int("tag_id") },
        .table_name = "zt_link",
    });
    const LinkPlain = schema("MemberTagPlain", .{
        .fields = &.{ field.Int("member_id"), field.Int("tag_id") },
    });
    const Tag = struct {
        pub const schema_name = TagBase.schema_name;
        pub const fields = TagBase.fields;
        pub const edges = &.{edge.To("members", MemberBase).Through(Link)};
        pub const indexes = TagBase.indexes;
    };
    const Member = struct {
        pub const schema_name = MemberBase.schema_name;
        pub const fields = MemberBase.fields;
        pub const edges = &.{edge.To("tags", TagBase).Through(Link)};
        pub const indexes = MemberBase.indexes;
    };
    const MemberPlain = struct {
        pub const schema_name = MemberBase.schema_name;
        pub const fields = MemberBase.fields;
        pub const edges = &.{edge.To("tags", TagBase).Through(LinkPlain)};
        pub const indexes = MemberBase.indexes;
    };

    // Declared table_name wins on the edge, and every junction reader —
    // through_name on the EdgeInfo (create.zig's write path) and the
    // eager-load step's edge_table (buildEdgeStep) — sees the same name the
    // through entity's own TypeInfo carries. Resolved through buildGraph so
    // the pair of To edges is detected as m2m, exactly as at runtime.
    const graph = comptime buildGraph(&.{ Member, Tag, Link });
    const infos = graph.types;
    try std.testing.expectEqual(edge_mod.Relation.m2m, infos[0].edges[0].relation);
    try std.testing.expectEqualStrings("zt_link", infos[0].edges[0].through_name.?);
    const step = comptime buildEdgeStep(infos[0].edges[0], infos[0], infos[1]);
    try std.testing.expectEqualStrings("zt_link", step.edge_table);
    const link_info = comptime fromSchema(Link);
    try std.testing.expectEqualStrings("zt_link", link_info.table_name);

    // No override: the historical snake derivation, byte-for-byte unchanged.
    const member_plain_info = comptime fromSchema(MemberPlain);
    try std.testing.expectEqualStrings("member_tag_plain", member_plain_info.edges[0].through_name.?);
}

const StressGen = struct {
    fn make(comptime n: usize) type {
        const field = @import("../core/field.zig");
        const schema = @import("../core/schema.zig").Schema;
        return schema(std.fmt.comptimePrint("Stress{d}", .{n}), .{
            .fields = &.{ field.String("value"), field.Int("num") },
        });
    }

    /// Realistic shape: ~8 fields of varied types per table.
    fn makeRich(comptime n: usize) type {
        const field = @import("../core/field.zig");
        const schema = @import("../core/schema.zig").Schema;
        return schema(std.fmt.comptimePrint("Rich{d}", .{n}), .{
            .fields = &.{
                field.String("name"),
                field.String("slug").Unique(),
                field.Int("count").Default(0),
                field.Bool("enabled"),
                field.Float("score"),
                field.Enum("status", &.{ "active", "inactive", "archived" }),
                field.Time("created_at"),
                field.String("note").Optional(),
            },
            .indexes = &.{@import("../core/index.zig").Fields(&.{"name"})},
        });
    }

    fn list(comptime N: usize, comptime rich: bool) [N]type {
        @setEvalBranchQuota(budget.flat);
        var arr: [N]type = undefined;
        for (0..N) |i| arr[i] = if (rich) makeRich(i) else make(i);
        return arr;
    }

    /// Hub-and-spoke: every node has a To edge to node 0 — stresses
    /// resolveGraphEdges / addEdgeFieldsToAll at O(edges × types).
    fn listEdged(comptime N: usize) [N]type {
        @setEvalBranchQuota(budget.flat);
        const edge = @import("../core/edge.zig");
        const Hub = makeRich(0);
        var arr: [N]type = undefined;
        arr[0] = Hub;
        for (1..N) |i| {
            const Base = makeRich(i);
            arr[i] = struct {
                pub const schema_name = Base.schema_name;
                pub const fields = Base.fields;
                pub const edges = &.{edge.To("hub", Hub)};
                pub const indexes = Base.indexes;
            };
        }
        return arr;
    }

    /// Same hub-and-spoke shape over the *minimal* two-field schemas: the
    /// Client stress test below wants the per-entity cost (entity struct,
    /// five builders, predicates, order terms, meta) times hundreds of
    /// entities, without the 8-field predicate fan-out of `listEdged`
    /// swamping the measurement.
    fn listEdgedMinimal(comptime N: usize) [N]type {
        @setEvalBranchQuota(budget.flat);
        const edge = @import("../core/edge.zig");
        const Hub = make(0);
        var arr: [N]type = undefined;
        arr[0] = Hub;
        for (1..N) |i| {
            const Base = make(i);
            arr[i] = struct {
                pub const schema_name = Base.schema_name;
                pub const fields = Base.fields;
                pub const edges = &.{edge.To("hub", Hub)};
                pub const indexes = Base.indexes;
            };
        }
        return arr;
    }
};

test "Graph stress: 400 minimal schemas build within the default quota" {
    const schemas = comptime StressGen.list(400, false);
    const graph = comptime buildGraph(&schemas);
    try std.testing.expectEqual(@as(usize, 400), graph.types.len);
    try std.testing.expectEqualStrings("stress0", graph.types[0].table_name);
    try std.testing.expectEqualStrings("stress399", graph.types[399].table_name);
}

test "Graph stress: 400 realistic 8-field schemas build within the default quota" {
    const schemas = comptime StressGen.list(400, true);
    const graph = comptime buildGraph(&schemas);
    try std.testing.expectEqual(@as(usize, 400), graph.types.len);
    try std.testing.expectEqualStrings("rich0", graph.types[0].table_name);
    try std.testing.expectEqualStrings("rich399", graph.types[399].table_name);
}

test "Graph stress: 300 hub-and-spoke edged schemas build within the default quota" {
    const schemas = comptime StressGen.listEdged(300);
    const graph = comptime buildGraph(&schemas);
    try std.testing.expectEqual(@as(usize, 300), graph.types.len);
    // Every spoke resolves its To edge to the hub.
    try std.testing.expectEqual(@as(usize, 1), graph.types[100].edges.len);
    try std.testing.expectEqualStrings("Rich0", graph.types[100].edges[0].target_name);
}

test "Graph stress: 300-entity graph instantiates Client, Entity and predicates" {
    // The heaviest consumer in the codegen: per entity the root Client
    // generates the Entity struct, five builders, the predicate namespace,
    // edge-order terms and meta — once per graph entry. Every spoke also
    // resolves one To edge through buildEdgeStep (edge predicates + order
    // terms + the injected FK column on the hub), so medium graphs randomly
    // hit "quota exceeded" unless every one of those comptime stacks carries
    // its own quota. The schemas are the minimal two-field ones: the cost
    // under test is the per-entity client stack times the entity count, not
    // one entity's field fan-out.
    const schemas = comptime StressGen.listEdgedMinimal(300);
    const graph = comptime buildGraph(&schemas);
    const infos = graph.types;

    const RootClient = comptime @import("client.zig").Client(infos);
    // 5 root fields (allocator, driver, logger, interceptors,
    // owns_interceptors) + one sub-client per entity.
    try std.testing.expectEqual(@as(usize, 305), @typeInfo(RootClient).@"struct".field_names.len);
    comptime {
        if (!@hasField(RootClient, "stress0")) @compileError("Client is missing the hub sub-client");
        if (!@hasField(RootClient, "stress299")) @compileError("Client is missing the last spoke sub-client");
    }

    // One entity's full Entity type, generated from the same resolved graph.
    const StressEntity = comptime @import("entity.zig").Entity(infos, infos[200]);
    try std.testing.expect(@hasField(StressEntity, "value"));
    try std.testing.expect(@hasField(StressEntity, "edges"));

    // One predicate-namespace generation, including the edge predicates that
    // lower through buildEdgeStep.
    const preds = comptime @import("predicate.zig").makePredicates(infos, infos[200]);
    try std.testing.expect(preds.HasHub() == .has_neighbors_with);
    try std.testing.expect(preds.valueEQ(.{ .string = "x" }) == .eq);
}

// ------------------------------------------------------------------
// Name-derivation references: the original concat implementations,
// kept byte-for-byte as the semantic definition the fixed-buffer
// rewrites of toSnakeCase / generateIndexName are tested against.
// ------------------------------------------------------------------

fn toSnakeCaseConcat(name: []const u8) []const u8 {
    comptime {
        var result: []const u8 = "";
        for (name, 0..) |c, i| {
            if (std.ascii.isUpper(c) and i > 0) {
                result = result ++ "_";
            }
            result = result ++ &[_]u8{std.ascii.toLower(c)};
        }
        return result;
    }
}

fn generateIndexNameConcat(comptime type_name: []const u8, comptime columns: []const []const u8) []const u8 {
    comptime {
        var result: []const u8 = type_name;
        for (columns) |col| {
            result = result ++ "_" ++ col;
        }
        return result;
    }
}

test "toSnakeCase fixed-buffer rewrite matches the concat reference byte-for-byte" {
    // Uppercase acronyms, consecutive capitals, digits, underscores, the
    // empty string and single characters — every shape the old O(n²)
    // character-by-character `++` handled.
    const inputs = [_][]const u8{
        "",
        "a",
        "A",
        "id",
        "ID",
        "OrderProduct",
        "HTTPServer",
        "URLParser",
        "ABC",
        "ABCDef",
        "Order2Go",
        "Line2",
        "v2",
        "already_snake",
        "Mixed_CaseName",
        "xdaofood_upload_file",
        "Rich0",
        "HomePush",
        "aBcDe",
    };
    comptime {
        for (inputs) |input| {
            if (!std.mem.eql(u8, toSnakeCaseConcat(input), toSnakeCase(input)))
                @compileError("toSnakeCase rewrite diverged from the concat reference for input: " ++ input);
        }
    }
    // Exact expectations pin the derivation itself, not just self-consistency
    // (the four layers that share this derivation rely on these bytes).
    try std.testing.expectEqualStrings("order_product", comptime toSnakeCase("OrderProduct"));
    try std.testing.expectEqualStrings("h_t_t_p_server", comptime toSnakeCase("HTTPServer"));
    try std.testing.expectEqualStrings("a_b_c_def", comptime toSnakeCase("ABCDef"));
    try std.testing.expectEqualStrings("already_snake", comptime toSnakeCase("already_snake"));
    try std.testing.expectEqualStrings("", comptime toSnakeCase(""));
}

test "generateIndexName fixed-buffer rewrite matches the concat reference byte-for-byte" {
    const cases = [_]struct {
        type_name: []const u8,
        columns: []const []const u8,
    }{
        .{ .type_name = "Rich0", .columns = &.{"name"} },
        .{ .type_name = "OrderProduct", .columns = &.{ "order", "product" } },
        .{ .type_name = "t", .columns = &.{} },
        .{ .type_name = "", .columns = &.{"c"} },
        .{ .type_name = "User", .columns = &.{ "email", "tenant_id", "created_at" } },
    };
    inline for (cases) |case| {
        try std.testing.expectEqualStrings(
            comptime generateIndexNameConcat(case.type_name, case.columns),
            comptime generateIndexName(case.type_name, case.columns),
        );
    }
    try std.testing.expectEqualStrings("Rich0_name", comptime generateIndexName("Rich0", &.{"name"}));
    try std.testing.expectEqualStrings("t", comptime generateIndexName("t", &.{}));
}

test "resolveGraphEdges and getEdgeFKColumn preserve O2M alongside M2M and honor From.Field + target_name + StorageKey" {
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const schema = @import("../core/schema.zig").Schema;

    const UserBase = schema("GraphUser", .{ .fields = &.{field.String("name")} });
    const CatBase = schema("GraphCat", .{ .fields = &.{field.String("title")} });
    const PostBase = schema("GraphPost", .{
        .fields = &.{
            field.String("body"),
            field.Int("author_fk").StorageKey("author_col"),
            field.Int("cat_fk"),
        },
    });

    // User and Post share BOTH an O2M edge (authored_posts <-> author) AND a
    // separate M2M edge (liked_posts <-> likers). Meanwhile both User and Cat
    // declare a To("items", Post) edge whose inverse From edges on Post both
    // carry .Ref("items") and custom .Field(...) names.
    const User = struct {
        pub const schema_name = UserBase.schema_name;
        pub const fields = UserBase.fields;
        pub const edges = &.{
            edge.To("items", PostBase),
            edge.To("liked_posts", PostBase),
        };
        pub const indexes = UserBase.indexes;
    };
    const Cat = struct {
        pub const schema_name = CatBase.schema_name;
        pub const fields = CatBase.fields;
        pub const edges = &.{
            edge.To("items", PostBase),
        };
        pub const indexes = CatBase.indexes;
    };
    const Post = struct {
        pub const schema_name = PostBase.schema_name;
        pub const fields = PostBase.fields;
        pub const edges = &.{
            edge.From("author", UserBase).Ref("items").Field("author_fk").Unique(),
            edge.From("category", CatBase).Ref("items").Field("cat_fk").Unique(),
            edge.To("likers", UserBase),
        };
        pub const indexes = PostBase.indexes;
    };

    const g = comptime buildGraph(&.{ User, Cat, Post });
    const user_info = g.types[0];
    const cat_info = g.types[1];
    const post_info = g.types[2];

    // User.items has an explicit From inverse (Post.author) -> MUST stay O2M
    // rather than being overwritten to M2M by Post.likers!
    try std.testing.expectEqual(edge_mod.Relation.o2m, user_info.edges[0].relation);
    try std.testing.expectEqualStrings("author", user_info.edges[0].inverse_name.?);
    // User.liked_posts <-> Post.likers has no From inverse -> M2M.
    try std.testing.expectEqual(edge_mod.Relation.m2m, user_info.edges[1].relation);
    try std.testing.expectEqualStrings("likers", user_info.edges[1].inverse_name.?);
    try std.testing.expectEqual(edge_mod.Relation.m2m, post_info.edges[2].relation);
    try std.testing.expectEqualStrings("liked_posts", post_info.edges[2].inverse_name.?);

    // Cat.items matches Post.category (not Post.author even though both Ref("items"))!
    try std.testing.expectEqual(edge_mod.Relation.o2m, cat_info.edges[0].relation);
    try std.testing.expectEqualStrings("category", cat_info.edges[0].inverse_name.?);

    // buildEdgeStep resolves FK columns through From.Field(...) AND StorageKey!
    const user_items_step = comptime buildEdgeStep(user_info.edges[0], user_info, post_info);
    try std.testing.expectEqualStrings("author_col", user_items_step.edge_columns[0]);

    const cat_items_step = comptime buildEdgeStep(cat_info.edges[0], cat_info, post_info);
    try std.testing.expectEqualStrings("cat_fk", cat_items_step.edge_columns[0]);

    const post_author_step = comptime buildEdgeStep(post_info.edges[0], post_info, user_info);
    try std.testing.expectEqualStrings("author_col", post_author_step.edge_columns[0]);
}

test "Pass 28 graph: M2O Unique From FK is non-unique and self-ref To is not M2M" {
    const S = struct {
        const P28Owner = struct {
            pub const schema_name = "P28Owner";
            pub const fields: []const field_mod.Field = &.{field_mod.String("name")};
            pub const edges: []const edge_mod.Edge = &.{edge_mod.To("cars", P28Car)};
            pub const indexes: []const index_mod.Index = &.{};
        };
        const P28Car = struct {
            pub const schema_name = "P28Car";
            pub const fields: []const field_mod.Field = &.{field_mod.String("model")};
            pub const edges: []const edge_mod.Edge = &.{edge_mod.From("owner", P28Owner).Ref("cars").Unique()};
            pub const indexes: []const index_mod.Index = &.{};
        };
        const P28Node = struct {
            pub const schema_name = "P28Node";
            pub const fields: []const field_mod.Field = &.{field_mod.String("label")};
            pub const edges: []const edge_mod.Edge = &.{edge_mod.To("children", @This())};
            pub const indexes: []const index_mod.Index = &.{};
        };
    };
    const g = comptime buildGraph(&.{ S.P28Owner, S.P28Car, S.P28Node });
    const car_info = g.types[1];
    const node_info = g.types[2];

    // Car.owner is M2O, so synthesized owner_id must NOT be unique.
    var found_fk = false;
    inline for (car_info.fields) |f| {
        if (std.mem.eql(u8, f.name, "owner_id")) {
            found_fk = true;
            try std.testing.expect(!f.unique);
        }
    }
    try std.testing.expect(found_fk);

    // Self-referencing To("children", Node) must stay O2M, not become M2M.
    try std.testing.expectEqual(edge_mod.Relation.o2m, node_info.edges[0].relation);
}

test "Track1 graph: one-sided To.Through does not inject FK, UUID PK FK inherits type, Immutable propagates" {
    const S = struct {
        const ThroughJoin = struct {
            pub const schema_name = "T1ThroughJoin";
            pub const fields: []const field_mod.Field = &.{field_mod.Int("weight")};
            pub const edges: []const edge_mod.Edge = &.{};
            pub const indexes: []const index_mod.Index = &.{};
        };
        const Tag = struct {
            pub const schema_name = "T1Tag";
            pub const fields: []const field_mod.Field = &.{field_mod.String("name")};
            pub const edges: []const edge_mod.Edge = &.{};
            pub const indexes: []const index_mod.Index = &.{};
        };
        const Article = struct {
            pub const schema_name = "T1Article";
            pub const fields: []const field_mod.Field = &.{field_mod.String("title")};
            pub const edges: []const edge_mod.Edge = &.{
                edge_mod.To("tags", Tag).Through(ThroughJoin),
            };
            pub const indexes: []const index_mod.Index = &.{};
        };
        const UuidUser = struct {
            pub const schema_name = "T1UuidUser";
            pub const fields: []const field_mod.Field = &.{
                field_mod.UUID("id"),
                field_mod.String("name"),
            };
            pub const edges: []const edge_mod.Edge = &.{
                edge_mod.To("posts", UuidPost),
            };
            pub const indexes: []const index_mod.Index = &.{};
        };
        const UuidPost = struct {
            pub const schema_name = "T1UuidPost";
            pub const fields: []const field_mod.Field = &.{field_mod.String("title")};
            pub const edges: []const edge_mod.Edge = &.{
                edge_mod.From("author", UuidUser).Ref("posts").Unique().Immutable(),
            };
            pub const indexes: []const index_mod.Index = &.{};
        };
    };

    const g = comptime buildGraph(&.{ S.ThroughJoin, S.Tag, S.Article, S.UuidUser, S.UuidPost });
    const tag_info = g.types[1];
    const post_info = g.types[4];

    // Bug #8: one-sided To.Through must NOT inject t1_article_id on Tag.
    inline for (tag_info.fields) |f| {
        try std.testing.expect(!std.mem.eql(u8, f.name, "t1_article_id"));
    }

    // Bug #9 & #13: synthesized author_id inherits UUID type and Immutable().
    var found_author_fk = false;
    inline for (post_info.fields) |f| {
        if (std.mem.eql(u8, f.name, "author_id")) {
            found_author_fk = true;
            try std.testing.expectEqual(field_mod.FieldType.uuid, f.field_type);
            try std.testing.expect(f.zig_type == []const u8);
            try std.testing.expect(f.immutable);
        }
    }
    try std.testing.expect(found_author_fk);
}

test "Wave2a BUG-1: one-sided To.Through resolves as m2m in fromSchema and buildGraph" {
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const schema = @import("../core/schema.zig").Schema;

    const Tag = schema("W2aTag", .{ .fields = &.{field.String("label")} });
    const ArticleTag = schema("W2aArticleTag", .{
        .fields = &.{ field.Int("article_id"), field.Int("tag_id") },
    });
    const Article = schema("W2aArticle", .{
        .fields = &.{field.String("title")},
        .edges = &.{edge.To("tags", Tag).Through(ArticleTag)},
    });

    const lone_article = comptime fromSchema(Article);
    try std.testing.expectEqual(edge_mod.Relation.m2m, lone_article.edges[0].relation);

    const g = comptime buildGraph(&.{ Article, Tag, ArticleTag });
    try std.testing.expectEqual(edge_mod.Relation.m2m, g.types[0].edges[0].relation);
    try std.testing.expectEqual(@as(?[]const u8, null), g.types[0].edges[0].inverse_name);
}

test "Wave2a BUG-2: resolveThroughColumns honors custom From.Field, StorageKey, and self-ref M2M Through" {
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const schema = @import("../core/schema.zig").Schema;

    // 1. Non-self-ref Through with custom FK field names and StorageKey.
    const Member = schema("W2aMember", .{ .fields = &.{field.String("name")} });
    const Group = schema("W2aGroup", .{ .fields = &.{field.String("title")} });
    const Membership = schema("W2aMembership", .{
        .fields = &.{
            field.Int("account_fk").StorageKey("acct_col"),
            field.Int("team_fk").StorageKey("team_col"),
        },
        .edges = &.{
            edge.From("account", Member).Field("account_fk").Required(),
            edge.From("team", Group).Field("team_fk").Required(),
        },
    });
    const MemberWithEdge = struct {
        pub const schema_name = Member.schema_name;
        pub const fields = Member.fields;
        pub const edges = &.{edge.To("groups", Group).Through(Membership)};
        pub const indexes = Member.indexes;
    };

    const g1 = comptime buildGraph(&.{ MemberWithEdge, Group, Membership });
    const cols1 = comptime resolveThroughColumns(g1.types[0].edges[0], g1.types[0], g1.types[1], g1.types);
    try std.testing.expectEqualStrings("acct_col", cols1.source_col);
    try std.testing.expectEqualStrings("team_col", cols1.target_col);

    const step1 = comptime buildEdgeStep(g1.types[0].edges[0], g1.types[0], g1.types[1]);
    try std.testing.expectEqualStrings("team_col", step1.targetPK());
    try std.testing.expectEqualStrings("acct_col", step1.sourcePK());

    // 2. Self-ref M2M Through with distinct From edges (matched by Ref and by order).
    const S = struct {
        const PersonBase = struct {
            pub const schema_name = "W2aPerson";
            pub const fields: []const field_mod.Field = &.{field_mod.String("name")};
            pub const edges: []const edge_mod.Edge = &.{};
            pub const indexes: []const index_mod.Index = &.{};
        };
        const Follow = struct {
            pub const schema_name = "W2aFollow";
            pub const fields: []const field_mod.Field = &.{
                field_mod.Int("follower_fk").StorageKey("follower_col"),
                field_mod.Int("followee_fk").StorageKey("followee_col"),
            };
            pub const edges: []const edge_mod.Edge = &.{
                edge_mod.From("follower", PersonBase).Field("follower_fk").Required(),
                edge_mod.From("followee", PersonBase).Field("followee_fk").Ref("following").Required(),
            };
            pub const indexes: []const index_mod.Index = &.{};
        };
        const Person = struct {
            pub const schema_name = "W2aPerson";
            pub const fields = PersonBase.fields;
            pub const edges: []const edge_mod.Edge = &.{
                edge_mod.To("following", @This()).Through(Follow),
                edge_mod.To("followers", @This()).Through(Follow),
                edge_mod.To("follower", @This()).Through(Follow),
            };
            pub const indexes = PersonBase.indexes;
        };
    };

    const g2 = comptime buildGraph(&.{ S.Person, S.Follow });
    const person_info = g2.types[0];
    // "following" matches Follow.followee via .Ref("following") -> target=followee_col, source=follower_col.
    const following_cols = comptime resolveThroughColumns(person_info.edges[0], person_info, person_info, g2.types);
    try std.testing.expectEqualStrings("follower_col", following_cols.source_col);
    try std.testing.expectEqualStrings("followee_col", following_cols.target_col);
    const following_step = comptime buildEdgeStep(person_info.edges[0], person_info, person_info);
    try std.testing.expectEqualStrings("followee_col", following_step.targetPK());
    try std.testing.expectEqualStrings("follower_col", following_step.sourcePK());

    // "followers" matches neither edge name/ref -> 1st From is source, 2nd From is target.
    const followers_cols = comptime resolveThroughColumns(person_info.edges[1], person_info, person_info, g2.types);
    try std.testing.expectEqualStrings("follower_col", followers_cols.source_col);
    try std.testing.expectEqualStrings("followee_col", followers_cols.target_col);

    // "follower" matches Follow.follower by name -> target=follower_col, source=followee_col.
    const by_name_cols = comptime resolveThroughColumns(person_info.edges[2], person_info, person_info, g2.types);
    try std.testing.expectEqualStrings("followee_col", by_name_cols.source_col);
    try std.testing.expectEqualStrings("follower_col", by_name_cols.target_col);
}

test "Wave2a BUG-3 & BUG-4: multiple self-ref To edges stay O2M and synthesize optional FKs" {
    const S = struct {
        const TreeNode = struct {
            pub const schema_name = "W2aTreeNode";
            pub const fields: []const field_mod.Field = &.{field_mod.String("label")};
            pub const edges: []const edge_mod.Edge = &.{
                edge_mod.To("left_children", @This()).Field("left_parent_id"),
                edge_mod.To("right_children", @This()).Field("right_parent_id"),
                edge_mod.To("children", @This()),
            };
            pub const indexes: []const index_mod.Index = &.{};
        };
        const Alpha = struct {
            pub const schema_name = "W2aAlpha";
            pub const fields: []const field_mod.Field = &.{field_mod.String("name")};
            pub const edges: []const edge_mod.Edge = &.{
                edge_mod.To("betas", Beta).Field("alpha_fk"),
            };
            pub const indexes: []const index_mod.Index = &.{};
        };
        const Beta = struct {
            pub const schema_name = "W2aBeta";
            pub const fields: []const field_mod.Field = &.{field_mod.String("name")};
            pub const edges: []const edge_mod.Edge = &.{
                edge_mod.To("alphas", Alpha).Field("beta_fk"),
            };
            pub const indexes: []const index_mod.Index = &.{};
        };
    };

    const g = comptime buildGraph(&.{ S.TreeNode, S.Alpha, S.Beta });
    const node_info = g.types[0];
    const alpha_info = g.types[1];
    const beta_info = g.types[2];

    // All three self-ref To edges remain .o2m, never misclassified as .m2m.
    try std.testing.expectEqual(edge_mod.Relation.o2m, node_info.edges[0].relation);
    try std.testing.expectEqual(edge_mod.Relation.o2m, node_info.edges[1].relation);
    try std.testing.expectEqual(edge_mod.Relation.o2m, node_info.edges[2].relation);

    // Cross-entity To edges with explicit .Field(...) also stay .o2m.
    try std.testing.expectEqual(edge_mod.Relation.o2m, alpha_info.edges[0].relation);
    try std.testing.expectEqual(edge_mod.Relation.o2m, beta_info.edges[0].relation);

    // BUG-4: self-ref cross-ref To edges synthesize optional FKs; non-self-ref stays required.
    var found_self_default = false;
    var found_self_left = false;
    inline for (node_info.fields) |f| {
        if (std.mem.eql(u8, f.name, "w2a_tree_node_id")) {
            found_self_default = true;
            try std.testing.expect(f.optional);
        }
        if (std.mem.eql(u8, f.name, "left_parent_id")) {
            found_self_left = true;
            try std.testing.expect(f.optional);
        }
    }
    try std.testing.expect(found_self_default);
    try std.testing.expect(found_self_left);

    var found_beta_fk = false;
    inline for (beta_info.fields) |f| {
        if (std.mem.eql(u8, f.name, "alpha_fk")) {
            found_beta_fk = true;
            try std.testing.expect(!f.optional);
        }
    }
    try std.testing.expect(found_beta_fk);
}

test "Wave2a BUG-5 & BUG-7: keyless views skip synthetic id and views never get synthetic FK fields" {
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const schema = @import("../core/schema.zig").Schema;

    const BaseItem = schema("W2aBaseItem", .{
        .fields = &.{field.String("category")},
    });
    const SummaryView = schema("W2aSummaryView", .{
        .view = true,
        .pk = "",
        .view_sql = "SELECT category, COUNT(*) AS total FROM w2a_base_item GROUP BY category",
        .fields = &.{
            field.String("category"),
            field.Int("total"),
        },
        .edges = &.{
            edge.From("item", BaseItem),
            edge.To("items", BaseItem),
        },
    });
    const ItemWithViewEdge = struct {
        pub const schema_name = BaseItem.schema_name;
        pub const fields = BaseItem.fields;
        pub const edges = &.{edge.To("summaries", SummaryView)};
        pub const indexes = BaseItem.indexes;
    };

    const g = comptime buildGraph(&.{ ItemWithViewEdge, SummaryView });
    const item_info = g.types[0];
    const view_info = g.types[1];

    // BUG-5: keyless view (.pk = "") does NOT inject synthetic `id`, and no field is marked is_id.
    try std.testing.expectEqual(@as(usize, 2), view_info.fields.len);
    try std.testing.expectEqualStrings("category", view_info.fields[0].name);
    try std.testing.expectEqualStrings("total", view_info.fields[1].name);
    try std.testing.expect(!view_info.fields[0].is_id);
    try std.testing.expect(!view_info.fields[1].is_id);
    try std.testing.expectEqualStrings("category", view_info.pk_field);

    // BUG-7: neither the view nor the physical table gets a synthetic FK from view-involving edges.
    inline for (view_info.fields) |f| {
        try std.testing.expect(!std.mem.eql(u8, f.name, "item_id"));
        try std.testing.expect(!std.mem.eql(u8, f.name, "w2a_base_item_id"));
    }
    inline for (item_info.fields) |f| {
        try std.testing.expect(!std.mem.eql(u8, f.name, "w2a_summary_view_id"));
    }
}

test "Wave2a BUG-13: softDeleteColumn honors StorageKey and propagates to Step" {
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const schema = @import("../core/schema.zig").Schema;

    const SoftTarget = schema("W2aSoftTarget", .{
        .soft_delete = true,
        .fields = &.{
            field.String("title"),
            field.Time("deleted_at").StorageKey("removed_at").Optional().Nillable(),
        },
    });
    const PlainTarget = schema("W2aPlainTarget", .{
        .soft_delete = true,
        .fields = &.{
            field.String("title"),
            field.Time("deleted_at").Optional().Nillable(),
        },
    });
    const Owner = schema("W2aSoftOwner", .{
        .fields = &.{field.String("name")},
        .edges = &.{
            edge.To("soft_targets", SoftTarget),
            edge.To("plain_targets", PlainTarget),
        },
    });

    const g = comptime buildGraph(&.{ Owner, SoftTarget, PlainTarget });
    try std.testing.expectEqualStrings("removed_at", comptime softDeleteColumn(g.types[1]));
    try std.testing.expectEqualStrings("deleted_at", comptime softDeleteColumn(g.types[2]));

    const step_custom = comptime buildEdgeStep(g.types[0].edges[0], g.types[0], g.types[1]);
    try std.testing.expectEqualStrings("removed_at", step_custom.soft_delete_column);

    const step_default = comptime buildEdgeStep(g.types[0].edges[1], g.types[0], g.types[2]);
    try std.testing.expectEqualStrings("deleted_at", step_default.soft_delete_column);
}
