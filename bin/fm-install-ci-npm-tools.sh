#!/usr/bin/env bash
# fm-install-ci-npm-tools.sh - install CI's pinned npm tools reproducibly.
#
# Installs the Pi package, TypeScript, and tasks-axi from the committed
# .github/ci-tools/package-lock.json with `npm ci`, so every transitive
# dependency resolves to the exact locked version instead of whatever the
# registry lists at run time. A plain `npm install -g <pkg>@<pin>` still
# re-resolves transitive ranges and can fail with ETARGET when a range is
# re-resolved against a freshly listed version the registry cannot serve yet.
#
# The tools land in <prefix>/lib/node_modules, the layout npm uses for global
# packages, and .github/ci-tools/.npmrc selects npm's shallow install strategy
# (the one global installs use) so each tool keeps its own dependencies nested
# under its package directory, where the Pi typecheck tests look for them.
# A caller that sets NPM_CONFIG_PREFIX=<prefix> gets the real `npm root -g`
# and `npm ls -g` answers the Pi extension tests read.
# Executables are linked in <prefix>/lib/node_modules/.bin.
#
# Usage:
#   fm-install-ci-npm-tools.sh <prefix-directory>
#     Install, then print two lines for the caller to apply:
#       NPM_CONFIG_PREFIX=<prefix>
#       PATH_ADD=<prefix>/lib/node_modules/.bin
#
# To change a pin, edit .github/ci-tools/package.json and regenerate the lock
# (the .npmrc beside it keeps the regenerated lock in the shallow layout):
#   (cd .github/ci-tools && npm install --package-lock-only --ignore-scripts)
set -eu

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOLS_DIR="$ROOT/.github/ci-tools"

die() {
  printf 'fm-install-ci-npm-tools.sh: %s\n' "$*" >&2
  exit 1
}

case "${1:-}" in
  -h|--help)
    sed -n '2,/^set -eu$/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
    exit 0
    ;;
esac

PREFIX=${1:?usage: fm-install-ci-npm-tools.sh <prefix-directory>}
command -v npm >/dev/null 2>&1 || die "npm is required"
[ -f "$TOOLS_DIR/package.json" ] || die "missing $TOOLS_DIR/package.json"
[ -f "$TOOLS_DIR/package-lock.json" ] || die "missing $TOOLS_DIR/package-lock.json"
[ -f "$TOOLS_DIR/.npmrc" ] || die "missing $TOOLS_DIR/.npmrc"

mkdir -p "$PREFIX/lib"
PREFIX=$(cd "$PREFIX" && pwd)
cp "$TOOLS_DIR/package.json" "$TOOLS_DIR/package-lock.json" "$TOOLS_DIR/.npmrc" "$PREFIX/lib/"
(cd "$PREFIX/lib" && npm ci --no-audit --no-fund) >&2 || die "npm ci failed"

printf 'NPM_CONFIG_PREFIX=%s\n' "$PREFIX"
printf 'PATH_ADD=%s\n' "$PREFIX/lib/node_modules/.bin"
