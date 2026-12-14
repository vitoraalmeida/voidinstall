#!/usr/bin/env bash
set -Eeuo pipefail

# install-niri-noctalia-secure.sh
#
# Desktop layer for the secure Void base installation.
#
# Target:
#   Void Linux x86_64 glibc + runit
#   Niri + Noctalia v5
#
# Installs/configures:
#   - Niri + Noctalia v5
#   - Intel/Mesa graphics stack
#   - PipeWire + WirePlumber + Bluetooth audio
#   - NetworkManager, BlueZ, UPower
#   - elogind lid/suspend/hibernate handling
#   - Noctalia lock screen + idle policy
#   - TLP + tlp-pd + tlp-rdw
#   - XDG portals, gnome-keyring, polkit, automount
#   - Alacritty, Brave (Flatpak), Nautilus, MPV
#   - adw-gtk3 from the latest upstream release
#   - nwg-look from the official Void repository
#   - GTK integration helpers and Noctalia GTK/Alacritty templates
#   - Iosevka Nerd Font
#   - PT-BR ThinkPad XKB: br(thinkpad)
#
# Machine-specific integration (this setup targets one ThinkPad P15 Gen 1):
#   With APPLY_DOTFILES=1 (default), the dotfiles repository is cloned to
#   ~/dotfiles (override with DOTFILES_DIR / DOTFILES_REPO) if missing, and
#   its install.sh is executed at the end — after the generated configs, so
#   the personal Stow configs always win. The dotfiles integration also:
#   - installs the root packages from dotfiles packages/xbps-roots.txt
#     (XBPS resolves the rest of the dependency tree)
#   - installs every Flatpak app from dotfiles packages/flatpak-apps.txt
#   - copies the dotfiles wallpapers into ~/Pictures/Wallpapers
#
# Deliberately does NOT install:
#   - NVIDIA drivers / PRIME tooling
#   - Steam / gaming libraries
#   - qemu / libvirt / virt-manager / VFIO tooling
#   - a display manager
#   - swaylock / swayidle / mako / waybar / rofi / blueman / nm-applet
#     because Noctalia covers those desktop-facing functions
#
# Usage:
#   sudo USERNAME=vitor ./install-niri-noctalia-secure.sh
#
# Optional environment variables:
#   INSTALL_BRAVE=1
#   INSTALL_IOSEVKA_NERD_FONT=1
#   INSTALL_ADW_GTK3=1
#   INSTALL_NWG_LOOK=1
#   GPU_CONTEXT=auto  (hybrid-host on bare metal with Intel, vfio-guest in a
#                     QEMU/KVM VM with NVIDIA passthrough, generic elsewhere,
#                     e.g. emulated VM graphics)
#   DOTFILES_DIR=~/dotfiles
#   DOTFILES_REPO=https://github.com/vitoraalmeida/dotfiles.git
#   APPLY_DOTFILES=1   (clone if missing and run dotfiles install.sh at the end)

INSTALL_BRAVE="${INSTALL_BRAVE:-1}"
INSTALL_IOSEVKA_NERD_FONT="${INSTALL_IOSEVKA_NERD_FONT:-1}"
INSTALL_ADW_GTK3="${INSTALL_ADW_GTK3:-1}"
INSTALL_NWG_LOOK="${INSTALL_NWG_LOOK:-1}"
GPU_CONTEXT="${GPU_CONTEXT:-auto}"
DOTFILES_DIR="${DOTFILES_DIR:-}"
DOTFILES_REPO="${DOTFILES_REPO:-https://github.com/vitoraalmeida/dotfiles.git}"
APPLY_DOTFILES="${APPLY_DOTFILES:-1}"
DOTFILES_APPLIED=0

log()  { printf '\n==> %s\n' "$*"; }
warn() { printf '\nWARNING: %s\n' "$*" >&2; }
die()  { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "Run as root (normally via sudo)."
[[ "$(uname -m)" == "x86_64" ]] || die "This script targets x86_64."

command -v xbps-install >/dev/null 2>&1 ||
    die "xbps not found: this script must run inside the installed Void system, not on the host or live ISO."

validate_bool() {
    local name="$1"
    local value="$2"

    case "$value" in
        0|1) ;;
        *) die "$name must be 0 or 1." ;;
    esac
}

validate_bool INSTALL_BRAVE "$INSTALL_BRAVE"
validate_bool INSTALL_IOSEVKA_NERD_FONT "$INSTALL_IOSEVKA_NERD_FONT"
validate_bool INSTALL_ADW_GTK3 "$INSTALL_ADW_GTK3"
validate_bool INSTALL_NWG_LOOK "$INSTALL_NWG_LOOK"
validate_bool APPLY_DOTFILES "$APPLY_DOTFILES"

case "$GPU_CONTEXT" in
    auto|hybrid-host|vfio-guest|generic) ;;
    *) die "GPU_CONTEXT must be auto, hybrid-host, vfio-guest or generic." ;;
esac

TARGET_USER="${USERNAME:-${SUDO_USER:-}}"
[[ -n "$TARGET_USER" && "$TARGET_USER" != root ]] ||
    die "Run via sudo as the target desktop user or set USERNAME explicitly."
id "$TARGET_USER" >/dev/null 2>&1 || die "No such user: $TARGET_USER"

USER_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
TARGET_GROUP="$(id -gn "$TARGET_USER")"
[[ -d "$USER_HOME" ]] || die "Home directory not found: $USER_HOME"

DOTFILES_DIR="${DOTFILES_DIR:-$USER_HOME/dotfiles}"

for USER_ANCESTOR in "$USER_HOME" "$USER_HOME/.config" "$USER_HOME/.local"; do
    [[ ! -L "$USER_ANCESTOR" ]] ||
        die "Refusing to manage a symlinked user directory: $USER_ANCESTOR"
done

INTEL_PCI_DEVICE=""
NVIDIA_PCI_DEVICE=""
for PCI_DEVICE in /sys/bus/pci/devices/*; do
    [[ -r "$PCI_DEVICE/vendor" && -r "$PCI_DEVICE/class" ]] || continue
    [[ "$(<"$PCI_DEVICE/class")" == 0x03* ]] || continue

    case "$(<"$PCI_DEVICE/vendor")" in
        0x8086) [[ -n "$INTEL_PCI_DEVICE" ]] || INTEL_PCI_DEVICE="${PCI_DEVICE##*/}" ;;
        0x10de) [[ -n "$NVIDIA_PCI_DEVICE" ]] || NVIDIA_PCI_DEVICE="${PCI_DEVICE##*/}" ;;
    esac
done

VM_DETECTED=no
for DMI_FILE in /sys/class/dmi/id/sys_vendor /sys/class/dmi/id/product_name; do
    [[ -r "$DMI_FILE" ]] || continue
    if grep -Eqi 'qemu|kvm|bochs|openstack|red hat' "$DMI_FILE"; then
        VM_DETECTED=yes
        break
    fi
done

if [[ "$GPU_CONTEXT" == auto ]]; then
    if [[ "$VM_DETECTED" == yes && -n "$NVIDIA_PCI_DEVICE" ]]; then
        GPU_CONTEXT=vfio-guest
    elif [[ -n "$INTEL_PCI_DEVICE" ]]; then
        GPU_CONTEXT=hybrid-host
    else
        GPU_CONTEXT=generic
        warn "No Intel or NVIDIA display controller found; using the generic GPU profile (no render-device pin)."
    fi
fi

if [[ "$GPU_CONTEXT" == hybrid-host && -z "$INTEL_PCI_DEVICE" ]]; then
    die "GPU_CONTEXT=hybrid-host requires an Intel display controller."
fi
if [[ "$GPU_CONTEXT" == vfio-guest && -z "$NVIDIA_PCI_DEVICE" ]]; then
    die "GPU_CONTEXT=vfio-guest requires a passed-through NVIDIA display controller."
fi

INTEL_RENDER_NODE=""
NVIDIA_RENDER_NODE=""
[[ -z "$INTEL_PCI_DEVICE" ]] || INTEL_RENDER_NODE="/dev/dri/by-path/pci-${INTEL_PCI_DEVICE}-render"
[[ -z "$NVIDIA_PCI_DEVICE" ]] || NVIDIA_RENDER_NODE="/dev/dri/by-path/pci-${NVIDIA_PCI_DEVICE}-render"

