#!/bin/bash
# Builds, notarizes and installs iSCSIKit on a test Mac over SSH, replacing the
# running driver with nobody at its screen.
#
#   scripts/deploy-driver.sh <ssh-host> [--app path/to/notarized/iSCSIKit.app] [--reboot]
#
# Requirements on the test Mac: key-based SSH, the same user logged in at the
# console, and the driver approved once in System Settings (first install only).
# It never connects a target and never touches a disk.
# --reboot restarts the test Mac if macOS says the swap needs it.
# Exit: 0 active, 1 error, 3 needs first approval, 4 needs reboot, 5 timeout.
set -euo pipefail

HOST=${1:?usage: deploy-driver.sh <ssh-host> [--app path] [--reboot]}; shift
APP="" REBOOT=0
while [ $# -gt 0 ]; do
  case $1 in
    --app) APP=${2:?--app needs a path}; shift 2 ;;
    --reboot) REBOOT=1; shift ;;
    *) echo "unknown option: $1" >&2; exit 1 ;;
  esac
done

ROOT=$(cd "$(dirname "$0")/.." && pwd)
DEXT_ID=com.taunais.iscsi-initiator.dext
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
remote() { ssh -o BatchMode=yes -o ConnectTimeout=10 "$HOST" "$@"; }

[ "$(remote 'stat -f %Su /dev/console')" = "$(remote 'id -un')" ] ||
  { echo "error: the SSH user has no console session on $HOST" >&2; exit 1; }
# A daemon still serving disks must be disconnected first: swapping the HBA
# under a mounted filesystem is exactly what we must not do.
if remote 'pgrep -x iSCSIKitDaemon >/dev/null || pgrep -x iscsikitd >/dev/null'; then
  echo "error: the iSCSIKit daemon is running on $HOST; disconnect it first" >&2; exit 1
fi

if [ -z "$APP" ]; then
  (cd "$ROOT" && xcodegen generate --quiet &&
    xcodebuild -project iSCSIKit.xcodeproj -scheme iSCSIKit -configuration Release \
      -derivedDataPath "$WORK/dd" -quiet build)
  APP="$WORK/dd/Build/Products/Release/iSCSIKit.app"
  ditto -c -k --keepParent "$APP" "$WORK/submit.zip"
  xcrun notarytool submit "$WORK/submit.zip" --keychain-profile iscsikit-notary --wait
  xcrun stapler staple "$APP"
fi
xcrun stapler validate -q "$APP"
codesign --verify --deep --strict "$APP"
WANT=$(plutil -extract CFBundleVersion raw \
  "$APP/Contents/Library/SystemExtensions/$DEXT_ID.dext/Info.plist")

ditto -c -k --keepParent "$APP" "$WORK/iSCSIKit.zip"
RDIR=$(remote 'mktemp -d')
scp -q -o BatchMode=yes "$WORK/iSCSIKit.zip" "$HOST:$RDIR/"
# The previous app is kept as a sibling so a bad build can be rolled back.
remote "set -e; ditto -x -k '$RDIR/iSCSIKit.zip' '$RDIR'
  osascript -e 'quit app \"iSCSIKit\"' >/dev/null 2>&1 || true
  if [ -d /Applications/iSCSIKit.app ]; then
    rm -rf \"\$HOME/iSCSIKit-previous.app\"; mv /Applications/iSCSIKit.app \"\$HOME/iSCSIKit-previous.app\"
  fi
  mv '$RDIR/iSCSIKit.app' /Applications/iSCSIKit.app"

# \`open\` runs it inside the console session, where sysextd accepts requests.
OUT=$(remote "open -n -W --stdout '$RDIR/out' --stderr '$RDIR/err' /Applications/iSCSIKit.app --args --driver activate || true; cat '$RDIR/out' '$RDIR/err'; rm -rf '$RDIR'")
echo "$OUT"
CODE=$(sed -n 's/^DRIVER_EXIT=//p' <<<"$OUT" | tail -1); CODE=${CODE:-1}

if [ "$CODE" = 4 ] && [ "$REBOOT" = 1 ]; then
  echo "rebooting $HOST"
  BOOT=$(remote 'sysctl -n kern.boottime')
  remote "osascript -e 'tell application \"System Events\" to restart'"
  for _ in $(seq 60); do
    sleep 10
    NOW=$(remote 'sysctl -n kern.boottime' 2>/dev/null) || continue
    [ "$NOW" != "$BOOT" ] && { CODE=0; break; }
  done
fi
[ "$CODE" = 0 ] || exit "$CODE"

# Trust what is installed, not what the request reported.
for _ in $(seq 15); do
  if remote systemextensionsctl list | grep "$DEXT_ID" | grep -q "/$WANT).*\[activated enabled\]"; then
    echo "driver build $WANT active on $HOST"; exit 0
  fi
  sleep 2
done
echo "error: build $WANT is not the active driver on $HOST" >&2
remote systemextensionsctl list | grep "$DEXT_ID" >&2 || true
exit 1
