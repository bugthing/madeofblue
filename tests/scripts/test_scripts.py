#!/usr/bin/python3
"""Tests for blueme, refresh and madeofblue-keybinds, with stubbed commands."""

from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

FILES = Path(__file__).resolve().parents[2] / "system_files"
LIBEXEC = FILES / "usr/libexec/madeofblue"
KEYBINDS = FILES / "usr/bin/madeofblue-keybinds"

STUBS = {
    "sudo": 'exec "$@"',
    "bw": """case "$1" in
status) echo '{"status":"locked"}' ;;
unlock) echo SESSION ;;
list) echo '[{"name":"wg","notes":null,"login":{"password":"REALKEY"}}]' ;;
esac""",
    "nmcli": """echo "$*" >>"$NMCLI_LOG"
case "$*" in
*"connection show"*) echo "old-uuid:wireguard:wg0" ;;
*import*)
    for conf; do :; done
    [ "$(cat "$conf")" = SECRET ] || exit 9
    echo "$conf" >"$NMCLI_LOG.conf"
    exit "${IMPORT_RC:-0}" ;;
esac""",
}


class ScriptTest(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.home = self.tmp / "home"
        self.home.mkdir()
        stubs = self.tmp / "bin"
        stubs.mkdir()
        for name, body in STUBS.items():
            (stubs / name).write_text(f"#!/bin/bash\n{body}\n")
            (stubs / name).chmod(0o755)
        self.log = self.tmp / "nmcli.log"
        self.env = {
            "HOME": str(self.home),
            "PATH": f"{stubs}:{os.environ['PATH']}",
            "NMCLI_LOG": str(self.log),
            "BLUEME_NO_MAIN": "1",
        }

    def run_cmd(self, *argv: object, **env: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [str(a) for a in argv],
            env={**self.env, **env},
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
        )

    def blueme(self, script: str, **env: str) -> subprocess.CompletedProcess[str]:
        return self.run_cmd("bash", "-c", f'source "{LIBEXEC}/blueme"\n{script}', **env)

    def test_bw_fetch_prints_only_the_secret(self) -> None:
        self.assertEqual(self.blueme("bw_fetch wg secret").stdout, "REALKEY\n")

    def test_vpn_import_returns_to_its_caller(self) -> None:
        res = self.blueme(
            "confirm() { return 1; }\nouter() { import_wg_conf wg0 SECRET; }\nouter\necho next-step"
        )
        self.assertEqual((res.returncode, res.stdout), (0, "next-step\n"), res.stderr)
        self.assertIn("connection delete uuid old-uuid", self.log.read_text())
        self.assert_key_removed()

    def test_failed_vpn_import_removes_key_and_keeps_old_connection(self) -> None:
        res = self.blueme("import_wg_conf wg0 SECRET", IMPORT_RC="1")
        self.assertEqual(res.returncode, 1)
        self.assertNotIn("delete", self.log.read_text())
        self.assert_key_removed()

    def assert_key_removed(self) -> None:
        conf = Path(Path(f"{self.log}.conf").read_text().strip())
        self.assertEqual(conf.name, "wg0.conf")
        self.assertFalse(conf.parent.exists())

    def test_refresh_backs_up_changed_files_only(self) -> None:
        niri = self.home / ".config/niri"
        niri.mkdir(parents=True)
        (niri / "config.kdl").write_text("mine")
        skel = str(FILES / "etc/skel/.config")
        for _ in range(2):
            res = self.run_cmd("bash", LIBEXEC / "refresh", "niri", SKEL=skel)
            self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("include", (niri / "config.kdl").read_text())
        backups = list(niri.glob("config.kdl.bak.*"))
        self.assertEqual([b.read_text() for b in backups], ["mine"])
        self.assertEqual(self.run_cmd("bash", LIBEXEC / "refresh").returncode, 2)

    def test_keybinds_follow_includes_and_later_binds_win(self) -> None:
        (self.tmp / "default.kdl").write_text(
            'binds {\n    // ── Apps ──\n    Mod+Return { spawn "foot"; }\n    Mod+W { close-window; }\n}\n'
        )
        config = self.tmp / "config.kdl"
        config.write_text(
            'include "default.kdl"\ninclude optional=true "gone.kdl"\n'
            'binds {\n    Mod+Return { spawn "ghostty"; }\n}\n'
        )
        out = self.run_cmd("python3", KEYBINDS, "--print", config).stdout
        self.assertEqual(out, "Super+Return  —  ghostty\nSuper+W  —  Close window  [Apps]\n")

    def test_keybinds_default_config_includes_handy_toggle(self) -> None:
        default_kdl = FILES / "usr/share/madeofblue/niri/default.kdl"
        out = self.run_cmd("python3", KEYBINDS, "--print", default_kdl).stdout
        self.assertIn("Super+Ctrl+X  —  Voice to text  [Shell]", out)


if __name__ == "__main__":
    unittest.main()
