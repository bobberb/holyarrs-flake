#!/usr/bin/env bash
# Moves package.nix to a HolyArrs release and fills in its three hashes.
#   ./update.sh            the newest release tag
#   ./update.sh 1.4.2      a given one
# Each hash is found the usual Nix way: build with an empty hash and read the
# "got:" line. Go is checked too, since a release may ask for a newer one.
set -euo pipefail
cd "$(dirname "$0")"

repo=https://github.com/HolyArrs/holyarrs
fake=sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=

want=${1:-$(git ls-remote --tags --refs "$repo" |
  sed -n 's|.*refs/tags/\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$|\1|p' | sort -V | tail -1)}
[[ $want =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "update.sh: not a version: '$want'" >&2; exit 1; }

have=$(sed -n 's/^  version = "\(.*\)";/\1/p' package.nix)
echo "HolyArrs $have -> $want"
if [ "$want" != "$have" ] && [ "$(printf '%s\n%s\n' "$want" "$have" | sort -V | head -1)" = "$want" ]; then
  echo "update.sh: $want is older than $have; going back. A newer release may have changed the database: see Going back a version in README.md" >&2
fi

# Each hash sits on a line found from the one above it, so the three stay
# apart; each edit must change exactly one line.
set_hash() { # $1: src, npm or vendor; $2: the new hash
  case "$1" in
    src) sed -i "/^    tag = version;$/{n;s|^    hash = \".*\";$|    hash = \"$2\";|}" package.nix ;;
    npm) sed -i "/^      src = \"\${src}\/app\/frontend\";$/{n;s|^      hash = \".*\";$|      hash = \"$2\";|}" package.nix ;;
    vendor) sed -i "s|^  vendorHash = \".*\";$|  vendorHash = \"$2\";|" package.nix ;;
  esac
  [ "$(grep -c -- "\"$2\"" package.nix)" = 1 ] || { echo "update.sh: could not set the $1 hash" >&2; return 1; }
}

got() { # $1: attribute to build; prints the hash Nix wanted, or nothing
  { nix build ".#$1" --no-link 2>&1 || true; } | sed -n '/^ *got: *sha256-/{s/^ *got: *\(sha256-[^ ]*\)$/\1/p;q;}'
}

# Any failure, Ctrl-C included, puts the edited files back as they were, so a
# half-updated package.nix is never left behind.
edited=(package.nix README.md)
for f in "${edited[@]}"; do
  if [ -e "$f.before-update" ]; then
    echo "update.sh: $f.before-update is left from a run that was cut short; check $f against it, then remove it" >&2
    exit 1
  fi
done
for f in "${edited[@]}"; do cp "$f" "$f.before-update"; done
finished=
finish() {
  local status=$?
  if [ -z "$finished" ]; then
    for f in "${edited[@]}"; do mv -f "$f.before-update" "$f"; done
    echo "update.sh: stopped; ${edited[*]} put back as they were" >&2
    [ "$status" -ne 0 ] || status=1
  fi
  rm -f "${edited[@]/%/.before-update}"
  exit "$status"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

need_go() { # stops when the release's go.mod asks for a newer Go than the build has
  local need have
  need=$(nix eval --raw ".#holyarrs.src" --apply 'p: builtins.readFile "${p}/go.mod"' |
    sed -n 's/^go \([0-9.]*\)$/\1/p')
  [ -n "$need" ] || { echo "update.sh: found no go line in the release's go.mod" >&2; return 1; }
  have=$(nix eval --raw ".#holyarrs.go.version")
  if [ "$(printf '%s\n%s\n' "$need" "$have" | sort -V | head -1)" != "$need" ]; then
    echo "update.sh: go.mod needs Go $need but the build has $have; update the Go override in package.nix" >&2
    return 1
  fi
}

sed -i "s/^  version = \".*\";/  version = \"$want\";/" package.nix
sed -i "s/^Packaged version: \*\*.*\*\*\.$/Packaged version: **$want**./" README.md
sed -i "s|github.com/HolyArrs/holyarrs/blob/$have/|github.com/HolyArrs/holyarrs/blob/$want/|g" README.md
for part in src:holyarrs.src npm:holyarrs.web vendor:holyarrs; do
  mark=${part%%:*}
  set_hash "$mark" "$fake"
  h=$(got "${part#*:}")
  [ -n "$h" ] || { echo "update.sh: no hash came back for $mark; see: nix build .#${part#*:}" >&2; false; }
  set_hash "$mark" "$h"
  echo "  $mark $h"
  # Checked once the source is known and before the Go modules, whose build
  # would fail on an old Go with no hash to read.
  [ "$mark" != src ] || need_go
done

nix build .#holyarrs --no-link
finished=1
echo "Built $want. Run: nix flake check -L"