is_dotfiles_managed() {
    local resolved
    resolved="$(readlink -f -- "$1" 2>/dev/null || true)"
    [[ "$resolved" == "$DOTFILES_DIR"/* ]]
}

refuse_unmanaged_symlink() {
    local target="$1"

    if [[ -L "$target" ]] && ! is_dotfiles_managed "$target"; then
        die "Refusing to write through an unmanaged user symlink: $target"
    fi
}

enable_service() {
    local svc="$1"
    if [[ -d "/etc/sv/$svc" ]]; then
        mkdir -p /var/service
        ln -sfn "/etc/sv/$svc" "/var/service/$svc"
        printf '  enabled %s\n' "$svc"
    else
        warn "runit service not found: $svc"
    fi
}

disable_service() {
    local svc="$1"
    if [[ -e "/var/service/$svc" || -L "/var/service/$svc" ]]; then
        # Stop the service if runit is live; the || true covers running this
        # in environments where runsvdir is not supervising (e.g. chroot).
        sv down "/var/service/$svc" 2>/dev/null || true
        rm -f "/var/service/$svc"
    fi
}

install_required() {
    log "Installing packages: $*"
    xbps-install -Sy "$@"
}

append_once() {
    local file="$1"
    local marker="$2"
    local content="$3"

    touch "$file"
    if ! grep -Fq "$marker" "$file"; then
        printf '\n%s\n' "$content" >> "$file"
    fi
}

# ---------------------------------------------------------------------------
# Snapshot before changes
# ---------------------------------------------------------------------------

if command -v system-snapshot >/dev/null 2>&1; then
    log "Creating paired / + /var snapshot before desktop installation"
    system-snapshot "before-niri-noctalia-desktop"
fi

VOIDERS_CONF=/etc/xbps.d/10-voiders-community.conf
VOIDERS_CONF_SAVED="${VOIDERS_CONF}.installer-disabled"
[[ ! -L "$VOIDERS_CONF" && ! -L "$VOIDERS_CONF_SAVED" ]] ||
    die "Refusing to manage a symlinked Voiders repository configuration."
if [[ -f "$VOIDERS_CONF_SAVED" ]]; then
    [[ ! -e "$VOIDERS_CONF" ]] ||
        die "Both active and saved Voiders repository configurations exist."
    mv "$VOIDERS_CONF_SAVED" "$VOIDERS_CONF"
fi
if [[ -f "$VOIDERS_CONF" ]]; then
    mv "$VOIDERS_CONF" "$VOIDERS_CONF_SAVED"
fi

restore_voiders_repo() {
    if [[ -f "$VOIDERS_CONF_SAVED" ]]; then
        mv "$VOIDERS_CONF_SAVED" "$VOIDERS_CONF"
    fi
}
trap restore_voiders_repo EXIT

log "Updating the official Void package set before adding third-party repositories"
xbps-install -Su -y xbps
xbps-install -Su -y
restore_voiders_repo
trap - EXIT

# ---------------------------------------------------------------------------
# Noctalia repository
# ---------------------------------------------------------------------------

log "Adding the Noctalia-documented Void community repository"
cat > "$VOIDERS_CONF" <<'EOF'
repository=https://repo.voiders.dev
EOF

warn "The first repository sync asks to trust the repo.voiders.dev RSA key; verify the fingerprint before accepting."
xbps-install -S ||
    die "Syncing the voiders community repository failed; check /etc/xbps.d/10-voiders-community.conf."

# ---------------------------------------------------------------------------
# Core utilities + Niri / session / portals / storage integration
# ---------------------------------------------------------------------------

install_required \
    dbus \
    NetworkManager \
    python3 \
    git \
    curl \
    wget \
    jq \
    unzip \
    xz \
    niri \
    noctalia \
    sdbus-c++ \
    xwayland-satellite \
    xkeyboard-config \
    elogind \
    polkit \
    polkit-gnome \
    upower \
    brightnessctl \
    xdg-user-dirs \
    xdg-utils \
    xdg-desktop-portal \
    xdg-desktop-portal-gtk \
    xdg-desktop-portal-gnome \
    gnome-keyring \
    udisks2 \
    gvfs \
    gvfs-mtp \
    wl-clipboard \
    grim \
    slurp \
    playerctl \
    wev

# ---------------------------------------------------------------------------
# Audio + Bluetooth
# ---------------------------------------------------------------------------

install_required \
    pipewire \
    wireplumber \
    wireplumber-elogind \
    alsa-pipewire \
    alsa-utils \
    libspa-bluetooth \
    rtkit \
    pulseaudio-utils \
    pavucontrol \
    bluez

log "Configuring PipeWire/WirePlumber"

mkdir -p /etc/pipewire/pipewire.conf.d /etc/alsa/conf.d

[[ -e /usr/share/examples/wireplumber/10-wireplumber.conf ]] && \
    ln -sfn /usr/share/examples/wireplumber/10-wireplumber.conf \
        /etc/pipewire/pipewire.conf.d/10-wireplumber.conf

[[ -e /usr/share/examples/pipewire/20-pipewire-pulse.conf ]] && \
    ln -sfn /usr/share/examples/pipewire/20-pipewire-pulse.conf \
        /etc/pipewire/pipewire.conf.d/20-pipewire-pulse.conf

[[ -e /usr/share/alsa/alsa.conf.d/50-pipewire.conf ]] && \
    ln -sfn /usr/share/alsa/alsa.conf.d/50-pipewire.conf \
        /etc/alsa/conf.d/50-pipewire.conf

[[ -e /usr/share/alsa/alsa.conf.d/99-pipewire-default.conf ]] && \
    ln -sfn /usr/share/alsa/alsa.conf.d/99-pipewire-default.conf \
        /etc/alsa/conf.d/99-pipewire-default.conf

# ---------------------------------------------------------------------------
# Laptop power management
# ---------------------------------------------------------------------------

# TLP owns the actual laptop tuning. tlp-pd provides the power-profile API
# consumed by desktop shells such as Noctalia.
if xbps-query power-profiles-daemon >/dev/null 2>&1; then
    warn "Removing power-profiles-daemon to avoid competing with TLP/tlp-pd."
    disable_service power-profiles-daemon
    xbps-remove -Ry power-profiles-daemon
fi

install_required \
    tlp \
    tlp-pd \
    tlp-rdw

mkdir -p /etc/tlp.d
cat > /etc/tlp.d/10-thinkpad.conf <<'EOF'
TLP_ENABLE=1

CPU_ENERGY_PERF_POLICY_ON_AC=balance_performance
CPU_ENERGY_PERF_POLICY_ON_BAT=balance_power

WIFI_PWR_ON_AC=off
WIFI_PWR_ON_BAT=on

RUNTIME_PM_ON_AC=on
RUNTIME_PM_ON_BAT=auto
EOF

# elogind, rather than acpid, owns lid/power/suspend events.
disable_service acpid

mkdir -p /etc/elogind/logind.conf.d
cat > /etc/elogind/logind.conf.d/10-thinkpad.conf <<'EOF'
[Login]
HandlePowerKey=poweroff
HandleSuspendKey=suspend
HandleHibernateKey=hibernate

HandleLidSwitch=suspend
HandleLidSwitchExternalPower=suspend
HandleLidSwitchDocked=ignore
EOF

# ---------------------------------------------------------------------------
# Intel / Mesa graphics
# ---------------------------------------------------------------------------

install_required \
    mesa-dri \
    mesa-vulkan-intel \
    vulkan-loader \
    intel-video-accel \
    glxinfo

# ---------------------------------------------------------------------------
# Applications, Flatpak, GTK helpers and fonts
# ---------------------------------------------------------------------------

install_required \
    alacritty \
    nautilus \
    mpv \
    imv \
    flatpak \
    dconf \
    gsettings-desktop-schemas \
    fontconfig \
    dejavu-fonts-ttf \
    noto-fonts-ttf \
    noto-fonts-emoji \
    font-firacode

# ---------------------------------------------------------------------------
# nwg-look
# ---------------------------------------------------------------------------

if [[ "$INSTALL_NWG_LOOK" == 1 ]]; then
    install_required nwg-look
fi

# ---------------------------------------------------------------------------
# adw-gtk3 (upstream release, not XBPS)
# ---------------------------------------------------------------------------

if [[ "$INSTALL_ADW_GTK3" == 1 ]]; then
    log "Installing adw-gtk3 from the latest upstream release"

    THEMES_DIR="$USER_HOME/.local/share/themes"
    refuse_unmanaged_symlink "$THEMES_DIR"
    TMP_ADW_DIR="$(mktemp -d)"
    ADW_ARCHIVE="$TMP_ADW_DIR/adw-gtk3.tar.xz"

    mkdir -p "$THEMES_DIR"

    ADW_URL="$(
        curl -fsSL https://api.github.com/repos/lassekongo83/adw-gtk3/releases/latest |
        jq -r '[.assets[] | select(.name | startswith("adw-gtk3") and endswith(".tar.xz"))][0].browser_download_url // empty'
    )"

    [[ -n "$ADW_URL" && "$ADW_URL" != "null" ]] ||
        die "Could not determine the latest adw-gtk3 tar.xz release asset."

    curl -fL "$ADW_URL" -o "$ADW_ARCHIVE"

    rm -rf \
        "$THEMES_DIR/adw-gtk3" \
        "$THEMES_DIR/adw-gtk3-dark"

    tar -xJf "$ADW_ARCHIVE" -C "$THEMES_DIR"
    rm -rf "$TMP_ADW_DIR"

    chown -R "$TARGET_USER:$TARGET_GROUP" \
        "$THEMES_DIR" \
        "$THEMES_DIR/adw-gtk3" \
        "$THEMES_DIR/adw-gtk3-dark"

    # Upstream recommends these theme extensions for GTK3 Flatpak apps.
    flatpak remote-add --if-not-exists \
        flathub \
        https://dl.flathub.org/repo/flathub.flatpakrepo

    flatpak install -y --noninteractive \
        flathub \
        org.gtk.Gtk3theme.adw-gtk3 \
        org.gtk.Gtk3theme.adw-gtk3-dark ||
        warn "Could not install adw-gtk3 Flatpak theme extensions."
fi

# ---------------------------------------------------------------------------
# System services
# ---------------------------------------------------------------------------

log "Enabling system services"

enable_service udevd
enable_service dbus
enable_service NetworkManager
enable_service elogind
enable_service bluetoothd
enable_service tlp
enable_service tlp-pd
enable_service polkitd

if [[ ! -e /run/udev/control ]] && command -v sv >/dev/null 2>&1; then
    sv up udevd
    [[ -e /run/udev/control ]] ||
        die "udevd is not running; elogind and input hotplug require it. Check 'sv status udevd'."
fi

# NetworkManager is the sole network manager.
disable_service dhcpcd
disable_service wpa_supplicant

for grp in audio video input network; do
    getent group "$grp" >/dev/null 2>&1 && usermod -aG "$grp" "$TARGET_USER"
done

# ---------------------------------------------------------------------------
# User directories
# ---------------------------------------------------------------------------

runuser -u "$TARGET_USER" -- \
    env HOME="$USER_HOME" \
    xdg-user-dirs-update || true

NIRI_MACHINE_GPU="$USER_HOME/.config/niri-machine/gpu-mode.kdl"
[[ ! -L "${NIRI_MACHINE_GPU%/*}" && ! -L "$NIRI_MACHINE_GPU" ]] ||
    die "Refusing to write the machine GPU profile through a symlink."

mkdir -p \
    "$USER_HOME/.config/niri" \
    "$USER_HOME/.config/niri-machine" \
    "$USER_HOME/.config/noctalia" \
    "$USER_HOME/.config/fontconfig" \
    "$USER_HOME/.config/alacritty" \
    "$USER_HOME/.local/bin" \
    "$USER_HOME/.local/share/fonts"

for USER_DIR in \
    "$USER_HOME/.config" \
    "$USER_HOME/.config/niri" \
    "$USER_HOME/.config/niri-machine" \
    "$USER_HOME/.config/noctalia" \
    "$USER_HOME/.config/fontconfig" \
    "$USER_HOME/.config/alacritty" \
    "$USER_HOME/.local" \
    "$USER_HOME/.local/bin" \
    "$USER_HOME/.local/share" \
    "$USER_HOME/.local/share/fonts"
do
    [[ -L "$USER_DIR" ]] || chown "$TARGET_USER:$TARGET_GROUP" "$USER_DIR"
done

case "$GPU_CONTEXT" in
    hybrid-host)
        if [[ -n "$NVIDIA_RENDER_NODE" ]]; then
            cat > "$NIRI_MACHINE_GPU" <<EOF
// Machine-local renderer policy. Copied into the effective Niri config.
debug {
    render-drm-device "$INTEL_RENDER_NODE"
    ignore-drm-device "$NVIDIA_RENDER_NODE"
}
EOF
        else
            cat > "$NIRI_MACHINE_GPU" <<EOF
// Machine-local renderer policy for an Intel-only host.
debug {
    render-drm-device "$INTEL_RENDER_NODE"
}
EOF
        fi
        ;;
    vfio-guest)
        cat > "$NIRI_MACHINE_GPU" <<EOF
// Machine-local renderer policy for the NVIDIA VFIO guest.
debug {
    render-drm-device "$NVIDIA_RENDER_NODE"
}
EOF
        ;;
    generic)
        cat > "$NIRI_MACHINE_GPU" <<'EOF'
// Machine-local renderer policy: generic GPU (emulated or undetected).
// No render-device pin; Niri uses its normal DRM device selection.
EOF
        ;;
esac

chown "$TARGET_USER:$TARGET_GROUP" "$NIRI_MACHINE_GPU"
chmod 0600 "$NIRI_MACHINE_GPU"

# ---------------------------------------------------------------------------
# Iosevka Nerd Font
# ---------------------------------------------------------------------------

if [[ "$INSTALL_IOSEVKA_NERD_FONT" == 1 ]]; then
    log "Installing Iosevka Nerd Font"

    TMP_FONT_ZIP="$(mktemp --suffix=.zip)"
    FONT_DIR="$USER_HOME/.local/share/fonts/IosevkaNerdFont"
    refuse_unmanaged_symlink "$FONT_DIR"

    mkdir -p "$FONT_DIR"

    curl -fL \
        https://github.com/ryanoasis/nerd-fonts/releases/latest/download/Iosevka.zip \
        -o "$TMP_FONT_ZIP"

    unzip -q -o "$TMP_FONT_ZIP" '*.ttf' -d "$FONT_DIR"
    rm -f "$TMP_FONT_ZIP"

    chown -R "$TARGET_USER:$TARGET_GROUP" "$FONT_DIR"

    runuser -u "$TARGET_USER" -- \
        env HOME="$USER_HOME" \
        fc-cache -f
fi

# The dotfiles fontconfig prefers Iosevka everywhere (sans-serif, serif and
# monospace aliases); this file matches it, and the Stow step later overwrites
# it with the canonical version anyway. Only written when the font was
# installed, so fontconfig never points at a missing family.
if [[ "$INSTALL_IOSEVKA_NERD_FONT" == 1 ]]; then
    FONT_CONF="$USER_HOME/.config/fontconfig/fonts.conf"

    if is_dotfiles_managed "$FONT_CONF"; then
        log "Keeping dotfiles-managed fontconfig: $FONT_CONF"
    else
        refuse_unmanaged_symlink "$FONT_CONF"
        if [[ -e "$FONT_CONF" ]]; then
        cp -a "$FONT_CONF" \
            "$FONT_CONF.backup.$(date +%Y%m%d-%H%M%S)"
        fi

        cat > "$FONT_CONF" <<'EOF'
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
<fontconfig>
  <alias>
    <family>sans-serif</family>
    <prefer>
      <family>Iosevka Nerd Font</family>
    </prefer>
  </alias>

  <alias>
    <family>serif</family>
    <prefer>
      <family>Iosevka Nerd Font</family>
    </prefer>
  </alias>

  <alias>
    <family>monospace</family>
    <prefer>
      <family>Iosevka Nerd Font Mono</family>
    </prefer>
  </alias>
</fontconfig>
EOF

        chown -R "$TARGET_USER:$TARGET_GROUP" "$USER_HOME/.config/fontconfig"
    fi
fi

# ---------------------------------------------------------------------------
# Flatpak + Brave
# ---------------------------------------------------------------------------

if [[ "$INSTALL_BRAVE" == 1 ]]; then
    log "Installing Brave from Flathub"

    flatpak remote-add --if-not-exists \
        flathub \
        https://dl.flathub.org/repo/flathub.flatpakrepo

    flatpak install -y --noninteractive \
        flathub \
        com.brave.Browser
fi

# ---------------------------------------------------------------------------
# Dotfiles repository + machine-specific integration
# ---------------------------------------------------------------------------

if [[ ! -d "$DOTFILES_DIR" && "$APPLY_DOTFILES" == 1 ]]; then
    log "Cloning the dotfiles repository into $DOTFILES_DIR"

    runuser -u "$TARGET_USER" -- \
        env HOME="$USER_HOME" \
        git clone "$DOTFILES_REPO" "$DOTFILES_DIR" ||
        die "Could not clone $DOTFILES_REPO into $DOTFILES_DIR."
fi

if [[ -d "$DOTFILES_DIR" ]]; then
    log "Dotfiles repository found at $DOTFILES_DIR"

    # Stow is required by the dotfiles' own install.sh.
    install_required stow

    # Root packages only: everything else in the setup is a transitive
    # dependency that XBPS resolves on its own. Falls back to the
    # auto-captured manual list when the curated roots file is absent.
    PKG_LIST="$DOTFILES_DIR/packages/xbps-roots.txt"

    if [[ ! -s "$PKG_LIST" ]]; then
        PKG_LIST="$DOTFILES_DIR/packages/xbps-manual.txt"
    fi

    if [[ -s "$PKG_LIST" ]]; then
        DOTFILES_PKGS=()
        SKIPPED_DOTFILES_PKGS=()

        while IFS= read -r PKG; do
            [[ -n "$PKG" ]] || continue

            # These packages belong to the separate NVIDIA layer or to the
            # deliberately omitted gaming/virtualization stacks.
            case "$PKG" in
                nvidia* | *-32bit | void-repo-nonfree | void-repo-multilib* | \
                gamemode* | lutris | steam* | wine | wine-* | winetricks | \
                bridge-utils | edk2-ovmf | libvirt* | qemu* | swtpm* | virt-*)
                    SKIPPED_DOTFILES_PKGS+=("$PKG")
                    ;;
                *)
                    DOTFILES_PKGS+=("$PKG")
                    ;;
            esac
        done < <(
            sed -E \
                -e 's/[[:space:]]*#.*$//' \
                -e 's/-[0-9][0-9A-Za-z.+~]*_[0-9]+$//' \
                -e '/^[[:space:]]*$/d' \
                "$PKG_LIST"
        )

        if ((${#SKIPPED_DOTFILES_PKGS[@]} > 0)); then
            log "Skipping packages owned by other layers: ${SKIPPED_DOTFILES_PKGS[*]}"
        fi

        if ((${#DOTFILES_PKGS[@]} > 0)); then
            log "Installing the dotfiles package set (${#DOTFILES_PKGS[@]} roots from $(basename "$PKG_LIST"))"

            if ! xbps-install -Sy "${DOTFILES_PKGS[@]}"; then
                warn "Bulk install failed; retrying package by package."
                FAILED=()
                for PKG in "${DOTFILES_PKGS[@]}"; do
                    xbps-install -Sy "$PKG" || FAILED+=("$PKG")
                done
                if ((${#FAILED[@]} > 0)); then
                    warn "Packages not installed: ${FAILED[*]}"
                fi
            fi
        fi
    else
        warn "No xbps-roots.txt or xbps-manual.txt in $DOTFILES_DIR; skipping the package set."
    fi

    FLATPAK_LIST="$DOTFILES_DIR/packages/flatpak-apps.txt"

    if [[ -s "$FLATPAK_LIST" ]]; then
        log "Installing Flatpak apps from $FLATPAK_LIST"

        flatpak remote-add --if-not-exists \
            flathub \
            https://dl.flathub.org/repo/flathub.flatpakrepo

        while IFS= read -r APP_ID; do
            APP_ID="${APP_ID%%#*}"
            APP_ID="${APP_ID#"${APP_ID%%[![:space:]]*}"}"
            APP_ID="${APP_ID%"${APP_ID##*[![:space:]]}"}"
            [[ -n "$APP_ID" ]] || continue

            if [[ "$APP_ID" == com.brave.Browser && "$INSTALL_BRAVE" == 0 ]]; then
                log "Skipping Brave from the dotfiles Flatpak list (INSTALL_BRAVE=0)"
                continue
            fi

            flatpak install -y --noninteractive flathub "$APP_ID" ||
                warn "Could not install Flatpak app: $APP_ID"
        done < "$FLATPAK_LIST"
    fi

    if compgen -G "$DOTFILES_DIR/*.jpg" > /dev/null; then
        log "Installing dotfiles wallpapers"

        WALLPAPER_DIR="$USER_HOME/Pictures/Wallpapers"
        refuse_unmanaged_symlink "$WALLPAPER_DIR"
        # Positional parameters are expanded by the target user's shell.
        # shellcheck disable=SC2016
        runuser -u "$TARGET_USER" -- \
            env HOME="$USER_HOME" \
            sh -c 'mkdir -p "$1" && cp -a "$2"/*.jpg "$1"/' \
            sh "$WALLPAPER_DIR" "$DOTFILES_DIR"
    fi
else
    warn "DOTFILES_DIR not found at $DOTFILES_DIR; skipping the machine-specific package set."
fi

# Ensure Flatpak desktop files are visible to Noctalia and other launchers
# even on a minimal runit login environment.
PROFILE_MARKER="# --- Flatpak XDG exports (Niri/Noctalia installer) ---"
# Expanded by the user's login shell, not by this installer.
# shellcheck disable=SC2016
PROFILE_CONTENT='
# --- Flatpak XDG exports (Niri/Noctalia installer) ---
export XDG_DATA_DIRS="$HOME/.local/share/flatpak/exports/share:/var/lib/flatpak/exports/share:${XDG_DATA_DIRS:-/usr/local/share:/usr/share}"
# --- end Flatpak XDG exports ---'

if [[ "$APPLY_DOTFILES" == 1 &&
      -f "$DOTFILES_DIR/install.sh" &&
      -f "$DOTFILES_DIR/shell/.profile" ]]; then
    log "The dotfiles will provide $USER_HOME/.profile (Stow)"
elif is_dotfiles_managed "$USER_HOME/.profile"; then
    log "Keeping dotfiles-managed profile: $USER_HOME/.profile"
else
    refuse_unmanaged_symlink "$USER_HOME/.profile"
    append_once "$USER_HOME/.profile" "$PROFILE_MARKER" "$PROFILE_CONTENT"
    chown "$TARGET_USER:$TARGET_GROUP" "$USER_HOME/.profile"
fi

# ---------------------------------------------------------------------------
# GTK theme defaults
# ---------------------------------------------------------------------------

if [[ "$INSTALL_ADW_GTK3" == 1 ]]; then
    log "Setting adw-gtk3-dark as the GTK theme"

    runuser -u "$TARGET_USER" -- \
        env HOME="$USER_HOME" \
        dbus-run-session -- \
        gsettings set org.gnome.desktop.interface gtk-theme 'adw-gtk3-dark' || true

    runuser -u "$TARGET_USER" -- \
        env HOME="$USER_HOME" \
        dbus-run-session -- \
        gsettings set org.gnome.desktop.interface color-scheme 'prefer-dark' || true
fi

# ---------------------------------------------------------------------------
# Noctalia configuration
# ---------------------------------------------------------------------------

NOCTALIA_CFG="$USER_HOME/.config/noctalia/config.toml"

if is_dotfiles_managed "$NOCTALIA_CFG"; then
    log "Keeping dotfiles-managed Noctalia config: $NOCTALIA_CFG"
else
    refuse_unmanaged_symlink "$NOCTALIA_CFG"
    if [[ -e "$NOCTALIA_CFG" ]]; then
        cp -a "$NOCTALIA_CFG" \
            "${NOCTALIA_CFG}.backup.$(date +%Y%m%d-%H%M%S)"
    fi

    cat > "$NOCTALIA_CFG" <<'EOF'
[shell]
font_family = "Iosevka Nerd Font Mono"
niri_overview_type_to_launch_enabled = true

[theme]
mode = "dark"
source = "builtin"
builtin = "Noctalia"

[lockscreen]
enabled = true
lock_before_suspend = true
fingerprint = false

[idle]
behavior_order = ["lock", "screen-off", "suspend"]
pre_action_fade_seconds = 2.0

[idle.behavior.lock]
timeout = 300
action = "lock"
enabled = true

[idle.behavior.screen-off]
timeout = 600
action = "screen_off"
enabled = true

[idle.behavior.suspend]
timeout = 1800
action = "lock_and_suspend"
enabled = true
EOF
    chown "$TARGET_USER:$TARGET_GROUP" "$NOCTALIA_CFG"
fi

# Builtin GTK3/GTK4 and Alacritty theme templates are enabled by default, so
# no templates override file is written.

# ---------------------------------------------------------------------------
# PAM: unlock gnome-keyring on TTY login
# ---------------------------------------------------------------------------

log "Configuring gnome-keyring PAM unlock for TTY login"

# Without PAM integration the keyring stays locked after a TTY login, so
# Brave, Wi-Fi secrets and the session helper's keyring start all prompt or
# fail. The auth line must run after pam_unix (appending keeps that order);
# the session line starts the daemon with the login.
[[ -e /usr/lib/security/pam_gnome_keyring.so ]] ||
    die "gnome-keyring PAM module missing from /usr/lib/security."

LOGIN_PAM=/etc/pam.d/login
touch "$LOGIN_PAM"

append_once "$LOGIN_PAM" "auth       optional    pam_gnome_keyring.so" \
    "auth       optional    pam_gnome_keyring.so"

append_once "$LOGIN_PAM" "session     optional    pam_gnome_keyring.so auto_start" \
    "session     optional    pam_gnome_keyring.so auto_start"

# ---------------------------------------------------------------------------
# Session helper
# ---------------------------------------------------------------------------

SESSION_HELPER="/usr/local/bin/niri-session-services"

install -m 0755 /dev/stdin "$SESSION_HELPER" <<'EOF'
#!/bin/sh
set -u

dbus-update-activation-environment \
    DISPLAY \
    WAYLAND_DISPLAY \
    XDG_CURRENT_DESKTOP \
    XDG_SESSION_DESKTOP \
    XDG_SESSION_TYPE \
    XDG_RUNTIME_DIR \
    XDG_DATA_DIRS 2>/dev/null || true

# Void's PipeWire example snippets start WirePlumber and the PulseAudio
# compatibility server from the main PipeWire process.
USER_UID="$(id -u)"

if ! pgrep -u "$USER_UID" -x pipewire >/dev/null 2>&1; then
    pipewire >/tmp/pipewire-"$USER_UID".log 2>&1 &
fi

i=0
while [ "$i" -lt 50 ] && \
      [ ! -S "${XDG_RUNTIME_DIR:-/run/user/$USER_UID}/pipewire-0" ]; do
    sleep 0.1
    i=$((i + 1))
done

if [ ! -S "${XDG_RUNTIME_DIR:-/run/user/$USER_UID}/pipewire-0" ]; then
    printf '%s\n' "ERROR: PipeWire failed to create its runtime socket" >&2
    exit 1
fi

# The Void PipeWire snippets start these from the main PipeWire process.
i=0
while [ "$i" -lt 50 ]; do
    if pgrep -u "$USER_UID" -x pipewire-pulse >/dev/null 2>&1 && \
       pgrep -u "$USER_UID" -x wireplumber >/dev/null 2>&1; then
        break
    fi
    sleep 0.1
    i=$((i + 1))
done

for process in pipewire-pulse wireplumber; do
    if ! pgrep -u "$USER_UID" -x "$process" >/dev/null 2>&1; then
        printf '%s\n' "ERROR: $process failed to start through PipeWire" >&2
        exit 1
    fi
done

if ! pgrep -u "$USER_UID" -x gnome-keyring-daemon >/dev/null 2>&1; then
    gnome-keyring-daemon \
        --start \
        --components=secrets \
        >/dev/null 2>&1 || true
fi

POLKIT_AGENT=/usr/libexec/polkit-gnome-authentication-agent-1
if ! pgrep -u "$USER_UID" -f "$POLKIT_AGENT" >/dev/null 2>&1; then
    "$POLKIT_AGENT" >/tmp/polkit-gnome-"$USER_UID".log 2>&1 &
fi
sleep 0.2
if ! pgrep -u "$USER_UID" -f "$POLKIT_AGENT" >/dev/null 2>&1; then
    printf '%s\n' "ERROR: polkit-gnome authentication agent failed to start" >&2
    exit 1
fi

# --daemon returns after Noctalia has initialized.
if ! pgrep -u "$USER_UID" -x noctalia >/dev/null 2>&1 && \
   ! pgrep -u "$USER_UID" -x noctalia-shell >/dev/null 2>&1; then
    noctalia --daemon || {
        printf '%s\n' "ERROR: Noctalia failed to start" >&2
        exit 1
    }
fi

# Apply GTK/Alacritty templates selected in ~/.config/noctalia/config.toml.
# Skip it when the dotfiles own these paths through Stow: writing through the
# directory symlinks would mutate the dotfiles repository on every session.
config_home="${XDG_CONFIG_HOME:-$HOME/.config}"

if [ -L "$config_home/gtk-3.0" ] || \
   [ -L "$config_home/gtk-4.0" ] || \
   [ -L "$config_home/alacritty" ]; then
    printf '%s\n' "GTK/Alacritty are Stow-managed; skipping templates-apply." >&2
else
    # Retry briefly until the daemon's IPC is accepting commands.
    i=0
    while [ "$i" -lt 20 ]; do
        if noctalia msg templates-apply >/dev/null 2>&1; then
            break
        fi
        sleep 0.1
        i=$((i + 1))
    done

    if [ "$i" -eq 20 ]; then
        printf '%s\n' "WARNING: Noctalia started, but templates-apply failed" >&2
    fi
fi

if [ -n "${NIRI_CONFIG:-}" ]; then
    source_theme="$config_home/niri/noctalia.kdl"
    effective_theme="${NIRI_CONFIG%/*}/noctalia.kdl"
    if [ -f "$source_theme" ] && [ -d "${NIRI_CONFIG%/*}" ]; then
        # Niri watches the detached effective config, not the Stow source.
        cp "$source_theme" "$effective_theme"
    fi
fi
EOF

# ---------------------------------------------------------------------------
# Niri configuration
# ---------------------------------------------------------------------------

NIRI_CFG="$USER_HOME/.config/niri/config.kdl"

if is_dotfiles_managed "$NIRI_CFG"; then
    log "Keeping dotfiles-managed Niri config: $NIRI_CFG"
else
    refuse_unmanaged_symlink "$NIRI_CFG"
    log "Building Niri config from this installed Niri version's default"

NIRI_DEFAULT=""
for f in \
    /usr/share/examples/niri/default-config.kdl \
    /usr/share/examples/niri/config.kdl \
    /etc/niri/config.kdl
do
    if [[ -f "$f" ]]; then
        NIRI_DEFAULT="$f"
        break
    fi
done

if [[ -z "$NIRI_DEFAULT" ]]; then
    NIRI_DEFAULT="$(
        xbps-query -f niri 2>/dev/null |
        awk '{print $NF}' |
        grep -E '/(default-)?config\.kdl$' |
        while read -r f; do
            [[ -f "$f" ]] && { echo "$f"; break; }
        done
    )"
fi

[[ -n "$NIRI_DEFAULT" && -f "$NIRI_DEFAULT" ]] ||
    die "Could not locate the Niri default config."

if [[ -e "$NIRI_CFG" ]]; then
    cp -a "$NIRI_CFG" \
        "${NIRI_CFG}.backup.$(date +%Y%m%d-%H%M%S)"
fi

cp "$NIRI_DEFAULT" "$NIRI_CFG"

export PATCH_NIRI_CFG="$NIRI_CFG"
export PATCH_SESSION_HELPER="$SESSION_HELPER"

python3 <<'PY'
import os
import re
from pathlib import Path

path = Path(os.environ["PATCH_NIRI_CFG"])
session_helper = os.environ["PATCH_SESSION_HELPER"]

text = path.read_text()

def replace_once(old, new, required=True):
    global text
    if old not in text:
        if required:
            raise SystemExit(
                f"Niri default config changed; expected text missing: {old!r}"
            )
        return
    text = text.replace(old, new, 1)

# Modify the existing xkb block. Never append a second input {}.
m = re.search(r'(\n\s*xkb\s*\{\s*\n)', text)
if not m:
    raise SystemExit("Could not find xkb block in Niri default config.")

# Match the existing indentation so the inserted lines sit flush with
# whatever depth the default config uses for the xkb block.
indent = re.match(r'\n(\s*)xkb', m.group(1)).group(1)

new_xkb = (
    m.group(1)
    + f'{indent}    layout "br"\n'
    + f'{indent}    variant "thinkpad"\n'
)

text = text[:m.start()] + new_xkb + text[m.end():]

# No Waybar: Noctalia is the desktop shell.
replace_once(
    'spawn-at-startup "waybar"',
    f'spawn-at-startup "{session_helper}"'
)

# Niri's current default terminal is already Alacritty, so no terminal
# replacement is needed.

replace_once(
    'Mod+D hotkey-overlay-title="Run an Application: fuzzel" { spawn "fuzzel"; }',
    'Mod+D hotkey-overlay-title="Application Launcher: Noctalia" { spawn "noctalia" "msg" "panel-toggle" "launcher"; }'
)

replace_once(
    'Super+Alt+L hotkey-overlay-title="Lock the Screen: swaylock" { spawn "swaylock"; }',
    'Super+Alt+L hotkey-overlay-title="Lock: Noctalia" { spawn "noctalia" "msg" "session" "lock"; }'
)

# Multimedia-line formatting changes between Niri releases. These replacements
# are optional because the stock wpctl/brightnessctl bindings still work.
for old, new in {
    'XF86AudioRaiseVolume allow-when-locked=true { spawn-sh "wpctl set-volume @DEFAULT_AUDIO_SINK@ 0.1+ -l 1.0"; }':
        'XF86AudioRaiseVolume allow-when-locked=true { spawn "noctalia" "msg" "volume-up"; }',

    'XF86AudioLowerVolume allow-when-locked=true { spawn-sh "wpctl set-volume @DEFAULT_AUDIO_SINK@ 0.1-"; }':
        'XF86AudioLowerVolume allow-when-locked=true { spawn "noctalia" "msg" "volume-down"; }',

    'XF86MonBrightnessUp allow-when-locked=true { spawn "brightnessctl" "--class=backlight" "set" "+10%"; }':
        'XF86MonBrightnessUp allow-when-locked=true { spawn "noctalia" "msg" "brightness-up"; }',

    'XF86MonBrightnessDown allow-when-locked=true { spawn "brightnessctl" "--class=backlight" "set" "10%-"; }':
        'XF86MonBrightnessDown allow-when-locked=true { spawn "noctalia" "msg" "brightness-down"; }',
}.items():
    replace_once(old, new, required=False)

# The default config pads XF86AudioMute with extra spaces, so match
# whitespace-tolerantly instead of via the exact-string table above.
text, _ = re.subn(
    r'XF86AudioMute\s+allow-when-locked=true \{ spawn-sh "wpctl set-mute @DEFAULT_AUDIO_SINK@ toggle"; \}',
    'XF86AudioMute allow-when-locked=true { spawn "noctalia" "msg" "volume-mute"; }',
    text,
    count=1,
)

# Add Noctalia bindings inside the one existing binds {} block.
extra_binds = """binds {
    // Noctalia integration.
    Mod+Space hotkey-overlay-title="Noctalia Launcher" { spawn "noctalia" "msg" "panel-toggle" "launcher"; }
    Mod+S hotkey-overlay-title="Noctalia Control Center" { spawn "noctalia" "msg" "panel-toggle" "control-center"; }
    Mod+Shift+S hotkey-overlay-title="Noctalia Settings" { spawn "noctalia" "msg" "settings-toggle"; }
    Alt+Tab hotkey-overlay-title="Noctalia Window Switcher" { spawn "noctalia" "msg" "window-switcher"; }
    Mod+Shift+Escape hotkey-overlay-title="Session Menu" { spawn "noctalia" "msg" "panel-toggle" "session"; }
    Super+Alt+H hotkey-overlay-title="Lock and Hibernate" { spawn-sh "noctalia msg session lock; sleep 1; loginctl hibernate"; }
"""

replace_once("binds {", extra_binds)

# Desktop integration.
text += r"""

// Desktop integration added by install-niri-noctalia-secure.sh.
window-rule {
    geometry-corner-radius 12
    clip-to-geometry true
}

window-rule {
    match app-id="dev.noctalia.Noctalia"
    open-floating true
}

debug {
    honor-xdg-activation-with-invalid-serial
}

include "gpu-mode.kdl"
"""

path.write_text(text)
PY

    install -m 0600 -o "$TARGET_USER" -g "$TARGET_GROUP" \
        "$NIRI_MACHINE_GPU" "${NIRI_CFG%/*}/gpu-mode.kdl"
    chown "$TARGET_USER:$TARGET_GROUP" "$NIRI_CFG"

    log "Validating generated Niri config"
    runuser -u "$TARGET_USER" -- \
        env \
            HOME="$USER_HOME" \
            XDG_CONFIG_HOME="$USER_HOME/.config" \
        niri validate ||
        die "niri validate failed; inspect $NIRI_CFG"
fi

# ---------------------------------------------------------------------------
# Effective Niri config
# ---------------------------------------------------------------------------

install -m 0755 /dev/stdin /usr/local/bin/prepare-niri-config <<'EOF'
#!/bin/sh
set -eu

config_home="${XDG_CONFIG_HOME:-$HOME/.config}"
cache_home="${XDG_CACHE_HOME:-$HOME/.cache}"
source_dir="$config_home/niri"
machine_profile="$config_home/niri-machine/gpu-mode.kdl"
cache_parent="$cache_home/niri-machine"
target_dir="$cache_parent/effective"

[ -r "$source_dir/config.kdl" ] || {
    printf '%s\n' "ERROR: missing Niri source config: $source_dir/config.kdl" >&2
    exit 1
}
[ -r "$machine_profile" ] || {
    printf '%s\n' "ERROR: missing machine GPU profile: $machine_profile" >&2
    exit 1
}
grep -Eq '^[[:space:]]*include[[:space:]]+"gpu-mode\.kdl"' "$source_dir/config.kdl" || {
    printf '%s\n' "ERROR: $source_dir/config.kdl must include \"gpu-mode.kdl\"" >&2
    exit 1
}

mkdir -p "$cache_parent"
tmp_dir="$(mktemp -d "$cache_parent/effective.XXXXXX")"
trap 'rm -rf "$tmp_dir"' EXIT HUP INT TERM

cp -RL "$source_dir/." "$tmp_dir/"
install -m 0644 "$machine_profile" "$tmp_dir/gpu-mode.kdl"

# Audio services are started once by niri-session-services.
sed -i -E '/^[[:space:]]*spawn-at-startup.*(pipewire|wireplumber)/d' \
    "$tmp_dir/config.kdl"
sed -i -E \
    's|^([[:space:]]*spawn-at-startup[[:space:]]+)"niri-session-services"|\1"/usr/local/bin/niri-session-services"|' \
    "$tmp_dir/config.kdl"
grep -Eq '^[[:space:]]*spawn-at-startup[[:space:]]+"/usr/local/bin/niri-session-services"' \
    "$tmp_dir/config.kdl" || {
    printf '%s\n' "ERROR: Niri config does not start niri-session-services" >&2
    exit 1
}

rm -rf "$target_dir"
mv "$tmp_dir" "$target_dir"
trap - EXIT HUP INT TERM

printf '%s\n' "$target_dir/config.kdl"
EOF

# ---------------------------------------------------------------------------
# TTY launcher for runit/Void
# ---------------------------------------------------------------------------

cat > /usr/local/bin/start-niri <<'EOF'
#!/bin/sh
set -eu

if [ -z "${XDG_RUNTIME_DIR:-}" ]; then
    echo "XDG_RUNTIME_DIR is missing." >&2
    echo "elogind should create it on a normal TTY login; log out and back in." >&2
    exit 1
fi

export XDG_CURRENT_DESKTOP=niri
export XDG_SESSION_DESKTOP=niri
export XDG_SESSION_TYPE=wayland

export XDG_DATA_DIRS="$HOME/.local/share/flatpak/exports/share:/var/lib/flatpak/exports/share:${XDG_DATA_DIRS:-/usr/local/share:/usr/share}"
export PATH="$HOME/.local/bin:/usr/local/bin:$PATH"

NIRI_CONFIG="$(prepare-niri-config)"
export NIRI_CONFIG

if ! niri validate -c "$NIRI_CONFIG"; then
    printf '%s\n' "ERROR: effective Niri configuration is invalid: $NIRI_CONFIG" >&2
    exit 1
fi

# On runit there is no systemd user manager. Give the graphical session its
# own D-Bus session bus and let Niri perform its normal --session setup.
exec dbus-run-session -- niri --config "$NIRI_CONFIG" --session
EOF

chmod 755 /usr/local/bin/start-niri

# ---------------------------------------------------------------------------
# GPU mode switcher (host NVIDIA HDMI <-> VM/VFIO)
# ---------------------------------------------------------------------------

install -m 0755 /dev/stdin /usr/local/bin/gpu-mode <<'EOF'
#!/bin/sh
# gpu-mode — switch Niri's GPU policy on the hybrid host.
#
#   gpu-mode vfio    Niri on Intel; NVIDIA freed for PRIME/VFIO (start the VM)
#   gpu-mode hdmi    Niri on the NVIDIA GPU (host HDMI output)
#   gpu-mode status  driver, VM state, HDMI, NVIDIA users, boot safety
#
# Writes ~/.config/niri-machine/gpu-mode.kdl, which start-niri's
# prepare-niri-config copies into the effective config. The Stow-managed
# dotfiles are never modified.

set -u

MACHINE_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/niri-machine"
CONFIG="$MACHINE_DIR/gpu-mode.kdl"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/gpu-mode"
VFIO_BOOT_FILE="$STATE_DIR/vfio-boot-id"
VM="${GPU_MODE_VM_NAME:-voidlinux-base-niri}"

detect_pci() {
    # $1: PCI vendor in sysfs form (0x8086 = Intel, 0x10de = NVIDIA)
    for dev in /sys/bus/pci/devices/*; do
        [ -r "$dev/vendor" ] && [ -r "$dev/class" ] || continue
        case "$(cat "$dev/class")" in
            0x03*) ;;
            *) continue ;;
        esac
        if [ "$(cat "$dev/vendor")" = "$1" ]; then
            basename "$dev"
            return 0
        fi
    done
    return 1
}

render_node() {
    printf '/dev/dri/by-path/pci-%s-render\n' "$1"
}

write_profile_vfio() {
    INTEL_ADDR="$(detect_pci 0x8086)" || {
        echo "ERROR: no Intel display controller; the vfio profile pins Niri to it." >&2
        return 1
    }
    NVIDIA_ADDR="$(detect_pci 0x10de || true)"

    mkdir -p "$MACHINE_DIR"
    {
        echo "// gpu-mode vfio: Niri renders on Intel; NVIDIA is freed for VFIO."
        echo "debug {"
        echo "    render-drm-device \"$(render_node "$INTEL_ADDR")\""
        if [ -n "${NVIDIA_ADDR:-}" ]; then
            echo "    ignore-drm-device \"$(render_node "$NVIDIA_ADDR")\""
        fi
        echo "}"
    } > "$CONFIG"
}

write_profile_hdmi() {
    NVIDIA_ADDR="$(detect_pci 0x10de)" || {
        echo "ERROR: no NVIDIA display controller; the hdmi profile pins Niri to it." >&2
        return 1
    }

    mkdir -p "$MACHINE_DIR"
    {
        echo "// gpu-mode hdmi: Niri renders on the NVIDIA GPU (host HDMI)."
        echo "debug {"
        echo "    render-drm-device \"$(render_node "$NVIDIA_ADDR")\""
        echo "}"
    } > "$CONFIG"
}

validate_effective() {
    command -v niri >/dev/null 2>&1 || return 0
    command -v prepare-niri-config >/dev/null 2>&1 || return 0

    effective="$(prepare-niri-config)" || {
        echo "ERROR: could not build the effective Niri config." >&2
        return 1
    }
    niri validate -c "$effective" || {
        echo "ERROR: the effective Niri config is invalid after the switch." >&2
        return 1
    }
}

# ============================================================
# Boot / VFIO history
# ============================================================

current_boot_id() {
    cat /proc/sys/kernel/random/boot_id
}

mark_vfio_this_boot() {
    mkdir -p "$STATE_DIR"
    current_boot_id > "$VFIO_BOOT_FILE"
}

vfio_used_this_boot() {
    [ -f "$VFIO_BOOT_FILE" ] || return 1

    saved_boot="$(cat "$VFIO_BOOT_FILE" 2>/dev/null || true)"
    [ "$saved_boot" = "$(current_boot_id)" ]
}

# ============================================================
# GPU state
# ============================================================

gpu_driver() {
    if [ -L "/sys/bus/pci/devices/${NVIDIA_ADDR}/driver" ]; then
        basename "$(readlink "/sys/bus/pci/devices/${NVIDIA_ADDR}/driver")"
    else
        echo "none"
    fi
}

vm_state() {
    virsh -c qemu:///system domstate "$VM" 2>/dev/null | tr -d '\r'
}

configured_mode() {
    [ -f "$CONFIG" ] || { echo "UNKNOWN"; return; }
    if grep -q 'ignore-drm-device' "$CONFIG"; then
        echo "VFIO"
    elif grep -q 'render-drm-device' "$CONFIG"; then
        echo "HDMI"
    else
        echo "GENERIC"
    fi
}

nvidia_users() {
    command -v lsof >/dev/null 2>&1 || return 0
    sudo lsof /dev/nvidia* 2>/dev/null || true
}

niri_uses_nvidia() {
    nvidia_users | awk '$1 == "niri" { found=1 } END { exit !found }'
}

any_nvidia_users() {
    [ -n "$(nvidia_users)" ]
}

hdmi_state() {
    for f in /sys/class/drm/card*-HDMI-A-*/status; do
        [ -e "$f" ] || continue

        dev="$(readlink -f "$(dirname "$f")/device" 2>/dev/null || true)"

        case "$dev" in
        *"${NVIDIA_ADDR}"*)
            cat "$f"
            return
            ;;
        esac
    done

    echo "unknown"
}

# ============================================================
# Status
# ============================================================

show_status() {
    MODE="$(configured_mode)"
    DRIVER="$(gpu_driver)"
    VMSTATE="$(vm_state)"
    HDMI="$(hdmi_state)"
    USERS="$(nvidia_users)"

    echo "========== GPU MODE STATUS =========="
    echo
    echo "Configured mode : $MODE"
    echo "GPU driver      : $DRIVER"
    echo "VM state        : $VMSTATE"
    echo "HDMI            : $HDMI"

    if vfio_used_this_boot; then
        echo "VFIO this boot  : YES"
    else
        echo "VFIO this boot  : NO"
    fi

    echo
    echo "=== NVIDIA USERS ==="

    if [ -n "$USERS" ]; then
        printf '%s\n' "$USERS"
    else
        echo "none"
    fi

    echo
    echo "=== VFIO ==="

    if printf '%s\n' "$VMSTATE" | grep -qi '^running'; then
        mark_vfio_this_boot

        if [ "$DRIVER" = "vfio-pci" ]; then
            echo "ACTIVE: VM currently owns the NVIDIA GPU."
        else
            echo "WARNING: VM is running but GPU driver is '$DRIVER'."
        fi

    elif [ "$MODE" != "VFIO" ]; then
        echo "NOT READY: configured mode is $MODE."
        echo "Run:"
        echo "  gpu-mode vfio"

    elif niri_uses_nvidia; then
        echo "NOT READY: Niri still owns the NVIDIA GPU."
        echo "Restart the Niri session."

    elif any_nvidia_users; then
        echo "NOT READY: another process is using NVIDIA."
        echo "Close the process shown above."

    elif [ "$DRIVER" != "nvidia" ]; then
        echo "NOT READY: expected host driver 'nvidia', got '$DRIVER'."

    else
        echo "READY: you can start the VFIO VM."
        echo
        echo "  virsh -c qemu:///system start $VM"
    fi

    echo
    echo "=== HDMI HOST MODE ==="

    if printf '%s\n' "$VMSTATE" | grep -qi '^running'; then
        echo "NOT READY: VM currently owns the NVIDIA GPU."
        echo "Shut down the VM first."

    elif vfio_used_this_boot; then
        echo "UNSAFE: NVIDIA has entered the VFIO workflow during this boot."
        echo
        echo "The GPU may return to the nvidia driver, but its DRM/KMS"
        echo "display state is not reliable after VFIO."
        echo
        echo "Connecting HDMI in this state may cause both displays"
        echo "to go black."
        echo
        echo "REBOOT REQUIRED before using HDMI."

    elif [ "$DRIVER" != "nvidia" ]; then
        echo "NOT READY: NVIDIA is not attached to the host driver."
        echo "Current driver: $DRIVER"

    elif [ "$MODE" = "HDMI" ] && niri_uses_nvidia; then
        echo "ACTIVE: Niri is using the NVIDIA GPU."

        if [ "$HDMI" = "connected" ]; then
            echo "HDMI monitor is connected."
        else
            echo "HDMI monitor is not currently detected."
        fi

    elif [ "$MODE" = "HDMI" ]; then
        echo "PENDING: HDMI profile is selected, but Niri has not attached to NVIDIA."
        echo "Restart the Niri session."

    else
        echo "READY TO SWITCH: GPU belongs to the host."
        echo "Run:"
        echo "  gpu-mode hdmi"
        echo "Then restart the Niri session."
    fi

    echo
    echo "====================================="
}

# ============================================================
# Commands
# ============================================================

case "${1:-}" in
vfio)
    state="$(vm_state)"

    if printf '%s\n' "$state" | grep -qi '^running'; then
        mark_vfio_this_boot
        echo "VFIO is already active: VM is running."
        exit 0
    fi

    write_profile_vfio || exit 1
    validate_effective || exit 1
    sleep 1

    if niri_uses_nvidia; then
        echo "VFIO profile selected."
        echo "Niri still owns NVIDIA."
        echo
        echo "Restart Niri:"
        echo "  niri msg action quit --skip-confirmation"
        echo
        echo "Then from the TTY:"
        echo "  start-niri"
        exit 2
    fi

    if any_nvidia_users; then
        echo "VFIO profile selected, but NVIDIA is still in use:"
        nvidia_users
        exit 1
    fi

    #
    # From this point onward we consider this boot unsafe
    # for HDMI. The expected next action is starting the VM,
    # which will bind the GPU to vfio-pci.
    #
    mark_vfio_this_boot

    echo "OK: NVIDIA is free for VFIO."
    echo
    echo "NOTE: HDMI host mode will require a reboot after this."
    ;;

