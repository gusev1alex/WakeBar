#!/bin/bash
# Restore the pre-WakeBar lid setting; remove only WakeBar-owned wakes.
# Never touch other system power events.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
label=com.wakebar.helper
binary="/Library/PrivilegedHelperTools/$label"
plist="/Library/LaunchDaemons/$label.plist"
state="/Library/Application Support/WakeBar"
if [ "$(/usr/bin/id -u)" -ne 0 ]; then echo "Run with administrator approval (sudo)." >&2; exit 1; fi
if [ ! -f "$plist" ] || [ ! -x "$binary" ]; then echo "WakeBar helper is not installed." >&2; exit 1; fi
uid=$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:2' "$plist")
if ! [[ "$uid" =~ ^[0-9]+$ ]] || [ "$uid" -lt 500 ]; then echo "Unsafe owner UID." >&2; exit 1; fi
if /bin/launchctl print "system/$label" >/dev/null 2>&1; then /bin/launchctl bootout "system/$label"; fi
# If restore fails, leave files intact so it can be retried.
"$binary" restore "$uid"
/bin/rm -f -- "$plist" "$binary" "$state/state.json"
# rmdir refuses to remove anything unexpected; no recursive removal.
[ ! -d "$state" ] || /bin/rmdir "$state" || true
[ ! -d "/var/run/$label" ] || /bin/rmdir "/var/run/$label" || true
echo "WakeBar helper removed. The previous lid setting was restored if managed."
