#!/usr/bin/env python3
"""Build Minerva's Stream Deck plugin folder for one target.

Compiles plugins/elgato/src/index.ts with the Bun release pinned in
plugins/elgato/toolchain.json, writes the executable to the path manifest.json
declares for the target's platform, and copies the plugin's git-tracked
manifest, assets and property inspector beside it. The result,
OUT/com.minerva.streamdeck.sdPlugin, is what Minerva's installer copies into
the Stream Deck or OpenDeck plugins directory (StreamDeckPluginInstaller.gd).

Local builds and CI both run this script:

  python3 scripts/build-streamdeck-plugin.py [--target TARGET] [--out DIR]

TARGET defaults to the host's; OUT defaults to plugins/elgato/build, where a
source run of Minerva looks for it.
"""
import argparse
import hashlib
import http.client
import json
import platform
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.request
import zipfile
from dataclasses import dataclass
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PLUGIN_SOURCE = ROOT / "plugins" / "elgato"
PLUGIN_FOLDER = "com.minerva.streamdeck.sdPlugin"
TRACKED_CONTENT = ("manifest.json", "assets", "propertyInspector")
DEFAULT_OUT = PLUGIN_SOURCE / "build"
SMOKE_TIMEOUT_S = 30
DOWNLOAD_ATTEMPTS = 3
RETRY_DELAY_S = 2
SMOKE_EXPECTED = "Stream Deck connection closed. Exiting."


@dataclass(frozen=True)
class Target:
    manifest_code_path: str
    slices: tuple[tuple[str, str], ...]
    build_host: str
    compile_flags: tuple[str, ...] = ()


# Each slice is (bun --target, toolchain.json asset providing that runtime).
# Linux and Windows use Bun's baseline x64 runtime so CPUs and VMs without AVX2
# run it; every Intel Mac that runs macOS 13 has AVX2. Stream Deck starts the
# Windows plugin itself, so its console window is hidden.
TARGETS = {
    "macos-universal": Target("CodePathMac", (
        ("bun-darwin-arm64", "bun-darwin-aarch64"),
        ("bun-darwin-x64", "bun-darwin-x64"),
    ), "Darwin"),
    "linux-x86_64": Target("CodePathLin", (
        ("bun-linux-x64-baseline", "bun-linux-x64-baseline"),
    ), "any"),
    "windows-x86_64": Target("CodePathWin", (
        ("bun-windows-x64-baseline", "bun-windows-x64-baseline"),
    ), "any", ("--windows-hide-console",)),
}

HOST_BUN_ASSETS = {
    ("Darwin", "arm64"): "bun-darwin-aarch64",
    ("Darwin", "x86_64"): "bun-darwin-x64",
    ("Linux", "x86_64"): "bun-linux-x64-baseline",
    ("Linux", "aarch64"): "bun-linux-aarch64",
    ("Windows", "AMD64"): "bun-windows-x64-baseline",
}

HOST_TARGETS = {
    ("Darwin", "arm64"): "macos-universal",
    ("Darwin", "x86_64"): "macos-universal",
    ("Linux", "x86_64"): "linux-x86_64",
    ("Windows", "AMD64"): "windows-x86_64",
}


def host_key() -> tuple[str, str]:
    return platform.system(), platform.machine()


def default_target(host: tuple[str, str]) -> str:
    target = HOST_TARGETS.get(host)
    if target is None:
        raise SystemExit(f"no Stream Deck plugin target for host {host[0]}/{host[1]}; "
                         f"pass --target ({', '.join(TARGETS)})")
    return target


def runnable_on_host(target: str, host: tuple[str, str]) -> bool:
    return HOST_TARGETS.get(host) == target


