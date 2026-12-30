#!/usr/bin/env python3
"""End-to-end VM smoke test for a built madeofblue QCOW2 image.

Boots the QCOW2 image ephemerally (-snapshot) in QEMU, provisions an ephemeral
root SSH key and wheel test user via systemd SMBIOS Type 11 credentials, and
verifies:
  1. systemd boots cleanly (no failed units)
  2. greetd, docker, and modular libvirt sockets are active
  3. wheel user is added to docker, libvirt, and kvm groups on boot
  4. libvirt/QEMU/quickemu tooling works (and nested KVM if /dev/kvm exists)
  5. greetd renders a non-blank framebuffer via QMP screendump
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

OVMF_CODE_CANDIDATES = (
    "/usr/share/edk2/ovmf/OVMF_CODE.fd",
    "/usr/share/OVMF/OVMF_CODE_4M.fd",
    "/usr/share/OVMF/OVMF_CODE.fd",
    "/usr/share/qemu/OVMF.fd",
)

OVMF_VARS_CANDIDATES = (
    "/usr/share/edk2/ovmf/OVMF_VARS.fd",
    "/usr/share/OVMF/OVMF_VARS_4M.fd",
    "/usr/share/OVMF/OVMF_VARS.fd",
)


def find_first(paths: tuple[str, ...]) -> str | None:
    for path in paths:
        if os.path.isfile(path):
            return path
    return None


def free_tcp_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def b64(text: str) -> str:
    return base64.b64encode(text.encode("utf-8")).decode("ascii")


class QmpClient:
    """Minimal QEMU Machine Protocol client over a UNIX socket."""

    def __init__(self, sock_path: Path, timeout: float = 15.0) -> None:
        self._sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self._sock.settimeout(timeout)
        deadline = time.monotonic() + timeout
        while True:
            try:
                self._sock.connect(str(sock_path))
                break
            except OSError:
                if time.monotonic() >= deadline:
                    raise
                time.sleep(0.2)
        self._file = self._sock.makefile("r", encoding="utf-8")
        greeting = self._read_json()
        if "QMP" not in greeting:
            raise RuntimeError(f"Unexpected QMP greeting: {greeting}")
        self.command("qmp_capabilities")

    def _read_json(self) -> dict:
        while True:
            line = self._file.readline()
            if not line:
                raise RuntimeError("QMP socket closed unexpectedly")
            msg = json.loads(line)
            # Skip async events while waiting for command replies.
            if "event" not in msg:
                return msg

    def command(self, execute: str, arguments: dict | None = None) -> dict:
        payload: dict = {"execute": execute}
        if arguments:
            payload["arguments"] = arguments
        self._sock.sendall((json.dumps(payload) + "\n").encode("utf-8"))
        reply = self._read_json()
        if "error" in reply:
            raise RuntimeError(f"QMP {execute} failed: {reply['error']}")
        return reply

    def screendump(self, output_path: Path) -> None:
        self.command("screendump", {"filename": str(output_path)})

    def quit(self) -> None:
        try:
            self.command("quit")
        except Exception:
            pass

    def close(self) -> None:
        try:
            self._file.close()
        finally:
            self._sock.close()


def verify_non_blank_ppm(ppm_path: Path) -> tuple[int, int, int]:
    """Parse a binary P6 PPM screendump and assert it has >1 unique pixel color."""
    data = ppm_path.read_bytes()
    # Header format: P6\n<width> <height>\n<maxval>\n<binary RGB...>
    header_end = 0
    tokens: list[bytes] = []
    i = 0
    n = len(data)
    while len(tokens) < 4 and i < n:
        if data[i : i + 1] == b"#":
            nl = data.find(b"\n", i)
            i = n if nl == -1 else nl + 1
            continue
        if data[i : i + 1] in (b" ", b"\t", b"\r", b"\n"):
            i += 1
            continue
        j = i
        while j < n and data[j : j + 1] not in (b" ", b"\t", b"\r", b"\n"):
            j += 1
        tokens.append(data[i:j])
        i = j
        header_end = j + 1

    if len(tokens) < 4 or tokens[0] != b"P6":
        raise AssertionError(f"Unexpected PPM header in {ppm_path}: {tokens!r}")
    width, height, maxval = int(tokens[1]), int(tokens[2]), int(tokens[3])
    pixels = data[header_end:]
    if width <= 0 or height <= 0 or len(pixels) < width * height * 3:
        raise AssertionError(f"Truncated PPM framebuffer: {width}x{height}, {len(pixels)} bytes")

    # Sample every 16th pixel to quickly confirm the screen is not a solid fill.
    step = 16 * 3
    unique = {pixels[idx : idx + 3] for idx in range(0, len(pixels) - 2, step)}
    if len(unique) <= 1:
        raise AssertionError(f"Framebuffer {ppm_path} appears blank (only {len(unique)} color)")
    return width, height, len(unique)


class SshClient:
    """Run commands against the guest VM over SSH."""

    def __init__(self, key_path: Path, port: int) -> None:
        self.key_path = key_path
        self.port = port

    def _base_cmd(self) -> list[str]:
        return [
            "ssh",
            "-i",
            str(self.key_path),
            "-p",
            str(self.port),
            "-o",
            "StrictHostKeyChecking=no",
            "-o",
            "UserKnownHostsFile=/dev/null",
            "-o",
            "BatchMode=yes",
            "-o",
            "ConnectTimeout=5",
            "root@127.0.0.1",
        ]

    def wait_ready(self, timeout: float = 240.0) -> None:
        deadline = time.monotonic() + timeout
        last_err = ""
        while time.monotonic() < deadline:
            res = subprocess.run(
                [*self._base_cmd(), "true"],
                capture_output=True,
                text=True,
                timeout=15,
            )
            if res.returncode == 0:
                return
            last_err = res.stderr.strip()
            time.sleep(2.0)
        raise TimeoutError(f"SSH did not become ready within {timeout}s: {last_err}")

    def run(self, script: str, check: bool = True, timeout: float = 60.0) -> subprocess.CompletedProcess[str]:
        res = subprocess.run(
            [*self._base_cmd(), "bash", "-xeuo", "pipefail", "-s"],
            input=script,
            capture_output=True,
            text=True,
            timeout=timeout,
        )
        if check and res.returncode != 0:
            raise AssertionError(
                f"Guest command failed (rc={res.returncode}):\n"
                f"--- script ---\n{script}\n"
                f"--- stdout ---\n{res.stdout}\n"
                f"--- stderr ---\n{res.stderr}"
            )
        return res


def run_e2e(qcow2_path: Path, artifacts_dir: Path, boot_timeout: float, ram_mb: int, cpus: int) -> None:
    if not qcow2_path.is_file():
        raise FileNotFoundError(f"QCOW2 image not found: {qcow2_path}")
    qemu_bin = shutil.which("qemu-system-x86_64")
    if not qemu_bin:
        raise RuntimeError("qemu-system-x86_64 not found on PATH")

    artifacts_dir.mkdir(parents=True, exist_ok=True)
    serial_log = artifacts_dir / "serial.log"
    greeter_ppm = artifacts_dir / "greeter.ppm"

    with tempfile.TemporaryDirectory(prefix="madeofblue-e2e-") as tmp:
        tmp_dir = Path(tmp)
        ssh_key = tmp_dir / "id_ed25519"
        subprocess.run(
            ["ssh-keygen", "-t", "ed25519", "-N", "", "-f", str(ssh_key)],
            check=True,
            capture_output=True,
        )
        pubkey = ssh_key.with_suffix(".pub").read_text(encoding="utf-8").strip()

        ssh_port = free_tcp_port()
        qmp_sock = tmp_dir / "qmp.sock"

        # Provision root SSH access and a wheel test user via systemd SMBIOS credentials.
        sysusers_cfg = "u testuser - 'MadeOfBlue E2E User' /home/testuser /bin/bash\nm testuser wheel\n"
        tmpfiles_cfg = (
            "d /root/.ssh 0700 root root -\n"
            f"f+ /root/.ssh/authorized_keys 0600 root root - {pubkey}\\n\n"
        )
        qemu_cmd = [
            qemu_bin,
            "-name",
            "madeofblue-e2e",
            "-m",
            str(ram_mb),
            "-smp",
            str(cpus),
            "-snapshot",
            "-drive",
            f"if=virtio,format=qcow2,file={qcow2_path}",
            "-nic",
            f"user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:{ssh_port}-:22",
            "-device",
            "virtio-vga",
            "-display",
            "none",
            "-qmp",
            f"unix:{qmp_sock},server,nowait",
            "-serial",
            f"file:{serial_log}",
            "-smbios",
            f"type=11,value=io.systemd.credential.binary:tmpfiles.extra={b64(tmpfiles_cfg)}",
            "-smbios",
            f"type=11,value=io.systemd.credential.binary:sysusers.extra={b64(sysusers_cfg)}",
        ]

        if os.access("/dev/kvm", os.R_OK | os.W_OK):
            qemu_cmd += ["-enable-kvm", "-cpu", "host"]
            print("Using KVM acceleration (/dev/kvm)")
        else:
            qemu_cmd += ["-accel", "tcg"]
            print("Warning: /dev/kvm unavailable, falling back to TCG")

        ovmf_code = find_first(OVMF_CODE_CANDIDATES)
        ovmf_vars = find_first(OVMF_VARS_CANDIDATES)
        if ovmf_code and ovmf_vars:
            vars_copy = tmp_dir / "OVMF_VARS.fd"
            shutil.copy2(ovmf_vars, vars_copy)
            qemu_cmd += [
                "-drive",
                f"if=pflash,format=raw,readonly=on,file={ovmf_code}",
                "-drive",
                f"if=pflash,format=raw,file={vars_copy}",
            ]

        proc = subprocess.Popen(
            qemu_cmd,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            text=True,
        )
        qmp: QmpClient | None = None
        ssh = SshClient(ssh_key, ssh_port)
        try:
            qmp = QmpClient(qmp_sock, timeout=30.0)
            print(f"Booting {qcow2_path} (SSH forwarded on 127.0.0.1:{ssh_port})...")
            ssh.wait_ready(timeout=boot_timeout)
            print("SSH connected; running guest assertions...")

            # 1. Verify systemd reached a clean state (allow time for first-boot flatpak-preinstall).
            state = ssh.run("systemctl is-system-running --wait || true", timeout=300.0).stdout.strip()
            print(f"systemd state: {state}")
            if state not in ("running", "degraded"):
                raise AssertionError(f"Unexpected systemd state: {state}")
            if state == "degraded":
                failed_lines = ssh.run(
                    "systemctl --failed --no-legend --no-pager --plain",
                    check=False,
                ).stdout.strip().splitlines()
                # Hardware-dependent daemons that are expected to fail inside a QEMU VM.
                vm_ignored = {"mcelog.service", "tuned-ppd.service"}
                unexpected = [line for line in failed_lines if line.split()[0] not in vm_ignored]
                if failed_lines:
                    print("Failed units (ignored in VM):", *failed_lines, sep="\n  ")
                if unexpected:
                    raise AssertionError("Unexpected failed systemd units:\n" + "\n".join(unexpected))

            # 2. Verify desktop greeter, sshd, container sockets, and libvirt sockets.
            ssh.run(
                """
                systemctl is-active --quiet greetd.service
                systemctl is-active --quiet sshd.service
                # Not grep -q: it exits early, and sshd's SIGPIPE fails the pipeline.
                sshd -T | grep -ix 'passwordauthentication no' >/dev/null
                sshd -T | grep -ix 'kbdinteractiveauthentication no' >/dev/null
                systemctl is-active --quiet docker.socket
                systemctl is-active --quiet podman.socket
                systemctl is-active --quiet virtqemud.socket
                systemctl is-active --quiet virtnetworkd.socket
                systemctl is-active --quiet virtstoraged.socket
                """
            )
            print("Core services and sockets are active.")

            # 3. Verify wheel user membership in docker, libvirt, and kvm.
            groups = ssh.run("id -nG testuser").stdout.split()
            for required in ("wheel", "docker", "libvirt", "kvm"):
                if required not in groups:
                    raise AssertionError(f"Expected testuser in group '{required}', got: {groups}")
            print(f"testuser groups verified: {' '.join(groups)}")

            # 4. Verify virtualization binaries, libvirt connection, and Handy voice-to-text tooling.
            ssh.run(
                """
                command -v qemu-system-x86_64 qemu-img virsh virt-install virt-manager virt-viewer swtpm quickemu quickget
                command -v handy wtype
                handy_ldd="$(ldd /usr/bin/handy)"
                ! grep "not found" <<<"$handy_ldd"
                ldconfig -p | grep "libgtk-layer-shell.so.0" >/dev/null
                ldconfig -p | grep "libayatana-appindicator3.so.1" >/dev/null
                handy_help="$(handy --help)"
                grep -- "--start-hidden" <<<"$handy_help" >/dev/null
                grep -- "--toggle-transcription" <<<"$handy_help" >/dev/null
                virsh -c qemu:///system net-list --all
                test -f /etc/dconf/db/local.d/01-madeofblue-virt-manager
                """
            )
            print("Virtualization CLI and libvirt qemu:///system verified.")

            # 5. If nested KVM is available inside the guest, verify QEMU can start with -enable-kvm.
            has_nested_kvm = ssh.run("test -c /dev/kvm && echo yes || echo no").stdout.strip()
            if has_nested_kvm == "yes":
                ssh.run(
                    """
                    qemu-img create -f qcow2 /tmp/nested-smoke.qcow2 32M
                    timeout 3 qemu-system-x86_64 -enable-kvm -nographic -m 64M -drive if=virtio,file=/tmp/nested-smoke.qcow2 || test $? -eq 124
                    rm -f /tmp/nested-smoke.qcow2
                    """
                )
                print("Nested KVM execution verified.")
            else:
                print("Skipping nested KVM execution (/dev/kvm not exposed inside guest).")

            # 6. Verify greetd/Noctalia greeter rendered a non-blank framebuffer.
            # Wait briefly for greetd's Wayland compositor to finish its first frame.
            time.sleep(3.0)
            qmp.screendump(greeter_ppm)
            w, h, colors = verify_non_blank_ppm(greeter_ppm)
            print(f"Greeter framebuffer verified: {w}x{h} ({colors} sampled colors).")
        except Exception:
            try:
                journal = ssh.run("journalctl -p err -b --no-pager", check=False, timeout=15.0).stdout
                (artifacts_dir / "journal-errors.txt").write_text(journal, encoding="utf-8")
            except Exception:
                pass
            raise
        finally:
            if qmp is not None:
                qmp.quit()
                qmp.close()
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=5)
            if proc.stderr:
                stderr_out = proc.stderr.read().strip()
                if stderr_out:
                    (artifacts_dir / "qemu-stderr.log").write_text(stderr_out, encoding="utf-8")


def main() -> int:
    parser = argparse.ArgumentParser(description="Run E2E VM tests on a madeofblue QCOW2 image.")
    parser.add_argument(
        "--qcow2",
        type=Path,
        default=Path(os.environ.get("E2E_QCOW2", "output/qcow2/disk.qcow2")),
        help="Path to the built QCOW2 image",
    )
    parser.add_argument(
        "--artifacts",
        type=Path,
        default=Path(os.environ.get("E2E_ARTIFACTS", "output/e2e-artifacts")),
        help="Directory to write serial logs and QMP screendumps",
    )
    parser.add_argument("--boot-timeout", type=float, default=240.0, help="SSH readiness timeout in seconds")
    parser.add_argument("--ram", type=int, default=4096, help="Guest RAM in MiB")
    parser.add_argument("--cpus", type=int, default=2, help="Guest vCPU count")
    args = parser.parse_args()

    run_e2e(args.qcow2, args.artifacts, args.boot_timeout, args.ram, args.cpus)
    print("All E2E VM checks passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
