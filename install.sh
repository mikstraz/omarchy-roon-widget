#!/usr/bin/env bash
# Install the Roon bar widget into an Omarchy shell.
set -euo pipefail

PLUGIN_ID="${PLUGIN_ID:-xpresso.roon}"
DEST="$HOME/.config/omarchy/plugins/$PLUGIN_ID"
UNIT="$HOME/.config/systemd/user/omarchy-roon.service"
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

command -v node >/dev/null || { echo "node is required but not on PATH" >&2; exit 1; }

echo "==> Installing plugin to $DEST"
mkdir -p "$DEST/daemon"
cp "$SRC/manifest.json" "$SRC/Panel.qml" "$DEST/"
cp "$SRC/daemon/roon-daemon.js" "$SRC/daemon/package.json" "$SRC/daemon/package-lock.json" "$DEST/daemon/"

# npm ci honours the pinned commit SHAs in package-lock.json; --ignore-scripts
# because none of these dependencies define install hooks and we do not want to
# start running them silently if that ever changes.
echo "==> Installing daemon dependencies"
(cd "$DEST/daemon" && npm ci --omit=dev --ignore-scripts --no-audit --no-fund)

echo "==> Installing systemd user unit to $UNIT"
mkdir -p "$(dirname "$UNIT")"
sed "s|%h/.local/share/mise/shims/node|$(command -v node)|" \
  "$SRC/systemd/omarchy-roon.service" > "$UNIT"

systemctl --user daemon-reload
systemctl --user enable --now omarchy-roon.service

# The LAN subnet, so the firewall hint below can be pasted as is.
# Best effort: under set -e, a failure here must not abort a finished install.
LAN_DEV="$(ip -4 route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}' || true)"
SUBNET=""
if [ -n "$LAN_DEV" ]; then
  SUBNET="$(ip -4 route show dev "$LAN_DEV" scope link proto kernel 2>/dev/null | awk 'NR == 1 { print $1 }' || true)"
fi
SUBNET="${SUBNET:-192.168.1.0/24}"

cat <<MSG

Done.

Next steps:
  1. Open Roon on any remote: Settings -> Extensions, and enable "Omarchy Bar".
  2. Add the widget to your bar:
       omarchy bar put $PLUGIN_ID --section right
  3. Watch it connect:
       journalctl --user -u omarchy-roon -f

If the panel stays on "Looking for a Roon Core", your firewall is dropping
Roon's discovery replies. Allow them from your LAN:
       sudo ufw allow proto udp from $SUBNET port 9003 comment 'Roon SOOD replies'
Avoid pinning ROON_HOST in $UNIT unless the Core has a reserved address:
a pinned DHCP address goes stale. See "Firewall" in the README.
MSG

if systemctl is-active --quiet ufw 2>/dev/null; then
  cat <<MSG

Note: ufw is active on this machine, so the rule above is needed unless you
have already added one like it.
MSG
fi
