#!/usr/bin/env bash
# Lint AI-written raw SQL for the two failure modes that document rules alone
# do not catch: unscoped driver calls (tenant bypass) and non-portable SQL.
#
#   bash scripts/check-ai-sql.sh [--self-test] [path ...]
#
# Default path is `examples/` (application code; library internals in `src/`
# call drivers directly by design). Exit 1 on any violation, 0 otherwise.
#
# Scope contract (docs/AI_SQL_CONTRACT.md §3): any raw driver.query/exec or
# crud_helpers.queryRows call carrying SQL text must be accompanied in the same
# function by the zent.scope chain (forClient/forTable + withClause/writeClause)
# or by an explicit `// zent-scope: pass-through <reason>` annotation for calls
# that genuinely do not target a tenant-scoped table (catalog SQL, diagnostics).
set -euo pipefail
cd "$(dirname "$0")/.."

python3 - "$@" <<'PY'
import os
import re
import sys

CALL_RE = re.compile(r'(?:\.(?:query|exec|queryCtx|execCtx)\s*\(|\bqueryRows(?:In)?\s*\()')
SQL_RE = re.compile(r'\b(SELECT|INSERT|UPDATE|DELETE|WITH|CREATE|ALTER|DROP)\b', re.I)
FN_RE = re.compile(r'^\s*(?:pub\s+)?(?:fn|test)\b')
KW_SQLITE = re.compile(r'\.(?:sqlite|mysql)\b')

SCOPE_MARKERS = (
    'zent.scope', 'scope.forClient', 'scope.forTable', 'scope.appendForClient',
    'withClause(', 'writeClause(', 'appendToSelector(', 'appendToUpdate(',
)
PASS_THROUGH = 'zent-scope: pass-through'

VIOLATION_UNSCOPED = 'unscoped raw SQL (use zent.scope.forClient + withClause, or annotate // zent-scope: pass-through <reason>)'
VIOLATION_PG_PLACEHOLDER = 'PostgreSQL raw SQL uses ? placeholder (use $N or zent.sql_statement.render)'
VIOLATION_PG_MYSQL = 'MySQL-only syntax in PostgreSQL raw SQL'
VIOLATION_JOIN_QUAL = 'unqualified shared column in JOIN (qualify with the table alias)'


def function_span(lines, idx):
    """Approximate [start, end) line indices of the function containing idx."""
    indent = len(lines[idx]) - len(lines[idx].lstrip())
    start = 0
    for j in range(idx, -1, -1):
        if FN_RE.match(lines[j]):
            start = j
            break
    fn_indent = len(lines[start]) - len(lines[start].lstrip())
    end = len(lines)
    for j in range(start + 1, len(lines)):
        line = lines[j]
        if line.strip() and not line.lstrip().startswith('//'):
            cur = len(line) - len(line.lstrip())
            if cur <= fn_indent and line.lstrip().startswith('}'):
                end = j + 1
                break
    return start, end


def sql_literals(line):
    return re.findall(r'"([^"\\]*(?:\\.[^"\\]*)*)"', line)


def check_source(path, text):
    lines = text.splitlines()
    findings = []
    pg_path = ('postgres' in path.lower() or '/pg_' in path.lower())
    # Merge consecutive Zig multiline string literals (`\\ ...`) so SQL written
    # across lines is checked as one statement, not as isolated fragments.
    multiline_at = {}
    i = 0
    while i < len(lines):
        if lines[i].lstrip().startswith('\\\\'):
            start = i
            parts = []
            while i < len(lines) and lines[i].lstrip().startswith('\\\\'):
                parts.append(lines[i].lstrip()[2:])
                i += 1
            multiline_at[start] = '\n'.join(parts)
        else:
            i += 1

    for idx, line in enumerate(lines):
        stripped = line.strip()
        if stripped.startswith('//'):
            continue
        literals = sql_literals(line)
        if idx in multiline_at:
            literals.append(multiline_at[idx])
        is_call = bool(CALL_RE.search(line))
        has_sql = is_call and any(SQL_RE.search(s) for s in literals)
        # Multi-line raw SQL: the `.query(` is on one line, the SQL literal on
        # one of the next few lines.
        if is_call and not has_sql:
            for k in range(idx + 1, min(idx + 5, len(lines))):
                candidates = [multiline_at[k]] if k in multiline_at else sql_literals(lines[k])
                if any(SQL_RE.search(s) for s in candidates):
                    has_sql = True
                    literals.extend(candidates)
                    break
        if not (has_sql or (pg_path and literals)):
            continue

        start, end = function_span(lines, idx)
        # Scope markers must be real code, not a comment mentioning withClause;
        # and they should be near this call rather than anywhere in a long fn.
        window_raw = lines[max(start, idx - 30):min(end, idx + 10)]
        body = '\n'.join(window_raw)
        code_body = '\n'.join(re.sub(r'//.*', '', l) for l in window_raw)
        if has_sql and PASS_THROUGH not in body and not any(m in code_body for m in SCOPE_MARKERS):
            findings.append((idx + 1, VIOLATION_UNSCOPED))

        for lit in literals:
            if not SQL_RE.search(lit):
                continue
            if pg_path and re.search(r'(?<!\$)\?(?!\?)', lit):
                findings.append((idx + 1, VIOLATION_PG_PLACEHOLDER))
            if pg_path and re.search(r'`|ON\s+DUPLICATE\s+KEY|\bDATE\s*\(|FROM_UNIXTIME\s*\(', lit, re.I):
                findings.append((idx + 1, VIOLATION_PG_MYSQL))
            if re.search(r'\bJOIN\b', lit, re.I):
                for col in ('deleted_at', 'is_delete', 'tenant_id'):
                    if re.search(r'(?<![\w."`])' + col + r'\b', lit, re.I):
                        findings.append((idx + 1, VIOLATION_JOIN_QUAL))
                        break
    return findings


