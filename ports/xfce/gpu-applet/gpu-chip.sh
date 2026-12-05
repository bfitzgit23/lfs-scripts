#!/usr/bin/env bash
# XFCE counterpart of the Hyprland bar's GPU chip, for an AMD *or* NVIDIA
# discrete GPU (Intel-only machines show a plain "GPU" chip).
#
# On Hyprland the chip is a QML rectangle in quickshell/shell.qml that runs
# gpu-switch.sh on click. XFCE has no QML bar, so the same chip is an
# xfce4-genmon-plugin instance: the panel runs this script every few seconds and
# takes its text, tooltip and click target from the output.
#
#   gpu-chip.sh            genmon XML (<txt>, <icon>, <tool>, <click>)
#   gpu-chip.sh --status    plain text, used by gpu-switch.sh's status view
#   gpu-chip.sh --vendor    amd | nvidia | none  (used by gpu-switch.sh)
#
# Read-only: nothing here changes GPU state, so it is safe to run every period.
# GPU_VENDOR_OVERRIDE=amd|nvidia forces a vendor branch (for testing on a box
# that does not have that card).
set -u

# Where gpu-switch.sh lives, derived from this file rather than $HOME: genmon
# can run the command with a trimmed environment, and an unset HOME would trip
# `set -u` before anything was printed.
DIR=$(cd -- "$(dirname -- "$(readlink -f "$0")")" 2>/dev/null && pwd) || DIR=/usr/bin

rd() { cat "$1" 2>/dev/null || true; }        # empty when absent or unreadable
trim() { printf '%s' "$1" | tr -d ' '; }

detect_vendor() {   # 0x10de = NVIDIA, 0x1002 = AMD, 0x8086 = Intel iGPU (skip)
    case "${GPU_VENDOR_OVERRIDE:-}" in
        amd|nvidia) echo "$GPU_VENDOR_OVERRIDE"; return 0 ;;
    esac
    local d v
    for d in /sys/class/drm/card*/device; do
        v=$(rd "$d/vendor")
        [ "$v" = 0x10de ] && { echo nvidia; return 0; }
    done
    for d in /sys/class/drm/card*/device; do
        v=$(rd "$d/vendor")
        [ "$v" = 0x1002 ] && { echo amd; return 0; }
    done
    echo none
}

dev_for() {   # dev_for amd|nvidia -> resolved sysfs device path
    local want=$1 d v
    for d in /sys/class/drm/card*/device; do
        v=$(rd "$d/vendor")
        case "$want:$v" in
            amd:0x1002|nvidia:0x10de) readlink -f "$d"; return 0 ;;
        esac
    done
    return 1
}

vendor=$(detect_vendor)
if [ "${1:-}" = --vendor ]; then echo "$vendor"; exit 0; fi

DEV=$(dev_for "$vendor" 2>/dev/null || true)
HWMON=""
[ -n "${DEV:-}" ] && HWMON=$(ls -d "$DEV"/hwmon/hwmon* 2>/dev/null | head -1)

state="" busy="" vram_used="" vram_total="" temp="" watts="" sclk=""
name="" extra=""      # extra: vendor-only tooltip detail

mib()  { [ -n "${1:-}" ] && echo "$(( $1 / 1048576 ))"; }
gib1() { [ -n "${1:-}" ] && awk -v b="$1" 'BEGIN { printf "%.1f", b / 1073741824 }'; }
deg()  { [ -n "${1:-}" ] && echo "$(( $1 / 1000 ))"; }
watt() { [ -n "${1:-}" ] && awk -v u="$1" 'BEGIN { printf "%.1f", u / 1000000 }'; }
mhz()  { [ -n "${1:-}" ] && echo "$(( $1 / 1000000 ))"; }

case "$vendor" in
    amd)
        pci=$(rd "$DEV/uevent" | sed -n 's/^PCI_ID=//p')
        case "${pci:-}" in
            1002:67E8) name="AMD Radeon Pro WX 4130/4150 (Baffin)" ;;
            1002:*)    name="AMD Radeon ($pci)" ;;
            "")        name="AMD dGPU not found" ;;
            *)         name="AMD ($pci)" ;;
        esac
        state=$(rd "$DEV/power/runtime_status")
        # Every node below touches the card and takes it out of runtime suspend,
        # so they are only read when it is already awake: a 5 s poll that woke
        # the dGPU would cost battery for a temperature nobody asked for.
        if [ "${state:-}" = active ]; then
            busy=$(rd "$DEV/gpu_busy_percent")
            vram_used=$(rd "$DEV/mem_info_vram_used")
            vram_total=$(rd "$DEV/mem_info_vram_total")
            temp=$(rd "$HWMON/temp1_input")          # millidegrees
            watts=$(rd "$HWMON/power1_input")        # microwatts
            sclk=$(rd "$HWMON/freq1_input")          # Hz
        fi
        ;;
    nvidia)
        if command -v nvidia-smi >/dev/null 2>&1; then
            name=$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1)
            nums=$(nvidia-smi --query-gpu=temperature.gpu,utilization.gpu,memory.used,memory.total,power.draw \
                               --format=csv,noheader,nounits 2>/dev/null | head -1)
            if [ -n "${nums:-}" ]; then
                # read (not `set --`) so the script's own positional parameters,
                # i.e. the --status flag, survive
                IFS=',' read -r n_temp n_util n_mem n_total n_pow <<EOF
