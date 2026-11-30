#!/usr/bin/env bash
# Hot-switch an NVIDIA laptop dGPU between the host nvidia driver and vfio-pci.
#
# Designed for muxless Optimus laptops where the iGPU drives the display and the
# dGPU has no display outputs. No initramfs rebuild, no kernel cmdline changes,
# and no reboot are required.
#
# Usage:
#   sudo ./gpu-hotswitch.sh status [--wake]
#   sudo ./gpu-hotswitch.sh to-vfio
#   sudo ./gpu-hotswitch.sh to-vfio --vm win11
#   sudo ./gpu-hotswitch.sh to-host
#   sudo ./gpu-hotswitch.sh power-off [--remove]
#   sudo ./gpu-hotswitch.sh power-on          (alias of to-host)
#
# Options:
#   --vm NAME        Start this libvirt domain after binding vfio-pci
#   --no-unload      Do not try to unload nvidia modules during to-vfio
#   --kill-holders   Terminate processes still using the dGPU (TERM, then KILL)
#   --remove         power-off: remove the GPU from the PCI bus (deepest power saving)
#   --wake           status: allow nvidia-smi (this powers the GPU back on)
#   --force          Allow a non-isolated IOMMU group (not recommended)
#   --dry-run        Print what would be done
#   -q, --quiet      Log only (for libvirt hooks)
#
# Environment:
#   GPU_PCI=0000:01:00.0   Override GPU detection
#   GPU_USER=alice         Desktop user whose user services should be stopped
#   EXTRA_SERVICES="..."   Extra system services that hold the GPU (default: penguin-burnerd)
#
# Safety:
#   - The GPU is only touched after checking QEMU, open device fds and IOMMU isolation.
#   - status never calls nvidia-smi by default, so it does not wake a D3cold GPU.

set -Eeuo pipefail

detect_nvidia_gpu() {
    # Use sysfs only. Reading PCI config space via lspci can wake a D3cold GPU.
    local d class vendor
    for d in /sys/bus/pci/devices/*; do
        [ -r "$d/class" ] || continue
        class="$(cat "$d/class" 2>/dev/null || true)"
        case "$class" in
            0x030000|0x030200) ;;
            *) continue ;;
        esac
        vendor="$(cat "$d/vendor" 2>/dev/null || true)"
        [ "$vendor" = "0x10de" ] || continue
        basename "$d"
        return 0
    done
    return 1
}

detect_desktop_user() {
    stat -c %U /run/user/*/bus 2>/dev/null | head -n 1
}

GPU_PCI="${GPU_PCI:-$(detect_nvidia_gpu || true)}"
if [ -z "$GPU_PCI" ]; then
    case "${1:-}" in
        -h|--help)
            exec awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"
            ;;
    esac
    echo "No NVIDIA display/3D controller found. Set GPU_PCI=0000:xx:xx.x explicitly." >&2
    exit 1
fi

SYS="/sys/bus/pci/devices/${GPU_PCI}"
LOG_FILE="${LOG_FILE:-/var/log/gpu-hotswitch.log}"
TARGET_USER="${GPU_USER:-${SUDO_USER:-$(detect_desktop_user)}}"
STATE_DIR="/run/gpu-hotswitch"

EXTRA_SERVICES="${EXTRA_SERVICES:-penguin-burnerd}"
read -r -a EXTRA_SERVICE_LIST <<< "${EXTRA_SERVICES:-}"
SERVICE_LIST=("${EXTRA_SERVICE_LIST[@]}" nvidia-powerd nvidia-persistenced)

QUIET=0
DRY_RUN=0
FORCE=0
UNLOAD_MODULES=1
KILL_HOLDERS=0
REMOVE_DEVICE=0
WAKE=0
START_VM=""
ACTION=""

usage() {
    awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"
}

log() {
    local ts
    ts="$(date '+%F %T')"
    if [ "$QUIET" -eq 1 ]; then
        printf '[%s] %s\n' "$ts" "$*" >>"$LOG_FILE" 2>/dev/null || true
    else
        printf '[%s] %s\n' "$ts" "$*" | tee -a "$LOG_FILE" >&2
    fi
}

