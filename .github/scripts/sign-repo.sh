#!/bin/bash

# Signs what build-repo.sh left in /src/unsigned and makes the repository
# database, for publish-repo.yml. It has the signing key, so it runs in a
# container of its own and builds nothing.

set -euo pipefail
shopt -s nullglob

: "${ARCH:?}" "${SIGNING_KEYID:?}" "${COLLIE_GPG_PRIVATE_KEY:?}"

export GNUPGHOME=/gnupg
mkdir -m 700 "$GNUPGHOME"
printf '%s' "$COLLIE_GPG_PRIVATE_KEY" | gpg --batch --import
unset COLLIE_GPG_PRIVATE_KEY

repo=/repo/$ARCH
mkdir -p "$repo"
mv /src/unsigned/recipes.txt "/src/repo-out/recipes-$ARCH.txt"
cp /src/unsigned/* "$repo/"

# The prebuilt kernel, only as its own workflow signed it.
if [[ -d /src/kernel ]]; then
  for name in linux-collie linux-collie-headers linux-collie-nvidia-open; do
    found=("/src/kernel/$name"-[0-9]*.pkg.tar.zst)
    if (( ${#found[@]} != 1 )); then
      echo "Expected one $name package in the kernel release, found ${#found[@]}" >&2
      exit 1
    fi
    cp "${found[0]}" "${found[0]}.sig" "$repo/"
  done
fi

cd "$repo"
# pacman.conf requires package signatures (SigLevel = Required DatabaseOptional),
# so each package has a detached .sig that repo-add embeds into the database. One
# that came with its signature must verify against the key.
for package in ./*.pkg.tar.zst ./*.pkg.tar.xz; do
  if [[ -f $package.sig ]]; then
    gpg --batch --verify "$package.sig" "$package"
  else
    gpg --batch --yes --pinentry-mode loopback --local-user "$SIGNING_KEYID" --detach-sign --no-armor "$package"
  fi
done

# -s signs the database itself; -k selects the key. pacman 7 fetches the
# uncompressed names (collie.db, collie.files); older pacman takes the .tar.gz
# forms. repo-add emits both, with a signature for each.
repo-add -s -k "$SIGNING_KEYID" collie.db.tar.gz ./*.pkg.tar.zst ./*.pkg.tar.xz
tar -czf "/src/repo-out/repo-$ARCH.tar.gz" -C /repo "$ARCH"
