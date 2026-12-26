#!/bin/bash

# Makes Aether a Collie app: it looks for Collie, reads and writes Collie's
# theme folders, and runs Collie's commands. Run in Aether's source directory.
#
# Collie keeps the layout and command names Aether already knows under its own
# name, so this is a rename. What must not change: the license, where Aether
# itself comes from, and the names used in files and links that other people's
# themes already contain (omarchy_theme_name, as_omarchy_theme).

set -euo pipefail

mapfile -t files < <(grep -rIil omarchy . --exclude-dir=.git --exclude-dir=.github --exclude=LICENSE --exclude='*.md')
sed -i -E \
  -e 's/omarchy_theme(_name)?\b/@theme\1@/g' \
  -e 's#https://omarchy\.org#https://github.com/collielinux/collie#g' \
  -e 's/\b([Aa])n Omarchy/\1 Collie/g' \
  -e 's/OMARCHY/COLLIE/g; s/Omarchy/Collie/g; s/omarchy/collie/g' \
  -e 's/@theme(_name)?@/omarchy_theme\1/g' \
  "${files[@]}"
find . -depth -name '*[oO]marchy*' -not -path './.git/*' | while read -r path; do
  name=${path##*/}
  name=${name//omarchy/collie}
  mv "$path" "${path%/*}/${name//Omarchy/Collie}"
done

# Collie counts its own versions, and every one of them has what Aether needs.
sed -i -E \
  -e 's/(minimum := )\[3\]int\{4, 5, 0\}/\1[3]int{1, 0, 0}/' \
  -e 's/(devBuildMinimum = )[0-9]+/\11/' \
  -e 's/(state = )classifyLinkedCheckout\(linkedCheckoutPath\(\)\)/\1SupportSupported/' \
  internal/collie/support.go
sed -i -E '/Collie|collie/s/\b(v?)4\.5\b/\11.0/g' internal/collie/support.go frontend/src/lib/i18n/locales/*.json
grep -q 'int{1, 0, 0}' internal/collie/support.go
grep -q '\bstate = SupportSupported$' internal/collie/support.go
grep -q 'devBuildMinimum = 1$' internal/collie/support.go
sed -i 's/hyprland;waybar;/niri;/' ./*.desktop build/linux/*.desktop