warn() { log "WARNING: $*"; }
die()  { log "ERROR: $*"; exit 1; }

run() {
    if [ "$DRY_RUN" -eq 1 ]; then
        log "[dry-run] $*"
    else
        "$@"
    fi
}

need_root() {
    [ "$(id -u)" -eq 0 ] || die "Run with sudo: sudo $0 $ACTION"
}

as_user() {
    local uid
    [ -n "$TARGET_USER" ] || return 1
    uid="$(id -u "$TARGET_USER" 2>/dev/null)" || return 1
    if [ "$(id -u)" -eq 0 ]; then
        runuser -u "$TARGET_USER" -- \
            env XDG_RUNTIME_DIR="/run/user/$uid" \
                DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
            "$@"
    else
        env XDG_RUNTIME_DIR="/run/user/$uid" \
            DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
            "$@"
    fi
}

driver_name() {
    local d
    # An unbound PCI device has no driver symlink at all.
    if [ ! -e "$SYS/driver" ]; then
        echo "none"
        return 0
    fi
    d="$(readlink -f "$SYS/driver" 2>/dev/null || true)"
    if [ -n "$d" ]; then basename "$d"; else echo "none"; fi
}

iommu_group() {
    basename "$(readlink -f "$SYS/iommu_group" 2>/dev/null)"
}

check_iommu() {
    [ -e "$SYS/iommu_group" ] || \
        die "No IOMMU group for $GPU_PCI. Enable VT-d/IOMMU in firmware and intel_iommu=on/amd_iommu=on."
    local g
    g="$(iommu_group)"
    local -a devs=()
    mapfile -t devs < <(ls "$SYS/iommu_group/devices" 2>/dev/null)
    [ "${#devs[@]}" -ge 1 ] || die "Cannot read devices in IOMMU group $g"
    if [ "${#devs[@]}" -ne 1 ]; then
        warn "IOMMU group $g also contains: ${devs[*]}"
        [ "$FORCE" -eq 1 ] || \
            die "IOMMU group is not isolated. Passing it through may be unsafe; use --force only if you know why."
    fi
    printf '%s\n' "$g"
}

is_gpu_node() {
    local node="$1" base
    case "$node" in
        /dev/nvidia*) return 0 ;;
        /dev/dri/card*|/dev/dri/renderD*)
            base="${node##*/}"
            [ "$(readlink -f "/sys/class/drm/$base/device" 2>/dev/null)" = "$(readlink -f "$SYS")" ] && return 0
            ;;
    esac
    return 1
}