hdmi)
    state="$(vm_state)"

    if printf '%s\n' "$state" | grep -qi '^running'; then
        mark_vfio_this_boot

        echo "ERROR: VM is running and owns the NVIDIA GPU."
        echo "Shut down the VM first."
        exit 1
    fi

    if vfio_used_this_boot; then
        echo "ERROR: HDMI mode is unsafe during this boot."
        echo
        echo "The GPU has entered the VFIO workflow."
        echo "Although it may currently be attached to 'nvidia',"
        echo "its DRM/KMS display state may be corrupted."
        echo
        echo "Connecting HDMI can cause both displays to go black."
        echo
        echo "Reboot before enabling HDMI mode."
        exit 1
    fi

    if [ "$(gpu_driver)" != "nvidia" ]; then
        echo "ERROR: NVIDIA is not attached to the host driver."
        echo "Current driver: $(gpu_driver)"
        exit 1
    fi

    write_profile_hdmi || exit 1
    validate_effective || exit 1
    sleep 1

    if niri_uses_nvidia; then
        echo "OK: HDMI mode is active."
    else
        echo "HDMI profile selected."
        echo "Restart Niri:"
        echo "  niri msg action quit --skip-confirmation"
        echo
        echo "Then from the TTY:"
        echo "  start-niri"
    fi
    ;;

