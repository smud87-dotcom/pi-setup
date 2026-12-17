#!/usr/bin/env bash
#
# wave-pi-setup.sh
# Unattended setup of Hanwha WAVE Server on a Raspberry Pi 5 with an
# X1001 NVMe board and an X-FAN40 PWM fan.
#
# Usage (once, on a fresh Raspberry Pi OS 64-bit image):
#     sudo bash wave-pi-setup.sh
#
# The Pi reboots twice by itself. After the first reboot the script carries
# on automatically; nothing needs to be typed. Progress is written to
#     /var/log/wave-pi-setup.log
#
# Phase 1: update the OS, enable PCIe, set the bootloader options, reboot
# Phase 2: prepare and mount the NVMe, install WAVE, install the fan
#          service, reboot
#
# Running it again after it has finished does nothing.

set -euo pipefail

# ----------------------------------------------------------------------------
# Settings - change these here, or pass them on the command line, e.g.
#     sudo WIPE_NVME=1 bash wave-pi-setup.sh
# ----------------------------------------------------------------------------

# WAVE Server package to install.
WAVE_DEB_URL="${WAVE_DEB_URL:-https://updates.wavevms.com/hanwha/42921/arm/wave-server-6.1.2.42921-linux_arm64.deb}"

# NVMe drive and where it is mounted.
NVME_DISK="${NVME_DISK:-/dev/nvme0n1}"
MOUNT_POINT="${MOUNT_POINT:-/media/wave}"

# 0 = only format the NVMe if it is blank (safe default).
# 1 = erase whatever is on the NVMe and format it.
WIPE_NVME="${WIPE_NVME:-0}"

# Bootloader (EEPROM) options.
PSU_MAX_CURRENT="${PSU_MAX_CURRENT:-5000}"     # empty string = leave unset
POWER_OFF_ON_HALT="${POWER_OFF_ON_HALT:-1}"

# X-FAN40 controller.
FAN_REPO="${FAN_REPO:-https://github.com/suptronics/x-fan40.git}"
FAN_DIR="${FAN_DIR:-/opt/x-fan40}"

# 1 = reboot when everything is finished.
FINAL_REBOOT="${FINAL_REBOOT:-1}"

# ----------------------------------------------------------------------------
# Internals
# ----------------------------------------------------------------------------

STATE_DIR=/var/lib/wave-pi-setup
SETTINGS_FILE="$STATE_DIR/settings.env"
INSTALLED_COPY=/usr/local/sbin/wave-pi-setup.sh
RESUME_UNIT=/etc/systemd/system/wave-pi-setup-resume.service
LOG_FILE=/var/log/wave-pi-setup.log
CONFIG_TXT=/boot/firmware/config.txt

