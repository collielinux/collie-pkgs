"""Compile linux-collie on a rented Modal machine.

  linux_collie_modal.py check [OUT] [ARCH]   a tiny package, to prove the machine works
  linux_collie_modal.py build OUT [ARCH]     the kernel, with its packages put in OUT

ARCH is x86_64, the default, or aarch64. Modal rents ARM machines only as
Sandboxes, so ARM builds in one of those and x86_64 in a Function.

Needs MODAL_TOKEN_ID and MODAL_TOKEN_SECRET. Modal only compiles: the signing
key never leaves GitHub.
"""

import pathlib
import shlex
import subprocess
import sys

import modal

CORES = 32

CHECK_PKGBUILD = """
pkgname=modal-check
pkgver=1
pkgrel=1
arch=(x86_64 aarch64)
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


# Builds /home/builder/pkg with $1 jobs.
MAKEPKG = """
  pacman -Syu --disable-sandbox --noconfirm
  cd /home/builder/pkg
  mapfile -t makedeps < <(CARCH=$(uname -m); source ./PKGBUILD; printf '%s\\n' "${makedepends[@]}")
  (( ${#makedeps[@]} == 0 )) || [[ -z ${makedeps[0]} ]] ||
    pacman -S --disable-sandbox --needed --noconfirm "${makedeps[@]}"
  chown -R builder:builder .
  # Every checksum and signature is checked, against the keys the recipe carries.
  su builder -c "
    [[ ! -d keys/pgp ]] || gpg --batch --import keys/pgp/*.asc
    MAKEFLAGS=-j$1 PKGEXT=.pkg.tar.zst makepkg --noconfirm --nodeps"
"""


def makepkg(jobs: int):
    """Build /home/builder/pkg and yield each package as (name, bytes) pieces."""
    subprocess.run(["bash", "-euo", "pipefail", "-c", MAKEPKG, "bash", str(jobs)], check=True)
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


def arm_image():
    # The image publish-repo.yml builds the other ARM packages in.
    return modal.Image.from_registry(
        "ghcr.io/menci/archlinuxarm@sha256:3e1074c407fc1a57c2a2117af6920c96a7cc906fa6f1f2da8a4a7fd3aa2c2f4e",
        platform="linux/arm64",
        setup_dockerfile_commands=[
            "RUN pacman -Syu --disable-sandbox --noconfirm --needed base-devel python python-pip"
            " && rm -f /usr/lib/python3*/EXTERNALLY-MANAGED && useradd -m builder",
        ],
    ).add_local_dir(repo / "pkgbuilds/linux-collie-aarch64", "/recipe")


def arm(mode, out):
    """Run the build in an ARM Sandbox and copy its packages to OUT."""
    kernel = mode == "build"
    if kernel:
        cores, memory, timeout = CORES, 64 * 1024, 2 * 60 * 60
        prepare = "cp -r /recipe /home/builder/pkg"
    else:
        cores, memory, timeout = 2, 4096, 15 * 60
        prepare = f"mkdir /home/builder/pkg; printf %s {shlex.quote(CHECK_PKGBUILD)} >/home/builder/pkg/PKGBUILD"
    sandbox = modal.Sandbox.create(
        app=app, image=arm_image(), cpu=(cores, cores), memory=memory, timeout=timeout
    )
    try:
        # One stream, so the log keeps its order and neither pipe can fill up.
        script = f"exec 2>&1; uname -m; nproc; {prepare}\n{MAKEPKG}"
        process = sandbox.exec("bash", "-euo", "pipefail", "-c", script, "bash", str(cores * 2))
        for line in process.stdout:
            print(line, end="", flush=True)
        if process.wait() != 0:
            sys.exit(f"The build failed with status {process.returncode}")
        listing = sandbox.exec("bash", "-c", "cd /home/builder/pkg && ls *.pkg.tar.zst")
        for name in listing.stdout.read().split():
            sandbox.filesystem.copy_to_local(f"/home/builder/pkg/{name}", str(out / name))
    finally:
        sandbox.terminate()


def main():
    mode = sys.argv[1]
    arch = sys.argv[3] if len(sys.argv) > 3 else "x86_64"
    out = pathlib.Path(sys.argv[2] if len(sys.argv) > 2 else "out")
    out.mkdir(parents=True, exist_ok=True)
    with modal.enable_output(), app.run():
        if arch == "aarch64":
            arm(mode, out)
        else:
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
