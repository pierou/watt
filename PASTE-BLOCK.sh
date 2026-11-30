# NOT A SCRIPT — do not chmod or execute this file. It is kept only as the trail of how the
# immediate fix was worked out. The runnable version is:
#
#     ~/watt/scripts/reclaim-tmp-feed.sh --status     # look
#     ~/watt/scripts/reclaim-tmp-feed.sh              # truncate in place (daemon keeps running)
#     ~/watt/scripts/reclaim-tmp-feed.sh --build      # build the patched app (CPU-heavy)
#
# Why the original block below was replaced — two defects found on review:
#
#  1. It ran `launchctl bootout system` first and NEVER bootstrapped the job again, so executing it
#     as written killed the Watt power feed until the user reinstalled the service from the app's
#     Settings pane. Stopping the daemon is also unnecessary: `truncate -s 0` frees the blocks while
#     root still holds the fd, so the reclaim works without interrupting anything.
#  2. "This re-bootstraps the daemon with the patched app code" is wrong. The LaunchDaemon only runs
#     /usr/bin/powermetrics -o /tmp/watt_powermetrics.plist; it carries no app code. The truncation
#     fix lives in Watt.app itself (PowerMetricsDaemon.swift), so what must be rebuilt and relaunched
#     is the APP. The plist does not need reinstalling for this bug.
#
# ---------------------------------------------------------------------------
# Original content (archived, do not run as-is):
# ---------------------------------------------------------------------------
# sudo launchctl bootout system /Library/LaunchDaemons/com.watt.powermetrics.plist 2>/dev/null
# sudo launchctl unload /Library/LaunchDaemons/com.watt.powermetrics.plist 2>/dev/null   # fallback
# rm -f /tmp/watt_powermetrics.plist
# ls -lh /tmp/watt_powermetrics.plist
# cd ~/watt && make build-release SIGN_IDENTITY= && make install     # then Settings -> Install Service
# stat -f '%z' /tmp/watt_powermetrics.plist | awk '{printf "%.1f MB\n", $1/1048576}'
