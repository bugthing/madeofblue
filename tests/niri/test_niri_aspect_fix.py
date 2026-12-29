#!/usr/bin/python3
"""Unit tests for system_files/usr/libexec/madeofblue/niri-aspect-fix."""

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
    / "niri-aspect-fix"
)

_loader = importlib.machinery.SourceFileLoader("niri_aspect_fix", str(SCRIPT_PATH))
_spec = importlib.util.spec_from_loader("niri_aspect_fix", _loader)
assert _spec is not None
niri_aspect_fix = importlib.util.module_from_spec(_spec)
_loader.exec_module(niri_aspect_fix)


class TestNiriAspectFix(unittest.TestCase):
    def test_ultrawide_32_9_switches_to_native_mode(self) -> None:
        outputs = {
            "HDMI-A-1": {
                "name": "HDMI-A-1",
                "physical_size": [1200, 330],
                "current_mode": 0,
                "modes": [
                    {
                        "width": 3840,
                        "height": 2160,
                        "refresh_rate": 60000,
                        "is_preferred": True,
                    },
                    {
                        "width": 5120,
                        "height": 1440,
                        "refresh_rate": 60000,
                        "is_preferred": True,
                    },
                    {
                        "width": 3840,
                        "height": 1080,
                        "refresh_rate": 120000,
                        "is_preferred": False,
                    },
                ],
            }
        }
        fixes = niri_aspect_fix.select_mode_fixes(outputs)
        self.assertEqual(fixes, [("HDMI-A-1", "5120x1440@60.000")])

    def test_ultrawide_with_object_current_mode_and_list_outputs(self) -> None:
        outputs = [
            {
                "name": "DP-1",
                "physical_size": [1200, 330],
                "current_mode": {
                    "width": 3840,
                    "height": 2160,
                    "refresh_rate": 60000,
                    "is_preferred": True,
                },
                "modes": [
                    {
                        "width": 3840,
                        "height": 2160,
                        "refresh_rate": 60000,
                        "is_preferred": True,
                    },
                    {
                        "width": 5120,
                        "height": 1440,
                        "refresh_rate": 60000,
                        "is_preferred": True,
                    },
                ],
            }
        ]
        fixes = niri_aspect_fix.select_mode_fixes(outputs)
        self.assertEqual(fixes, [("DP-1", "5120x1440@60.000")])

    def test_normal_16_9_and_16_10_monitors_unchanged(self) -> None:
        outputs = {
            "eDP-1": {
                "name": "eDP-1",
                "physical_size": [344, 215],  # 16:10
                "current_mode": 0,
                "modes": [
                    {
                        "width": 2560,
                        "height": 1600,
                        "refresh_rate": 120000,
                        "is_preferred": True,
                    }
                ],
            },
            "DP-2": {
                "name": "DP-2",
                "physical_size": [597, 336],  # 16:9
                "current_mode": 0,
                "modes": [
                    {
                        "width": 2560,
                        "height": 1440,
                        "refresh_rate": 144000,
                        "is_preferred": True,
                    }
                ],
            },
        }
        self.assertEqual(niri_aspect_fix.select_mode_fixes(outputs), [])

    def test_zero_or_missing_physical_size_skipped(self) -> None:
        outputs = {
            "Virtual-1": {
                "name": "Virtual-1",
                "physical_size": [0, 0],
                "current_mode": 0,
                "modes": [
                    {
                        "width": 1920,
                        "height": 1080,
                        "refresh_rate": 60000,
                        "is_preferred": True,
                    }
                ],
            },
            "Virtual-2": {
                "name": "Virtual-2",
                "physical_size": None,
                "current_mode": 0,
                "modes": [
                    {
                        "width": 1920,
                        "height": 1080,
                        "refresh_rate": 60000,
                        "is_preferred": True,
                    }
                ],
            },
        }
        self.assertEqual(niri_aspect_fix.select_mode_fixes(outputs), [])

    def test_user_configured_output_mode_not_overridden(self) -> None:
        kdl = """
        output "*" {
            scale 1.0
        }
        // output "DP-1" { mode "1920x1080@60.000" }
        output "HDMI-A-1" {
            mode "3840x2160@60.000"
            scale 1.0
        }
        """
        with tempfile.TemporaryDirectory() as tmpdir:
            cfg = Path(tmpdir) / "config.kdl"
            cfg.write_text(kdl, encoding="utf-8")
            configured = niri_aspect_fix.configured_output_modes(cfg)

        self.assertEqual(configured, {"HDMI-A-1"})

        outputs = {
            "HDMI-A-1": {
                "name": "HDMI-A-1",
                "physical_size": [1200, 330],
                "current_mode": 0,
                "modes": [
                    {
                        "width": 3840,
                        "height": 2160,
                        "refresh_rate": 60000,
                        "is_preferred": True,
                    },
                    {
                        "width": 5120,
                        "height": 1440,
                        "refresh_rate": 60000,
                        "is_preferred": True,
                    },
                ],
            },
            "DP-1": {
                "name": "DP-1",
                "physical_size": [1200, 330],
                "current_mode": 0,
                "modes": [
                    {
                        "width": 3840,
                        "height": 2160,
                        "refresh_rate": 60000,
                        "is_preferred": True,
                    },
                    {
                        "width": 5120,
                        "height": 1440,
                        "refresh_rate": 60000,
                        "is_preferred": True,
                    },
                ],
            },
        }
        fixes = niri_aspect_fix.select_mode_fixes(outputs, configured)
        self.assertEqual(fixes, [("DP-1", "5120x1440@60.000")])

    def test_finds_modes_in_included_files(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            cfg = Path(tmpdir) / "config.kdl"
            cfg.write_text(
                'include "outputs.kdl"\n// include "old.kdl"\ninclude optional=true "gone.kdl"\n',
                encoding="utf-8",
            )
            (Path(tmpdir) / "outputs.kdl").write_text(
                'include "config.kdl"\noutput "DP-2" { mode "5120x1440"; }\n', encoding="utf-8"
            )
            (Path(tmpdir) / "old.kdl").write_text('output "DP-9" { mode "1x1"; }\n', encoding="utf-8")
            configured = niri_aspect_fix.configured_output_modes(cfg)
        self.assertEqual(configured, {"DP-2"})


if __name__ == "__main__":
    unittest.main()