def load_toolchain(plugin_source: Path) -> dict:
    return json.loads((plugin_source / "toolchain.json").read_text(encoding="utf-8"))


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def fetch_asset(toolchain: dict, asset: str, cache: Path) -> Path:
    """Return a verified copy of a pinned Bun release zip, downloading it once."""
    expected = toolchain["assets"].get(asset)
    if expected is None:
        raise SystemExit(f"toolchain.json pins no sha256 for {asset}")
    archive = cache / f"{asset}.zip"
    if archive.is_file() and sha256_file(archive) == expected:
        return archive
    cache.mkdir(parents=True, exist_ok=True)
    url = f"{toolchain['release_url']}/{asset}.zip"
    partial = archive.with_suffix(".zip.partial")
    problem = ""
    for attempt in range(1, DOWNLOAD_ATTEMPTS + 1):
        if attempt > 1:
            print(f"retrying after: {problem}", file=sys.stderr, flush=True)
            time.sleep(RETRY_DELAY_S * attempt)
        print(f"Downloading {url} (attempt {attempt}/{DOWNLOAD_ATTEMPTS})", flush=True)
        try:
            with urllib.request.urlopen(url, timeout=120) as response, \
                    partial.open("wb") as out:
                shutil.copyfileobj(response, out)
        except (OSError, http.client.HTTPException) as error:
            problem = f"could not download {url}: {error}"
            continue
        actual = sha256_file(partial)
        if actual == expected:
            partial.replace(archive)
            return archive
        partial.unlink()
        problem = f"{asset}.zip sha256 {actual} does not match pinned {expected}"
    raise SystemExit(problem)


def extract_bun(archive: Path, asset: str, work: Path) -> Path:
    """Unpack one Bun release zip into WORK and return its bun executable."""
    with zipfile.ZipFile(archive) as bundle:
        bundle.extractall(work)
    for name in ("bun", "bun.exe"):
        executable = work / asset / name
        if executable.is_file():
            executable.chmod(0o755)
            return executable
    raise SystemExit(f"{archive.name} has no {asset}/bun executable")


def compile_slice(host_bun: Path, runtime_bun: Path, bun_target: str, flags: tuple[str, ...],
                  plugin_source: Path, outfile: Path) -> None:
    command = [
        str(host_bun), "build", "--compile", f"--target={bun_target}",
        f"--compile-executable-path={runtime_bun}",
        "--no-compile-autoload-dotenv", "--no-compile-autoload-bunfig", *flags,
        "src/index.ts", "--outfile", str(outfile),
    ]
    subprocess.run(command, cwd=plugin_source, check=True)


def make_universal_mac(slices: list[Path], destination: Path) -> None:
    subprocess.run(["lipo", "-create", "-output", str(destination), *map(str, slices)],
                   check=True)
    subprocess.run(["codesign", "--force", "--sign", "-", str(destination)], check=True)
    subprocess.run(["codesign", "--verify", "--strict", str(destination)], check=True)


def tracked_files(plugin_source: Path) -> list[str]:
    listing = subprocess.run(
        ["git", "-C", str(plugin_source), "ls-files", "-z", "--", *TRACKED_CONTENT],
        check=True, capture_output=True)
    files = [name for name in listing.stdout.decode("utf-8").split("\0") if name]
    if "manifest.json" not in files:
        raise SystemExit(f"{plugin_source} has no git-tracked manifest.json")
    return files


def manifest_image_paths(node: object) -> list[str]:
    """Every Icon/Image value in a manifest; Stream Deck appends .png to each."""
    found: list[str] = []
    if isinstance(node, dict):
        for key, value in node.items():
            if key in ("Icon", "Image") and isinstance(value, str):
                found.append(value)
            else:
                found.extend(manifest_image_paths(value))
    elif isinstance(node, list):
        for item in node:
            found.extend(manifest_image_paths(item))
    return found


def missing_manifest_paths(stage: Path, manifest: dict, code_path_key: str) -> list[str]:
    required = [manifest[code_path_key], manifest["PropertyInspectorPath"]]
    required += [image + ".png" for image in manifest_image_paths(manifest)]
    return [path for path in required if not (stage / path).is_file()]


