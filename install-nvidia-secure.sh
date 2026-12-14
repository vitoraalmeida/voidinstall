#!/usr/bin/env bash
set -Eeuo pipefail

# install-nvidia-secure.sh
#
# NVIDIA driver layer for the secure Void base installation.
#
# Target:
#   Void Linux x86_64 glibc + runit
#   Hybrid graphics: Intel iGPU (compositor) + NVIDIA Turing dGPU
#
# Installs/configures:
#   - NVIDIA driver from the nonfree repository (nvidia + nvidia-dkms +
#     nvidia-libs + nvidia-firmware via the metapackage)
#   - DKMS module build against the running kernel (linux-headers)
#   - Secure Boot: DKMS signs modules with the custom db key during every build
#   - nouveau/nova_core/nova_drm blacklisting (package-provided + dracut)
#   - nvidia-drm modeset + fbdev for Wayland (niri)
#   - Runtime power management (RTD3) for the dGPU, coordinated with TLP
#   - PRIME render offload through Void's prime-run wrapper
#   - Niri GPU context: Intel on the hybrid host, NVIDIA inside a VFIO guest
#
# Usage:
#   sudo ./install-nvidia-secure.sh
#
# Optional environment variables:
#   GPU_CONTEXT=auto        auto-detect hybrid-host or vfio-guest
#   GPU_CONTEXT=hybrid-host keep niri on Intel; NVIDIA is PRIME/VFIO capable
#   GPU_CONTEXT=vfio-guest  render niri on the passed-through NVIDIA GPU
#   INSTALL_NVIDIA_VAAPI=1  install nvidia-vaapi-driver (NVDEC VA-API backend)
#   NVIDIA_RTD3=0           force-disable runtime power management (RTD3)
#   NVIDIA_RTD3=1           force-enable RTD3 (the bare-metal default)
#                           Auto-detection: inside a QEMU/KVM VM (matched via
#                           DMI sys_vendor) RTD3 is disabled by default - a
#                           suspended GPU also drops its HDMI audio function,
#                           which makes passthrough VM audio cycle up and down.
#
# VM usage (GPU passthrough):
#   When using this script inside a libvirt/QEMU VM, create the VM with the
#   following or the NVIDIA layer will not work correctly:
#     - UEFI (OVMF) firmware. If Secure Boot is enabled, the VM firmware must
#       have the base install's db key enrolled, or keep SB disabled (the
#       script then warns that modules are unsigned).
#     - BOTH GPU functions as VFIO hostdevs: the VGA controller (class 0x0300)
#       AND its HDMI audio function (class 0x0403). Passing only the VGA part
#       leaves the guest with no sound path.
#     - USB hostdevs matched by vendor/product, never by bus/device number:
#       bus/device re-enumerate on host reboot and the VM then fails to start
#       with "Did not find matching USB device".
#     - No emulated audio backend tied to a host user session (e.g. PipeWire
#       when QEMU runs as root) - either run QEMU as the desktop user or omit
#       the emulated sound device and rely on HDMI audio.

GPU_CONTEXT="${GPU_CONTEXT:-auto}"
INSTALL_NVIDIA_VAAPI="${INSTALL_NVIDIA_VAAPI:-0}"
NVIDIA_RTD3="${NVIDIA_RTD3:-}"
TEMP_DIR=""

log()  { printf '\n==> %s\n' "$*"; }
warn() { printf '\nWARNING: %s\n' "$*" >&2; }
die()  { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

cleanup() {
    [[ -z "$TEMP_DIR" ]] || rm -rf "$TEMP_DIR"
}
trap cleanup EXIT
trap 'printf "\nERROR: %s: command failed at line %d: %s\n" "$0" "$LINENO" "$(sed -n "${LINENO}p" "$0")" >&2' ERR

[[ $EUID -eq 0 ]] || die "Run as root (normally via sudo)."
[[ "$(uname -m)" == "x86_64" ]] || die "This script targets x86_64."

command -v xbps-install >/dev/null 2>&1 ||
    die "xbps not found: this script must run inside the installed Void system."

case "$GPU_CONTEXT" in
    auto|hybrid-host|vfio-guest) ;;
    *) die "GPU_CONTEXT must be auto, hybrid-host or vfio-guest." ;;
