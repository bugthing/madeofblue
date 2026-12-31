# Allow build scripts to be referenced without being copied into the final image
FROM scratch AS ctx
COPY build_files /

# Homebrew, packaged by Universal Blue the same way Bluefin ships it: a tarball
# that brew-setup.service unpacks into /home/linuxbrew on first boot, plus its
# update timers and shell profile.
FROM ghcr.io/ublue-os/brew:latest AS brew

# Base Image: Universal Blue's desktop-less Fedora Atomic image (codecs, drivers,
# Flathub, podman, distrobox) without Bluefin's GNOME desktop. build.sh adds
# Niri, Noctalia and the developer tooling we kept from Bluefin-DX.
FROM ghcr.io/ublue-os/base-main:45

COPY --from=brew /system_files /

### [IM]MUTABLE /opt
## Some bootable images, like Fedora, have /opt symlinked to /var/opt, in order to
## make it mutable/writable for users. However, some packages write files to this directory,
## thus its contents might be wiped out when bootc deploys an image, making it troublesome for
## some packages. Eg, google-chrome, docker-desktop.
##
## Uncomment the following line if one desires to make /opt immutable and be able to be used
## by the package manager.

# RUN rm /opt && mkdir /opt

### MODIFICATIONS
## make modifications desired in your image and install packages by modifying the build.sh script
## the following RUN directive does all the things required to run "build.sh" as recommended.

RUN --mount=type=bind,from=ctx,source=/,target=/ctx \
    --mount=type=cache,dst=/var/cache \
    --mount=type=cache,dst=/var/log \
    --mount=type=tmpfs,dst=/tmp \
    /ctx/build.sh

### SYSTEM OVERLAY
## Files under system_files/ are copied verbatim onto the final image, preserving their
## path relative to /. This is where default user skel configs, session files, etc live.

COPY system_files /

## Units shipped in system_files: flatpak-preinstall.service installs the apps
## under /usr/share/flatpak/preinstall.d/; madeofblue-docker-group.service adds
## wheel users to the docker group; appimage-desktop-sync.timer creates .desktop
## entries for executable AppImages in ~/Applications; dconf update compiles
## the system-wide dark theme defaults under /etc/dconf/db/local.d/.
RUN dconf update && \
    systemctl enable flatpak-preinstall.service madeofblue-docker-group.service madeofblue-virt-group.service && \
    systemctl --global enable appimage-desktop-sync.timer

### AGENT PLUGIN
## Fail the build if the agent plugin did not land where agent.toml expects it.
RUN test -f /usr/share/madeofblue/noctalia-plugins/agent/plugin.toml

### DEFAULT SESSION CONFIG
## Fail the build on a Niri config error, or a screensaver that cannot start.
RUN niri validate -c /etc/skel/.config/niri/config.kdl && \
    python3 -c "import ast, cairo, gi, json, sys; gi.require_version('Gtk', '4.0'); ast.parse(open(sys.argv[1]).read()); ast.parse(open(sys.argv[2]).read()); ast.parse(open(sys.argv[3]).read()); ast.parse(open(sys.argv[4]).read()); json.load(open(sys.argv[5]))" \
        /usr/libexec/madeofblue/screensaver.py \
        /usr/libexec/madeofblue/niri-aspect-fix \
        /usr/libexec/madeofblue/greeter-aspect-fix \
        /usr/bin/madeofblue-keybinds \
        /etc/skel/.config/noctalia/palettes/MadeOfBlue.json && \
    madeofblue-keybinds --print /etc/skel/.config/niri/config.kdl | grep -q "Super+K" && \
    madeofblue-keybinds --print /etc/skel/.config/niri/config.kdl | grep -q "Super+Shift+B" && \
    madeofblue-keybinds --print /etc/skel/.config/niri/config.kdl | grep -q "Super+Ctrl+X" && \
    command -v appimage-desktop-sync madeofblue-browser madeofblue-keybinds madeofblue-screensaver foot grim gtk-launch handy htop jq kdeconnect-app kdeconnect-cli kdeconnect-indicator qemu-system-x86_64 qemu-img quickemu quickget qrencode stow swtpm virsh virt-install virt-manager virt-viewer wg wl-copy wl-paste wtype xdg-mime xdg-settings xwayland-satellite && \
    ldd /usr/bin/handy >/dev/null && \
    ! ldd /usr/bin/handy | grep "not found" && \
    ldconfig -p | grep "libgtk-layer-shell.so.0" >/dev/null && \
    ldconfig -p | grep "libayatana-appindicator3.so.1" >/dev/null && \
    handy_help="$(handy --help)" && \
    printf '%s\n' "$handy_help" | grep -- "--start-hidden" >/dev/null && \
    printf '%s\n' "$handy_help" | grep -- "--toggle-transcription" >/dev/null && \
    cmp -s /usr/share/pixmaps/madeofblue-logo.svg /usr/share/noctalia-greeter/assets/noctalia.svg && \
    cmp -s /usr/share/pixmaps/madeofblue-logo.svg /usr/share/noctalia/assets/noctalia.svg && \
    test -f /etc/skel/.config/foot/foot.ini && \
    test -f /etc/ssh/sshd_config.d/00-madeofblue-key-only.conf && \
    test -f /usr/share/madeofblue/flatpak/overrides/com.bitwarden.desktop && \
    test -f /usr/lib/systemd/user/appimage-desktop-sync.service && \
    test -f /usr/lib/systemd/user/appimage-desktop-sync.timer && \
    test -x /usr/libexec/madeofblue/blueme && \
    test -x /usr/libexec/madeofblue/refresh && \
    test -f /etc/pki/containers/madeofblue.pub && \
    test -x /usr/libexec/madeofblue/niri-aspect-fix && \
    test -x /usr/libexec/madeofblue/greeter-aspect-fix && \
    test -x /usr/libexec/madeofblue/virt-group

## Rebuild the initramfs so the boot splash (Plymouth) picks up the MadeOfBlue
## logo from system_files.
RUN --mount=type=bind,from=ctx,source=/,target=/ctx \
    --mount=type=tmpfs,dst=/tmp \
    /ctx/initramfs.sh

### LINTING
## Verify final image and contents are correct.
RUN bootc container lint