$nums
EOF
                n_temp=$(trim "${n_temp:-}"); n_util=$(trim "${n_util:-}")
                n_mem=$(trim "${n_mem:-}");   n_total=$(trim "${n_total:-}")
                n_pow=$(trim "${n_pow:-}")
                case "$n_temp" in ''|*[!0-9]*) n_temp="" ;; esac
                case "$n_mem"  in ''|*[!0-9]*) n_mem="" ;; esac
                [ -n "${n_temp:-}" ] && temp=$(( n_temp * 1000 ))
                [ -n "${n_util:-}" ] && busy=$n_util
                [ -n "${n_mem:-}" ]  && vram_used=$(( n_mem * 1048576 ))
                [ -n "${n_total:-}" ] && vram_total=$(( n_total * 1048576 ))
                [ -n "${n_pow:-}" ] && watts=$(awk -v w="$n_pow" 'BEGIN { printf "%d", w * 1000000 }')
            fi
        fi
        # Fall back to sysfs when nvidia-smi is missing (nouveau, or the card is
        # runtime-suspended and smi refuses to answer).
        [ -n "${name:-}" ] || {
            [ -n "${DEV:-}" ] && name=$(lspci -s "$(basename "$DEV")" 2>/dev/null | sed 's/.*: //')
        }
        [ -n "${name:-}" ] || name="NVIDIA GPU"
        [ -n "${DEV:-}" ] && state=$(rd "$DEV/power/runtime_status")
        if [ -n "${HWMON:-}" ]; then
            [ -n "${temp:-}" ] || temp=$(rd "$HWMON/temp1_input")
            sclk=$(rd "$HWMON/freq1_input")
        fi
        ;;
    *)
        name="no discrete GPU"
        ;;
esac

if [ -n "${DEV:-}" ] && [ -z "${state:-}" ]; then
    # no runtime status (proprietary nvidia without nvidia-drm, or no driver)
    if [ "$vendor" = nvidia ] && ! command -v nvidia-smi >/dev/null 2>&1; then
        state="driver not loaded"
    fi
fi

# The renderer only changes on logout/config, so cache it for a minute: the panel
# calls this script every 5 s and glxinfo is the only slow part.
renderer=""
cache="${XDG_RUNTIME_DIR:-/tmp}/gpu-chip.renderer"
if [ -r "$cache" ] && [ $(( $(date +%s) - $(stat -c %Y "$cache" 2>/dev/null || echo 0) )) -lt 60 ]; then
    renderer=$(cat "$cache")
elif command -v glxinfo >/dev/null 2>&1; then
    renderer=$(glxinfo -B 2>/dev/null | sed -n 's/^ *Device: //p' | head -1)
    [ -n "$renderer" ] && printf '%s\n' "$renderer" >"$cache" 2>/dev/null
fi
[ -n "$renderer" ] || renderer=$(lspci -s 00:02.0 2>/dev/null | sed 's/.*: //')

sensors_line=""
[ -n "$(deg "$temp")" ] && sensors_line="${sensors_line}${sensors_line:+ · }$(deg "$temp") °C"
[ -n "$busy" ]          && sensors_line="${sensors_line}${sensors_line:+ · }${busy}% busy"
[ -n "$watts" ]         && sensors_line="${sensors_line}${sensors_line:+ · }$(watt "$watts") W"
[ -n "$sclk" ]          && sensors_line="${sensors_line}${sensors_line:+ · }sclk $(mhz "$sclk") MHz"

if [ -n "${vram_used:-}" ]; then
    vram_line="VRAM $(mib "$vram_used") MiB/$(gib1 "$vram_total") GiB"
else
    vram_line="VRAM not sampled (dGPU suspended)"
fi
[ "$vendor" = none ] && vram_line="no discrete GPU node"

if [ "${1:-}" = "--status" ]; then
    echo "$name"
    echo "  vendor     : $vendor"
    echo "  state      : ${state:-n/a}"
    if [ -n "$sensors_line" ]; then
        echo "  sensors    : $sensors_line"
    else
        echo "  sensors    : not sampled - dGPU suspended or driver absent"
    fi
    echo "  memory     : $vram_line"
    echo "  desktop    : $renderer"
    case "$vendor" in
        nvidia)
            if command -v nvidia-smi >/dev/null 2>&1; then
                echo "  offload    : $(__NV_PRIME_RENDER_OFFLOAD=1 __GLX_VENDOR_LIBRARY_NAME=nvidia \
                                       glxinfo -B 2>/dev/null | sed -n 's/^OpenGL renderer string: //p' | head -1)"
            else
                echo "  offload    : nvidia-smi missing - install the NVIDIA driver to offload"
            fi
            ;;
        amd)
            command -v glxinfo >/dev/null 2>&1 && \
                echo "  offload    : $(DRI_PRIME=1 glxinfo -B 2>/dev/null | sed -n 's/^OpenGL renderer string: //p' | head -1)"
            ;;
    esac
    exit 0
fi

chip="GPU"
[ -n "$(deg "$temp")" ] && chip="GPU $(deg "$temp")°C"

esc() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }

tool="$name
state ${state:-n/a}${sensors_line:+ · $sensors_line}
$vram_line
desktop renderer: $renderer
click: GPU menu (run on ${vendor} · status)"

printf '<txt>%s</txt>\n'   "$(esc "$chip")"
printf '<icon>video-display-symbolic</icon>\n'
printf '<tool>%s</tool>\n' "$(esc "$tool")"
printf '<click>%s/gpu-switch.sh</click>\n' "$DIR"
