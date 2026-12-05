#!/usr/bin/env bash
# GPU controls for an Intel + AMD or Intel + NVIDIA hybrid laptop. The Hyprland
# bar chip (quickshell/shell.qml) and the XFCE one (xfce4-genmon-plugin running
# gpu-chip.sh) both call this, and so can scripts:
#
#   gpu-switch.sh run CMD...    run CMD on the discrete GPU (offload)
#   gpu-switch.sh status        which GPU renders, and what the dGPU is doing
#   gpu-switch.sh intel         primary GPU -> Intel iGPU (battery)
#   gpu-switch.sh amd|nvidia    primary GPU -> the discrete GPU (performance)
#   gpu-switch.sh config intel|amd|nvidia    print the config, change nothing
#   gpu-switch.sh               the same choices as a rofi menu
#
# The "switch" verbs differ by session, because that is where the primary GPU is
# decided - everything else is shared:
#
#   Hyprland - AQ_DRM_DEVICES in hyprland.conf, read at login.
#   X11/XFCE - Option "PrimaryGPU" in /etc/X11/xorg.conf.d/20-gpu-primary.conf,
#              read by the X server; needs sudo and a re-login.
set -u

SELF=$(readlink -f "$0")
DIR=$(dirname "$SELF")
CHIP="$DIR/gpu-chip.sh"

XORG_CONF=/etc/X11/xorg.conf.d/20-gpu-primary.conf
XORG_STAGED="$HOME/.config/xfce-gpu-primary.conf"
HYPR_CONF="$HOME/.config/hypr/hyprland.conf"

in_hyprland() { [ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" ]; }

rd() { cat "$1" 2>/dev/null || true; }

# ---------------------------------------------------------------- what is here
VENDOR=$(GPU_VENDOR_OVERRIDE="${GPU_VENDOR_OVERRIDE:-}" "$CHIP" --vendor 2>/dev/null || true)
[ -n "${VENDOR:-}" ] || VENDOR=none

dev_for() {
    local want=$1 d v
    for d in /sys/class/drm/card*/device; do
        v=$(rd "$d/vendor")
        case "$want:$v" in
            amd:0x1002|nvidia:0x10de|intel:0x8086) readlink -f "$d"; return 0 ;;
        esac
    done
    # no DRM node: fall back to lspci so a card without a driver is still found
    local id
    case "$want" in amd) id=1002 ;; nvidia) id=10de ;; intel) id=8086 ;; *) return 1 ;; esac
    lspci -D -nn 2>/dev/null | grep -iE 'vga|3d controller' | grep -i "\[$id:" \
        | awk '{print $1}' | head -1
}

INTEL_DEV=$(dev_for intel || true)
DG_DEV=""
case "$VENDOR" in amd|nvidia) DG_DEV=$(dev_for "$VENDOR" || true) ;; esac

busid() {   # 0000:01:00.0 -> PCI:1:0:0
    local s=$1 b d f rest
    rest=${s#*:}; b=${rest%%:*}; rest=${rest#*:}; d=${rest%%.*}; f=${rest##*.}
    printf 'PCI:%d:%d:%d\n' "$((16#$b))" "$((16#$d))" "$((16#$f))"
}

drm_node() {   # by-path node for a PCI address, as AQ_DRM_DEVICES wants
    local p=${1##*/}
    printf '/dev/dri/by-path/pci-%s-card\n' "$p"
}

case "$VENDOR" in
    amd)    DG_NAME="AMD WX 4150";          DG_LABEL="AMD WX 4150"
            OFFLOAD="DRI_PRIME=1" ;;
    nvidia) DG_NAME="NVIDIA GPU";           DG_LABEL="NVIDIA GPU"
            OFFLOAD="__NV_PRIME_RENDER_OFFLOAD=1 __NV_PRIME_RENDER_OFFLOAD_PROVIDER=NVIDIA-G0 __GLX_VENDOR_LIBRARY_NAME=nvidia __VK_LAYER_NV_optimus=NVIDIA_only" ;;
    *)      DG_NAME="discrete GPU";         DG_LABEL="dGPU"; OFFLOAD="DRI_PRIME=1" ;;
