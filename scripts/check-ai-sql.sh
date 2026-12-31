#!/usr/bin/env bash
# Lint AI-written raw SQL for the failure modes that document rules alone
# do not catch: unscoped driver calls (tenant bypass), non-portable SQL and
# nondeterministic pagination.
#
#   bash scripts/check-ai-sql.sh [options] [path ...]
#
# Options:
#   --self-test          Run built-in self-tests and exit (no file scan).
#   --check-pagination   Enable BOTH pagination rules (also --strict-pagination).
#   --strict-pagination  Alias of --check-pagination.
#   --no-pagination      Disable pagination rules.
# Default path is `examples/` (application code; library internals in `src/`
# call drivers directly by design). Exit 1 on any violation, 0 otherwise.
#
# Scope contract (docs/AI_SQL_CONTRACT.md §3): any raw driver.query/exec or
# crud_helpers.queryRows call carrying SQL text must be accompanied by the
# zent.scope chain (forClient/forTable + withClause/writeClause) near the call
# or by an explicit `// zent-scope: pass-through <reason>` annotation.
#
# Pagination rules (docs/AI_SQL_CONTRACT.md §2):
#   - default: `limit-without-order` (top-level LIMIT without top-level ORDER BY;
#     exempts trailing literal `LIMIT 1`).
#   - with --check-pagination / --strict-pagination: also `order-without-tiebreaker`
#     (last top-level ORDER BY key not `id`/`*_id` and no GROUP BY).
#   - Both skip statements marked `// pagination: deterministic <reason>`.
set -euo pipefail
cd "$(dirname "$0")/.."

python3 - "$@" <<'PY'
import os
import re
import sys

CALL_RE = re.compile(r'(?:\.(?:query|exec|queryCtx|execCtx)\s*\(|\bqueryRows(?:In)?\s*\()')
SQL_RE = re.compile(r'\b(SELECT|INSERT|UPDATE|DELETE|WITH|CREATE|ALTER|DROP)\b', re.I)
FN_RE = re.compile(r'^\s*(?:pub\s+)?(?:fn|test)\b')

SCOPE_MARKERS = (
    'zent.scope', 'scope.forClient', 'scope.forTable', 'scope.appendForClient',
    'withClause(', 'writeClause(', 'appendToSelector(', 'appendToUpdate(',
)
PASS_THROUGH = 'zent-scope: pass-through'
PAG_PASS = 'pagination: deterministic'

VIOLATION_UNSCOPED = 'unscoped raw SQL (use zent.scope.forClient + withClause, or annotate // zent-scope: pass-through <reason>)'
VIOLATION_PG_PLACEHOLDER = 'PostgreSQL raw SQL uses ? placeholder (use $N or zent.sql_statement.render)'
VIOLATION_PG_MYSQL = 'MySQL-only syntax in PostgreSQL raw SQL'
VIOLATION_JOIN_QUAL = 'unqualified shared column in JOIN (qualify with the table alias)'
VIOLATION_LIMIT_NO_ORDER = 'limit-without-order: LIMIT without top-level ORDER BY (paginated batches can return different rows)'
VIOLATION_ORDER_NO_TIEBREAK = 'order-without-tiebreaker: last ORDER BY key is not id/*_id (append a unique tiebreaker)'


def function_span(lines, idx):
    """Approximate [start, end) line indices of the function containing idx."""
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


def top_level_keyword(sql, pattern, start_pos=0, limit_pos=None):
    """Return [match_start, match_end) of the first regex match at paren depth 0
    outside quotes and comments, at or after `start_pos` and before `limit_pos`."""
    depth = 0
    i = 0
    n = len(sql)
    while i < n:
        if limit_pos is not None and i >= limit_pos:
            return None
        c = sql[i]
        if c == "'":
            i += 1
            while i < n:
                if sql[i] == '\\' and i + 1 < n:
                    i += 2
                    continue
                if sql[i] == "'":
                    if i + 1 < n and sql[i + 1] == "'":
                        i += 2
                        continue
                    i += 1
                    break
                i += 1
            continue
        if c == '"' or c == '`':
            q = c
            i += 1
            while i < n and sql[i] != q:
                i += 1
            i += 1
            continue
        if sql.startswith('--', i):
            nl = sql.find('\n', i)
            i = n if nl < 0 else nl + 1
            continue
        if sql.startswith('/*', i):
            end_c = sql.find('*/', i + 2)
            i = n if end_c < 0 else end_c + 2
            continue
        if c == '(':
            depth += 1
            i += 1
            continue
        if c == ')':
            if depth > 0:
                depth -= 1
            i += 1
            continue
        if depth == 0 and i >= start_pos:
            m = pattern.match(sql, i)
            if m:
                return (m.start(), m.end())
        i += 1
    return None