# Print "PID COMM NODE" for every process holding a dGPU device node.
gpu_holders() {
    local fd link pid comm
    for fd in /proc/[0-9]*/fd/*; do
        link="$(readlink "$fd" 2>/dev/null || true)"
        [ -n "$link" ] || continue
        is_gpu_node "$link" || continue
        pid="${fd#/proc/}"; pid="${pid%%/*}"
        [ "$pid" = "$$" ] && continue
        comm="$(cat "/proc/$pid/comm" 2>/dev/null || echo '?')"
        case "$comm" in
            nvidia-smi|nvidia-powerd|nvidia-persistenced|gpu-hotswitch.sh|bash|sh)
                continue
                ;;
        esac
        printf '%s %s %s\n' "$pid" "$comm" "$link"
    done | sort -u
}

check_holders() {
    local line pid comm link entry holders i
    local -a blocking=() niri=()
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        pid="${line%% *}"; line="${line#* }"
        comm="${line%% *}"; link="${line#* }"
        if [ "$comm" = "niri" ]; then
            niri+=("$pid $comm $link")
        else
            blocking+=("$pid $comm $link")
        fi
    done < <(gpu_holders)

    if [ "${#niri[@]}" -gt 0 ]; then
        warn "niri still holds dGPU nodes: ${niri[*]}"
        die "niri has not applied ignore-drm-device at startup. See README and log out/in once."
    fi
    [ "${#blocking[@]}" -gt 0 ] || return 0

    log "Processes still using the dGPU:"
    printf '  %s\n' "${blocking[@]}" >&2

    if [ "$KILL_HOLDERS" -ne 1 ]; then
        die "Close them first (or pass --kill-holders to terminate them)"
    fi

    # Never kill the graphical session by accident.
    for entry in "${blocking[@]}"; do
        comm="${entry#* }"; comm="${comm%% *}"
        case "$comm" in
            Xorg|Xwayland|kwin_wayland|kwin_x11|gnome-shell|plasmashell|sddm|gdm)
                die "$comm belongs to the desktop session; refusing to kill it"
                ;;
        esac
    done

    if [ "$DRY_RUN" -eq 1 ]; then
        log "[dry-run] would terminate the processes above"
        return 0
    fi

    log "Sending SIGTERM"
    for entry in "${blocking[@]}"; do
        pid="${entry%% *}"
        kill -TERM "$pid" 2>/dev/null || true
    done

    holders=""
    for i in $(seq 1 20); do
        holders="$(gpu_holders || true)"
        [ -z "$holders" ] && break
        sleep 0.25
    done

    if [ -n "$holders" ]; then
        log "Sending SIGKILL"
        while IFS= read -r entry; do
            [ -n "$entry" ] || continue
            pid="${entry%% *}"
            kill -KILL "$pid" 2>/dev/null || true
        done <<<"$holders"
        sleep 0.5
        holders="$(gpu_holders || true)"
    fi

    if [ -n "$holders" ]; then
        log "Still holding the dGPU:"
        printf '  %s\n' "$holders" >&2
        die "Could not release the dGPU; close these processes manually"
    fi
    log "All holders released the dGPU"
}

stop_services() {
    local svc
    if [ "$DRY_RUN" -eq 1 ]; then
        log "[dry-run] stop: ${SERVICE_LIST[*]} and user service sunshine"
        return 0
    fi
    mkdir -p "$STATE_DIR"
    for svc in "${SERVICE_LIST[@]}"; do
        [ -n "$svc" ] || continue
        if systemctl is-active --quiet "$svc" 2>/dev/null; then
            touch "$STATE_DIR/$svc.was-active"
            run systemctl stop "$svc" || warn "failed to stop $svc"
        fi
    done
    if as_user systemctl --user is-active --quiet sunshine 2>/dev/null; then
        touch "$STATE_DIR/sunshine.was-active"
        run as_user systemctl --user stop sunshine || true
    fi
    sleep 0.2
}

start_services() {
    local svc i
    if [ "$DRY_RUN" -eq 1 ]; then
        log "[dry-run] start: ${SERVICE_LIST[*]} and user service sunshine"
        return 0
    fi
    for ((i=${#SERVICE_LIST[@]}-1; i>=0; i--)); do
        svc="${SERVICE_LIST[$i]}"
        [ -n "$svc" ] || continue
        if [ -e "$STATE_DIR/$svc.was-active" ]; then
            rm -f "$STATE_DIR/$svc.was-active"
            run systemctl start "$svc" || warn "failed to start $svc"
        fi
    done
    if [ -e "$STATE_DIR/sunshine.was-active" ]; then
        rm -f "$STATE_DIR/sunshine.was-active"
        run as_user systemctl --user start sunshine || warn "failed to start sunshine"
    fi
}

vm_running() {
    pgrep -f '[q]emu-system' >/dev/null 2>&1
}

to_vfio() {
    need_root
    local group drv m

    # power-off --remove takes the device off the PCI bus; scan it back first.
    if [ ! -e "$SYS" ]; then
        log "$GPU_PCI is not on the PCI bus; rescanning"
        if [ "$DRY_RUN" -eq 0 ]; then
            echo 1 > /sys/bus/pci/rescan
            sleep 1
        else
            log "[dry-run] echo 1 > /sys/bus/pci/rescan"
            return 0
        fi
        [ -e "$SYS" ] || die "Cannot find $GPU_PCI after rescan"
    fi

    group="$(check_iommu)"
    vm_running && die "A QEMU VM is still running; shut it down first"

    drv="$(driver_name)"
    if [ "$drv" = "vfio-pci" ]; then
        log "Already bound to vfio-pci (IOMMU group $group)"
        [ -n "$START_VM" ] && run virsh -c qemu:///system start "$START_VM"
        return 0
    fi
    [ "$drv" = "nvidia" ] || [ "$drv" = "none" ] || \
        die "Current driver is $drv, not nvidia; refusing to touch it"

    stop_services
    check_holders

    if [ "$DRY_RUN" -eq 0 ]; then
        nvidia-smi -pm 0 >/dev/null 2>&1 || true
    fi

    # Load vfio-pci before touching the device. It has no static ID table, so it
    # cannot steal the GPU until driver_override/bind is used.
    for m in vfio vfio_iommu_type1 vfio-pci; do
        run modprobe "$m" || die "Failed to load $m; check modinfo $m and dmesg"
    done
    if [ "$DRY_RUN" -eq 0 ] && [ ! -e /sys/bus/pci/drivers/vfio-pci/bind ]; then
        die "vfio-pci did not register; check modprobe vfio-pci output"
    fi

    # Set the override before unbinding so udev cannot bind nvidia again.
    run bash -c "echo vfio-pci > '$SYS/driver_override'"

    # Unbind nvidia. Unbinding is enough for vfio-pci to take over; rmmod is optional.
    if [ "$(driver_name)" = "nvidia" ]; then
        drv="$(readlink -f "$SYS/driver")"
        run bash -c "echo '$GPU_PCI' > '$drv/unbind'"
    fi

    if [ "$UNLOAD_MODULES" -eq 1 ] && lsmod | grep -q '^nvidia'; then
        if ! run modprobe -r nvidia_drm nvidia_modeset nvidia_uvm nvidia 2>/dev/null; then
            warn "nvidia modules are still in use; continuing with PCI bind only"
        fi
    fi

    if [ "$DRY_RUN" -eq 0 ] && [ "$(driver_name)" = "vfio-pci" ]; then
        log "Device was auto-bound to vfio-pci"
    elif ! run bash -c "echo '$GPU_PCI' > /sys/bus/pci/drivers/vfio-pci/bind"; then
        if [ "$DRY_RUN" -eq 0 ] && [ "$(driver_name)" != "vfio-pci" ]; then
            die "Failed to bind vfio-pci"
        fi
    fi

    if [ "$DRY_RUN" -eq 0 ]; then
        [ "$(driver_name)" = "vfio-pci" ] || die "Failed to bind vfio-pci"
        [ -e "/dev/vfio/$group" ] || warn "/dev/vfio/$group is missing; check vfio_iommu_type1"
        log "Bound to vfio-pci: IOMMU group $group, /dev/vfio/$group"
    fi

    if [ -n "$START_VM" ]; then
        run virsh -c qemu:///system start "$START_VM"
    fi
}

to_host() {
    need_root
    local drv group parent

    # power-off --remove takes the device off the PCI bus; scan it back first.
    if [ ! -e "$SYS" ]; then
        log "$GPU_PCI is not on the PCI bus; rescanning"
        if [ "$DRY_RUN" -eq 0 ]; then
            echo 1 > /sys/bus/pci/rescan
            sleep 1
        else
            log "[dry-run] echo 1 > /sys/bus/pci/rescan"
            return 0
        fi
        [ -e "$SYS" ] || die "Cannot find $GPU_PCI after rescan"
    fi

    group="$(iommu_group || true)"
    vm_running && die "A QEMU VM is still running; use virsh shutdown and wait for it to exit"

    drv="$(driver_name)"
    if [ "$drv" = "nvidia" ]; then
        log "Already in host (nvidia) mode"
        start_services
        return 0
    fi
    [ "$drv" = "vfio-pci" ] || [ "$drv" = "none" ] || \
        die "Current driver is $drv, not vfio-pci; refusing to touch it"

    if [ "$(driver_name)" = "vfio-pci" ]; then
        drv="$(readlink -f "$SYS/driver")"
        run bash -c "echo '$GPU_PCI' > '$drv/unbind'"
    fi

    if [ -e "$SYS/driver_override" ]; then
        run bash -c "printf '\n' > '$SYS/driver_override'"
    fi

    # Coming back from D3cold: wake the device and its parent port first,
    # otherwise FLR may fail because the device is not accessible.
    if [ -e "$SYS/power/control" ]; then
        run bash -c "echo on > '$SYS/power/control'" || true
    fi
    parent="$(dirname "$(readlink -f "$SYS")")"
    if [ -e "$parent/power/control" ]; then
        run bash -c "echo on > '$parent/power/control'" || true
    fi

    if [ "$DRY_RUN" -eq 0 ]; then
        if ! echo 1 > "$SYS/reset" 2>/dev/null; then
            warn "PCI reset failed; falling back to remove/rescan"
            echo 1 > "$SYS/remove" 2>/dev/null || true
            sleep 1
            echo 1 > /sys/bus/pci/rescan 2>/dev/null || true
            sleep 1
        fi
    else
        log "[dry-run] reset $GPU_PCI"
    fi

    if ! lsmod | grep -q '^nvidia '; then
        run modprobe nvidia
    fi
    if ! lsmod | grep -q '^nvidia_drm '; then
        run modprobe nvidia_drm modeset=1 fbdev=1
    fi
    if [ "$DRY_RUN" -eq 0 ] && [ "$(driver_name)" != "nvidia" ]; then
        run bash -c "echo '$GPU_PCI' > /sys/bus/pci/drivers/nvidia/bind" || true
    fi

    if [ "$DRY_RUN" -eq 0 ]; then
        local i
        for i in $(seq 1 20); do
            nvidia-smi >/dev/null 2>&1 && break
            sleep 0.5
        done
        if nvidia-smi >/dev/null 2>&1; then
            log "Back in host (nvidia) mode"
        else
            warn "nvidia-smi still fails; if the GPU is wedged, a reboot may be required"
        fi
    fi

    start_services
}

power_off() {
    need_root
    vm_running && die "A QEMU VM is still running; shut it down first"

    if [ ! -e "$SYS" ]; then
        log "Device is already off the PCI bus; nothing to do"
        return 0
    fi

    local drv state i parent
    drv="$(driver_name)"
    if [ "$drv" = "vfio-pci" ]; then
        die "Current mode is vfio-pci; run to-host after the VM is shut down, then power-off"
    fi
    [ "$drv" = "nvidia" ] || [ "$drv" = "none" ] || \
        die "Current driver is $drv, not nvidia; refusing to touch it"

    stop_services
    check_holders

    if [ "$DRY_RUN" -eq 0 ]; then
        nvidia-smi -pm 0 >/dev/null 2>&1 || true
    fi

    # Set the override before unbinding so udev cannot bind nvidia again.
    if [ -e "$SYS/driver_override" ]; then
        run bash -c "echo none > '$SYS/driver_override'"
    fi

    if [ "$(driver_name)" = "nvidia" ]; then
        drv="$(readlink -f "$SYS/driver")"
        run bash -c "echo '$GPU_PCI' > '$drv/unbind'"
    fi

    if [ "$UNLOAD_MODULES" -eq 1 ] && lsmod | grep -q '^nvidia'; then
        if ! run modprobe -r nvidia_drm nvidia_modeset nvidia_uvm nvidia 2>/dev/null; then
            warn "nvidia modules are still in use; relying on runtime PM only"
        fi
    fi

    if [ ! -e "$SYS/power/control" ]; then
        die "No power/control attribute; runtime PM is unavailable"
    fi
    run bash -c "echo auto > '$SYS/power/control'"

    # The parent PCIe port must also suspend, or the GPU cannot reach D3cold.
    parent="$(dirname "$(readlink -f "$SYS")")"
    if [ -e "$parent/power/control" ]; then
        run bash -c "echo auto > '$parent/power/control'"
    fi
    if [ -e "$parent/d3cold_allowed" ]; then
        run bash -c "echo 1 > '$parent/d3cold_allowed'"
    fi

    if [ "$DRY_RUN" -eq 1 ]; then
        log "[dry-run] wait for D3cold"
        return 0
    fi

    state=""
    for i in $(seq 1 20); do
        state="$(cat "$SYS/power_state" 2>/dev/null || echo unknown)"
        [ "$state" = "D3cold" ] && break
        sleep 0.5
    done
    log "power_state=$state runtime_status=$(cat "$SYS/power/runtime_status" 2>/dev/null || echo unknown)"

    if [ "$state" != "D3cold" ]; then
        if [ "$REMOVE_DEVICE" -eq 1 ]; then
            echo 1 > "$SYS/remove" 2>/dev/null || die "Failed to remove the device from the PCI bus"
            log "Removed $GPU_PCI from the PCI bus; use power-on/to-host to rescan it"
            return 0
        fi
        warn "GPU did not reach D3cold (stopped at $state)"
        warn "If you do not need the dGPU, try: sudo $0 power-off --remove"
        warn "If --remove still does not help, disable the dGPU in firmware"
    else
        log "GPU reached D3cold (power rail off)"
    fi
}

power_on() {
    # Same target state as to-host; this name exists for symmetry with power-off.
    to_host
}

show_status() {
    local drv group h
    printf 'GPU:          %s\n' "$GPU_PCI"

    if [ ! -e "$SYS" ]; then
        printf 'State:        removed from PCI bus (power-on/to-host will rescan)\n'
        h="$(gpu_holders || true)"
        if [ -n "$h" ]; then
            printf 'Holders:\n%s\n' "$h"
        else
            printf 'Holders:      none\n'
        fi
        return 0
    fi

    drv="$(driver_name)"
    group="$(iommu_group || true)"
    printf 'Driver:       %s\n' "$drv"
    printf 'Power:        %s / %s\n' \
        "$(cat "$SYS/power_state" 2>/dev/null || echo unknown)" \
        "$(cat "$SYS/power/runtime_status" 2>/dev/null || echo unknown)"
    printf 'IOMMU group:  %s\n' "${group:-none}"
    if [ -n "$group" ] && [ -e "/dev/vfio/$group" ]; then
        printf 'VFIO device:  /dev/vfio/%s\n' "$group"
    else
        printf 'VFIO device:  none\n'
    fi

    # nvidia-smi powers a D3cold GPU back on; only run it on request.
    if [ "$drv" = "nvidia" ]; then
        if [ "$WAKE" -eq 1 ]; then
            nvidia-smi --query-gpu=name,driver_version,persistence_mode,power.draw --format=csv,noheader 2>/dev/null \
                | sed 's/^/nvidia-smi:   /' || printf 'nvidia-smi:   unavailable\n'
        else
            printf 'nvidia-smi:   not called (use --wake; it powers the GPU on)\n'
        fi
    fi

    h="$(gpu_holders || true)"
    if [ -n "$h" ]; then
        printf 'Holders:\n%s\n' "$h"
    else
        printf 'Holders:      none\n'
    fi
    if as_user systemctl --user is-active --quiet sunshine 2>/dev/null; then
        printf 'sunshine:     active\n'
    else
        printf 'sunshine:     inactive\n'
    fi
}

while [ $# -gt 0 ]; do
    case "$1" in
        status|to-vfio|to-host|power-off|power-on)
            ACTION="$1"; shift ;;
        --vm)
            [ $# -ge 2 ] || die "--vm requires a domain name"
            START_VM="$2"; shift 2 ;;
        --no-unload)
            UNLOAD_MODULES=0; shift ;;
        --kill-holders)
            KILL_HOLDERS=1; shift ;;
        --remove)
            REMOVE_DEVICE=1; shift ;;
        --wake)
            WAKE=1; shift ;;
        --force)
            FORCE=1; shift ;;
        --dry-run)
            DRY_RUN=1; shift ;;
        -q|--quiet)
            QUIET=1; shift ;;
        -h|--help)
            usage; exit 0 ;;
        *)
            die "Unknown argument: $1" ;;
    esac
done

[ -n "$ACTION" ] || { usage; exit 1; }

case "$ACTION" in
    status)    show_status ;;
    to-vfio)   to_vfio ;;
    to-host)   to_host ;;
    power-off) power_off ;;
    power-on)  power_on ;;
esac