esac

case "$INSTALL_NVIDIA_VAAPI" in
    0|1) ;;
    *) die "INSTALL_NVIDIA_VAAPI must be 0 or 1." ;;
esac

if [[ -n "$NVIDIA_RTD3" ]]; then
    case "$NVIDIA_RTD3" in
        0|1) ;;
        *) die "NVIDIA_RTD3 must be 0 or 1." ;;
    esac
fi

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
# Hardware and prerequisites
# ---------------------------------------------------------------------------

KVER="$(uname -r)"

log "Checking for NVIDIA hardware"
NVIDIA_PCI_DEVICE=""
INTEL_PCI_DEVICE=""
for PCI_DEVICE in /sys/bus/pci/devices/*; do
    [[ -r "$PCI_DEVICE/vendor" && -r "$PCI_DEVICE/class" ]] || continue
    [[ "$(<"$PCI_DEVICE/class")" == 0x03* ]] || continue

    case "$(<"$PCI_DEVICE/vendor")" in
        0x10de) [[ -n "$NVIDIA_PCI_DEVICE" ]] || NVIDIA_PCI_DEVICE="${PCI_DEVICE##*/}" ;;
        0x8086) [[ -n "$INTEL_PCI_DEVICE" ]] || INTEL_PCI_DEVICE="${PCI_DEVICE##*/}" ;;
    esac
done

if [[ -z "$NVIDIA_PCI_DEVICE" ]]; then
    die "No NVIDIA GPU (PCI vendor 10de) found; nothing to install."
fi

VM_DETECTED=no
for DMI_FILE in /sys/class/dmi/id/sys_vendor /sys/class/dmi/id/product_name; do
    [[ -r "$DMI_FILE" ]] || continue
    if grep -Eqi 'qemu|kvm|bochs|openstack|red hat' "$DMI_FILE"; then
        VM_DETECTED=yes
        break
    fi
done

if [[ "$GPU_CONTEXT" == auto ]]; then
    if [[ "$VM_DETECTED" == yes ]]; then
        GPU_CONTEXT=vfio-guest
    else
        GPU_CONTEXT=hybrid-host
    fi
fi

if [[ "$GPU_CONTEXT" == hybrid-host && -z "$INTEL_PCI_DEVICE" ]]; then
    die "GPU_CONTEXT=hybrid-host requires an Intel display controller."
fi

if [[ "$GPU_CONTEXT" == vfio-guest ]]; then
    NVIDIA_SLOT="${NVIDIA_PCI_DEVICE%.*}"
    NVIDIA_AUDIO_FOUND=no
    for PCI_DEVICE in "/sys/bus/pci/devices/$NVIDIA_SLOT".*; do
        [[ -r "$PCI_DEVICE/vendor" && -r "$PCI_DEVICE/class" ]] || continue
        if [[ "$(<"$PCI_DEVICE/vendor")" == 0x10de &&
              "$(<"$PCI_DEVICE/class")" == 0x0403* ]]; then
            NVIDIA_AUDIO_FOUND=yes
            break
        fi
    done
    [[ "$NVIDIA_AUDIO_FOUND" == yes ]] ||
        die "VFIO guest is missing the NVIDIA GPU's HDMI-audio PCI function."
fi

if [[ -n "$NVIDIA_RTD3" ]]; then
    log "NVIDIA_RTD3 explicitly set to $NVIDIA_RTD3"
elif [[ "$GPU_CONTEXT" == vfio-guest ]]; then
    NVIDIA_RTD3=0
    log "VFIO guest context detected - disabling RTD3 for stable HDMI audio"
else
    NVIDIA_RTD3=1
fi

