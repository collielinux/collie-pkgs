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
#
#   build-repo.sh              every recipe
#   build-repo.sh list         name the recipes that changed, building nothing
#   build-repo.sh one RECIPE   that recipe alone
#
# publish-repo.yml first has modal_packages.py build the changed recipes on
# rented machines, which run `one`, and leaves the results in /src/built. What
# is missing from there, for any reason, is built here.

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
# Drivers and firmware for particular machines, installed by collie's
# install/hardware. Many download from a vendor's site, so one that does not
# build keeps its last published packages instead of failing the run.
drivers=(libfprint-git qmk-hid v4l2-relayd xpadneo-dkms)
if [[ $ARCH == "aarch64" ]]; then
  drivers+=(
    asus-proart-p14-speaker-firmware asus-zenbook-a16-audio iptsd qcom-firmware-extract qemu-user-static
    surface-pro-11-sensors surface-pro-11-support surface-snapdragon-addresses
  )
else
  drivers+=(
    dell-xps-touchpad-haptics dell-xps13-sidecar-amps intel-ipu7-camera lib32-nvidia-580xx-utils
    linux-firmware-cirrus-dx13260 macbook12-spi-driver-dkms nvidia-580xx-utils supergfxctl
    tuxedo-drivers-nocompatcheck-dkms yt6801-dkms
  )
fi
# Apps from the Install menu that the AUR lacks, or that take too long to compile
# on the machine that wants them. They may fail as drivers may.
apps=(
  hermes-desktop libretro-cap32-git libretro-database-git libretro-fbneo-git libretro-uae-git
  libretro-vice-git retroarch-joypad-autoconfig-git
)
recipes=("${collie[@]}" "${hosted[@]}" "${drivers[@]}" "${apps[@]}")
# Device trees and Apple Silicon packages exist only on aarch64, and Arch has Ghostty for x86_64.
if [[ $ARCH == "aarch64" ]]; then
  recipes+=(linux-collie-dtbs collie-mac collie-mac-boot ghostty)
fi

src=${COLLIE_BUILD_SRC:-/src}
out=$src/unsigned
previous=$src/previous
mode=${1:-all}

recipe_hash() {
  awk -v recipe="$1" '$1 == recipe { print $2 }' "$src/recipe-hashes.txt"
}