LIMIT_KW = re.compile(r'LIMIT\b', re.I)
ORDER_KW = re.compile(r'ORDER\s+BY\b', re.I)
GROUP_KW = re.compile(r'GROUP\s+BY\b', re.I)


def pagination_findings(lit, strict):
    out = []
    lim = top_level_keyword(lit, LIMIT_KW)
    if lim is None:
        return out
    lim_start = lim[0]
    # Exempt trailing literal `LIMIT 1` (single-row key lookup / probe).
    tail = lit[lim_start:]
    if re.match(r'LIMIT\s+1\b(?!\s+OFFSET)', tail, re.I) and 'OFFSET' not in tail.upper():
        return out
    ord_pos = top_level_keyword(lit, ORDER_KW, 0, lim_start)
    if ord_pos is None:
        out.append(VIOLATION_LIMIT_NO_ORDER)
        return out
    if strict:
        if top_level_keyword(lit, GROUP_KW, 0, lim_start) is not None:
            return out  # grouped rows are distinct on group keys (issue #16 contract)
        keys_text = lit[ord_pos[1]:lim_start].strip()
        # Remove trailing commas before LIMIT and optional NULLS FIRST/LAST per key.
        last_key = keys_text.split(',')[-1].strip()
        last_key = re.sub(r'\s+(ASC|DESC)\b', '', last_key, flags=re.I).strip()
        last_key = re.sub(r'\s+NULLS\s+(FIRST|LAST)\b', '', last_key, flags=re.I).strip()
        # Extract unquoted final identifier (`"id"`, `t.id`, `` `id` ``).
        m = re.search(r'(?:["`]?([\w]+)["`]?)\s*$', last_key)
        col = m.group(1) if m else ''
        if not (col == 'id' or col.endswith('_id')):
            out.append(VIOLATION_ORDER_NO_TIEBREAK)
    return out


def check_source(path, text, pag_basic=True, pag_strict=False):
    lines = text.splitlines()
    findings = []
    pg_path = ('postgres' in path.lower() or '/pg_' in path.lower())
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
        window_raw = lines[max(start, idx - 30):min(end, idx + 10)]
        body = '\n'.join(window_raw)
        code_body = '\n'.join(re.sub(r'//.*', '', l) for l in window_raw)
        if has_sql and PASS_THROUGH not in body and not any(m in code_body for m in SCOPE_MARKERS):
            findings.append((idx + 1, VIOLATION_UNSCOPED))

        pag_exempt = PAG_PASS in body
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
            if has_sql and (pag_basic or pag_strict) and not pag_exempt:
                for msg in pagination_findings(lit, pag_strict):
                    findings.append((idx + 1, msg))
    return findings


def wrap_sql(sql):
    return f'fn f() !void {{ // zent-scope: pass-through pagination test\n var r = try drv.query("{sql}", &.{{}}); }}'