secure_boot_state() {
    local efivar value

    for efivar in /sys/firmware/efi/efivars/SecureBoot-*; do
        [[ -r "$efivar" ]] || continue
        value="$(od -An -t u1 -j 4 -N 1 "$efivar" 2>/dev/null | tr -d ' ')"
        case "$value" in
            1) printf 'enabled\n' ;;
            0) printf 'disabled\n' ;;
            *) printf 'unknown\n' ;;
        esac
        return
    done

    printf 'unknown\n'
}

SECURE_BOOT_STATE="$(secure_boot_state)"

SB_KEYS_DIR=/root/secureboot-keys
SB_SIGNING=no
if [[ -r "$SB_KEYS_DIR/db.key" && -r "$SB_KEYS_DIR/db.crt" ]]; then
    KEY_PUBLIC_HASH="$(openssl pkey -in "$SB_KEYS_DIR/db.key" -pubout -outform DER 2>/dev/null | openssl dgst -sha256)"
    CERT_PUBLIC_HASH="$(openssl x509 -in "$SB_KEYS_DIR/db.crt" -pubkey -noout 2>/dev/null | openssl pkey -pubin -outform DER 2>/dev/null | openssl dgst -sha256)"
    [[ -n "$KEY_PUBLIC_HASH" && "$KEY_PUBLIC_HASH" == "$CERT_PUBLIC_HASH" ]] ||
        die "Secure Boot db.key does not match db.crt."

    SB_SIGNING=yes
    log "Secure Boot keys found; DKMS modules will be signed with the db key"
else
    warn "Secure Boot keys not found in $SB_KEYS_DIR."
    [[ "$SECURE_BOOT_STATE" != enabled ]] ||
        die "Secure Boot is enabled, but the custom db signing key is unavailable."
    warn "Secure Boot is not enforcing; NVIDIA modules may remain unsigned."
fi

if [[ "$SECURE_BOOT_STATE" == enabled ]]; then
    command -v efi-readvar >/dev/null 2>&1 ||
        die "efi-readvar is required to verify the enrolled Secure Boot db."
    command -v sig-list-to-certs >/dev/null 2>&1 ||
        die "sig-list-to-certs is required to verify the enrolled Secure Boot db."

    TEMP_DIR="$(mktemp -d)"
    openssl x509 -in "$SB_KEYS_DIR/db.crt" -outform DER -out "$TEMP_DIR/expected-db.der"
    efi-readvar -v db -o "$TEMP_DIR/firmware-db.esl" >/dev/null
    sig-list-to-certs "$TEMP_DIR/firmware-db.esl" "$TEMP_DIR/enrolled" >/dev/null

    DB_CERT_ENROLLED=no
    for ENROLLED_CERT in "$TEMP_DIR"/enrolled-*.der; do
        [[ -f "$ENROLLED_CERT" ]] || continue
        if cmp -s "$TEMP_DIR/expected-db.der" "$ENROLLED_CERT"; then
            DB_CERT_ENROLLED=yes
            break
        fi
    done
    [[ "$DB_CERT_ENROLLED" == yes ]] ||
        die "Secure Boot is enabled, but this installation's db certificate is not enrolled."
    rm -rf "$TEMP_DIR"
    TEMP_DIR=""
fi

# ---------------------------------------------------------------------------
# Snapshot before changes
# ---------------------------------------------------------------------------

if command -v system-snapshot >/dev/null 2>&1; then
    log "Creating paired / + /var snapshot before NVIDIA installation"
    system-snapshot "before-nvidia-driver"
fi

log "Checking kernel headers for the running kernel ($KVER)"
if [[ ! -e "/lib/modules/$KVER/build" ]]; then
    install_required linux-headers
    [[ -e "/lib/modules/$KVER/build" ]] ||
        die "Headers for the running kernel $KVER are still missing; reboot into the freshly installed kernel and re-run."
fi

# ---------------------------------------------------------------------------
# Nonfree repository
# ---------------------------------------------------------------------------

if ! xbps-query void-repo-nonfree >/dev/null 2>&1; then
    log "Enabling the Void nonfree repository"
    install_required void-repo-nonfree