esac

notify() {   # notify <title> <body>
    # Some desktops here have no notification daemon at all, so notify-send
    # errors out; fall back to a short popup so the "log out to apply" half of a
    # switch is never silent.
    if command -v notify-send >/dev/null 2>&1 && notify-send "$1" "$2" 2>/dev/null; then
        return 0
    fi
    if command -v kitty >/dev/null 2>&1; then
        setsid kitty -e sh -c 'printf "%s\n\n%s\n" "$1" "$2"; sleep 6' _ "$1" "$2" >/dev/null 2>&1 &
        return 0
    fi
    printf '%s: %s\n' "$1" "$2" >&2
}

renderer() {
    if [ "$VENDOR" = nvidia ]; then
        __NV_PRIME_RENDER_OFFLOAD=1 __GLX_VENDOR_LIBRARY_NAME=nvidia glxinfo -B 2>/dev/null \
            | sed -n 's/^OpenGL renderer string: //p' | head -1
    else
        DRI_PRIME=1 glxinfo -B 2>/dev/null | sed -n 's/^OpenGL renderer string: //p' | head -1
    fi
}

show_status() {
    if [ -x "$CHIP" ]; then
        "$CHIP" --status
    else
        echo "gpu-chip.sh not found next to $SELF"
        echo "  desktop renderer: $(glxinfo -B 2>/dev/null | sed -n 's/^OpenGL renderer string: //p' | head -1)"
    fi
    echo
    if in_hyprland; then
        echo "  hyprland   : $(grep -m1 '^env = AQ_DRM_DEVICES' "$HYPR_CONF" 2>/dev/null || echo '(unset - Hyprland picks its own)')"
    else
        printf '  providers  : %s\n' "$(xrandr --listproviders 2>/dev/null | sed -n 's/^Provider \(0\):.*name:\(.*\)/\1 = \2/p' | tr -d '\r')"
        if [ -f "$XORG_CONF" ]; then
            echo "  xorg       : $XORG_CONF -> PrimaryGPU $(sed -n 's/.*Option *"PrimaryGPU" *"\(.*\)"/\1/p' "$XORG_CONF" | head -1) ($(sed -n 's/.*Identifier *"\(.*\)"/\1/p' "$XORG_CONF" | head -1))"
        else
            echo "  xorg       : no $XORG_CONF (Xorg chooses, currently $(glxinfo -B 2>/dev/null | sed -n 's/^ *Device: //p' | head -1))"
        fi
    fi
}

xorg_config() {   # xorg_config intel|amd|nvidia -> a complete Device pair on stdout
    local want=$1 intel_p dg_p dg_driver dg_id intel_bus dg_bus
    case "$want" in
        intel)   intel_p=yes; dg_p=no ;;
        nvidia)  intel_p=no;  dg_p=yes ;;
        *)       intel_p=no;  dg_p=yes ;;
    esac
    case "$VENDOR" in
        nvidia) dg_driver=nvidia;    dg_id="NVIDIA GPU"; dg_extra='    # needs nvidia_drm.modeset=1 on the kernel command line for PRIME primary' ;;
        amd)    dg_driver=modesetting; dg_id="AMD Radeon WX 4150"; dg_extra='' ;;
        *)      dg_driver=modesetting; dg_id="discrete GPU"; dg_extra='' ;;
    esac
    intel_bus=$( [ -n "$INTEL_DEV" ] && busid "$(basename "$INTEL_DEV")" || echo "PCI:0:2:0" )
    dg_bus=$( [ -n "$DG_DEV" ] && busid "$(basename "$DG_DEV")" || echo "PCI:1:0:0" )

    cat <<EOF
