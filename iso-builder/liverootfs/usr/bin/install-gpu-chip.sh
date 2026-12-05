#!/usr/bin/env bash
# Wire the GPU chip into a user's XFCE panel, and bind SUPER+G to the GPU menu.
#
#   install-gpu-chip.sh [--user NAME] [--check]
#
# Run as root to wire someone else's session, or as the desktop user to wire your
# own (the live image autostarts it that way). Safe to run repeatedly: an
# existing genmon item that already runs gpu-chip.sh is reused instead of a
# second one being added.
#
# Why this is a script and not just a file copy: xfce4-panel rewrites
# xfce4-panel.xml from its own memory when it exits, and xfconfd caches the
# channel, so editing the XML under a running session is silently reverted.
# With a session up the keys must go through xfconf-query while the panel is
# stopped; with no session (a fresh install, before first login) there is
# nothing to push, and a skel copy of the XML applies instead.
set -euo pipefail

CHIP=/usr/bin/gpu-chip.sh
MENU=/usr/bin/gpu-switch.sh

USER_NAME=""
CHECK=0
while [ $# -gt 0 ]; do
    case "$1" in
        --user)   USER_NAME=${2:?--user needs a name}; shift ;;
        --user=*) USER_NAME=${1#*=} ;;
        --check)  CHECK=1 ;;
        -h|--help) sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "install-gpu-chip: unknown argument: $1" >&2; exit 2 ;;
    esac
    shift
done

if [ "$(id -u)" -eq 0 ]; then
    RUN_AS_ROOT=1
    if [ -z "$USER_NAME" ]; then
        USER_NAME=$(getent passwd | awk -F: '$3 >= 1000 && $3 < 60000 && $7 !~ /(nologin|false)$/ {print $1; exit}')
    fi
    [ -n "${USER_NAME:-}" ] || { echo "install-gpu-chip: no desktop user found" >&2; exit 1; }
    HOME_DIR=$(getent passwd "$USER_NAME" | cut -d: -f6)
else
    # Running inside the session it configures - the live image autostarts it as
    # the desktop user. xfconf is per-user, so no privilege is needed or wanted.
    RUN_AS_ROOT=0
    [ -z "$USER_NAME" ] || { echo "install-gpu-chip: --user needs root" >&2; exit 2; }
    USER_NAME=$(id -un)
    HOME_DIR=$HOME
fi

# genmon's module directory is /usr/lib64 on a merged-/usr multilib build and
# /usr/lib on everything else, so probe instead of assuming.
MODULE=""
for m in /usr/lib64/xfce4/panel/plugins/libgenmon.so \
         /usr/lib/xfce4/panel/plugins/libgenmon.so \
         /usr/lib/x86_64-linux-gnu/xfce4/panel/plugins/libgenmon.so; do
    [ -e "$m" ] && { MODULE=$m; break; }
done

asuser() {   # run a command in the user's live X session
    if [ "$RUN_AS_ROOT" -eq 1 ]; then
        su - "$USER_NAME" -c "export DISPLAY=:0 XAUTHORITY=$HOME_DIR/.Xauthority DBUS_SESSION_BUS_ADDRESS='$DBUS'; $1"
    else
        sh -c "$1"
    fi
}
session_up() { pgrep -u "$USER_NAME" xfce4-panel >/dev/null 2>&1; }
xfq() { asuser "xfconf-query -c xfce4-panel -p '$1'"; }

echo "user   : $USER_NAME ($HOME_DIR)"
echo "chip   : $CHIP"

# ---------------------------------------------------------------- prerequisites
if [ -n "$MODULE" ]; then
    echo "plugin : genmon present ($MODULE)"
else
    echo "plugin : MISSING - install the xfce4-genmon-plugin port and run this again"
    [ "$CHECK" -eq 1 ] && exit 1
    exit 1
fi
for f in "$CHIP" "$MENU"; do
    [ -x "$f" ] || { echo "install-gpu-chip: $f is missing or not executable" >&2; exit 1; }
done

if ! session_up; then
    echo "session: none running - start the panel as $USER_NAME once to have the item added"
    [ "$CHECK" -eq 1 ] && exit 0
    echo "         (or copy an xfce4-panel.xml with the genmon item into $HOME_DIR/.config/xfce4/xfconf/xfce-perchannel-xml/)"
    exit 0
fi

DBUS=$(tr '\0' '\n' < /proc/"$(pgrep -u "$USER_NAME" xfce4-panel | head -1)"/environ \
       | sed -n 's/^DBUS_SESSION_BUS_ADDRESS=//p')