status)
    show_status
    ;;

*)
    echo "Usage: gpu-mode {vfio|hdmi|status}"
    exit 1
    ;;
esac
EOF

# ---------------------------------------------------------------------------
# Default browser
# ---------------------------------------------------------------------------

if [[ "$INSTALL_BRAVE" == 1 ]]; then
    log "Setting Brave as the default browser"

    runuser -u "$TARGET_USER" -- \
        env \
            HOME="$USER_HOME" \
            XDG_DATA_DIRS="$USER_HOME/.local/share/flatpak/exports/share:/var/lib/flatpak/exports/share:/usr/local/share:/usr/share" \
        xdg-mime default com.brave.Browser.desktop text/html || true

    runuser -u "$TARGET_USER" -- \
        env \
            HOME="$USER_HOME" \
            XDG_DATA_DIRS="$USER_HOME/.local/share/flatpak/exports/share:/var/lib/flatpak/exports/share:/usr/local/share:/usr/share" \
        xdg-mime default com.brave.Browser.desktop x-scheme-handler/http || true

    runuser -u "$TARGET_USER" -- \
        env \
            HOME="$USER_HOME" \
            XDG_DATA_DIRS="$USER_HOME/.local/share/flatpak/exports/share:/var/lib/flatpak/exports/share:/usr/local/share:/usr/share" \
        xdg-mime default com.brave.Browser.desktop x-scheme-handler/https || true
