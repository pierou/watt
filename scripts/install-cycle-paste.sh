#!/usr/bin/env bash
# PASTE-BLOCK for the Watt feed leak durable fix — run once, as root (or sudo).
# Replaces the plain powermetrics LaunchDaemon with the cycling wrapper. The label is UNCHANGED
# (com.watt.powermetrics), so anything Watt.app expects from it keeps working.
#
#   paste the whole file into a root shell, or:  sudo bash ~/watt/scripts/install-cycle-paste.sh
set -euo pipefail

cp /Users/pvjacquier/watt/scripts/powermetrics-cycle.sh /usr/local/sbin/powermetrics-cycle.sh
chmod 755 /usr/local/sbin/powermetrics-cycle.sh
cp /Users/pvjacquier/watt/scripts/com.watt.powermetrics.plist /Library/LaunchDaemons/com.watt.powermetrics.plist
chown root:wheel /Library/LaunchDaemons/com.watt.powermetrics.plist
plutil -lint /Library/LaunchDaemons/com.watt.powermetrics.plist

launchctl bootout system /Library/LaunchDaemons/com.watt.powermetrics.plist 2>/dev/null || true
sleep 1
# Remove the OLD feed BEFORE the new daemon starts: if this ran after bootstrap, powermetrics would
# hold an fd on the unlinked inode and the feed would be invisible until the first 900 s cycle.
rm -f /tmp/watt_powermetrics.plist
launchctl bootstrap system /Library/LaunchDaemons/com.watt.powermetrics.plist

echo "--- verifying ---"
launchctl print system/com.watt.powermetrics | grep -E 'state =|pid =' | head -2
pgrep -x powermetrics >/dev/null && echo "powermetrics: running (fresh start, offset 0)"
head -2 /var/log/powermetrics-cycle.log
sz=$(stat -f '%z' /tmp/watt_powermetrics.plist 2>/dev/null || echo 0)
echo "feed logical size right after install: $sz bytes (grows to ~35 MB by end of the first 900 s cycle, then resets)"

echo
echo "Done. The feed is now bounded at ~cycle x rate = ~35 MB."
echo "Check in 16 minutes: stat -f '%z' /tmp/watt_powermetrics.plist   (should be < 40 MB, not GB)"
echo "The app patch (timer/truncate in Swift) is NO LONGER REQUIRED for the leak - skip it if you only wanted the fix."