def self_test():
    cases = [
        ('default', 'app.zig', 'fn f() !void { var r = try drv.query("SELECT id FROM t WHERE tenant_id = ?", &.{}); }', [VIOLATION_UNSCOPED]),
        ('default', 'app.zig', 'fn f() !void { var s = try zent.scope.forClient(infos, "t", &client.t, .{});\n const q = try zent.scope.withClause(s, a, "SELECT id FROM t", false);\n var r = try drv.query(q, &.{}); }', []),
        ('default', 'app.zig', 'fn f() !void { // zent-scope: pass-through sqlite_master catalog\n var r = try drv.query("SELECT sql FROM sqlite_master", &.{}); }', []),
        ('default', 'postgres/repo.zig', 'fn f() !void { // zent-scope: pass-through catalog\n var r = try drv.query("SELECT id FROM t WHERE id = ?", &.{}); }', [VIOLATION_PG_PLACEHOLDER]),
        ('default', 'app.zig', 'fn f() !void { // zent-scope: pass-through report\n var r = try drv.query("SELECT o.id FROM o JOIN u ON o.uid = u.id WHERE deleted_at IS NULL", &.{}); }', [VIOLATION_JOIN_QUAL]),
        ('default', 'app.zig', 'fn f() !void { var q = client.t.Query();\n _ = try q.Where(preds.tEQ(1));\n var rows = try q.All(); }', []),
        ('default', 'app.zig', 'fn f() !void { // mention withClause( in a comment only\n var r = try drv.query("SELECT id FROM t", &.{}); }', [VIOLATION_UNSCOPED]),
        ('default', 'app.zig', 'fn f() !void { // zent-scope: pass-through report\n var r = try drv.query(\n    \\\\SELECT id FROM t\n    \\\\WHERE deleted_at IS NULL\n ); }', []),
        ('default', 'app.zig', 'fn f() !void { var r = try drv.query(\n    \\\\SELECT id FROM t\n    \\\\WHERE deleted_at IS NULL\n ); }', [VIOLATION_UNSCOPED]),
        # Issue #16 pagination acceptance cases.
        ('default', 'app.zig', wrap_sql('SELECT id FROM t LIMIT 10'), [VIOLATION_LIMIT_NO_ORDER]),
        ('strict', 'app.zig', wrap_sql('SELECT id FROM t ORDER BY tenant_id, id LIMIT 10'), []),
        ('strict', 'app.zig', wrap_sql('SELECT id FROM t ORDER BY created_at DESC LIMIT 10'), [VIOLATION_ORDER_NO_TIEBREAK]),
        ('default', 'app.zig', wrap_sql('SELECT id FROM t ORDER BY created_at DESC LIMIT 10'), []),  # strict-only rule
        ('strict', 'app.zig', wrap_sql('SELECT id FROM t WHERE pk = $1 LIMIT 1'), []),
        ('strict', 'app.zig', wrap_sql('SELECT day, COUNT(*) AS cnt FROM t GROUP BY day ORDER BY cnt DESC LIMIT 10'), []),
        ('strict', 'app.zig', 'fn f() !void { // zent-scope: pass-through t // pagination: deterministic id cursor only\n var r = try drv.query("SELECT id FROM t LIMIT 50", &.{}); }', []),
        ('strict', 'app.zig', wrap_sql('SELECT ROW_NUMBER() OVER (ORDER BY score DESC) AS rn FROM t LIMIT 10'), [VIOLATION_LIMIT_NO_ORDER]),
        ('off', 'app.zig', wrap_sql('SELECT id FROM t LIMIT 10'), []),
    ]
    failed = False
    for mode, path, text, expected in cases:
        if mode == 'default':
            got = [msg for _, msg in check_source(path, text, True, False)]
        elif mode == 'strict':
            got = [msg for _, msg in check_source(path, text, True, True)]
        else:
            got = [msg for _, msg in check_source(path, text, False, False)]
        if got != expected:
            print(f'self-test FAIL ({mode}): {text}: expected {expected}, got {got}', file=sys.stderr)
            failed = True
    if failed:
        return 1
    print('check-ai-sql: self-test OK')
    return 0


args = sys.argv[1:]
if '--self-test' in args:
    sys.exit(self_test())

pag_basic = True
pag_strict = False
paths = []
for a in args:
    if a == '--check-pagination' or a == '--strict-pagination':
        pag_basic = True
        pag_strict = True
    elif a == '--no-pagination':
        pag_basic = False
        pag_strict = False
    elif a.startswith('-'):
        print(f'unknown option: {a}', file=sys.stderr)
        sys.exit(2)
    else:
        paths.append(a)
if not paths:
    paths = ['examples']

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
        findings = check_source(path, f.read(), pag_basic, pag_strict)
    for line, msg in findings:
        total += 1
        print(f'{path}:{line}: {msg}', file=sys.stderr)

if total:
    print(f'check-ai-sql: {total} violation(s); see docs/AI_SQL_CONTRACT.md §2/§3/§5', file=sys.stderr)
    sys.exit(1)
print(f'check-ai-sql: OK ({len(files)} file(s))')
PY