def stage_plugin(plugin_source: Path, executable: Path, target: str, out: Path) -> Path:
    """Assemble OUT/com.minerva.streamdeck.sdPlugin, replacing any previous build."""
    manifest = json.loads((plugin_source / "manifest.json").read_text(encoding="utf-8"))
    code_path_key = TARGETS[target].manifest_code_path
    out.mkdir(parents=True, exist_ok=True)
    partial = Path(tempfile.mkdtemp(prefix=f".{PLUGIN_FOLDER}.", dir=out))
    try:
        for name in tracked_files(plugin_source):
            destination = partial / name
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(plugin_source / name, destination)
        binary = partial / manifest[code_path_key]
        binary.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(executable, binary)
        binary.chmod(0o755)
        missing = missing_manifest_paths(partial, manifest, code_path_key)
        if missing:
            raise SystemExit(f"staged plugin lacks manifest paths: {', '.join(missing)}")
        partial.chmod(0o755)
        final = out / PLUGIN_FOLDER
        if final.exists():
            shutil.rmtree(final)
        partial.rename(final)
        return final
    finally:
        if partial.exists():
            shutil.rmtree(partial)


def smoke(executable: Path) -> None:
    """Run the plugin against a closed Stream Deck port; it must exit 0 cleanly."""
    command = [str(executable), "-port", "1", "-pluginUUID", "smoke",
               "-registerEvent", "registerPlugin", "-info", "{}"]
    with tempfile.TemporaryDirectory() as cwd:
        try:
            result = subprocess.run(command, cwd=cwd, capture_output=True, text=True,
                                    timeout=SMOKE_TIMEOUT_S, check=False)
        except subprocess.TimeoutExpired as error:
            raise SystemExit(f"smoke: {executable.name} did not exit within "
                             f"{SMOKE_TIMEOUT_S}s") from error
    if result.returncode != 0 or SMOKE_EXPECTED not in result.stderr:
        raise SystemExit(f"smoke: {executable.name} exited {result.returncode}; "
                         f"stderr:\n{result.stderr}")
    print(f"smoke: {executable.name} started and exited cleanly", flush=True)


def build(target: str, out: Path, cache: Path, host: tuple[str, str]) -> Path:
    spec = TARGETS[target]
    if spec.build_host != "any" and spec.build_host != host[0]:
        raise SystemExit(f"{target} must be built on {spec.build_host} (it needs lipo and "
                         f"codesign); this host is {host[0]}")
    host_asset = HOST_BUN_ASSETS.get(host)
    if host_asset is None:
        raise SystemExit(f"no pinned Bun for build host {host[0]}/{host[1]}")
    toolchain = load_toolchain(PLUGIN_SOURCE)
    with tempfile.TemporaryDirectory() as temporary:
        work = Path(temporary)
        host_bun = extract_bun(fetch_asset(toolchain, host_asset, cache), host_asset,
                               work / "host")
        built: list[Path] = []
        for bun_target, runtime_asset in spec.slices:
            runtime = extract_bun(fetch_asset(toolchain, runtime_asset, cache), runtime_asset,
                                  work / "runtime" / runtime_asset)
            suffix = ".exe" if bun_target.startswith("bun-windows") else ""
            outfile = work / "slices" / f"{bun_target}{suffix}"
            compile_slice(host_bun, runtime, bun_target, spec.compile_flags, PLUGIN_SOURCE,
                          outfile)
            built.append(outfile)
        if len(built) > 1:
            executable = work / "universal"
            make_universal_mac(built, executable)
        else:
            executable = built[0]
        if runnable_on_host(target, host):
            smoke(executable)
        else:
            print(f"smoke: skipped, {target} does not run on {host[0]}/{host[1]}", flush=True)
        return stage_plugin(PLUGIN_SOURCE, executable, target, out)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--target", choices=sorted(TARGETS))
    parser.add_argument("--out", type=Path, default=DEFAULT_OUT)
    parser.add_argument("--cache", type=Path, default=DEFAULT_OUT / ".cache",
                        help="where verified Bun release zips are kept between builds")
    args = parser.parse_args(argv)
    host = host_key()
    target = args.target or default_target(host)
    staged = build(target, args.out.resolve(), args.cache.resolve(), host)
    print(f"Stream Deck plugin ({target}) staged in {staged}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