fi

# ---------------------------------------------------------------------------
# Dotfiles personal configs (applied last, so they win over the generated ones)
# ---------------------------------------------------------------------------

if [[ -d "$DOTFILES_DIR" && "$APPLY_DOTFILES" == 1 ]]; then
    if [[ -f "$DOTFILES_DIR/install.sh" ]]; then
        log "Applying the dotfiles personal configs (Stow)"

        runuser -u "$TARGET_USER" -- \
            env HOME="$USER_HOME" \
            dbus-run-session -- sh "$DOTFILES_DIR/install.sh" ||
            die "The dotfiles install.sh failed; inspect the output above."

        DOTFILES_APPLIED=1

        # An old dotfiles checkout may still ship its own gpu-mode in
        # ~/.local/bin, which shadows /usr/local/bin/gpu-mode (HOME bin comes
        # first in PATH) and writes into the Stow repository.
        if [[ -e "$USER_HOME/.local/bin/gpu-mode" ]]; then
            warn "An outdated dotfiles checkout still ships ~/.local/bin/gpu-mode; remove it from the dotfiles scripts package."
        fi
    else
        die "No install.sh in $DOTFILES_DIR; personal configs cannot be applied."
    fi
fi

# Validate what start-niri will actually load after Stow has replaced any
# generated personal configuration.
[[ -x /usr/libexec/polkit-gnome-authentication-agent-1 ]] ||
    die "polkit-gnome authentication agent is missing."

