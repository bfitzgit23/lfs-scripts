#!/bin/sh
#
# Runs inside the freshly assembled live root, before switch_root (called from
# files/liveiso.hook, mount_stormfs). Everything written here is in place for the
# first login, and nothing here reaches an installed system: iso-builder's
# post-extract.sh skips *live_script.sh when it copies the overlay to disk.
#
# The GPU chip itself ships in this overlay as /usr/bin/gpu-chip.sh (with
# gpu-switch.sh and install-gpu-chip.sh beside it). What cannot be shipped as a
# file is the xfce4-genmon-plugin the chip feeds - that is a compiled panel
# module from the package set - so a home only gets the autostart entry when the
# module is actually present; otherwise the entry would just fail at login.
#
set -u

MODULE=""
for m in /usr/lib64/xfce4/panel/plugins/libgenmon.so \
         /usr/lib/xfce4/panel/plugins/libgenmon.so \
         /usr/lib/x86_64-linux-gnu/xfce4/panel/plugins/libgenmon.so; do
	[ -e "$m" ] && { MODULE=$m; break; }
done

chip=no
[ -x /usr/bin/gpu-chip.sh ] && chip=yes

if [ -z "$MODULE" ] || [ "$chip" != yes ]; then
	echo "live_script: GPU chip not staged (genmon module: ${MODULE:-missing}, /usr/bin/gpu-chip.sh: $chip)"
	exit 0
fi

# install-gpu-chip.sh runs as the session user (no root needed for xfconf), adds
# the genmon item in front of the clock, binds SUPER+G and reloads the panel.
for home in /home/*; do
	[ -d "$home" ] || continue
	user=$(basename "$home")
	id "$user" >/dev/null 2>&1 || continue

	mkdir -p "$home/.config/autostart" || continue
	cat > "$home/.config/autostart/gpu-chip.desktop" <<'EOS'
[Desktop Entry]
Type=Application
Name=GPU chip
Comment=Add the GPU chip to the panel and bind SUPER+G
Exec=/usr/bin/install-gpu-chip.sh
Terminal=false
NoDisplay=true
X-GNOME-Autostart-enabled=true
EOS
	chmod 0644 "$home/.config/autostart/gpu-chip.desktop"
	chown "$user": "$home/.config" "$home/.config/autostart" \
	      "$home/.config/autostart/gpu-chip.desktop" 2>/dev/null ||
		chown -R "$user" "$home/.config" 2>/dev/null || true
	echo "live_script: GPU chip autostart staged in $home"
done

exit 0