IDS=$(xfq /panels/panel-1/plugin-ids | grep -oE '^[0-9]+$' | tr '\n' ' ')

# Reuse an existing genmon item that already runs our chip, so re-running this
# does not stack duplicates.
PLUGIN=""
for id in $IDS; do
    [ "$(xfq "/plugins/plugin-$id")" = genmon ] || continue
    case "$(xfq "/plugins/plugin-$id/command" || true)" in
        *gpu-chip.sh*) PLUGIN=$id; break ;;
    esac
done
if [ -n "$PLUGIN" ]; then
    echo "panel  : reusing plugin-$PLUGIN"
else
    PLUGIN=2
    while echo "$IDS" | grep -qw "$PLUGIN"; do PLUGIN=$((PLUGIN + 1)); done
fi

if [ "$CHECK" -eq 1 ]; then
    echo "command: $(xfq "/plugins/plugin-$PLUGIN/command" 2>&1)"
    echo "period : $(xfq "/plugins/plugin-$PLUGIN/update-period" 2>&1)"
    echo "SUPER+g: $(asuser "xfconf-query -c xfce4-keyboard-shortcuts -p '/commands/custom/<Super>g'" 2>&1)"
    exit 0
fi

# ------------------------------------------------------- panel stopped, then set
echo "panel  : stopping"
asuser "xfce4-panel -q" || true
i=0
while session_up && [ "$i" -lt 40 ]; do sleep 0.25; i=$((i + 1)); done
session_up && echo "warning: panel did not stop; settings may be overwritten on exit"

set_key() {  # set_key <path> <type> <value>
    asuser "xfconf-query -c xfce4-panel -p '$1' --create -t $2 -s '$3'" >/dev/null
}
set_key "/plugins/plugin-$PLUGIN"                    string genmon
set_key "/plugins/plugin-$PLUGIN/command"            string "$CHIP"
set_key "/plugins/plugin-$PLUGIN/update-period"      int    5000
set_key "/plugins/plugin-$PLUGIN/use-label"          bool   false
set_key "/plugins/plugin-$PLUGIN/text"               string ""
set_key "/plugins/plugin-$PLUGIN/enable-single-row"  bool   true
asuser "xfconf-query -c xfce4-panel -p /plugins/plugin-$PLUGIN/Command -r" 2>/dev/null || true
asuser "xfconf-query -c xfce4-panel -p /plugins/plugin-$PLUGIN/Period -r" 2>/dev/null || true
echo "keys   : plugin-$PLUGIN = genmon, command=$CHIP, 5 s"

# the panel has to list the id; put it in front of the clock if it is absent
case " $IDS " in
    *" $PLUGIN "*)
        echo "panel  : plugin-$PLUGIN already in the item list ($IDS)" ;;
    *)
        CLOCK=""
        for id in $IDS; do
            [ "$(xfq "/plugins/plugin-$id" || true)" = clock ] && { CLOCK=$id; break; }
        done
        NEW=""; inserted=""
        for id in $IDS; do
            [ "$id" = "$CLOCK" ] && [ -z "$inserted" ] && { NEW="$NEW $PLUGIN"; inserted=1; }
            NEW="$NEW $id"
        done
        [ -n "$inserted" ] || NEW="$NEW $PLUGIN"
        ARGS=""
        for id in $NEW; do ARGS="$ARGS -t int -s $id"; done
        # shellcheck disable=SC2086
        asuser "xfconf-query -c xfce4-panel -p /panels/panel-1/plugin-ids $ARGS" >/dev/null
        echo "panel  : item list now$NEW (inserted before the clock)" ;;
esac

# ------------------------------------------------------------------- SUPER+G bind
asuser "xfconf-query -c xfce4-keyboard-shortcuts -p '/commands/custom/<Super>g' --create -t string -s '$MENU'" >/dev/null
echo "keys   : SUPER+G -> $MENU"

echo "panel  : starting"
asuser "setsid xfce4-panel >/dev/null 2>&1 < /dev/null &"
sleep 4

echo
echo "result :"
asuser "xfconf-query -c xfce4-panel -p /plugins/plugin-$PLUGIN -l -v" | sed 's/^/  /' || true
asuser "xfconf-query -c xfce4-keyboard-shortcuts -p '/commands/custom/<Super>g'" | sed 's/^/  SUPER+g = /'
pgrep -u "$USER_NAME" -f "wrapper-2.0.*genmon" >/dev/null && echo "  genmon wrapper: running" || echo "  genmon wrapper: NOT running"