# Sets `files` to the last beta's packages for a recipe, when they are all there
# and were built from the recipe with this hash.
published() {
  local recipe=$1 hash=$2 line file
  files=()
  line=$(awk -v recipe="$recipe" -v hash="$hash" '$1 == recipe && $2 == hash' "$previous/recipes.txt" 2>/dev/null) || return 1
  read -ra files <<<"${line#* * }"
  (( ${#files[@]} > 0 )) || return 1
  for file in "${files[@]}"; do
    [[ -s $previous/$ARCH/$file && -s $previous/$ARCH/$file.sig ]] || return 1
  done
}

if [[ $mode == "list" ]]; then
  for recipe in "${recipes[@]}"; do
    hash=$(recipe_hash "$recipe")
    published "$recipe" "$hash" || echo "$recipe $hash"
  done
  exit
fi

mkdir -p "$out" /build

# A full upgrade: the pinned image is older than the mirrors, and installing one
# new package over old ones can break the rest.
pacman -Syyu --disable-sandbox --noconfirm --needed base-devel git pacman-contrib
id builder &>/dev/null || useradd -m -s /bin/bash builder
sed -i -E '/^OPTIONS=/s/([( ])debug\b/\1!debug/' /etc/makepkg.conf

reuse() {
  local recipe=$1 hash=$2 files file
  published "$recipe" "$hash" || return 1
  for file in "${files[@]}"; do
    cp "$previous/$ARCH/$file" "$previous/$ARCH/$file.sig" "$out/"
  done
  record "$recipe" "$hash" "${files[@]}"
}

record() {
  echo "$*" >>"$out/recipes.txt"
}

# The packages modal_packages.py brought back for a recipe.
take_built() {
  local recipe=$1 files=("$src/built/$1"/*.pkg.tar.*)
  (( ${#files[@]} > 0 )) || return 1
  mv "${files[@]}" "$out/"
  record "$recipe" "$(recipe_hash "$recipe")" "${files[@]##*/}"
}

# The last beta's packages for a driver or an app whose new recipe does not
# build. They stay recorded under the recipe they came from, so the next run tries again.
keep_last() {
  local recipe=$1 hash
  hash=$(awk -v recipe="$recipe" '$1 == recipe { print $2 }' "$previous/recipes.txt" 2>/dev/null) || true
  if [[ -n $hash ]] && reuse "$recipe" "$hash"; then
    echo "::warning::$recipe did not build on $ARCH; keeping its last published packages"
  else
    echo "::warning::$recipe did not build on $ARCH and has none published yet; leaving it out"
  fi
}

build() {
  local recipe=$1 dir fields packages needed files flags=(--noconfirm --nodeps -f --skippgpcheck)
  # A directory per attempt. They go when the container does.
  dir=$(mktemp -d "/build/$recipe.XXXXXX")
  cp -a "$src/pkgbuilds/$recipe/." "$dir/"
  mkdir "$dir/finished"
  chown -R builder:builder "$dir"
  # depends too: collie-nvim needs neovim at build time and it lives in depends,
  # not makedepends. The recipes that only copy files, or whose dependencies are
  # not in the repositories this container has, need makedepends alone.
  case $recipe in
    collie-desktop* | collie-settings* | *-bin | *-dkms | *nvidia-580xx* | ttf-* | ufw-docker | yaru-icon-theme) fields="makedepends" ;;
    dell-* | linux-firmware-*) fields="makedepends" ;;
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
  # Another of these drivers, which only the finished package needs.
  case $recipe in
    intel-ipu7-camera) mapfile -t needed < <(printf '%s\n' "${needed[@]}" | grep -vx 'v4l2-relayd') ;;
    surface-pro-11-support) mapfile -t needed < <(printf '%s\n' "${needed[@]}" | grep -vx 'surface-snapdragon-addresses') ;;
  esac
  if (( ${#needed[@]} > 0 )); then
    pacman -S --disable-sandbox --needed --noconfirm "${needed[@]}" || return 1
  fi
  case $recipe in
    # Their test suites want a desktop, a display or hardware.
    collie-power-profiles-daemon | limine-* | yaru-icon-theme) flags+=(--nocheck) ;;
    # Theirs compile the module against an installed kernel, which this has none of.
    xpadneo-dkms | intel-ipu7-camera) flags+=(--nocheck) ;;
  esac
  (cd "$dir" && su builder -c "HOME=/home/builder PKGDEST='$dir/finished' makepkg ${flags[*]}") || return 1
  # Apart from the recipe's own sources, which can be packages too.
  files=("$dir"/finished/*.pkg.tar.zst "$dir"/finished/*.pkg.tar.xz)
  if (( ${#files[@]} != packages )); then
    echo "Expected $packages packages from $recipe, found ${#files[@]}" >&2
    return 1
  fi
  mv "${files[@]}" "$out/"
  record "$recipe" "$(recipe_hash "$recipe")" "${files[@]##*/}"
}

if [[ $mode == "one" ]]; then
  # The rented machines have cores to spare, which make does not use unasked.
  export MAKEFLAGS="-j$(nproc)"
  build "$2" || { sleep 30; build "$2"; }
  exit
fi

failed=()
for recipe in "${recipes[@]}"; do
  if reuse "$recipe" "$(recipe_hash "$recipe")"; then
    echo "=== $recipe is unchanged"
  elif take_built "$recipe"; then
    echo "=== $recipe was built on Modal"
  else
    echo "::group::Building $recipe"
    # Once more after a pause: most failures are a download server's.
    built=true
    build "$recipe" || { sleep 30; build "$recipe"; } || built=false
    echo "::endgroup::"
    if [[ $built == "false" ]]; then
      if [[ " ${drivers[*]} ${apps[*]} " == *" $recipe "* ]]; then
        keep_last "$recipe"
      else
        failed+=("$recipe")
      fi
    fi
  fi
done

# A package that depends on one nobody publishes cannot be installed or updated.
# That stops the run for what every machine has, and is only reported for a
# driver, an app or Apple Silicon, whose missing packages may be in the AUR.
bash "$src/.github/scripts/check-installable.sh" "$out" "$src/kernel" || failed+=("installable-check")

# Fail loudly rather than publish a partial repo, once every recipe had a turn.
if (( ${#failed[@]} > 0 )); then
  echo "::error::These did not build on $ARCH: ${failed[*]}"
  exit 1
fi
