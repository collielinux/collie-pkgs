#!/bin/bash

# Builds one architecture's packages for publish-repo.yml, as root in an Arch
# container with the checkout at /src. It runs every recipe's own build scripts,
# so it never sees the signing key: sign-repo.sh signs what this leaves in
# /src/unsigned.
#
# A recipe that has not changed since the last beta is not built again. Its
# packages are taken from that beta (/src/previous) with their signatures, which
# sign-repo.sh checks. A rebuild against newer libraries therefore needs a new
# pkgrel, as it does for anyone who already has the package.

set -euo pipefail
shopt -s nullglob

: "${ARCH:?}"

collie=(collie-settings collie-desktop collie-settings-dev collie-desktop-dev collie-keyring collie-nvim collie-screensaver owe shear tally snip ttf-geist)
# What the default install took from Omarchy's package server.
hosted=(
  limine-mkinitcpio-hook limine-snapper-sync quickshell collie-power-profiles-daemon
  aether asdcontrol cliamp disktree-bin hex-bin hype mise-bin monologue signed
  ttf-ia-writer ttf-jetbrains-mono-nerd-basic ttfx tzupdate ufw-docker vi yaru-icon-theme yay
)
recipes=("${collie[@]}" "${hosted[@]}")
# Apple Silicon packages exist only on aarch64, and Arch has Ghostty for x86_64.
if [[ $ARCH == "aarch64" ]]; then
  recipes+=(collie-mac collie-mac-boot ghostty)
fi

out=/src/unsigned
previous=/src/previous
mkdir -p "$out" /build

# A full upgrade: the pinned image is older than the mirrors, and installing one
# new package over old ones can break the rest.
pacman -Syyu --disable-sandbox --noconfirm --needed base-devel git pacman-contrib
useradd -m -s /bin/bash builder
sed -i -E '/^OPTIONS=/s/([( ])debug\b/\1!debug/' /etc/makepkg.conf

recipe_hash() {
  awk -v recipe="$1" '$1 == recipe { print $2 }' /src/recipe-hashes.txt
}

# The last beta's packages for a recipe, when it was built from this very recipe.
reuse() {
  local recipe=$1 line files file
  line=$(awk -v recipe="$recipe" -v hash="$(recipe_hash "$recipe")" '$1 == recipe && $2 == hash' "$previous/recipes.txt" 2>/dev/null) || return 1
  read -ra files <<<"${line#* * }"
  (( ${#files[@]} > 0 )) || return 1
  for file in "${files[@]}"; do
    [[ -s $previous/$ARCH/$file && -s $previous/$ARCH/$file.sig ]] || return 1
  done
  for file in "${files[@]}"; do
    cp "$previous/$ARCH/$file" "$previous/$ARCH/$file.sig" "$out/"
  done
  record "$recipe" "${files[@]}"
}

record() {
  local recipe=$1
  shift
  echo "$recipe $(recipe_hash "$recipe") $*" >>"$out/recipes.txt"
}

build() {
  local recipe=$1 dir fields packages needed files flags=(--noconfirm --nodeps -f --skippgpcheck)
  # A directory per attempt. They go when the container does.
  dir=$(mktemp -d "/build/$recipe.XXXXXX")
  cp -a "/src/pkgbuilds/$recipe/." "$dir/"
  chown -R builder:builder "$dir"
  # depends too: collie-nvim needs neovim at build time and it lives in depends,
  # not makedepends. The recipes that only copy files, or whose dependencies are
  # not in the repositories this container has, need makedepends alone.
  case $recipe in
    collie-desktop* | collie-settings* | *-bin | ttf-* | ufw-docker | yaru-icon-theme) fields="makedepends" ;;
    # Their recipes run the packages' own tests, which need these.
    collie-mac*) fields="makedepends|checkdepends" ;;
    # power-profiles-daemon's meson setup asks for its test tools.
    collie-power-profiles-daemon | owe) fields="makedepends|checkdepends|depends" ;;
    *) fields="makedepends|depends" ;;
  esac
  if [[ " ${collie[*]} collie-mac collie-mac-boot " == *" $recipe "* ]]; then
    flags+=(--skipchecksums)
  fi
  local srcinfo
  srcinfo=$(cd "$dir" && su builder -c "makepkg --printsrcinfo") || return 1
  packages=$(grep -c '^pkgname = ' <<<"$srcinfo")
  # A package may need another from the same recipe, which this build makes.
  mapfile -t needed < <(comm -23 \
    <(sed -nE "s/^\s*($fields)(_$ARCH)? = //p" <<<"$srcinfo" | sed 's/[<>=].*//; /^$/d' | sort -u) \
    <(sed -n 's/^pkgname = //p' <<<"$srcinfo" | sort -u))
  if (( ${#needed[@]} > 0 )); then
    pacman -S --disable-sandbox --needed --noconfirm "${needed[@]}" || return 1
  fi
  case $recipe in
    # Their test suites want a desktop, a display or hardware.
    collie-power-profiles-daemon | limine-* | yaru-icon-theme) flags+=(--nocheck) ;;
  esac
  (cd "$dir" && su builder -c "HOME=/home/builder makepkg ${flags[*]}") || return 1
  files=("$dir"/*.pkg.tar.zst "$dir"/*.pkg.tar.xz)
  if (( ${#files[@]} != packages )); then
    echo "Expected $packages packages from $recipe, found ${#files[@]}" >&2
    return 1
  fi
  mv "${files[@]}" "$out/"
  record "$recipe" "${files[@]##*/}"
}

failed=()
for recipe in "${recipes[@]}"; do
  if reuse "$recipe"; then
    echo "=== $recipe is unchanged"
  else
    echo "::group::Building $recipe"
    # Once more after a pause: most failures are a download server's.
    build "$recipe" || { sleep 30; build "$recipe"; } || failed+=("$recipe")
    echo "::endgroup::"
  fi
done

# Fail loudly rather than publish a partial repo, once every recipe had a turn.
if (( ${#failed[@]} > 0 )); then
  echo "::error::These did not build on $ARCH: ${failed[*]}"
  exit 1
fi