export DEBIAN_FRONTEND=noninteractive
APT_OPTS=(-y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

log()  { echo "[$(date '+%F %T')] $*"; }
fail() { log "ERROR: $*"; exit 1; }

if [[ $EUID -ne 0 ]]; then
    echo "Run this as root: sudo bash $0" >&2
    exit 1
fi

mkdir -p "$STATE_DIR"

# After the first reboot, reuse the settings chosen on the first run.
if [[ -f "$SETTINGS_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$SETTINGS_FILE"
fi

exec > >(tee -a "$LOG_FILE") 2>&1
trap 'log "ERROR: stopped at line $LINENO. Fix the cause and run the script again: sudo bash $INSTALLED_COPY"' ERR

wait_for_network() {
    local host=$1 tries=60
    log "Waiting for network ($host)"
    until getent hosts "$host" >/dev/null 2>&1; do
        tries=$((tries - 1))
        [[ $tries -gt 0 ]] || fail "No network after 5 minutes (could not resolve $host)"
        sleep 5
    done
}

# Set KEY=VALUE in a file, replacing an existing line or adding a new one.
set_kv() {
    local file=$1 key=$2 value=$3
    if grep -q "^${key}=" "$file"; then
        sed -i "s|^${key}=.*|${key}=${value}|" "$file"
    else
        echo "${key}=${value}" >> "$file"
    fi
}

# ----------------------------------------------------------------------------
# Phase 1 - OS update, PCIe, bootloader, reboot
# ----------------------------------------------------------------------------
phase1() {
    log "===== Phase 1: OS update, PCIe and bootloader ====="

    # Remember the settings and keep a copy of this script for after the reboot.
    {
        printf 'WAVE_DEB_URL=%q\n'      "$WAVE_DEB_URL"
        printf 'NVME_DISK=%q\n'         "$NVME_DISK"
        printf 'MOUNT_POINT=%q\n'       "$MOUNT_POINT"
        printf 'WIPE_NVME=%q\n'         "$WIPE_NVME"
        printf 'PSU_MAX_CURRENT=%q\n'   "$PSU_MAX_CURRENT"
        printf 'POWER_OFF_ON_HALT=%q\n' "$POWER_OFF_ON_HALT"
        printf 'FAN_REPO=%q\n'          "$FAN_REPO"
        printf 'FAN_DIR=%q\n'           "$FAN_DIR"
        printf 'FINAL_REBOOT=%q\n'      "$FINAL_REBOOT"
    } > "$SETTINGS_FILE"

    if [[ "$(readlink -f "$0")" != "$INSTALLED_COPY" ]]; then
        install -m 0755 "$0" "$INSTALLED_COPY"
    fi

    wait_for_network deb.debian.org
    log "Updating the OS"
    apt-get update
    apt-get "${APT_OPTS[@]}" full-upgrade
    apt-get "${APT_OPTS[@]}" install git wget parted python3-gpiozero python3-lgpio

    log "Enabling PCIe in $CONFIG_TXT"
    [[ -f "$CONFIG_TXT" ]] || fail "$CONFIG_TXT not found - is this Raspberry Pi OS (Bookworm or later)?"
    if ! grep -Eq '^\s*dtparam=pciex1\s*$' "$CONFIG_TXT"; then
        printf '\n[all]\ndtparam=pciex1\n' >> "$CONFIG_TXT"
    fi

    log "Setting bootloader options"
    local current new
    current=$(mktemp) new=$(mktemp)
    rpi-eeprom-config > "$current"
    cp "$current" "$new"
    [[ -n "$PSU_MAX_CURRENT" ]]   && set_kv "$new" PSU_MAX_CURRENT   "$PSU_MAX_CURRENT"
    [[ -n "$POWER_OFF_ON_HALT" ]] && set_kv "$new" POWER_OFF_ON_HALT "$POWER_OFF_ON_HALT"
    if cmp -s "$current" "$new"; then
        log "Bootloader options already set"
    else
        rpi-eeprom-config --apply "$new"
    fi
    rm -f "$current" "$new"

    log "Installing the resume-after-reboot service"
    cat > "$RESUME_UNIT" <<EOF
[Unit]
Description=WAVE Pi setup - continue after reboot
After=network-online.target
Wants=network-online.target
ConditionPathExists=!$STATE_DIR/done

[Service]
Type=oneshot
ExecStart=/usr/bin/env bash $INSTALLED_COPY
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable wave-pi-setup-resume.service

    touch "$STATE_DIR/phase1.done"
    log "Phase 1 finished - rebooting. Setup continues by itself after the reboot."
    sleep 3
    systemctl reboot
    exit 0
}

# ----------------------------------------------------------------------------
# Phase 2 - NVMe, WAVE, fan
# ----------------------------------------------------------------------------
setup_nvme() {
    log "--- NVMe storage ---"
    local part="${NVME_DISK}p1" tries=30

    until [[ -b "$NVME_DISK" ]]; do
        tries=$((tries - 1))
        [[ $tries -gt 0 ]] || fail "$NVME_DISK not found. Check the X1001 ribbon cable and that the SSD is seated."
        sleep 2
    done

    # Never touch the drive the system is running from.
    local root_src
    root_src=$(findmnt -n -o SOURCE /)
    [[ "$root_src" != ${NVME_DISK}* ]] || fail "The OS is running from $NVME_DISK - refusing to format it."

    if findmnt -n "$MOUNT_POINT" >/dev/null; then
        log "$MOUNT_POINT is already mounted - leaving the NVMe alone"
        return
    fi

    local has_data=0
    if [[ -n "$(lsblk -n -o FSTYPE "$NVME_DISK" | tr -d '[:space:]')" ]] || \
       [[ "$(lsblk -n -o NAME "$NVME_DISK" | wc -l)" -gt 1 ]]; then
        has_data=1
    fi

    if [[ $has_data -eq 1 && "$WIPE_NVME" != "1" ]]; then
        if [[ "$(lsblk -n -o FSTYPE "$part" 2>/dev/null | tr -d '[:space:]')" == "ext4" ]]; then
            log "$part already has an ext4 filesystem - using it as it is (not formatting)"
        else
            lsblk "$NVME_DISK"
            fail "$NVME_DISK is not blank. To erase it, run: sudo WIPE_NVME=1 bash $INSTALLED_COPY"
        fi
    else
        log "Partitioning and formatting $NVME_DISK"
        wipefs -a "$NVME_DISK"
        parted -s "$NVME_DISK" mklabel gpt mkpart primary ext4 0% 100%
        partprobe "$NVME_DISK" || true
        udevadm settle
        [[ -b "$part" ]] || fail "$part did not appear after partitioning"
        mkfs.ext4 -F -L wave "$part"
        udevadm settle
    fi

    local uuid
    uuid=$(blkid -s UUID -o value "$part")
    [[ -n "$uuid" ]] || fail "Could not read the UUID of $part"

    mkdir -p "$MOUNT_POINT"
    if ! grep -Eq "^[^#]\S*\s+${MOUNT_POINT}\s" /etc/fstab; then
        echo "UUID=$uuid $MOUNT_POINT ext4 defaults,nofail 0 2" >> /etc/fstab
    fi
    systemctl daemon-reload
    mount "$MOUNT_POINT"
    findmnt -n "$MOUNT_POINT" >/dev/null || fail "$MOUNT_POINT did not mount"
    log "NVMe mounted: $(df -h --output=size,avail "$MOUNT_POINT" | tail -1)"
}

install_wave() {
    log "--- WAVE Server ---"
    local deb="/tmp/${WAVE_DEB_URL##*/}"
    wait_for_network "$(echo "$WAVE_DEB_URL" | awk -F/ '{print $3}')"

    log "Downloading $WAVE_DEB_URL"
    wget --tries=5 --waitretry=10 -nv -O "$deb" "$WAVE_DEB_URL"

    local pkg ver
    pkg=$(dpkg-deb -f "$deb" Package)
    ver=$(dpkg-deb -f "$deb" Version)
    if [[ "$(dpkg-query -W -f='${Version}' "$pkg" 2>/dev/null || true)" == "$ver" ]]; then
        log "$pkg $ver is already installed"
    else
        log "Installing $pkg $ver"
        apt-get "${APT_OPTS[@]}" install "$deb"
    fi
    rm -f "$deb"
}

install_fan() {
    log "--- X-FAN40 controller ---"
    wait_for_network github.com
    if [[ -d "$FAN_DIR/.git" ]]; then
        git -C "$FAN_DIR" pull --ff-only || log "Could not update $FAN_DIR - keeping the existing copy"
    else
        git clone "$FAN_REPO" "$FAN_DIR"
    fi
    [[ -f "$FAN_DIR/fan_controller.py" ]] || fail "fan_controller.py not found in $FAN_DIR"

    cat > /etc/systemd/system/fan-controller.service <<EOF
[Unit]
Description=Fan Controller

[Service]
Type=simple
User=root
ExecStart=/usr/bin/python3 $FAN_DIR/fan_controller.py
WorkingDirectory=$FAN_DIR
Restart=always
RestartSec=5
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable fan-controller.service
    systemctl restart fan-controller.service
    sleep 5
    systemctl is-active --quiet fan-controller.service \
        || fail "fan-controller.service did not stay running. See: journalctl -u fan-controller.service"
    log "Fan controller is running"
}

phase2() {
    log "===== Phase 2: NVMe, WAVE and fan ====="
    setup_nvme
    install_wave
    install_fan

    systemctl disable wave-pi-setup-resume.service >/dev/null 2>&1 || true
    rm -f "$RESUME_UNIT"
    systemctl daemon-reload
    touch "$STATE_DIR/done"

    log "===== Setup complete ====="
    log "Storage : $MOUNT_POINT"
    log "Fan     : systemctl status fan-controller.service"
    log "WAVE    : connect with the WAVE client to https://$(hostname -I | awk '{print $1}'):7001"
    log "Then check Server Settings > Storage Management uses $MOUNT_POINT"

    if [[ "$FINAL_REBOOT" == "1" ]]; then
        log "Rebooting one last time."
        sleep 3
        systemctl reboot
    fi
}

# ----------------------------------------------------------------------------

if [[ -f "$STATE_DIR/done" ]]; then
    log "Setup has already finished on this Pi - nothing to do."
    log "To run it again from scratch: sudo rm -rf $STATE_DIR"
    exit 0
elif [[ -f "$STATE_DIR/phase1.done" ]]; then
    phase2
else
    phase1
fi