fi

log "Syncing repository metadata"
xbps-install -S ||
    die "Syncing repositories failed; check /etc/xbps.d."

# ---------------------------------------------------------------------------
# Secure Boot module signing infrastructure
# ---------------------------------------------------------------------------

if [[ "$SB_SIGNING" == yes ]]; then
    log "Configuring DKMS to sign every module build with the Secure Boot db key"
    mkdir -p /etc/dkms/framework.conf.d
    cat > /etc/dkms/framework.conf.d/10-secureboot.conf <<'EOF'
mok_signing_key="/root/secureboot-keys/db.key"
mok_certificate="/root/secureboot-keys/db.crt"
EOF
    chmod 600 /etc/dkms/framework.conf.d/10-secureboot.conf
else
    rm -f /etc/dkms/framework.conf.d/10-secureboot.conf
fi

# Remove the obsolete post-install signer from earlier script revisions.
rm -f /etc/kernel.d/post-install/15-sb-sign-modules \
      /usr/local/sbin/sb-sign-modules

if [[ "$SB_SIGNING" == yes ]]; then
    install -m 0700 /dev/stdin /usr/local/sbin/verify-nvidia-modules <<'EOF'
#!/bin/sh
set -eu

KVER="${1:?usage: verify-nvidia-modules KERNEL_VERSION}"
CERT=/root/secureboot-keys/db.crt
EXPECTED_SIGNER="$(
    openssl x509 -in "$CERT" -noout -subject -nameopt RFC2253 |
        sed -n 's/^subject=CN=//p'
)"
[ -n "$EXPECTED_SIGNER" ] || {
    echo "Could not determine the Secure Boot db certificate signer." >&2
    exit 1
}

for MODULE in nvidia nvidia_uvm nvidia_modeset nvidia_drm; do
    MODULE_PATH="$(modinfo -k "$KVER" -n "$MODULE" 2>/dev/null || true)"
    [ -f "$MODULE_PATH" ] || {
        echo "$MODULE is missing for kernel $KVER." >&2
        exit 1
    }

    SIGNER="$(modinfo -k "$KVER" -F signer "$MODULE" 2>/dev/null || true)"
    [ "$SIGNER" = "$EXPECTED_SIGNER" ] || {
        echo "$MODULE for kernel $KVER is not signed by $EXPECTED_SIGNER (found: ${SIGNER:-none})." >&2
        exit 1
    }
done

echo "NVIDIA modules for $KVER are signed by $EXPECTED_SIGNER."
EOF

else
    rm -f /etc/kernel.d/post-install/15-verify-nvidia-signature \
          /usr/local/sbin/verify-nvidia-modules
fi

# ---------------------------------------------------------------------------
# Driver options, KMS and initramfs configuration
# ---------------------------------------------------------------------------

log "Configuring NVIDIA module options (modeset, fbdev, runtime PM: RTD3 $([[ "$NVIDIA_RTD3" == 1 ]] && echo on || echo off))"
if [[ "$NVIDIA_RTD3" == 1 ]]; then
    RTD3_OPTION="NVreg_DynamicPowerManagement=0x02"
else
    RTD3_OPTION="NVreg_DynamicPowerManagement=0x00"
fi
cat > /etc/modprobe.d/nvidia-secure.conf <<EOF
options nvidia-drm modeset=1 fbdev=1
options nvidia $RTD3_OPTION
EOF

log "Configuring dracut for NVIDIA early KMS"
cat > /etc/dracut.conf.d/30-nvidia.conf <<'EOF'
force_drivers+=" nvidia nvidia_modeset nvidia_drm "
add_drivers+=" nvidia_uvm "
omit_drivers+=" nouveau nova_core nova_drm "
EOF

# ---------------------------------------------------------------------------
# Laptop power management coordination (TLP)
# ---------------------------------------------------------------------------

TLP_NVIDIA_EXCLUDED=no
if xbps-query tlp >/dev/null 2>&1; then
    log "Using TLP's built-in NVIDIA runtime-PM exclusion"
    rm -f /etc/tlp.d/20-nvidia.conf
    TLP_NVIDIA_EXCLUDED=yes
