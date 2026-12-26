# collie-mac

Apple Silicon runtime support for Collie: the platform root (`/usr/share/collie-platform`), Wi-Fi resume recovery, the headset microphone mapping, speaker safety, the audio watchdog, setup and app hooks, battery charge limits and the hardware video decode default. The source is `collie-mac/` in [collielinux/collie-silicon-pkgs](https://github.com/collielinux/collie-silicon-pkgs). The recipe comes from Omarchy's `omarchy-mac`.

The package is aarch64-only. It keeps Omarchy's group name, `omarchy-platform-apple-silicon`, because the other Mac packages in this repository carry it. `depends` holds what every Mac needs, so an offline first boot has it; the removable defaults are in Collie's `install/collie-aarch64-apple.packages`.

## Updates

1. Set `_commit` to a full collie-silicon-pkgs commit and `pkgver` to `collie-mac/version` at that commit.
2. Reset `pkgrel` to 1 when `pkgver` increases; bump it to re-pin or rebuild the same version.
3. Refresh `sha256sums` with `makepkg -g`.

Publish it together with `collie-mac-boot`, and with or before a Collie that looks for them by name.