# Written by gpu-switch.sh: which GPU Xorg makes primary on this machine.
#   gpu-switch.sh intel | amd | nvidia   rewrites this file; log out and back in.
Section "Device"
    Identifier  "Intel UHD Graphics"
    Driver      "modesetting"
    BusID       "$intel_bus"
    Option      "PrimaryGPU" "$intel_p"
EndSection

Section "Device"
    Identifier  "$dg_id"
    Driver      "$dg_driver"
    BusID       "$dg_bus"
    Option      "PrimaryGPU" "$dg_p"
$dg_extra
EndSection
EOF
}

set_primary() {   # set_primary intel|amd|nvidia
    local want=$1 first second tmp intel_node dg_node
    if in_hyprland; then
        intel_node=$( [ -n "$INTEL_DEV" ] && drm_node "$INTEL_DEV" || echo "/dev/dri/by-path/pci-0000:00:02.0-card" )
        dg_node=$( [ -n "$DG_DEV" ] && drm_node "$DG_DEV" || echo "/dev/dri/by-path/pci-0000:01:00.0-card" )
        if [ "$want" = intel ]; then first=$intel_node; second=$dg_node
        else first=$dg_node; second=$intel_node; fi
        sed -i "s|^env = AQ_DRM_DEVICES,.*|env = AQ_DRM_DEVICES,${first}:${second}|" "$HYPR_CONF"
        notify "GPU Mode: $want" "Log out and back in to apply primary compositor switch."
        return 0
    fi

    tmp=$(mktemp) || return 1
    xorg_config "$want" >"$tmp"
    if sudo -n install -D -m 644 "$tmp" "$XORG_CONF" 2>/dev/null; then
        notify "GPU Mode: $want" "Written to $XORG_CONF. Log out and back in to apply."
    else
        install -D -m 644 "$tmp" "$XORG_STAGED"
        notify "GPU Mode: $want" "No passwordless sudo. Saved to $XORG_STAGED - install it with: sudo install -D -m644 $XORG_STAGED $XORG_CONF, then log out."
    fi
    rm -f "$tmp"
}

run_offload() {   # run_offload CMD...
    [ "$#" -gt 0 ] || return 0
    # shellcheck disable=SC2086
    exec env $OFFLOAD "$@"
}

run_from_menu() {   # pick an app, then offload it to the discrete GPU
    local app
    app=$(rofi -show drun -run-command "echo {cmd}" </dev/null)
    [ -n "${app:-}" ] || return 0
    setsid sh -c "env $OFFLOAD exec $app" >/dev/null 2>&1 &
}

status_window() {
    exec kitty -e sh -c "'$SELF' status; printf '\n'; read -r -p 'press enter to close' _"
}

menu() {
    local choice
    choice=$(printf '%s\n' \
        "Run App on $DG_LABEL" \
        "Switch Primary GPU to Intel (Battery)" \
        "Switch Primary GPU to $DG_LABEL (Performance)" \
        "Check Active GPUs" | rofi -dmenu -p "GPU Switcher")
    case "${choice:-}" in
        "Run App"*)         run_from_menu ;;
        *"Intel"*)          set_primary intel ;;
        *"(Performance)"*)  set_primary "$VENDOR" ;;
        *"Check Active"*)   status_window ;;
    esac
}

case "${1:-}" in
    run)    shift; run_offload "$@" ;;
    status) show_status ;;
    intel)  set_primary intel ;;
    amd)    set_primary amd ;;
    nvidia) set_primary nvidia ;;
    config) xorg_config "${2:-intel}" ;;   # print only, never writes
    "")     menu ;;
    -h|--help)
        sed -n '2,19p' "$SELF" | sed 's/^# \{0,1\}//' ;;
    *)      echo "usage: ${0##*/} [run CMD...|status|intel|amd|nvidia|config intel|amd|nvidia]" >&2; exit 2 ;;
esac