fi

# ---------------------------------------------------------------------------
# Driver installation
# ---------------------------------------------------------------------------

log "Installing NVIDIA driver and DKMS module"
install_required nvidia

if [[ "$INSTALL_NVIDIA_VAAPI" == 1 ]]; then
    install_required nvidia-vaapi-driver
fi

if [[ "$SB_SIGNING" == yes ]]; then
    NVIDIA_DKMS_PKGVER="$(xbps-query -p pkgver nvidia-dkms)"
    NVIDIA_DKMS_VERSION="${NVIDIA_DKMS_PKGVER#nvidia-dkms-}"
    NVIDIA_DKMS_VERSION="${NVIDIA_DKMS_VERSION%_*}"
    [[ -n "$NVIDIA_DKMS_VERSION" && "$NVIDIA_DKMS_VERSION" != "$NVIDIA_DKMS_PKGVER" ]] ||
        die "Could not determine the installed nvidia-dkms version."

    # Force a build/install for every installed kernel that still has headers.
    # This replaces modules signed by DKMS's generated key without deleting a
    # known-good installation before its replacement has built successfully.
    VERIFIED_KERNELS=0
    for KERNEL_DIR in /lib/modules/*; do
        [[ -d "$KERNEL_DIR/build" ]] || continue
        KERNEL_VERSION="${KERNEL_DIR##*/}"
        log "Building signed NVIDIA modules for kernel $KERNEL_VERSION"
        dkms build --force \
            -m nvidia -v "$NVIDIA_DKMS_VERSION" -k "$KERNEL_VERSION"
        dkms install --force \
            -m nvidia -v "$NVIDIA_DKMS_VERSION" -k "$KERNEL_VERSION"
        /usr/local/sbin/verify-nvidia-modules "$KERNEL_VERSION"
        VERIFIED_KERNELS=$((VERIFIED_KERNELS + 1))
    done
    (( VERIFIED_KERNELS > 0 )) ||
        die "No installed kernel with headers was available for NVIDIA DKMS."
fi

log "Verifying NVIDIA modules for the running kernel"
for MODULE in nvidia nvidia_uvm nvidia_modeset nvidia_drm; do
    MODULE_PATH="$(modinfo -k "$KVER" -n "$MODULE" 2>/dev/null || true)"
    [[ -f "$MODULE_PATH" ]] ||
        die "$MODULE was not built for the running kernel $KVER."
done

if [[ "$SB_SIGNING" == yes ]]; then
    /usr/local/sbin/verify-nvidia-modules "$KVER"

    # Runs after Void's 10-dkms hook and before the selected 20-initramfs hook,
    # so a future kernel transaction fails before embedding bad modules.
    install -m 0755 /dev/stdin /etc/kernel.d/post-install/15-verify-nvidia-signature <<'EOF'
#!/bin/sh
set -eu

# Void kernel hook arguments: package name, kernel version.
exec /usr/local/sbin/verify-nvidia-modules "$2"
EOF
fi

# ---------------------------------------------------------------------------
# Runtime power management udev rules (RTD3)
# ---------------------------------------------------------------------------

log "Installing NVIDIA runtime PM udev rules"
mkdir -p /etc/udev/rules.d
if [[ "$NVIDIA_RTD3" == 1 ]]; then
    cat > /etc/udev/rules.d/80-nvidia-pm.rules <<'EOF'
# Enable runtime PM for every function on an NVIDIA multifunction GPU.
ACTION=="bind", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x030000", TEST=="power/control", ATTR{power/control}="auto"
ACTION=="bind", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x030200", TEST=="power/control", ATTR{power/control}="auto"
ACTION=="bind", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x040300", TEST=="power/control", ATTR{power/control}="auto"
ACTION=="bind", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x0c0330", TEST=="power/control", ATTR{power/control}="auto"
ACTION=="bind", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x0c8000", TEST=="power/control", ATTR{power/control}="auto"

