"""Compile linux-collie on a rented Modal machine.

  linux_collie_modal.py check       a tiny package, to prove the machine works
  linux_collie_modal.py build OUT   the kernel, with its packages put in OUT

Needs MODAL_TOKEN_ID and MODAL_TOKEN_SECRET. Modal only compiles: the signing
key never leaves GitHub.
"""

import pathlib
import subprocess
import sys

import modal

CORES = 32

CHECK_PKGBUILD = """
pkgname=modal-check
pkgver=1
pkgrel=1
arch=(x86_64)
options=(!debug)
build() { echo 'int main(void) { return 0; }' >main.c; make main; }
package() { install -Dm755 main "$pkgdir/usr/bin/modal-check"; }
"""

app = modal.App("linux-collie")
image = modal.Image.from_registry(
    "ghcr.io/archlinux/archlinux:latest",
    setup_dockerfile_commands=[
        "RUN pacman -Syu --disable-sandbox --noconfirm --needed base-devel python python-pip"
        " && rm -f /usr/lib/python3*/EXTERNALLY-MANAGED && useradd -m builder",
    ],
)
# The machine loads this file again, without the repository around it.
if modal.is_local():
    repo = pathlib.Path(__file__).resolve().parents[2]
    image = image.add_local_dir(repo / "pkgbuilds/linux-collie", "/recipe")


def makepkg(jobs: int):
    """Build /home/builder/pkg and yield each package as (name, bytes) pieces."""
    script = """
      pacman -Syu --disable-sandbox --noconfirm
      cd /home/builder/pkg
      mapfile -t makedeps < <(CARCH=x86_64; source ./PKGBUILD; printf '%s\\n' "${makedepends[@]}")
      (( ${#makedeps[@]} == 0 )) || [[ -z ${makedeps[0]} ]] ||
        pacman -S --disable-sandbox --needed --noconfirm "${makedeps[@]}"
      chown -R builder:builder .
      # Every checksum and signature is checked, against the keys the recipe carries.
      su builder -c "
        [[ ! -d keys/pgp ]] || gpg --batch --import keys/pgp/*.asc
        MAKEFLAGS=-j$1 makepkg --noconfirm --nodeps"
    """
    subprocess.run(["bash", "-euo", "pipefail", "-c", script, "bash", str(jobs)], check=True)
    for package in sorted(pathlib.Path("/home/builder/pkg").glob("*.pkg.tar.zst")):
        with package.open("rb") as file:
            while piece := file.read(32 << 20):
                yield package.name, piece


# The limits cap what a runaway build can cost.
@app.function(image=image, cpu=(2, 2), memory=4096, timeout=15 * 60)
def check():
    pathlib.Path("/home/builder/pkg").mkdir()
    pathlib.Path("/home/builder/pkg/PKGBUILD").write_text(CHECK_PKGBUILD)
    yield from makepkg(4)


@app.function(image=image, cpu=(CORES, CORES), memory=64 * 1024, timeout=2 * 60 * 60)
def build():
    subprocess.run(["cp", "-r", "/recipe", "/home/builder/pkg"], check=True)
    # Modal counts physical cores, which run two jobs each.
    yield from makepkg(CORES * 2)


def main():
    mode = sys.argv[1]
    out = pathlib.Path(sys.argv[2] if len(sys.argv) > 2 else "out")
    out.mkdir(parents=True, exist_ok=True)
    with modal.enable_output(), app.run():
        for name, piece in (build if mode == "build" else check).remote_gen():
            with (out / name).open("ab") as file:
                file.write(piece)
    packages = sorted(out.glob("*.pkg.tar.zst"))
    if not packages:
        sys.exit("The build made no packages")
    for package in packages:
        print(package.name, package.stat().st_size)


if __name__ == "__main__":
    main()
