#!/usr/bin/python3
"""Unit tests for system_files/usr/libexec/madeofblue/greeter-aspect-fix."""

from __future__ import annotations

import importlib.machinery
import importlib.util
import tempfile
import unittest
from pathlib import Path

SCRIPT_PATH = (
    Path(__file__).resolve().parents[2]
    / "system_files"
    / "usr"
    / "libexec"
    / "madeofblue"
    / "greeter-aspect-fix"
)

_loader = importlib.machinery.SourceFileLoader("greeter_aspect_fix", str(SCRIPT_PATH))
_spec = importlib.util.spec_from_loader("greeter_aspect_fix", _loader)
assert _spec is not None
greeter_aspect_fix = importlib.util.module_from_spec(_spec)
_loader.exec_module(greeter_aspect_fix)


def make_edid(width_cm: int, height_cm: int) -> bytes:
    buf = bytearray(128)
    buf[21] = width_cm
    buf[22] = height_cm
    return bytes(buf)


class TestGreeterAspectFix(unittest.TestCase):
    def test_ultrawide_32_9_appends_output_section(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            drm = root / "drm"
            conn = drm / "card1-DP-1"
            conn.mkdir(parents=True)
            (conn / "status").write_text("connected\n", encoding="utf-8")
            (conn / "edid").write_bytes(make_edid(120, 33))
            (conn / "modes").write_text("3840x2160\n5120x1440\n3840x1080\n", encoding="utf-8")

            toml = root / "greeter.toml"
            toml.write_text('[appearance]\ntheme_mode = "dark"\n', encoding="utf-8")

            changed = greeter_aspect_fix.apply_greeter_output_fix(toml, drm)
            self.assertTrue(changed)
            text = toml.read_text(encoding="utf-8")
            self.assertIn('[output]\nname = "DP-1"\nwidth = 5120\nheight = 1440\n', text)

    def test_normal_16_9_is_unchanged(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            drm = root / "drm"
            conn = drm / "card0-eDP-1"
            conn.mkdir(parents=True)
            (conn / "status").write_text("connected\n", encoding="utf-8")
            (conn / "edid").write_bytes(make_edid(34, 19))
            (conn / "modes").write_text("1920x1080\n1280x720\n", encoding="utf-8")

            toml = root / "greeter.toml"
            original = '[appearance]\ntheme_mode = "dark"\n'
            toml.write_text(original, encoding="utf-8")

            self.assertFalse(greeter_aspect_fix.apply_greeter_output_fix(toml, drm))
            self.assertEqual(toml.read_text(encoding="utf-8"), original)

    def test_existing_output_section_is_not_overwritten(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            drm = root / "drm"
            conn = drm / "card1-DP-1"
            conn.mkdir(parents=True)
            (conn / "status").write_text("connected\n", encoding="utf-8")
            (conn / "edid").write_bytes(make_edid(120, 33))
            (conn / "modes").write_text("3840x2160\n5120x1440\n", encoding="utf-8")

            toml = root / "greeter.toml"
            original = '[output]\nname = "DP-1"\nwidth = 2560\nheight = 1440\n'
            toml.write_text(original, encoding="utf-8")

            self.assertFalse(greeter_aspect_fix.apply_greeter_output_fix(toml, drm))
            self.assertEqual(toml.read_text(encoding="utf-8"), original)


if __name__ == "__main__":
    unittest.main()