# Keep all functions awake while they are being unbound.
ACTION=="unbind", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x030000", TEST=="power/control", ATTR{power/control}="on"
ACTION=="unbind", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x030200", TEST=="power/control", ATTR{power/control}="on"
ACTION=="unbind", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x040300", TEST=="power/control", ATTR{power/control}="on"
ACTION=="unbind", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x0c0330", TEST=="power/control", ATTR{power/control}="on"
ACTION=="unbind", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x0c8000", TEST=="power/control", ATTR{power/control}="on"
EOF
else
    rm -f /etc/udev/rules.d/80-nvidia-pm.rules
    log "NVIDIA_RTD3=0: RTD3 udev rules removed"
fi

if [[ ! -e /run/udev/control ]]; then
    if [[ -d /etc/sv/udevd && -d /var/service ]]; then
        log "udevd is not running; enabling the udevd runit service"
        ln -sfnT /etc/sv/udevd /var/service/udevd
        sv up udevd
    fi
    [[ -e /run/udev/control ]] ||
        die "udevd is not running; enable it with 'ln -sfn /etc/sv/udevd /var/service/udevd && sv up udevd' and re-run."
fi

udevadm control --reload

# ---------------------------------------------------------------------------
# PRIME offload wrapper check
# ---------------------------------------------------------------------------

command -v prime-run >/dev/null 2>&1 ||
    die "prime-run not found; the nvidia package should have installed it."

# ---------------------------------------------------------------------------
# Rebuild initramfs with NVIDIA drivers
# ---------------------------------------------------------------------------

log "Regenerating initramfs (early KMS + nouveau omission)"
dracut --regenerate-all --force

# ---------------------------------------------------------------------------
# Niri GPU context
# ---------------------------------------------------------------------------

TARGET_USER="${USERNAME:-${SUDO_USER:-}}"
[[ -n "$TARGET_USER" && "$TARGET_USER" != root ]] ||
    die "Run via sudo as the target desktop user or set USERNAME explicitly."
id "$TARGET_USER" >/dev/null 2>&1 || die "No such user: $TARGET_USER"
USER_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
TARGET_GROUP="$(id -gn "$TARGET_USER")"
[[ -d "$USER_HOME" ]] || die "Home directory not found: $USER_HOME"
[[ ! -L "$USER_HOME" && ! -L "$USER_HOME/.config" ]] ||
    die "Refusing to write through a symlinked user home or .config directory."

GPU_CONFIG_DIR="$USER_HOME/.config/niri-machine"
GPU_CONFIG="$GPU_CONFIG_DIR/gpu-mode.kdl"
[[ ! -L "$GPU_CONFIG_DIR" && ! -L "$GPU_CONFIG" ]] ||
    die "Refusing to write the machine GPU profile through a symlink."
install -d -m 0755 -o "$TARGET_USER" -g "$TARGET_GROUP" "$USER_HOME/.config"
install -d -m 0700 -o "$TARGET_USER" -g "$TARGET_GROUP" "$GPU_CONFIG_DIR"

NVIDIA_RENDER_NODE="/dev/dri/by-path/pci-${NVIDIA_PCI_DEVICE}-render"
if [[ "$GPU_CONTEXT" == hybrid-host ]]; then
    INTEL_RENDER_NODE="/dev/dri/by-path/pci-${INTEL_PCI_DEVICE}-render"
    cat > "$GPU_CONFIG" <<EOF
debug {
    // Niri always renders on Intel on the physical hybrid host.
    render-drm-device "$INTEL_RENDER_NODE"
    ignore-drm-device "$NVIDIA_RENDER_NODE"
}
EOF
    log "Niri context: Intel host; NVIDIA remains available for PRIME or VFIO"
else
    cat > "$GPU_CONFIG" <<EOF
debug {
    // The passthrough guest renders directly on its NVIDIA GPU.
    render-drm-device "$NVIDIA_RENDER_NODE"
}
EOF
    log "Niri context: VFIO guest rendering on NVIDIA"
