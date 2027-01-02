#!/usr/bin/python3
"""Tests for blueme, refresh, madeofblue-browser and madeofblue-keybinds, with stubbed commands."""

from __future__ import annotations

import json
import os
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

FILES = Path(__file__).resolve().parents[2] / "system_files"
LIBEXEC = FILES / "usr/libexec/madeofblue"
BROWSER = FILES / "usr/bin/madeofblue-browser"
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

    def test_agent_config_upsert_migrates_legacy_and_preserves_other_providers(self) -> None:
        cfg_dir = self.home / ".local/state/noctalia/plugins/data/madeofblue/agent"
        cfg_dir.mkdir(parents=True)
        cfg_path = cfg_dir / "config.json"
        cfg_path.write_text(
            json.dumps(
                {
                    "provider": "openai",
                    "host": "http://aipro.lan:11435/v1",
                    "model": "qwen3",
                    "token": "",
                }
            )
        )
        res = self.blueme(
            'agent_config_upsert gemini "Gemini" "https://generativelanguage.googleapis.com" "gemini-2.5-flash" "AIzaFakeToken12345"'
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        data = json.loads(cfg_path.read_text())
        self.assertEqual(data["active"], "gemini")
        self.assertEqual(len(data["profiles"]), 2)
        self.assertEqual(data["profiles"][0]["provider"], "openai")
        self.assertEqual(data["profiles"][0]["model"], "qwen3")
        self.assertEqual(data["profiles"][1]["provider"], "gemini")
        self.assertEqual(data["profiles"][1]["model"], "gemini-2.5-flash")
        self.assertEqual(stat.S_IMODE(cfg_path.stat().st_mode), 0o600)

        # Updating an existing profile updates in place rather than duplicating.
        res2 = self.blueme(
            'agent_config_upsert gemini "Gemini" "https://generativelanguage.googleapis.com" "gemini-2.5-pro" "AIzaUpdatedToken123"'
        )
        self.assertEqual(res2.returncode, 0, res2.stderr)
        data2 = json.loads(cfg_path.read_text())
        self.assertEqual(len(data2["profiles"]), 2)
        self.assertEqual(data2["profiles"][1]["model"], "gemini-2.5-pro")
        self.assertEqual(data2["profiles"][1]["token"], "AIzaUpdatedToken123")

        listed = self.blueme("agent_list_profiles").stdout
        self.assertIn("* Gemini [gemini]", listed)
        self.assertIn("openai", listed)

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

    def test_keybinds_default_config_includes_browser(self) -> None:
        default_kdl = FILES / "usr/share/madeofblue/niri/default.kdl"
        out = self.run_cmd("python3", KEYBINDS, "--print", default_kdl).stdout
        self.assertIn("Super+Shift+B  —  Browser  [Apps]", out)


class BrowserLauncherTest(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        self.log = self.tmp / "launch.log"

    def write_stub(self, name: str, body: str) -> Path:
        path = self.bin / name
        path.write_text(f"#!/usr/bin/bash\n{body}\n")
        path.chmod(0o755)
        return path

    def run_browser(
        self, *args: str, browser_env: str | None = None
    ) -> subprocess.CompletedProcess[str]:
        # Use a minimal PATH with only stubs and basename so host browsers or
        # flatpak cannot leak into fallback tests.
        sys_bin = self.tmp / "sysbin"
        sys_bin.mkdir(exist_ok=True)
        basename_path = shutil.which("basename")
        assert basename_path is not None
        link = sys_bin / "basename"
        if not link.exists():
            link.symlink_to(basename_path)
        env = {
            "HOME": str(self.tmp),
            "PATH": f"{self.bin}:{sys_bin}",
            "LAUNCH_LOG": str(self.log),
        }
        if browser_env is not None:
            env["BROWSER"] = browser_env
        bash_path = shutil.which("bash") or "/usr/bin/bash"
        return subprocess.run(
            [bash_path, str(BROWSER), *args],
            env=env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
        )

    def test_launches_default_xdg_browser_with_args(self) -> None:
        self.write_stub("xdg-settings", 'echo "com.google.Chrome.desktop"')
        self.write_stub("gtk-launch", 'echo "gtk-launch $*" >>"$LAUNCH_LOG"')
        res = self.run_browser("https://example.com")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(
            self.log.read_text(),
            "gtk-launch -- com.google.Chrome.desktop https://example.com\n",
        )

    def test_falls_back_to_xdg_mime_when_xdg_settings_empty(self) -> None:
        self.write_stub("xdg-settings", "exit 4")
        self.write_stub(
            "xdg-mime",
            'if [ "$3" = "x-scheme-handler/https" ]; then echo "app.zen_browser.zen.desktop"; fi',
        )
        self.write_stub("gtk-launch", 'echo "gtk-launch $*" >>"$LAUNCH_LOG"')
        res = self.run_browser()
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(self.log.read_text(), "gtk-launch -- app.zen_browser.zen.desktop\n")

    def test_falls_back_to_preinstalled_desktop_when_default_missing(self) -> None:
        self.write_stub("xdg-settings", 'echo "org.mozilla.firefox.desktop"')
        self.write_stub(
            "gtk-launch",
            'echo "try $2" >>"$LAUNCH_LOG"\n'
            '[ "$2" = "com.google.Chrome.desktop" ] || exit 2',
        )
        res = self.run_browser()
        self.assertEqual(res.returncode, 0, res.stderr)
        # org.mozilla.firefox.desktop is tried once (not duplicated by fallback list).
        self.assertEqual(
            self.log.read_text(),
            "try org.mozilla.firefox.desktop\ntry com.google.Chrome.desktop\n",
        )

    def test_falls_back_to_flatpak_run_when_gtk_launch_unavailable(self) -> None:
        self.write_stub(
            "flatpak",
            'case "$1" in\n'
            'info) [ "$2" = "com.google.Chrome" ] ;;\n'
            'run) shift; echo "flatpak-run $*" >>"$LAUNCH_LOG" ;;\n'
            "esac",
        )
        res = self.run_browser()
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(self.log.read_text(), "flatpak-run com.google.Chrome\n")

    def test_honors_browser_env_and_skips_self_recursion(self) -> None:
        self.write_stub("custom-browser", 'echo "custom $*" >>"$LAUNCH_LOG"')
        res = self.run_browser(
            "https://madeofblue.local",
            browser_env="madeofblue-browser:/usr/bin/madeofblue-browser:custom-browser",
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(self.log.read_text(), "custom https://madeofblue.local\n")

    def test_errors_when_no_browser_found(self) -> None:
        res = self.run_browser()
        self.assertEqual(res.returncode, 1)
        self.assertIn("no web browser found", res.stderr)


if __name__ == "__main__":
    unittest.main()