log "Preparing and validating the effective Niri config"
EFFECTIVE_NIRI_CONFIG="$({
    runuser -u "$TARGET_USER" -- \
        env \
            HOME="$USER_HOME" \
            XDG_CONFIG_HOME="$USER_HOME/.config" \
            XDG_CACHE_HOME="$USER_HOME/.cache" \
            /usr/local/bin/prepare-niri-config
} 2>&1)" || die "$EFFECTIVE_NIRI_CONFIG"

runuser -u "$TARGET_USER" -- \
    env \
        HOME="$USER_HOME" \
        XDG_CONFIG_HOME="$USER_HOME/.config" \
        XDG_CACHE_HOME="$USER_HOME/.cache" \
    niri validate -c "$EFFECTIVE_NIRI_CONFIG" ||
    die "niri validate failed for $EFFECTIVE_NIRI_CONFIG"

if noctalia config validate --help >/dev/null 2>&1; then
    log "Validating the final Noctalia config"
    runuser -u "$TARGET_USER" -- \
        env \
            HOME="$USER_HOME" \
            XDG_CONFIG_HOME="$USER_HOME/.config" \
        noctalia config validate ||
        die "Noctalia config validation failed; inspect $NOCTALIA_CFG."
fi

# ---------------------------------------------------------------------------
# Final snapshot
# ---------------------------------------------------------------------------