fi
chown "$TARGET_USER:$TARGET_GROUP" "$GPU_CONFIG_DIR" "$GPU_CONFIG"

if [[ -x /usr/local/bin/prepare-niri-config && -x "$(command -v niri 2>/dev/null || true)" ]]; then
    log "Validating the effective Niri config with the new GPU policy"
    EFFECTIVE_NIRI_CONFIG="$({
        runuser -u "$TARGET_USER" -- \
            env \
                HOME="$USER_HOME" \
                XDG_CONFIG_HOME="$USER_HOME/.config" \
                XDG_CACHE_HOME="$USER_HOME/.cache" \
                /usr/local/bin/prepare-niri-config
    } 2>&1)" || die "$EFFECTIVE_NIRI_CONFIG"

    runuser -u "$TARGET_USER" -- \
        env HOME="$USER_HOME" \
        niri validate -c "$EFFECTIVE_NIRI_CONFIG" ||
        die "Niri rejected the effective GPU configuration."
else
    warn "Desktop layer is not installed yet; Niri GPU policy could not be validated."
fi

# ---------------------------------------------------------------------------
# Snapshot after changes
# ---------------------------------------------------------------------------

if command -v system-snapshot >/dev/null 2>&1; then
    log "Creating paired / + /var snapshot after NVIDIA installation"
    system-snapshot "nvidia-driver-installed"
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

printf '\n'
printf '====================================================================\n'
printf ' NVIDIA INSTALLATION COMPLETE\n'
printf '====================================================================\n\n'

printf 'Driver:        %s\n' "$(modinfo -F version nvidia 2>/dev/null || echo 'unknown')"
printf 'Module:        DKMS (%s)\n' "$(dkms status 2>/dev/null | head -n1 || echo 'see dkms status')"
printf 'Signed:        %s\n' "$([[ "$SB_SIGNING" == yes ]] && { modinfo -F signer nvidia 2>/dev/null || echo 'yes'; } || echo 'no (keys missing)')"
printf 'Modeset:       nvidia-drm modeset=1 fbdev=1\n'
printf 'Offload:       prime-run <command>\n'
printf 'GPU context:   %s\n' "$GPU_CONTEXT"
printf 'Compositor:    %s\n' "$([[ "$GPU_CONTEXT" == vfio-guest ]] && echo 'NVIDIA GPU (guest)' || echo 'Intel GPU (host)')"
printf 'Power:         RTD3 %s; TLP NVIDIA exclusion %s\n\n' \
    "$([[ "$NVIDIA_RTD3" == 1 ]] && echo enabled || echo disabled)" \
    "$([[ "$TLP_NVIDIA_EXCLUDED" == yes ]] && echo enabled || echo unavailable)"

printf 'REBOOT REQUIRED before the driver is active.\n\n'

printf 'After reboot:\n'
printf '  Verify driver:      nvidia-smi\n'
printf '  Verify modeset:     cat /sys/module/nvidia_drm/parameters/modeset\n'
printf '  Run app on dGPU:    prime-run glxinfo | grep "OpenGL renderer"\n'
printf '  Module signature:   modinfo -F signer nvidia\n'
printf '  RTD3 status:        cat /sys/bus/pci/devices/%s/power/runtime_status\n\n' "$NVIDIA_PCI_DEVICE"

printf 'Notes:\n'
printf '  - On the hybrid host, Niri stays on Intel and PRIME uses NVIDIA.\n'
printf '  - Inside a VFIO guest, Niri renders on the passed-through NVIDIA GPU.\n'
printf '  - DKMS signs each module during driver and kernel updates.\n'
printf '  - Suspend/resume hooks for the driver ship in the nvidia package.\n'
if [[ "$INSTALL_NVIDIA_VAAPI" == 1 ]]; then
    printf '  - nvidia-vaapi-driver: export LIBVA_DRIVER_NAME=nvidia and\n'
    printf '    NVD_BACKEND=direct for applications that use VA-API.\n'
fi
