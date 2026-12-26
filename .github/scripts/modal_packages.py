"""Build the recipes that changed on rented Modal machines, for publish-repo.yml.

  modal_packages.py ARCH

Runs in the checkout, after recipe-hashes.txt and previous/ are there. Each
recipe gets a machine of its own, and all build at once. Finished packages land
in built/RECIPE, where build-repo.sh takes them; it builds whatever is missing
itself, so nothing here has to succeed.

Every finished recipe is also kept in a Modal volume under the hash of its
recipe, so a run that is cancelled or fails leaves its work to the next one. The
machines never see the volume: a recipe's build scripts could otherwise change
another recipe's packages.

Needs MODAL_TOKEN_ID and MODAL_TOKEN_SECRET. Modal only compiles: the signing
key never leaves GitHub.
"""

import concurrent.futures
import os
import pathlib
import shutil
import subprocess
import sys
import threading
import time

import modal

IMAGES = {
    "x86_64": ("ghcr.io/archlinux/archlinux:latest", "linux/amd64"),
    # The same image the workflow builds the ARM packages in.
    "aarch64": (
        "ghcr.io/menci/archlinuxarm@sha256:3e1074c407fc1a57c2a2117af6920c96a7cc906fa6f1f2da8a4a7fd3aa2c2f4e",
        "linux/arm64",
    ),
}
# Reserved, and the most it may use. Modal bills what is used above the
# reservation, and the limits cap what a runaway build can cost.
CORES = (2, 16)
MEMORY = (4 * 1024, 32 * 1024)
TIMEOUT = 45 * 60
MACHINES = 12

arch = sys.argv[1]
repo = pathlib.Path.cwd()
built = repo / "built"
printing = threading.Lock()


def changed():
    listing = subprocess.run(
        ["bash", ".github/scripts/build-repo.sh", "list"],
        env={**os.environ, "ARCH": arch, "COLLIE_BUILD_SRC": str(repo)},
        check=True, capture_output=True, text=True,
    ).stdout
    return [line.split() for line in listing.splitlines()]


def keep(partial, recipe):
    """Put a complete set of packages where build-repo.sh looks, all at once."""
    partial.rename(built / recipe)


def listing_of(volume):
    """Every kept package as ARCH/RECIPE/HASH/FILE. Asked once: Modal limits how
    often a volume may be listed, and a question per recipe is over that."""
    for wait in (5, 15, 30, 0):
        try:
            entries = volume.listdir("/", recursive=True)
            return [path for entry in entries if (path := entry.path.strip("/")).count("/") == 3]
        except Exception as error:
            print(f"Cannot list the kept packages: {error!r}", flush=True)
            time.sleep(wait)
    return []


def from_volume(volume, kept, key, partial):
    paths = [path for path in kept if path.startswith(f"{key}/")]
    for path in paths:
        with (partial / pathlib.PurePosixPath(path).name).open("wb") as file:
            for piece in volume.read_file(path):
                file.write(piece)
    return bool(paths)


def to_volume(volume, kept, recipe, key, partial):
    with volume.batch_upload(force=True) as batch:
        for package in partial.iterdir():
            batch.put_file(package, f"/{key}/{package.name}")
    # Only the newest recipe is ever asked for.
    for old in {path.rpartition("/")[0] for path in kept if path.startswith(f"{arch}/{recipe}/")} - {key}:
        volume.remove_file(old, recursive=True)


def on_machine(app, image, recipe, partial, log):
    sandbox = modal.Sandbox.create(app=app, image=image, cpu=CORES, memory=MEMORY, timeout=TIMEOUT)
    try:
        # One stream, so the log keeps its order and neither pipe can fill up.
        process = sandbox.exec(
            "bash", "-c", 'exec 2>&1; ARCH=$1 bash /src/.github/scripts/build-repo.sh one "$2"', "bash", arch, recipe
        )
        log.extend(process.stdout)
        if process.wait() != 0:
            return False
        listing = sandbox.exec("bash", "-c", "cd /src/unsigned && ls *.pkg.tar.*")
        names = listing.stdout.read().split()
        for name in names:
            sandbox.filesystem.copy_to_local(f"/src/unsigned/{name}", str(partial / name))
        return bool(names)
    finally:
        sandbox.terminate()


def make(app, image, volume, kept, recipe, digest):
    started, log, how = time.monotonic(), [], "failed; GitHub builds it"
    key = f"{arch}/{recipe}/{digest}"
    partial = built / f".{recipe}"
    partial.mkdir(parents=True)
    try:
        if from_volume(volume, kept, key, partial):
            keep(partial, recipe)
            how = "kept from an earlier run"
        elif on_machine(app, image, recipe, partial, log):
            try:
                to_volume(volume, kept, recipe, key, partial)
            except Exception as error:
                log.append(f"Not kept for later runs: {error!r}\n")
            keep(partial, recipe)
            how = "built"
    except Exception as error:
        log.append(f"{error!r}\n")
    finally:
        shutil.rmtree(partial, ignore_errors=True)
    with printing:
        print(f"::group::{recipe}: {how} ({time.monotonic() - started:.0f}s)")
        print("".join(log), end="")
        print("::endgroup::", flush=True)
    return how


def main():
    recipes = changed()
    print(f"{len(recipes)} recipes changed for {arch}: {' '.join(name for name, _ in recipes)}", flush=True)
    if not recipes:
        return
    built.mkdir(exist_ok=True)
    reference, platform = IMAGES[arch]
    # The recipes are data here; the packages and .git would only slow this down.
    image = modal.Image.from_registry(
        reference,
        platform=platform,
        setup_dockerfile_commands=[
            "RUN pacman -Syu --disable-sandbox --noconfirm --needed base-devel git pacman-contrib python python-pip"
            " && rm -f /usr/lib/python3*/EXTERNALLY-MANAGED",
        ],
    ).add_local_dir(repo / "pkgbuilds", "/src/pkgbuilds").add_local_dir(
        repo / ".github/scripts", "/src/.github/scripts"
    ).add_local_file(repo / "recipe-hashes.txt", "/src/recipe-hashes.txt")
    volume = modal.Volume.from_name("collie-packages", create_if_missing=True)
    kept = listing_of(volume)
    app = modal.App("collie-packages")
    with modal.enable_output(), app.run(), concurrent.futures.ThreadPoolExecutor(MACHINES) as pool:
        # The first machine makes the image, which the others then share.
        image.build(app)
        results = list(pool.map(lambda recipe: make(app, image, volume, kept, *recipe), recipes))
    for (recipe, _), how in zip(recipes, results):
        if how.startswith("failed"):
            print(f"::warning::{recipe} did not build on Modal for {arch}; GitHub builds it")


if __name__ == "__main__":
    main()