if command -v system-snapshot >/dev/null 2>&1; then
    log "Creating paired / + /var snapshot after desktop installation"
    system-snapshot "niri-noctalia-desktop-installed"
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

printf '\n'
printf '====================================================================\n'
printf ' NIRI + NOCTALIA INSTALLATION COMPLETE\n'
printf '====================================================================\n\n'

printf 'User:          %s\n' "$TARGET_USER"
printf 'Desktop:       Niri + Noctalia v5\n'
printf 'Terminal:      Alacritty\n'
printf 'Browser:       %s\n' "$([[ "$INSTALL_BRAVE" == 1 ]] && echo 'Brave (Flatpak)' || echo 'not installed')"
printf 'Files:         Nautilus\n'
printf 'Audio:         PipeWire + WirePlumber\n'
printf 'Bluetooth:     BlueZ + PipeWire Bluetooth audio\n'
printf 'Network:       NetworkManager\n'
printf 'Power:         TLP + tlp-pd + tlp-rdw + UPower\n'
printf 'Session:       elogind\n'
printf 'Lock/idle:     Noctalia\n'
printf 'Keyboard:      br(thinkpad)\n'
printf 'Monospace:     Iosevka Nerd Font Mono\n'
printf 'GPU context:   %s\n' "$GPU_CONTEXT"
case "$GPU_CONTEXT" in
    hybrid-host) printf 'Niri renderer: %s\n' "$INTEL_RENDER_NODE" ;;
    vfio-guest)  printf 'Niri renderer: %s\n' "$NVIDIA_RENDER_NODE" ;;
    *)           printf 'Niri renderer: automatic (no pin)\n' ;;
