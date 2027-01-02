# madeofblue

A [bootc](https://github.com/bootc-dev/bootc) desktop image built on Universal Blue's desktop-less [`base-main`](https://github.com/ublue-os/main) (`ghcr.io/ublue-os/base-main:45`), with the [Niri](https://github.com/YaLTeR/niri) scrollable-tiling Wayland compositor and the [Noctalia](https://github.com/noctalia-dev/noctalia) desktop shell (bar, launcher, notifications, control center, wallpaper, and lock screen) as its only desktop, plus the developer tooling we used from [Bluefin-DX](https://github.com/ublue-os/bluefin): Homebrew, Docker, Podman and VS Code.

This repo is derived from [ublue-os/image-template](https://github.com/ublue-os/image-template).

## What's in the image

- **Base:** Universal Blue's `base-main`: Fedora Atomic with codecs, drivers, Flathub, Podman and distrobox, and no GNOME. Earlier versions of this image were built on Bluefin-DX, which carries a full GNOME desktop we did not use; dropping it shrinks the image from about 14 GB to about 9 GB.
- **Kept from Bluefin-DX:** Homebrew (copied from `ghcr.io/ublue-os/brew`; `brew-setup.service` unpacks it into `/home/linuxbrew` on first boot, timers keep it updated, and `ujust update` updates Homebrew alongside the system image, Flatpaks, and Distrobox containers), Docker CE with buildx and compose (wheel users join the `docker` group on boot), `podman-compose`, `podman-tui`, VS Code, git, gcc/make, zsh, fish, htop, jq, qrencode, stow, wireguard-tools, and Bazaar from Flathub.
- **Virtualization:** KVM/QEMU (`qemu-kvm`, `edk2-ovmf`, `swtpm`, `virtiofsd`), `libvirt` (modular sockets enabled), `virt-manager` (defaulting to `qemu:///system`), `virt-install`, `virt-viewer`, and `quickemu`/`quickget` for fast CLI VMs. Wheel users are automatically added to the `libvirt` and `kvm` groups on boot via `madeofblue-virt-group.service`.
- **Desktop pieces GNOME used to provide:** Nautilus (`Mod+Shift+F`), KDE Connect (`kde-connect`, autostarted in the bar tray via `kdeconnect-indicator` with firewall ports pre-opened), GNOME Keyring (unlocked at login through greetd's PAM stack), the GNOME and GTK portals, `tuned-ppd` power profiles, and Noto/JetBrains Mono fonts.
- **Voice-to-text:** [Handy](https://handy.computer/) (latest signed upstream RPM, paired with `wtype`, `wl-clipboard`, and `libayatana-appindicator-gtk3`) starts hidden in the Noctalia system tray (`handy --start-hidden`). Press `Mod+Ctrl+X` to start recording and press `Mod+Ctrl+X` again to stop, transcribe locally, and paste into the focused window (`handy --toggle-transcription`). On first use, open Handy from the tray icon to choose and download a local speech model.
- **Compositor:** Niri (installed via `dnf5`), `xwayland-satellite` for rootless XWayland, `wl-clipboard` (`wl-copy`/`wl-paste`), plus `swaybg`/`swayidle`/`swaylock` as fallbacks and `foot` (terminal). Noctalia provides the app launcher (`Mod+Space`) and clipboard history (`Mod+Ctrl+V`).
- **Desktop shell:** [Noctalia](https://github.com/noctalia-dev/noctalia), installed from Fedora's own `noctalia` package (binary at `/usr/bin/noctalia`, assets under `/usr/share/noctalia/`).
- **Login screen:** [`greetd`](https://sr.ht/~kennylevinsen/greetd/) running [Noctalia's own greeter](https://github.com/noctalia-dev/noctalia-greeter) (the prebuilt `noctalia-greeter-git` snapshot from the [LionHeartP COPR](https://copr.fedorainfracloud.org/coprs/lionheartp/Hyprland/), since Fedora does not package it), configured via `system_files/etc/greetd/config.toml` and `system_files/usr/share/madeofblue/noctalia-greeter/greeter.toml` (using the MadeOfBlue logo, wallpaper, and dark cyan/cobalt palette). The greeter's session picker reads the standard `/usr/share/wayland-sessions/*.desktop` entries; Niri is the only session.
- **Default session config & theme:** `system_files/usr/share/madeofblue/niri/default.kdl` holds the Niri defaults and is updated with the image. Every new user gets a short `~/.config/niri/config.kdl` that includes it; settings below the `include` line override the defaults. The defaults launch Noctalia via `spawn-at-startup`, style windows with rounded corners (`geometry-corner-radius 8`) and a cyan-to-cobalt focus ring gradient (`#38b4fc` -> `#2565e8`), and ship a keybinding set built around Noctalia (`Mod+Space` launcher, `Mod+Ctrl+V` clipboard history, `Mod+Escape` session menu, `Mod+Return` terminal, `Mod+Shift+B` browser, `Mod+W` close, `Mod+F` fullscreen, `Mod+T` float, `Mod+O` overview, `Mod+1..9` workspaces, `Mod+Shift+L` lock). `Mod+K` lists every binding on screen. Noctalia defaults to the custom `MadeOfBlue` palette (`/etc/skel/.config/noctalia/theme.toml` and `palettes/MadeOfBlue.json`), `foot` ships a matching dark workshop theme (`/etc/skel/.config/foot/foot.ini`), and GTK/portals default to dark mode via `/etc/dconf/db/local.d/00-madeofblue-theme` and `/etc/skel/.config/gtk-{3,4}.0/settings.ini`.
- **Screensaver and lock:** after 2 minutes idle (or after 30 seconds idle while on the lock screen), Noctalia starts `madeofblue-screensaver`, which captures the live screen with `grim` (falling back to the MadeOfBlue wallpaper) in a fullscreen GTK4/Cairo overlay window and unleashes a miniature MadeOfBlue Screaming Hand skateboard that grinds monitor and window ledges, throws sparks, carves urethane powerslides, and bails—progressively scratching, gouging, cracking the screen glass, scattering paint and wood chips, and leaving blood splatters and wheel tracks across the screen; any input closes it. After 5 minutes idle the session locks. Both timers live in `/etc/skel/.config/noctalia/idle.toml` (`timeout = 120`, `locked_timeout = 30`) and pause while "keep awake" (`Mod+Ctrl+I`) is on or a video is playing. `madeofblue-screensaver preview` previews it immediately (`--tty` renders a 24-bit half-block terminal version). `idle.toml` reaches new users only; existing users can run `ujust refresh noctalia`.
- **Browsers and apps:** Firefox, Google Chrome, Bitwarden, and Bazaar are installed from Flathub on first boot via `/usr/share/flatpak/preinstall.d/*.preinstall` (`flatpak-preinstall.service`). `Mod+Shift+B` (`madeofblue-browser`) opens your default browser, falling back to the preinstalled browsers if none is set. A system-wide Flatpak override (copied into `/var/lib/flatpak/overrides/com.bitwarden.desktop` on boot via `tmpfiles.d`) runs Bitwarden on native Wayland (`ELECTRON_OZONE_PLATFORM_HINT=auto`) so its clipboard works directly with Wayland apps like Firefox. An app a user uninstalls stays uninstalled. Executable `*.AppImage` files dropped in `~/Applications/` automatically get `~/.local/share/applications/appimage-*.desktop` launcher entries (and optional `<name>.png`/`.svg` icons alongside them) via `appimage-desktop-sync` (`appimage-desktop-sync.timer`, enabled globally for all users).
- **Agent:** a Noctalia plugin (`/usr/share/madeofblue/noctalia-plugins/agent/`) adds a robot icon to the bar (`Mod+A` also opens it). You can configure multiple named LLM providers (**OpenAI-compatible**, defaulting to `http://aipro.lan:11435/v1` with `/v1/models` auto-detection, **Anthropic**, or **Gemini**) and switch between them from the chat panel (switching starts a fresh chat so local conversation context is never sent to a remote provider); settings are saved to Noctalia's private plugin data directory, readable only by you, and tokens from every configured provider are scrubbed from outgoing requests and tool output. Afterwards the icon opens a chat in which the agent proposes commands and file edits, which run only when you click **Run**. With a model on this machine or the LAN, it reads files and lists directories without asking, unless the path (with symlinks resolved) looks sensitive; with a remote provider it asks for those too. Output is scrubbed for known secret formats, and output from sensitive paths or containing secrets is held for your review before it is sent. Redaction is best effort; use a local model for anything you must not share. The plugin is wired in through `/etc/skel/.config/noctalia/agent.toml`, so it reaches new users only; existing users can run `ujust refresh noctalia`. Because Noctalia replaces (not merges) arrays, a user `config.toml` that sets `[plugins] enabled`, `[[plugins.source]]` or `[bar.default] end` must repeat the agent's entries. Unit tests: `just test-agent`.
- **Refreshing configs (`ujust refresh <niri|noctalia|foot|gtk|all>`):** replaces your copy of a config with the image's current default. Changed files are kept as `<name>.bak.<timestamp>`. An account created before the Niri defaults moved to `/usr/share` should run `ujust refresh niri` once, then copy any personal settings back from the backup.
- **First-boot onboarding (`ujust blueme`):** `/usr/share/ublue-os/just/60-custom.just` and `/usr/libexec/madeofblue/blueme` provide `ujust blueme`, which walks through setting up the home WireGuard VPN in NetworkManager (`ujust blueme vpn`), adding or updating Noctalia AI agent providers — OpenAI-compatible, Gemini, or Anthropic (`ujust blueme agent`), cloning and stowing [`bugthing/dotfiles`](https://github.com/bugthing/dotfiles) (`ujust blueme dotfiles`), pairing Syncthing by QR code and linking synced folders into `$HOME` (`ujust blueme syncthing`), and installing the Homebrew bundle, `mise` tools, and Neovim plugins (`ujust blueme packages`). Secrets can be entered directly or pulled from your Bitwarden vault via `bw` (`bitwarden-cli`).

## Building locally

You need `podman` (or `docker`) installed. From the repository root:

```bash
just build madeofblue latest
# or, without Just:
podman build -t madeofblue:latest .
```

The build installs Noctalia and its greeter as prebuilt RPMs, so nothing is compiled, but it pulls the base image (about 6 GB) and needs network access for `dnf5`.

To boot the image locally in a VM without installing it anywhere, see the [Justfile Documentation](#justfile-documentation) section below (`just build-qcow2`, `just run-vm-qcow2`, etc.).

## Rebasing an existing Fedora Atomic system onto this image

From any `bootc`-based system (Fedora Silverblue/Kinoite, or any Universal Blue image):

```bash
# First time, from an image that does not have this image's signing key:
sudo bootc switch ghcr.io/bugthing/madeofblue:latest

# Once running madeofblue, require a valid signature:
sudo bootc switch --enforce-container-sigpolicy ghcr.io/bugthing/madeofblue:latest
```

The image carries its public key (`/etc/pki/containers/madeofblue.pub`) and a policy that rejects unsigned copies of itself. Images published before that policy existed are signed in a format it does not accept, so switching back to one of their dated tags is refused; `bootc rollback` still works.

Reboot to apply:

```bash
sudo systemctl reboot
```

After rebooting, select the "Niri" session at the Noctalia greeter login screen. To switch back to your previous image at any point, run `sudo bootc rollback` and reboot again.

## How an image is published

[`build.yml`](./.github/workflows/build.yml) builds, signs and pushes the image as `:testing`. [`build-disk.yml`](./.github/workflows/build-disk.yml) then builds a QCOW2 from it and boots that in a VM. Only if the tests pass is the same digest tagged `:latest`, `:latest.<date>` and `:<date>`, so an image that does not reach the login screen is never offered as an update. The QCOW2 artifact follows `:testing`; switch it to `:latest` if you keep it.

## Building or flashing an installer ISO

The [`build-disk.yml`](./.github/workflows/build-disk.yml) GitHub Actions workflow uses [bootc-image-builder](https://osbuild.org/docs/bootc/) to turn the published container image into an installer ISO and QCOW2 disk image after every image build on `main`.

To download the latest CI-built ISO and flash it to a USB drive:

```bash
just flash-iso
```

To build an ISO locally instead:

```bash
just build-iso madeofblue latest
```

or invoke `bootc-image-builder` directly:

```bash
sudo podman run --rm -it --privileged \
  --pull=newer \
  -v ./disk_config/iso.toml:/config.toml:ro \
  -v ./output:/output \
  -v /var/lib/containers/storage:/var/lib/containers/storage \
  quay.io/centos-bootc/bootc-image-builder:latest \
  --type iso \
  --config /config.toml \
  ghcr.io/bugthing/madeofblue:latest
```

The resulting ISO under `./output/bootiso/` will boot into an offline installer for this image.

## Verifying changes

Run the unit tests:

```bash
just test-agent
just test-scripts
```

Lint the `Containerfile`:

```bash
podman run --rm -i docker.io/hadolint/hadolint < Containerfile
```

and shellcheck the scripts:

```bash
just lint
```

## Justfile Documentation

The [`Justfile`](./Justfile) contains recipes for building and testing the container image, virtual machine images, and the Noctalia agent plugin.

### Environment Variables

- `image_name`: The name of the image (default: `"madeofblue"`).
- `default_tag`: The default tag for the image (default: `"latest"`).
- `bib_image`: The Bootc Image Builder (BIB) image (default: `"quay.io/centos-bootc/bootc-image-builder:latest"`).

### Building the Image

- `just build [target_image] [tag]`: Builds the container image using Podman.

### Building and Running Virtual Machines and ISOs

Available image types are `qcow2`, `iso`, and `raw`:

- `just build-qcow2 [target_image] [tag]` (alias `just build-vm`): Builds a QCOW2 virtual machine image from an existing container image.
- `just rebuild-qcow2 [target_image] [tag]` (alias `just rebuild-vm`): Rebuilds the container image and then builds a QCOW2 image.
- `just run-vm-qcow2 [target_image] [tag]` (alias `just run-vm`): Runs a virtual machine from the QCOW2 image in QEMU via Podman.
- `just spawn-vm [rebuild="0"] [type="qcow2"] [ram="6G"]`: Runs a virtual machine using `systemd-vmspawn`.
- `just flash-iso`: Downloads the newest CI-built installer ISO via `gh` and writes it to a selected USB drive.

### Testing and Maintenance

- `just test-agent`: Runs the Noctalia agent plugin's Luau unit test suite (`tests/agent/run.luau`).
- `just test-scripts`: Runs the tests for the shell and Python scripts.
- `just check` / `just fix`: Checks or formats the `Justfile` syntax.
- `just lint` / `just format`: Runs `shellcheck` or `shfmt` on all Bash scripts.
- `just clean`: Removes local build artifacts (`_build*`, `output/`, etc.).
