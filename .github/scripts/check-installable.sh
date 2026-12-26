#!/bin/bash

# check-installable.sh <directory of packages>...
#
# Asks pacman to resolve each package, as on a machine with nothing installed,
# against the configured repositories and the given packages together. Fails when
# one that every machine has cannot be resolved.

set -euo pipefail
shopt -s nullglob

required='^(collie-(desktop|settings)(-dev)?|linux-collie|linux-collie-headers)$'

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
files=()
for dir in "$@"; do
  files+=("$dir"/*.pkg.tar.zst "$dir"/*.pkg.tar.xz)
done
mkdir -p "$work/repo" "$work/db/local"
for file in "${files[@]}"; do
  ln -s "$(realpath "$file")" "$work/repo/"
done
repo-add -q "$work/repo/collie-check.db.tar.gz" "$work"/repo/*.pkg.tar.* >/dev/null

cp -a "${PACMAN_SYNC_DIR:-/var/lib/pacman/sync}" "$work/db/sync"
cp "$work/repo/collie-check.db.tar.gz" "$work/db/sync/collie-check.db"
# First, as Collie's own repository comes before the distribution's.
{
  printf '[options]\nArchitecture = auto\nSigLevel = Never\n[collie-check]\nServer = file://%s\n' "$work/repo"
  for db in "$work"/db/sync/*.db; do
    name=$(basename "$db" .db)
    [[ $name == "collie-check" ]] || printf '[%s]\nServer = file:///nowhere\n' "$name"
  done
} >"$work/pacman.conf"

status=0
while read -r package; do
  if ! problem=$(pacman --config "$work/pacman.conf" --dbpath "$work/db" -Sp --noconfirm "collie-check/$package" 2>&1 </dev/null); then
    # The unmet dependencies are ":: unable to satisfy" lines, not errors.
    problem=$(sed -n '/^file:/d; /failed to prepare/d; s/^:: //p; s/^\(error\|warning\): //p' <<<"$problem" | paste -sd ' ')
    if [[ $package =~ $required ]]; then
      echo "::error::$package cannot be installed: $problem"
      status=1
    else
      echo "::warning::$package needs packages from elsewhere: $problem"
    fi
  fi
done < <(pacman --config "$work/pacman.conf" --dbpath "$work/db" -Slq collie-check)
exit "$status"
