"""Staging, checksum and host checks for scripts/build-streamdeck-plugin.py."""
from __future__ import annotations

import hashlib
import importlib.util
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("build_streamdeck_plugin",
                                              ROOT / "scripts/build-streamdeck-plugin.py")
assert SPEC is not None and SPEC.loader is not None
BUILDER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(BUILDER)
MANIFEST = json.loads((BUILDER.PLUGIN_SOURCE / "manifest.json").read_text(encoding="utf-8"))


class StagePluginTest(unittest.TestCase):
    def test_stage_holds_every_manifest_path_and_replaces_a_previous_build(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            out = Path(temporary)
            stale = out / BUILDER.PLUGIN_FOLDER / "bin" / "stale-from-last-build"
            stale.parent.mkdir(parents=True)
            stale.write_text("old", encoding="utf-8")
            executable = out / "fake-plugin"
            executable.write_bytes(b"\x7fELF fake")
            staged = BUILDER.stage_plugin(BUILDER.PLUGIN_SOURCE, executable, "linux-x86_64", out)
            self.assertEqual(staged, out / "com.minerva.streamdeck.sdPlugin")
            if os.name == "posix":
                self.assertEqual(staged.stat().st_mode & 0o777, 0o755)
            self.assertEqual(BUILDER.missing_manifest_paths(staged, MANIFEST, "CodePathLin"), [])
            binary = staged / "bin" / "minerva-plugin-linux"
            self.assertEqual(binary.read_bytes(), b"\x7fELF fake")
            if os.name == "posix":
                self.assertTrue(os.access(binary, os.X_OK))
            self.assertFalse(stale.exists())
            self.assertFalse((staged / "src").exists())
            self.assertFalse((staged / "tests").exists())
            self.assertEqual([p.name for p in out.iterdir() if p.name.startswith(".")], [])

    def test_missing_icon_is_reported(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            stage = Path(temporary)
            for path in (MANIFEST["CodePathWin"], MANIFEST["PropertyInspectorPath"]):
                (stage / path).parent.mkdir(parents=True, exist_ok=True)
                (stage / path).write_text("x", encoding="utf-8")
            missing = BUILDER.missing_manifest_paths(stage, MANIFEST, "CodePathWin")
            self.assertIn(MANIFEST["Icon"] + ".png", missing)
            self.assertNotIn(MANIFEST["CodePathWin"], missing)


class ToolchainTest(unittest.TestCase):
    def test_download_with_wrong_checksum_is_refused_and_discarded(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            served = root / "served"
            served.mkdir()
            (served / "bun-fake.zip").write_bytes(b"not the pinned bytes")
            toolchain = {"release_url": served.as_uri(),
                         "assets": {"bun-fake": hashlib.sha256(b"pinned").hexdigest()}}
            cache = root / "cache"
            BUILDER.RETRY_DELAY_S = 0
            with self.assertRaises(SystemExit) as refusal:
                BUILDER.fetch_asset(toolchain, "bun-fake", cache)
            self.assertIn("does not match pinned", str(refusal.exception))
            self.assertEqual(list(cache.iterdir()), [])

    def test_every_target_runtime_and_build_host_is_pinned(self) -> None:
        pinned = BUILDER.load_toolchain(BUILDER.PLUGIN_SOURCE)["assets"]
        needed = {asset for spec in BUILDER.TARGETS.values() for _, asset in spec.slices}
        needed |= set(BUILDER.HOST_BUN_ASSETS.values())
        self.assertEqual(needed - set(pinned), set())
        self.assertEqual({target: MANIFEST[spec.manifest_code_path]
                          for target, spec in BUILDER.TARGETS.items()},
                         {"macos-universal": "bin/minerva-plugin-mac",
                          "linux-x86_64": "bin/minerva-plugin-linux",
                          "windows-x86_64": "bin/minerva-plugin.exe"})

    def test_mac_target_is_refused_off_macos_before_any_download(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            cache = Path(temporary) / "cache"
            with self.assertRaises(SystemExit) as refusal:
                BUILDER.build("macos-universal", Path(temporary) / "out", cache,
                              ("Linux", "x86_64"))
            self.assertIn("must be built on Darwin", str(refusal.exception))
            self.assertFalse(cache.exists())


if __name__ == "__main__":
    sys.dont_write_bytecode = True
    unittest.main()
