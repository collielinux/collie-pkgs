# collie-mac-boot

Apple Silicon boot support for Collie: the Mac initramfs drop-ins and hooks, in-place encryption, vendor firmware in early boot, first boot of a Mac image, Limine activation, the boot check and factory reset. The source is `collie-mac-boot/` in [collielinux/collie-silicon-pkgs](https://github.com/collielinux/collie-silicon-pkgs). The recipe comes from Omarchy's `omarchy-mac-boot`, without the scriptlet steps that moved Macs off earlier Omarchy packages.

The package is aarch64-only. `asahi-scripts` and `asahi-alarm-keyring` come from the asahi-alarm repository, which only the Apple pacman profile configures. `limine-mkinitcpio-hook` 1.39.0-2 is the first build that leaves a Mac's `/boot` to mkinitcpio until Limine is activated.

## Updates

1. Set `_commit` to a full collie-silicon-pkgs commit and `pkgver` to its UTC commit date (`TZ=UTC0 git show -s --format=%cd --date=format-local:%Y%m%d <sha>`); `prepare()` checks both.
2. Reset `pkgrel` to 1 when `pkgver` changes; bump it for a second pin on the same date or a rebuild.
3. Refresh `sha256sums` with `makepkg -g`.

Publish it together with `collie-mac`: that package owns `speakersafetyd`'s preset.
