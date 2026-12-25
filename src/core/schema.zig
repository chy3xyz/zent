/// Schema-level metadata. String-keyed annotations attach arbitrary
/// `key -> value` labels to a schema (e.g. owner, retention policy, doc URL).
pub const Annotation = struct {
    key: []const u8,
    value: []const u8,
};

/// Merge field arrays from mixins into a single array.
fn mergeMixinFields(comptime base: []const @import("field.zig").Field, comptime mixins: []const type) []const @import("field.zig").Field {
    comptime {
        // Every `Schema()` call merges its mixins, so this work grows with the
        // schema and must not inherit whatever branch budget the caller's
        // comptime scope happens to set. Since v0.83.0 `buildGraph` and every
        // hot codegen consumer pin their own budget the same way, so a large
        // graph does not have to be split into smaller schema files to compile
        // (BEST_PRACTICES.md §8a). 10_000 is a fixed ceiling, not a promise it
        // cannot be hit — raise it here if a schema ever does.
        @setEvalBranchQuota(budget.flat);
        var result: []const @import("field.zig").Field = base;
        for (mixins) |M| {
            if (@hasDecl(M, "fields")) {
                result = result ++ M.fields;
            }
        }
        return result;
    }
}

fn mergeMixinEdges(comptime base: []const @import("edge.zig").Edge, comptime mixins: []const type) []const @import("edge.zig").Edge {
    comptime {
        // See mergeMixinFields.
        @setEvalBranchQuota(budget.flat);
        var result: []const @import("edge.zig").Edge = base;
        for (mixins) |M| {
            if (@hasDecl(M, "edges")) {
                result = result ++ M.edges;
            }
        }
        return result;
    }
}

fn mergeMixinIndexes(comptime base: []const @import("index.zig").Index, comptime mixins: []const type) []const @import("index.zig").Index {
    comptime {
        // See mergeMixinFields.
        @setEvalBranchQuota(budget.flat);
        var result: []const @import("index.zig").Index = base;
        for (mixins) |M| {
            if (@hasDecl(M, "indexes")) {
                result = result ++ M.indexes;
            }
        }
        return result;
    }
}

fn mergeMixinPolicies(comptime base: ?@import("../privacy/policy.zig").Policy, comptime mixins: []const type) ?@import("../privacy/policy.zig").Policy {
    comptime {
        // See mergeMixinFields.
        @setEvalBranchQuota(budget.flat);
        const PolicyT = @import("../privacy/policy.zig").Policy;
        var result = base;
        for (mixins) |M| {
            if (@hasDecl(M, "policy")) {
                const mixin_policy: ?PolicyT = M.policy;
                if (mixin_policy) |mp| {
                    if (result) |*r| {
                        r.rules = r.rules ++ mp.rules;
                    } else {
                        result = mp;
                    }
                }
            }
        }
        return result;
    }
}

/// Schema factory. Returns an opaque type that carries comptime metadata.
pub fn Schema(comptime name: []const u8, comptime config: struct {
    fields: []const @import("field.zig").Field = &.{},
    edges: []const @import("edge.zig").Edge = &.{},
    indexes: []const @import("index.zig").Index = &.{},
    mixins: []const type = &.{},
    policy: ?@import("../privacy/policy.zig").Policy = null,
    view: bool = false,
    view_sql: ?[]const u8 = null,
    soft_delete: bool = false,
    annotations: []const Annotation = &.{},
    /// Optional physical table name. Defaults to `toSnakeCase(name)`.
    /// Lets schemas map onto pre-existing tables (e.g. `zigshop_tag`).
    table_name: ?[]const u8 = null,
    /// Optional primary-key field name. Defaults to `"id"`. Set it when the
    /// pre-existing table's PK is named differently (e.g. `push_id`); the
    /// schema must declare a field with that name.
    pk: ?[]const u8 = null,
}) type {
    const all_fields = mergeMixinFields(config.fields, config.mixins);
    const all_edges = mergeMixinEdges(config.edges, config.mixins);
    const all_indexes = mergeMixinIndexes(config.indexes, config.mixins);
    const all_policy = mergeMixinPolicies(config.policy, config.mixins);

    return struct {
        pub const schema_name = name;
        pub const table_name = config.table_name;
        pub const pk = config.pk;
        pub const fields = all_fields;
        pub const edges = all_edges;
        pub const indexes = all_indexes;
        pub const policy = all_policy;
        pub const is_view = config.view;
        pub const view_sql = config.view_sql;
        pub const soft_delete = config.soft_delete;
        pub const annotations = config.annotations;
    };
}

// ------------------------------------------------------------------
// Tests
// ------------------------------------------------------------------

const field = @import("field.zig");
const budget = @import("../base/budget.zig");
const edge = @import("edge.zig");
const index = @import("index.zig");

test "Schema definition" {
    const Car = Schema("Car", .{
        .fields = &.{
            field.String("model"),
            field.Time("registered_at"),
        },
    });

    const User = Schema("User", .{
        .fields = &.{
            field.Int("age").Positive(),
            field.String("name").Default("unknown"),
        },
        .edges = &.{
            edge.To("cars", Car),
        },
        .indexes = &.{
            index.Fields(&.{"name"}).Unique(),
        },
    });

    try @import("std").testing.expectEqualStrings("User", User.schema_name);
    try @import("std").testing.expectEqual(@as(usize, 2), User.fields.len);
    try @import("std").testing.expectEqual(@as(usize, 1), User.edges.len);
    try @import("std").testing.expectEqual(@as(usize, 1), User.indexes.len);
}

test "Schema merges optional mixin policies from Schema() and null policy mixins" {
    const std = @import("std");
    const policy_mod = @import("../privacy/policy.zig");

    // (a) A Schema(...) whose `pub const policy` has type `?Policy` used as a mixin
    // alongside a base policy.
    const TenantSchemaMixin = Schema("TenantBase", .{
        .fields = &.{field.Int("tenant_id")},
        .policy = policy_mod.OnDelete,
    });
    const WithSchemaMixin = Schema("Invoice", .{
        .fields = &.{field.String("code")},
        .mixins = &.{TenantSchemaMixin},
        .policy = policy_mod.OnCreate,
    });
    try std.testing.expect(WithSchemaMixin.policy != null);
    const merged = WithSchemaMixin.policy.?;
    try std.testing.expectEqual(@as(usize, 2), merged.rules.len);
    try std.testing.expectEqual(policy_mod.Decision.deny, merged.eval(.{ .op = .create }).decision);
    try std.testing.expectEqual(policy_mod.Decision.deny, merged.eval(.{ .op = .delete }).decision);
    try std.testing.expectEqual(policy_mod.Decision.allow, merged.eval(.{ .op = .query }).decision);

    // (b) A mixin declaring `pub const policy: ?Policy = null` alongside a base policy.
    const NullPolicyMixin = struct {
        pub const fields: []const field.Field = &.{field.String("note")};
        pub const policy: ?policy_mod.Policy = null;
    };
    const WithNullPolicyMixin = Schema("Receipt", .{
        .fields = &.{field.String("ref")},
        .mixins = &.{NullPolicyMixin},
        .policy = policy_mod.OnUpdate,
    });
    try std.testing.expect(WithNullPolicyMixin.policy != null);
    const kept = WithNullPolicyMixin.policy.?;
    try std.testing.expectEqual(@as(usize, 1), kept.rules.len);
    try std.testing.expectEqual(policy_mod.Decision.deny, kept.eval(.{ .op = .update }).decision);
    try std.testing.expectEqual(policy_mod.Decision.allow, kept.eval(.{ .op = .query }).decision);
}
