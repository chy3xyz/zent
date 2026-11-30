const std = @import("std");

/// Refusal from `validateIdent`: the name is not a plain SQL identifier that
/// can safely be interpolated (for example into a dynamic `ORDER BY`) without
/// going through `Dialect.quoteIdent` / a bound parameter.
pub const InvalidIdentifier = error{InvalidIdentifier};

/// True when `c` is allowed as the first character of an unquoted identifier
/// under the conservative subset this helper accepts (letter or `_`).
fn isIdentStart(c: u8) bool {
    return (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or c == '_';
}

/// True when `c` is allowed after the first character (letter, digit, or `_`).
fn isIdentContinue(c: u8) bool {
    return isIdentStart(c) or (c >= '0' and c <= '9');
}

/// Reject a name that is not a plain SQL identifier.
///
/// Use this before interpolating a *caller-supplied* column / order target into
/// SQL (dynamic `ORDER BY`, raw column lists). It is **not** a substitute for
/// `Dialect.quoteIdent`: quoting still escapes odd but legitimate names; this
/// helper refuses anything that is not the conservative `[A-Za-z_][A-Za-z0-9_]*`
/// shape — empty, digits-first, whitespace, quotes, NUL, punctuation.
///
/// Existing builder `ident()` paths keep quoting as before; they do not call
/// this. Call sites that used to prepare a whole statement just to learn the
/// column was nonsense can ask here instead (Z28).
pub fn validateIdent(name: []const u8) InvalidIdentifier!void {
    if (name.len == 0) return error.InvalidIdentifier;
    if (!isIdentStart(name[0])) return error.InvalidIdentifier;
    for (name[1..]) |c| {
        if (!isIdentContinue(c)) return error.InvalidIdentifier;
    }
}

test "validateIdent accepts plain identifiers" {
    try validateIdent("id");
    try validateIdent("_private");
    try validateIdent("created_at");
    try validateIdent("A1");
    try validateIdent("camelCase");
}

test "validateIdent refuses empty, digits-first, quotes, whitespace, and punctuation" {
    try std.testing.expectError(error.InvalidIdentifier, validateIdent(""));
    try std.testing.expectError(error.InvalidIdentifier, validateIdent("1id"));
    try std.testing.expectError(error.InvalidIdentifier, validateIdent("id name"));
    try std.testing.expectError(error.InvalidIdentifier, validateIdent("id\x00x"));
    try std.testing.expectError(error.InvalidIdentifier, validateIdent("id\"x"));
    try std.testing.expectError(error.InvalidIdentifier, validateIdent("id`x"));
    try std.testing.expectError(error.InvalidIdentifier, validateIdent("id;drop"));
    try std.testing.expectError(error.InvalidIdentifier, validateIdent("id-name"));
    try std.testing.expectError(error.InvalidIdentifier, validateIdent("id.table"));
    try std.testing.expectError(error.InvalidIdentifier, validateIdent("中文"));
}
