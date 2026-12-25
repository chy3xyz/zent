#!/usr/bin/env bash
# Release-consistency gate:
#   1. build.zig.zon version must be referenced by README.md / README_CN.md
#   2. build.zig.zon version must equal src/version.zig (the mirror consumers
#      read at comptime, e.g. `zent.version`)
#   3. CHANGELOG.md must not declare the same version twice, and its first
#      version section must be the package version
#   4. package version must never be older than the latest git tag
#      (guards the tag/version drift that hit v0.12.1 vs v0.17.0 tags)
# Run in CI so a manual bump can never leave the repo inconsistent.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VERSION="$(sed -n 's/^    \.version = "\([0-9.]*\)",$/\1/p' build.zig.zon | head -1)"
if [[ -z "$VERSION" ]]; then
  echo "check-version: cannot read version from build.zig.zon" >&2
  exit 1
fi

fail=0
for f in README.md README_CN.md; do
  if ! grep -q "$VERSION" "$f"; then
    echo "check-version: $f does not reference version $VERSION" >&2
    fail=1
  fi
done

# AGENTS.md carries the version too, and drifted for four releases (v0.74.0 →
# v0.75.0) because nothing checked it: the file that tells an agent which
# version it is working on was the one file the release flow did not touch.
AGENTS_VERSION="$(sed -n 's/^- Version: \*\*v\([0-9.]*\)\*\*.*$/\1/p' AGENTS.md | head -1)"
if [[ -z "$AGENTS_VERSION" ]]; then
  echo "check-version: cannot read the version from AGENTS.md" >&2
  fail=1
elif [[ "$AGENTS_VERSION" != "$VERSION" ]]; then
  echo "check-version: AGENTS.md says $AGENTS_VERSION but build.zig.zon is $VERSION" >&2
  fail=1
fi

# The comptime mirror consumers read must match the package manifest.
MIRROR="$(sed -n 's/^pub const version = "\([0-9.]*\)";$/\1/p' src/version.zig | head -1)"
if [[ -z "$MIRROR" ]]; then
  echo "check-version: cannot read version from src/version.zig" >&2
  fail=1
elif [[ "$MIRROR" != "$VERSION" ]]; then
  echo "check-version: src/version.zig is $MIRROR but build.zig.zon is $VERSION" >&2
  echo "check-version: keep them in sync (scripts/bump-version.sh does both)" >&2
  fail=1
fi

# CHANGELOG hygiene: a version declared twice means someone hand-wrote the
# release section and then let the release script promote [Unreleased] as well
# — the resulting empty duplicate silently absorbs the real entries for any
# reader that stops at the first heading.
DUPES="$(sed -n 's/^\(## \[[^]]*\]\).*/\1/p' CHANGELOG.md | sort | uniq -d || true)"
if [[ -n "$DUPES" ]]; then
  echo "check-version: CHANGELOG.md declares a version section twice:" >&2
  echo "$DUPES" >&2
  echo "check-version: do not pre-write the release section; scripts/release.sh promotes [Unreleased] itself" >&2
  fail=1
fi

FIRST_VERSION_SECTION="$(grep -m 1 '^## \[[0-9]' CHANGELOG.md || true)"
if [[ "$FIRST_VERSION_SECTION" != "## [$VERSION]"* ]]; then
  echo "check-version: CHANGELOG.md's first version section is '${FIRST_VERSION_SECTION:-none}', expected ## [$VERSION]" >&2
  fail=1
fi

# Drift guard: latest tag (e.g. v0.18.0) must not be newer than the package.
# Filter to strict 3-part semver tags so pre-release tags like `v0.99.7-rc1`
# never break bash arithmetic.
LATEST_TAG="$(git tag --list 'v[0-9]*.[0-9]*.[0-9]*' --sort=-v:refname | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | head -1 || true)"
if [[ -n "$LATEST_TAG" ]]; then
  TAG_VER="${LATEST_TAG#v}"
  older() { # $1 < $2 as semver
    IFS=. read -r a b c <<<"$1"
    IFS=. read -r x y z <<<"$2"
    (( 10#$a < 10#$x )) || { (( 10#$a == 10#$x && 10#$b < 10#$y )) || { (( 10#$a == 10#$x && 10#$b == 10#$y && 10#$c < 10#$z )); }; }
  }
  if older "$VERSION" "$TAG_VER"; then
    echo "check-version: package version $VERSION is older than latest tag $LATEST_TAG" >&2
    echo "check-version: run scripts/bump-version.sh <x.y.z> then tag accordingly" >&2
    fail=1
  fi
fi

if [[ "$fail" -ne 0 ]]; then
  echo "check-version: run scripts/bump-version.sh to sync all files" >&2
  exit 1
fi
echo "check-version: OK ($VERSION consistent, >= latest tag ${LATEST_TAG:-none})"
