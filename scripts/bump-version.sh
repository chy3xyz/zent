#!/usr/bin/env bash
# Bump the package version from a single source and keep every derived file
# in sync: build.zig.zon + README.md/README_CN.md + CHANGELOG.md + tag.
#
# Usage: scripts/bump-version.sh 0.18.0
#
# NOTE: build.zig.zon `.fingerprint` must NOT change on a version bump — it is
# the stable package identity consumers lock onto.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

NEW="${1:-}"
if [[ ! "$NEW" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "usage: $0 <new_version>   (e.g. $0 0.18.0)" >&2
  exit 1
fi

OLD="$(sed -n 's/^    \.version = "\([0-9.]*\)",$/\1/p' build.zig.zon | head -1)"
if [[ -z "$OLD" ]]; then
  echo "bump-version: could not read current version from build.zig.zon" >&2
  exit 1
fi
if ! git diff --quiet || ! git diff --cached --quiet; then
  echo "bump-version: working tree has uncommitted changes; commit or stash them first" >&2
  exit 1
fi
echo "bump-version: $OLD -> $NEW"

TMP_FILES=()
cleanup() {
  if (( ${#TMP_FILES[@]} > 0 )); then
    rm -f "${TMP_FILES[@]}"
  fi
}
trap cleanup EXIT

sed_inplace() {
  local expr="$1"
  local file="$2"
  local tmp
  tmp="$(mktemp)"
  TMP_FILES+=("$tmp")
  sed "$expr" "$file" > "$tmp"
  mv "$tmp" "$file"
}

OLD_RE="${OLD//./\\.}"

# 1) Single source of truth.
sed_inplace "s/\.version = \"$OLD_RE\"/.version = \"$NEW\"/" build.zig.zon

# Also the comptime mirror consumers read (`zent.version`), so
# scripts/check-version.sh finds them equal.
sed_inplace "s/^pub const version = \"$OLD_RE\";$/pub const version = \"$NEW\";/" src/version.zig

# 2) Derived doc references.
for f in README.md README_CN.md; do
  if [[ -f "$f" ]]; then
    sed_inplace "s/$OLD_RE/$NEW/g" "$f"
  fi
done
if [[ -f AGENTS.md ]]; then
  sed_inplace "s/^- Version: \*\*v$OLD_RE\*\*/- Version: **v$NEW**/" AGENTS.md
fi

# 3) CHANGELOG: rename [Unreleased] to the new release section and open a
#    fresh [Unreleased] above it (Keep a Changelog flow). Creates the file
#    when missing.
if [[ ! -f CHANGELOG.md ]]; then
  printf '# Changelog\n\nAll notable changes to this project will be documented in this file.\n\n## [Unreleased]\n\n' > CHANGELOG.md
fi
DATE="$(date +%F)"
sed_inplace "s/^## \[Unreleased\]$/## [$NEW] - $DATE/" CHANGELOG.md
first_section="$(grep -n '^## \[' CHANGELOG.md | head -1 | cut -d: -f1)"
if [[ -n "$first_section" ]]; then
  tmp="$(mktemp)"
  TMP_FILES+=("$tmp")
  head -n "$((first_section - 1))" CHANGELOG.md > "$tmp"
  {
    printf '## [Unreleased]\n\n'
    tail -n "+$first_section" CHANGELOG.md
  } >> "$tmp"
  mv "$tmp" CHANGELOG.md
fi

# 4) Commit version bump, then create annotated tag (local only; push explicitly).
release_files=(build.zig.zon src/version.zig CHANGELOG.md)
for f in README.md README_CN.md AGENTS.md; do
  if [[ -f "$f" ]]; then
    release_files+=("$f")
  fi
done
git add "${release_files[@]}"
git commit -m "chore(release): v$NEW"
git tag -a "v$NEW" -m "Release v$NEW"

echo "bump-version: done. verify with: bash scripts/check-version.sh"
echo "bump-version: push with: git push origin main && git push origin --tags"
