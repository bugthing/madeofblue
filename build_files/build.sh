#!/bin/bash

set -ouex pipefail

### Install packages

# The base is ublue-os/base-main: Fedora Atomic with no desktop. It already
# has NetworkManager, PipeWire/WirePlumber, bluez, polkit, flatpak (with the
# Flathub remote), podman, distrobox and just. Add the Niri session and the
# few desktop pieces GNOME used to provide.
dnf5 install -y \
    niri \
    xdg-desktop-portal-gnome \
    xdg-desktop-portal-gtk \
    gnome-keyring \
    gnome-keyring-pam \
    kde-connect \
    nautilus \
    xdg-user-dirs \
    tuned-ppd \
    playerctl \
    mesa-dri-drivers \
    mesa-libGL \
    mesa-libEGL \
    mesa-vulkan-drivers \
    vulkan-loader \
    wayland-utils \
    wl-clipboard \
    xwayland-satellite \
    swaybg \
    swayidle \
    swaylock \
    grim \
    gtk4 \
    gtk4-layer-shell \
    foot \
    lxpolkit \
    python3 \
    python3-cairo \
    python3-gobject \
    jetbrains-mono-fonts-all \
    google-noto-sans-fonts \
    google-noto-sans-mono-fonts \
    google-noto-emoji-fonts

### Developer tooling kept from Bluefin-DX

# Command-line basics Bluefin shipped that base-main does not.
dnf5 install -y \
    git \
    gcc \
    gcc-c++ \
    make \
    zsh \
    fish \
    htop \
    jq \
    qrencode \
    stow \
    wireguard-tools \
    podman-compose \
    podman-tui

### Virtualization (KVM/QEMU, libvirt, virt-manager, quickemu)

dnf5 install -y \
    qemu-kvm \
    qemu-char-spice \
    qemu-device-display-virtio-gpu \
    qemu-device-display-virtio-vga \
    qemu-device-usb-redirect \
    libvirt \
    libvirt-nss \
    virt-manager \
    virt-install \
    virt-viewer \
    edk2-ovmf \
    swtpm \
    swtpm-tools \
    virtiofsd \
    quickemu

# Docker CE and VS Code, from their vendors' repos as Bluefin-DX does. Each
# repo stays disabled once installed, so only these packages come from it.
dnf5 config-manager addrepo --from-repofile=https://download.docker.com/linux/fedora/docker-ce.repo
sed -i 's/enabled=.*/enabled=0/g' /etc/yum.repos.d/docker-ce.repo
dnf5 install -y --enablerepo=docker-ce-stable \
    containerd.io \
    docker-buildx-plugin \
    docker-ce \
    docker-ce-cli \
    docker-compose-plugin

tee /etc/yum.repos.d/vscode.repo <<'EOF'
[code]
name=Visual Studio Code
baseurl=https://packages.microsoft.com/yumrepos/vscode
enabled=0
gpgcheck=1
gpgkey=https://packages.microsoft.com/keys/microsoft.asc
EOF
dnf5 install -y --enablerepo=code code

### Install Noctalia and its greetd greeter

# Noctalia itself comes from Fedora's own repos (packaged since Fedora 44).
dnf5 install -y noctalia

# Fedora does not package noctalia-greeter, so take the prebuilt git snapshot
# from the LionHeartP COPR. Enable the COPR only for this install: left on, its
# noctalia-git package could replace Fedora's noctalia on later updates.
dnf5 -y copr enable lionheartp/Hyprland
dnf5 install -y greetd noctalia-greeter-git
dnf5 -y copr disable lionheartp/Hyprland

# The COPR package drops the greeter's tmpfiles rule, which would create its
# state dir for a "greeter" user Fedora lacks. Our own rule, under
# system_files/usr/lib/tmpfiles.d/, creates it for "greetd" instead.

# Unlock the login keyring with the login password, so browsers and VS Code
# can read their stored secrets without a second prompt.
# Fedora 45's greetd ships /usr/lib/pam.d/greetd with the keyring lines already
# in place; older releases ship /etc/pam.d/greetd without them.
pam_greetd=/etc/pam.d/greetd
[ -e "$pam_greetd" ] || pam_greetd=/usr/lib/pam.d/greetd
grep -q pam_gnome_keyring "$pam_greetd" || {
    sed -i '/^auth.*substack.*system-auth/a -auth       optional     pam_gnome_keyring.so' "$pam_greetd"
    sed -i '/^session.*include.*postlogin/a -session    optional     pam_gnome_keyring.so auto_start' "$pam_greetd"
}
grep -q '^-auth.*pam_gnome_keyring' "$pam_greetd"
grep -q '^-session.*pam_gnome_keyring' "$pam_greetd"

### Voice-to-text (Handy)

# Install Handy's latest x86_64 RPM from GitHub Releases, along with wtype
# (Wayland text injection on Niri), libayatana-appindicator-gtk3 (system tray
# icon in Noctalia), openssl3-libs (Handy is built on Ubuntu 24.04 against
# OpenSSL 3 without declaring libssl.so.3/libcrypto.so.3 in RPM Requires, while
# Fedora 45 ships OpenSSL 4), and Handy's declared RPM runtime deps.
dnf5 install -y \
    wtype \
    libayatana-appindicator-gtk3 \
    openssl3-libs \
    gtk-layer-shell \
    libappindicator-gtk3 \
    webkit2gtk4.1 \
    gtk3
