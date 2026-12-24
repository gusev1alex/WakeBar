#!/bin/bash
# Tight local helper setup, requiring deliberate administrator authorization.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
label=com.wakebar.helper
binary="/Library/PrivilegedHelperTools/$label"
plist="/Library/LaunchDaemons/$label.plist"
state="/Library/Application Support/WakeBar"
uid="${2:-${SUDO_UID:-}}"
source="${1:-"$(cd "$(dirname "$0")" && pwd)/wakebarctl"}"
if [ "$(/usr/bin/id -u)" -ne 0 ]; then
 printf '%s\n' "Administrator approval required: sudo /bin/bash $0 /path/to/wakebarctl USER_UID" >&2
 exit 1
fi
if ! [[ "$uid" =~ ^[0-9]+$ ]] || [ "$uid" -lt 500 ] || [ "$uid" -gt 2147483647 ] || ! /usr/bin/id "$uid" >/dev/null 2>&1; then
 echo "Specify an existing non-system user's numeric UID (>=500)." >&2; exit 1
fi
if [ ! -f "$source" ] || [ ! -x "$source" ]; then
 echo "Compiled wakebarctl executable not found: $source" >&2; exit 1
fi
# If installed already, preserve the configuration and never rebind it to
# another user's account.
if [ -e "$plist" ]; then
 installed_uid=$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:2' "$plist")
 if [ "$uid" != "$installed_uid" ]; then
  echo "This helper is installed for a different user. Uninstall it first." >&2; exit 1
 fi
fi
# Directory is root-owned; the daemon verifies this again at startup.
if [ -L "$state" ]; then echo "Unsafe state path" >&2; exit 1; fi
if [ ! -d "$state" ]; then /usr/bin/install -d -o root -g wheel -m 0700 "$state"; fi
if [ "$(/usr/bin/stat -f '%u' "$state")" -ne 0 ]; then echo "Unsafe state ownership" >&2; exit 1; fi
for directory in /Library/PrivilegedHelperTools /Library/LaunchDaemons; do
 if [ -L "$directory" ]; then echo "Unsafe system directory" >&2; exit 1; fi
 if [ ! -d "$directory" ]; then /usr/bin/install -d -o root -g wheel -m 0755 "$directory"; fi
 if [ "$(/usr/bin/stat -f '%u' "$directory")" -ne 0 ]; then echo "Unsafe ownership" >&2; exit 1; fi
done
if /bin/launchctl print "system/$label" >/dev/null 2>&1; then
 /bin/launchctl bootout "system/$label"
fi
# Stage under a root-owned directory, then rename into place.
tmpbin=$(/usr/bin/mktemp "/Library/PrivilegedHelperTools/.wakebar.XXXXXXXX")
tmpplist=$(/usr/bin/mktemp "/Library/LaunchDaemons/.wakebar.XXXXXXXX")
trap 'rm -f -- "$tmpbin" "$tmpplist"' EXIT
/usr/bin/install -o root -g wheel -m 0755 "$source" "$tmpbin"
/usr/bin/codesign --verify "$tmpbin"
/bin/mv -f -- "$tmpbin" "$binary"
cat > "$tmpplist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
 <key>Label</key><string>$label</string>
 <key>ProgramArguments</key><array><string>$binary</string><string>daemon</string><string>$uid</string></array>
 <key>AssociatedBundleIdentifiers</key><array><string>com.alexgusev.wakebar</string></array>
 <key>RunAtLoad</key><true/>
 <key>KeepAlive</key><true/>
 <key>ProcessType</key><string>Background</string>
 <key>ThrottleInterval</key><integer>10</integer>
 <key>AbandonProcessGroup</key><false/>
</dict>
</plist>
PLIST
/usr/bin/plutil -lint "$tmpplist"
/usr/sbin/chown root:wheel "$tmpplist"
/bin/chmod 644 "$tmpplist"
/bin/mv -f -- "$tmpplist" "$plist"
/bin/launchctl bootstrap system "$plist"
/bin/launchctl print "system/$label" >/dev/null
# Confirm the daemon socket is up and owned by the intended user.
for _ in {1..20}; do
 if [ -S "/var/run/$label/control.sock" ] && [ "$(/usr/bin/stat -f '%u' "/var/run/$label/control.sock")" = "$uid" ]; then
  echo "WakeBar helper installed for UID $uid."
  echo "Power management will only be changed when you choose a control."
  exit 0
 fi
 /bin/sleep 1
done
echo "Helper registered, but its socket is not ready. Inspect launchctl print system/$label." >&2
exit 1
