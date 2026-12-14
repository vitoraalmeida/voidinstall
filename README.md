# voidinstall — Secure Void Linux installation pipeline

Scripted Void Linux installation for one specific machine (Lenovo ThinkPad P15
Gen 1, x86_64 glibc, UEFI). Three layers, run in order from a Void live USB:

| # | Script | Layer | Where it runs |
|---|--------|-------|---------------|
| 1 | `install-void-secure-btrfs.sh` | Disk, LUKS, Btrfs, Secure Boot keys, base system, user | Void **live ISO** |
| 2 | `install-niri-noctalia-secure.sh` | Desktop: Niri + Noctalia v5, audio, power, **dotfiles** | Installed system (TTY, via `sudo`) |
| 3 | `install-nvidia-secure.sh` | NVIDIA dGPU driver (DKMS + Secure Boot signing) | Installed system (TTY, via `sudo`) |

The end state is the session defined by the
[dotfiles](https://github.com/vitoraalmeida/dotfiles) repository: Niri +
Noctalia with the personal Stow-managed configs applied on top.

**Is the installed system usable normally?**

- After **layer 1**: no — it is a bootable, encrypted, TTY-only base.
- After **layer 2**: **yes** — full daily desktop (browser, audio, Wi-Fi,
  Bluetooth, power management, lock screen). The system is complete for normal
  use even if you never run layer 3.
- Layer 3 only adds the NVIDIA dGPU (gaming, CUDA, PRIME offload).

Secure Boot is **optional** and can be enabled at any point **after** the
system is installed and validated — enabling it later never touches your data.
See [Enabling Secure Boot](#enabling-secure-boot) for the exact moment and
steps.

---

## Requirements

- ThinkPad P15 Gen 1 (or similar hybrid Intel+NVIDIA laptop), 16 GiB+ disk
- A USB stick with the official **Void Linux x86_64 glibc** live ISO
- Internet access (Wi-Fi or Ethernet) **on the live ISO** — the installer
  downloads every package
- ~1 h and the passwords listed below

## Execution order

```
Void live ISO (UEFI mode)  ←  Wi-Fi: `nmtui` first, then run the installer
  └── 1. install-void-secure-btrfs.sh      ERASES the target disk
         └── reboot → TTY login (br-abnt2)
                └── 2. install-niri-noctalia-secure.sh
                       └── reboot → TTY login → `start-niri`   ← usable desktop
                             └── 3. install-nvidia-secure.sh   (optional, dGPU)
                                   └── reboot → done
                                   └── (later, once everything is validated)
                                         → enable Secure Boot (see below)
```

---

## Phase 1 — Base system (`install-void-secure-btrfs.sh`)

Boot the official Void x86_64 glibc live ISO **in UEFI mode** (SeaBIOS/legacy
boot is rejected), connect to Wi-Fi (`nmtui`), then run:

```sh
DISK=/dev/nvme0n1 \
USERNAME=<your-user> \
TARGET_HOSTNAME=<your-host> \
TIMEZONE=America/Bahia \
./install-void-secure-btrfs.sh
```

| Variable | Default | Notes |
|---|---|---|
| `DISK` | `/dev/nvme0n1` | **Whole disk is erased** — double-check |
| `USERNAME` | *(required)* | Admin user, added to `wheel` |
| `TARGET_HOSTNAME` | `void` | Validated per RFC label rules |
| `TIMEZONE` | `America/Bahia` | Must exist in `/usr/share/zoneinfo` |
| `SWAP_GB` | RAM rounded up | Encrypted swap for hibernation |
| `LUKS_PASSPHRASE`, `ROOT_PASSWORD`, `USER_PASSWORD` | *(asked interactively)* | Only used together with `ASSUME_ERASE=yes` |

Prompts, in order: LUKS passphrase (twice), then a typed confirmation
(`ERASE <disk>`), then — after packages are installed — the **root password**
and the **user password**.

What it installs:

- GPT: 1 GiB plaintext ESP + LUKS1 covering the rest of the disk
- Btrfs subvolumes `@ /`, `@home`, `@var`, `@snapshots`, `@var_snapshots`, `@swap`
- Encrypted `/boot`, signed standalone GRUB EFI, custom Secure Boot
  PK/KEK/db keys **generated** here (activation comes later, see below)
- Encrypted swapfile + hibernation (`resume`/`resume_offset`)
- Snapper: paired `/` + `/var` snapshots, hourly timeline, `xbps-snapshot-update` wrapper
- NetworkManager, cronie, br-abnt2 keyboard (incl. ThinkPad `/` key fix), vim/git/rsync

A fully non-interactive variant exists: `ASSUME_ERASE=yes` plus all three
password variables (see the script header). Passphrases are staged in root-only
tmpfs files and destroyed immediately after use.

### First boot checklist (keep Secure Boot disabled here)

1. Log in on the TTY, confirm LUKS passphrase opens the disk
2. `sv status dbus NetworkManager` — services up
3. Wi-Fi: `nmtui` (this is the **installed** system's network now)
4. `swapon --show` and `sudo snapper --no-dbus -c root list` — swap + snapshots
5. Back up `/root/secureboot-keys` to **encrypted offline media** — without
   `db.key` no new kernel/module can ever be signed again

---

## Phase 2 — Desktop (`install-niri-noctalia-secure.sh`)

Still on the TTY (as your user, via `sudo`):

```sh
sudo USERNAME=<your-user> ./install-niri-noctalia-secure.sh
```

| Variable | Default |
|---|---|
| `INSTALL_BRAVE`, `INSTALL_IOSEVKA_NERD_FONT`, `INSTALL_ADW_GTK3`, `INSTALL_NWG_LOOK` | `1` |
| `GPU_CONTEXT` | `auto` → `hybrid-host` on bare metal with Intel, `vfio-guest` in a VM with NVIDIA passthrough, `generic` (no pin) for emulated graphics |
| `APPLY_DOTFILES` | `1` — clones `~/dotfiles` if missing and applies Stow |
| `DOTFILES_DIR` / `DOTFILES_REPO` | `~/dotfiles` / upstream dotfiles URL |

What it does, in order:

1. Pre-install paired snapshot; system update with the community repo
   temporarily disabled
2. Installs Niri, Noctalia v5, PipeWire/WirePlumber, portals, elogind, TLP,
   Intel/Mesa, gnome-keyring PAM, Polkit agent, `nwg-look` (official XBPS)
3. Iosevka Nerd Font + matching fontconfig (skipped if dotfiles manage it)
4. Dotfiles integration: root packages from `packages/xbps-roots.txt`
   (NVIDIA, 32-bit, gaming and virtualization packages are filtered out —
   they belong to layer 3 or stay outside this pipeline), Flatpak apps,
   wallpapers
5. Machine-local GPU policy at `~/.config/niri-machine/gpu-mode.kdl`
   (never touches the Stow repository); session helpers and the
   `gpu-mode` switcher in `/usr/local/bin`; Niri config generated only
   when no dotfiles config is active
6. **Runs the dotfiles `install.sh` under `dbus-run-session`** — personal
   Stow configs win over anything generated. When the dotfiles manage GTK
   and Alacritty through Stow, the session helper skips
   `noctalia msg templates-apply` so it never writes through the symlinks
   into the dotfiles repository
7. Validates the effective Niri + Noctalia configs, final paired snapshot

Then:

```sh
reboot
# TTY login →
start-niri
```

**From this point the system is ready for normal daily use.** Re-running the
script is safe (configs managed by the dotfiles are preserved).

---

## Phase 3 — NVIDIA (`install-nvidia-secure.sh`, optional)

Still on the TTY:

```sh
sudo USERNAME=<your-user> ./install-nvidia-secure.sh
```

- NVIDIA driver via DKMS from the nonfree repo, signed with the Secure Boot
  `db` key when keys are available, nouveau blacklisted, `nvidia-drm
  modeset=1 fbdev=1`, RTD3 runtime power management coordinated with TLP
- `GPU_CONTEXT`: `hybrid-host` (default on bare metal) pins Niri to the Intel
  GPU — dGPU apps use `prime-run <command>`; `vfio-guest` pins Niri to a
  passed-through NVIDIA GPU (VM use)
- With Secure Boot **enabled** and keys missing or signatures wrong: fatal
  abort. With SB **disabled** (the current state): proceeds with a warning
- `reboot` required; then verify `nvidia-smi` and
  `prime-run glxinfo | grep OpenGL`

GPU policy lives outside the dotfiles (`~/.config/niri-machine/gpu-mode.kdl`);
neither installer rewrites the Stow repository.

---

## Switching the GPU between host and VFIO VM

New installations ship `/usr/local/bin/gpu-mode` — the switcher for going
back and forth between "NVIDIA on the host (HDMI)" and "NVIDIA inside the
VFIO VM" on the same boot cycle:

```sh
gpu-mode vfio     # Niri moves to Intel; the NVIDIA GPU is freed for the VM
                  # → restart the session (niri msg action quit, then start-niri)
                  # → virsh -c qemu:///system start <vm>

gpu-mode hdmi     # Niri pins to the NVIDIA GPU (monitor on its HDMI output)
                  # → restart the session

gpu-mode status   # driver, VM state, HDMI status, NVIDIA users, boot safety
```

Behavior:

- Both modes only rewrite `~/.config/niri-machine/gpu-mode.kdl`; dotfiles and
  generated configs are untouched, and `start-niri` validates the effective
  config before launching
- Entering the VFIO workflow marks the boot (`boot_id` tracking): returning to
  `hdmi` **in the same boot** is refused because the GPU's DRM/KMS state after
  VFIO is unreliable — **reboot before using HDMI host mode**
- Before starting the VM, the switcher verifies nothing (Niri included) still
  holds the NVIDIA GPU; libvirt then binds both PCI functions to `vfio-pci`
  through the managed hostdevs

> The dotfiles no longer ship `~/.local/bin/gpu-mode`; the switcher in
> `/usr/local/bin` is authoritative. The installer still warns if an old
> checkout reintroduces it, since `~/.local/bin` comes first in `PATH` and
> would shadow the pipeline version.

---

## Enabling Secure Boot

**When in the cycle:** after the **complete** installation is validated —
that is, layer 1 boots, layer 2 desktop works, (if used) layer 3 works after
its reboot, **and** one full `sudo xbps-snapshot-update` + reboot cycle
succeeded. That proves the whole signing chain (kernel hook, GRUB rebuild,
DKMS) produces valid artifacts. Enabling earlier is possible but pointless if
a later layer would fail — Secure Boot is only a switch flipped at the end;
enabling it later never touches data.

### 1. Pre-flight — verify every boot artifact is already signed

```sh
sudo sbverify --cert /root/secureboot-keys/db.crt /boot/efi/EFI/Void/grubx64.efi
for k in /boot/vmlinuz-*; do sudo sbverify --cert /root/secureboot-keys/db.crt "$k"; done
for m in nvidia nvidia_uvm nvidia_modeset nvidia_drm; do
  echo "$m: $(modinfo -F signer "$m" 2>/dev/null || echo absent)"
done
```

Everything must verify (kernels/GRUB against `db.crt`; NVIDIA modules signed
by the `db` CN). If anything fails, fix it (e.g. `sudo secureboot-refresh-grub`,
`xbps-reconfigure -f <kernel-package>`) **before** continuing.

### 2. Back up the private keys

`/root/secureboot-keys` → encrypted offline media (LUKS USB, or `7z -p`).
Without `db.key`, no future kernel or module can be signed.

```sh
sudo system-snapshot "before secure boot enrollment"
```

### 3. Enrollment USB

Copy only the public certificates to a FAT32 stick:

```sh
sudo cp /boot/efi/EFI/keys/{PK,KEK,db}.cer /run/media/<user>/<stick>/
```

### 4. ThinkPad Setup (F1 during boot)

1. `Security → Password → Supervisor Password` — set it; it protects the
   Secure Boot settings and boot order
2. `Security → Secure Boot → Secure Boot Mode → Custom`
3. In the Custom submenu: **`Reset to Setup Mode`** (clears factory keys)
4. Enroll in this order, each via `Enroll` → select the file on the stick:
   1. `db.cer`
   2. `KEK.cer`
   3. `PK.cer` — **last**: writing the PK ends Setup Mode
5. `Secure Boot → Enabled` → **F10** save & reboot

(If your firmware offers signed `.auth` updates instead, the order inverts:
`PK.auth` → `KEK.auth` → `db.auth` — each one verifies against the key
enrolled before it.)

### 5. Verify and regression-test

```sh
od -An -t u1 -j4 -N1 /sys/firmware/efi/efivars/SecureBoot-*   # expect 1
sudo dmesg | grep -i 'secure boot'
sudo xbps-snapshot-update && sudo reboot   # must come back up with SB active
```

### Recovery

If the machine does not boot: **F1 → Secure Boot → Disabled → F10**. The
system returns exactly as before — LUKS, data and snapshots are unaffected.
Diagnose with the pre-flight `sbverify` commands; it is almost always an
unsigned kernel or GRUB.

---

## System snapshots and rollback

```sh
sudo snapper --no-dbus -c root list      # list snapshots
sudo system-snapshot "before change"     # manual paired / + /var snapshot
sudo xbps-snapshot-update                # snapshot → update → re-sign GRUB → snapshot
```

`/` and `/var` are always snapshotted together (XBPS database lives in
`/var/db/xbps`). `/home` is intentionally independent — the dotfiles are its
backup strategy (git).

## Dotfiles maintenance loop

Once the machine is up, day-to-day changes happen in `~/dotfiles`:

```sh
# edit configs live (~/.config/... are Stow symlinks into the repo), then:
~/dotfiles/update.sh                     # live state → repo (packages, dconf, noctalia state)
git -C ~/dotfiles add -A && git -C ~/dotfiles commit -m "..." && git -C ~/dotfiles push
```

To roll the machine back to a previous state: `git reset --hard <hash>` in
`~/dotfiles` (or `git checkout <hash> -- <path>`), then re-run
`~/dotfiles/install.sh` to reapply, then `sudo xbps-install` as needed for
package-list changes.

GPU policy is machine-specific and lives outside the dotfiles in
`~/.config/niri-machine/gpu-mode.kdl`; the effective Niri config is rebuilt
and validated by `start-niri` on every session.

## Appendix — VM / VFIO guest (advanced)

The same pipeline installs a QEMU/KVM guest: base with UEFI (OVMF) firmware
and `DISK=/dev/vda`, then the desktop with `GPU_CONTEXT=vfio-guest`, then the
NVIDIA layer. The guest expects **both** GPU functions (VGA + HDMI audio) as
VFIO hostdevs, USB hostdevs matched by vendor/product, and no emulated audio
backend tied to a host session. Inside a guest, RTD3 is auto-disabled. On a
VM with emulated graphics only, `GPU_CONTEXT=generic` skips the render pin.