esac
if [[ "$DOTFILES_APPLIED" == 1 ]]; then
    printf 'Dotfiles:      applied from %s\n' "$DOTFILES_DIR"
elif [[ -d "$DOTFILES_DIR" ]]; then
    printf 'Dotfiles:      found at %s (application disabled)\n' "$DOTFILES_DIR"
else
    printf 'Dotfiles:      not installed (DOTFILES_REPO=%s)\n' "$DOTFILES_REPO"
fi
printf '\n'

printf 'After reboot:\n'
printf '  1. Log in on the TTY as %s\n' "$TARGET_USER"
if [[ "$DOTFILES_APPLIED" == 1 ]]; then
    printf '  2. Run: start-niri\n\n'
else
    printf '  2. Run: %s/install.sh (personal configs)\n' "$DOTFILES_DIR"
    printf '  3. Run: start-niri\n\n'
fi

printf 'Useful checks:\n'
printf '  niri validate\n'
printf '  niri msg outputs\n'
printf '  gpu-mode status\n'
printf '  noctalia msg --help\n'
printf '  noctalia theme --list-templates\n'
printf '  fc-match monospace\n'
printf '  wpctl status\n'
printf '  pactl info\n'
printf '  tlp-stat -s\n'
printf '  loginctl hibernate\n\n'

printf 'Notes:\n'
printf '  - NVIDIA, Steam and virtualization packages remain owned by their separate layers.\n'
printf '  - No display manager was installed.\n'
printf '  - Noctalia handles launcher, notifications, lock screen and idle policy.\n'
printf '  - gpu-mode vfio|hdmi|status switches Niri between Intel and the NVIDIA\n'
printf '    GPU (host HDMI) without touching the dotfiles.\n'
printf '  - adw-gtk3 is installed from the latest upstream release.\n'
printf '  - nwg-look is installed from the official Void repository.\n'
printf '  - GTK3/GTK4 and Alacritty Noctalia templates are enabled unless the dotfiles manage them.\n'