def self_test():
    cases = [
        ('app.zig', 'fn f() !void { var r = try drv.query("SELECT id FROM t WHERE tenant_id = ?", &.{}); }', [VIOLATION_UNSCOPED]),
        ('app.zig', 'fn f() !void { var s = try zent.scope.forClient(infos, "t", &client.t, .{});\n const q = try zent.scope.withClause(s, a, "SELECT id FROM t", false);\n var r = try drv.query(q, &.{}); }', []),
        ('app.zig', 'fn f() !void { // zent-scope: pass-through sqlite_master catalog\n var r = try drv.query("SELECT sql FROM sqlite_master", &.{}); }', []),
        ('postgres/repo.zig', 'fn f() !void { // zent-scope: pass-through catalog\n var r = try drv.query("SELECT id FROM t WHERE id = ?", &.{}); }', [VIOLATION_PG_PLACEHOLDER]),
        ('app.zig', 'fn f() !void { // zent-scope: pass-through report\n var r = try drv.query("SELECT o.id FROM o JOIN u ON o.uid = u.id WHERE deleted_at IS NULL", &.{}); }', [VIOLATION_JOIN_QUAL]),
        ('app.zig', 'fn f() !void { var q = client.t.Query();\n _ = try q.Where(preds.tEQ(1));\n var rows = try q.All(); }', []),
        ('app.zig', 'fn f() !void { // mention withClause( in a comment only\n var r = try drv.query("SELECT id FROM t", &.{}); }', [VIOLATION_UNSCOPED]),
        ('app.zig', 'fn f() !void { // zent-scope: pass-through report\n var r = try drv.query(\n    \\\\SELECT id FROM t\n    \\\\WHERE deleted_at IS NULL\n ); }', []),
        ('app.zig', 'fn f() !void { var r = try drv.query(\n    \\\\SELECT id FROM t\n    \\\\WHERE deleted_at IS NULL\n ); }', [VIOLATION_UNSCOPED]),
    ]
    failed = False
    for path, text, expected in cases:
        got = [msg for _, msg in check_source(path, text)]
        if got != expected:
            print(f'self-test FAIL: {path}: expected {expected}, got {got}', file=sys.stderr)
            failed = True
    if failed:
        return 1
    print('check-ai-sql: self-test OK')
    return 0


args = sys.argv[1:]
if '--self-test' in args:
    sys.exit(self_test())

paths = args or ['examples']
files = []
for p in paths:
    if os.path.isfile(p):
        if p.endswith('.zig'):
            files.append(p)
    elif os.path.isdir(p):
        for root, dirs, names in os.walk(p):
            dirs[:] = [d for d in dirs if d not in ('.zig-cache', 'zig-out')]
            for name in names:
                if name.endswith('.zig'):
                    files.append(os.path.join(root, name))
    else:
        print(f'check-ai-sql: path does not exist: {p}', file=sys.stderr)
        sys.exit(2)

total = 0
for path in sorted(files):
    with open(path, 'r', encoding='utf-8') as f:
        findings = check_source(path, f.read())
    for line, msg in findings:
        total += 1
        print(f'{path}:{line}: {msg}', file=sys.stderr)

if total:
    print(f'check-ai-sql: {total} violation(s); see docs/AI_SQL_CONTRACT.md §3/§5', file=sys.stderr)
    sys.exit(1)
print(f'check-ai-sql: OK ({len(files)} file(s))')
PY