rpm --import https://raw.githubusercontent.com/cjpais/Handy/main/handy-rpm.asc
handy_release_url="$(curl -fsSL -o /dev/null -w '%{url_effective}' https://github.com/cjpais/Handy/releases/latest)"
handy_tag="${handy_release_url##*/}"
[[ "$handy_tag" == v* ]]
handy_ver="${handy_tag#v}"
curl -fsSL "https://github.com/cjpais/Handy/releases/download/${handy_tag}/Handy-${handy_ver}-1.x86_64.rpm" -o /tmp/handy.rpm
if rpm --checksig /tmp/handy.rpm; then
    dnf5 install -y /tmp/handy.rpm
elif [[ "$handy_tag" == "v0.10.3" ]]; then
    # v0.10.3 was published on 2026-12-07, two days before upstream added RPM
    # signing for Fedora 45 / RPM 6 (cjpais/Handy#2624). Verify its exact
    # SHA-256 digest and install with --nosignature; newer releases must pass
    # full OpenPGP verification via rpm --checksig and dnf5 install above.
    echo "3f018419d2efa734f0a9e355c406fa3cd8f8e49a640fd8570611f5f598ce83ee  /tmp/handy.rpm" | sha256sum -c -
    rpm -K --nosignature /tmp/handy.rpm
    rpm -i --nosignature /tmp/handy.rpm
else
    echo "Handy ${handy_tag} RPM failed OpenPGP signature verification" >&2
    exit 1
fi
rm -f /tmp/handy.rpm

### Brand the OS as MadeOfBlue

# bootc-image-builder names the installer ISO's boot menu entries after NAME
# in os-release ("Install Fedora Linux 45"), and ostree titles the installed
# system's boot entries with PRETTY_NAME. Rename both; leave ID, ID_LIKE and
# VERSION_ID alone so tooling that identifies the base distro keeps working.
# The image ships an empty /etc/hostname, so systemd falls back to
# DEFAULT_HOSTNAME; make that "madeofblue" instead of "fedora".
for f in /usr/lib/os-release /etc/os-release; do
    sed -i --follow-symlinks -E \
        -e 's/^NAME=.*/NAME="MadeOfBlue"/' \
        -e '/^PRETTY_NAME=/s/Fedora Linux/MadeOfBlue/' \
        -e 's/^DEFAULT_HOSTNAME=.*/DEFAULT_HOSTNAME="madeofblue"/' \
        -e 's/^LOGO=.*/LOGO="madeofblue-logo"/' \
        "$f"
    grep -q '^NAME="MadeOfBlue"$' "$f"
    grep -q '^PRETTY_NAME=.*MadeOfBlue' "$f"
    grep -q '^DEFAULT_HOSTNAME="madeofblue"$' "$f"
    grep -q '^LOGO="madeofblue-logo"$' "$f"
done

# Open KDE Connect ports (1714-1764 TCP/UDP) in Fedora's default firewall so
# phone discovery and file transfers work out of the box.
if command -v firewall-offline-cmd >/dev/null 2>&1; then
    firewall-offline-cmd --add-service=kdeconnect
fi

### Require signed updates

# Accept this image only when signed with cosign.pub (installed, with the
# matching registries.d entry, from system_files/). build.yml must keep signing
# in the .sig attachment format: containers/image ignores cosign's newer bundles.
policy=/etc/containers/policy.json
jq '.transports.docker["ghcr.io/bugthing/madeofblue"] = [{
        type: "sigstoreSigned",
        keyPath: "/etc/pki/containers/madeofblue.pub",
        signedIdentity: {type: "matchRepository"}
    }]' "$policy" >/tmp/policy.json
install -m 0644 /tmp/policy.json "$policy"

### Enable services

# greetd running the Noctalia greeter is the login screen.
systemctl disable gdm.service || true
systemctl enable greetd.service

# Container engines. madeofblue-docker-group adds wheel members to the docker
# group on boot, as Bluefin-DX did.
systemctl enable docker.socket podman.socket

# Virtualization. Modular libvirt sockets spin up QEMU/network/storage daemons
# on demand; madeofblue-virt-group adds wheel members to libvirt and kvm on boot.
systemctl enable \
    virtqemud.socket \
    virtnetworkd.socket \
    virtstoraged.socket \
    virtnodedevd.socket \
    virtsecretd.socket \
    virtproxyd.socket

# Homebrew: unpack on first boot, then keep it updated.
systemctl enable brew-setup.service brew-update.timer brew-upgrade.timer

# Enable SSH server by default for remote access.
systemctl enable sshd.service

# Flathub only: drop Fedora's flatpak remote, which base-main would add on
# first boot. flatpak-preinstall.service (from system_files) then installs the
# apps listed under /usr/share/flatpak/preinstall.d/.
systemctl disable flatpak-add-fedora-repos.service || true

### Clean up

dnf5 clean all
