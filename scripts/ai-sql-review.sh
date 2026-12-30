#!/usr/bin/env bash
# Review the SQL introduced by a diff (default: HEAD~1..HEAD).
#
#   bash scripts/ai-sql-review.sh [base-ref]
#
# Three layers, cheap to expensive:
#   1. static scope/dialect linter on changed .zig files (fails the script);
#   2. offline three-dialect preview of complete SQL string literals added in
#      the diff (informational: dynamically assembled fragments may need args);
#   3. prepare-only `checkStatement` against $ZENT_DSN, when set (does not
#      execute anything; a missing DSN skips this layer).
set -euo pipefail
cd "$(dirname "$0")/.."

BASE="${1:-HEAD~1}"
if ! git rev-parse --verify "$BASE" >/dev/null 2>&1; then
    echo "ai-sql-review: unknown base ref: $BASE" >&2
    exit 2
fi

echo "== 1/3: static scope & dialect lint =="
# `src/` is the library itself: its internal driver/introspection calls are
# unscoped by design. The scope contract applies to application SQL.
changed_zig=()
while IFS= read -r f; do
    [[ -n "$f" && "$f" != src/* ]] && changed_zig+=("$f")
done < <(git diff --name-only --diff-filter=ACM "$BASE" -- '*.zig')
if (( ${#changed_zig[@]} > 0 )); then
    bash scripts/check-ai-sql.sh "${changed_zig[@]}"
else
    echo "ai-sql-review: no changed application .zig files"
fi

echo "== 2/3: offline three-dialect SQL preview =="
tmp_sql="$(mktemp)"
tmp_diff="$(mktemp)"
trap 'rm -f "$tmp_sql" "$tmp_diff"' EXIT
git diff -U0 "$BASE" > "$tmp_diff"
python3 - "$tmp_diff" "$tmp_sql" <<'PY'
import re
import sys

diff_path = sys.argv[1]
out_path = sys.argv[2]
SQL_RE = re.compile(
    r'^\s*(SELECT|WITH)\b|^\s*(INSERT\s+INTO|UPDATE|DELETE\s+FROM|CREATE\s+(TABLE|INDEX|VIEW)|ALTER\s+TABLE|DROP\s+(TABLE|VIEW|INDEX))\b',
    re.I,
)
LIT_RE = re.compile(r'"((?:[^"\\]|\\.)*)"')
FRAGMENT_END = re.compile(r'\b(WHERE|AND|OR|SET|VALUES|FROM|JOIN|ON|BY|LIMIT|OFFSET|AS|IN|IS|NOT)\s*$', re.I)

seen = set()
with open(diff_path, 'r', encoding='utf-8') as diff:
    lines = diff.readlines()
for line in lines:
    if not line.startswith('+') or line.startswith('+++'):
        continue
    for raw in LIT_RE.findall(line[1:]):
        text = raw.replace('\\"', '"').replace('\\n', '\n').replace('\\\\', '\\')
        text = text.strip()
        if not SQL_RE.search(text):
            continue
        if FRAGMENT_END.search(text) or text.endswith(('=', '?', ',', '(', '+')):
            continue
        if text not in seen:
            seen.add(text)
with open(out_path, 'w', encoding='utf-8') as f:
    for text in seen:
        f.write(text + ';\n')
PY

preview_ok=0
if [[ -s "$tmp_sql" ]]; then
    zig build >/dev/null
    if ./zig-out/bin/check_sql --preview "$tmp_sql"; then
        preview_ok=1
    fi
    echo "ai-sql-review: preview is informational (fragments with bound args may show parameter_mismatch)"
else
    echo "ai-sql-review: no complete SQL literals added"
fi

echo "== 3/3: prepare-only check against ZENT_DSN =="
if [[ -n "${ZENT_DSN:-}" && "$preview_ok" = "1" ]]; then
    ./zig-out/bin/check_sql --dsn "$ZENT_DSN" "$tmp_sql"
elif [[ -n "${ZENT_DSN:-}" ]]; then
    echo "ai-sql-review: skipped because preview flagged statements (fix those first)"
else
    echo "ai-sql-review: ZENT_DSN unset — skipped (set it to prepare-check added SQL without executing)"
fi
