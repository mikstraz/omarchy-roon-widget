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

# One-time migration for installs that predate the state directory. The token
# and address cache used to sit in $DEST/daemon/, inside the tree Omarchy's
# shell watches; a write there while the session is locked crashes the shell.
# Move them so existing users keep their pairing instead of re-enabling in Roon.
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/omarchy-roon"
if [[ -f "$DEST/daemon/config.json" || -f "$DEST/daemon/last-core.json" ]]; then
  echo "==> Migrating daemon state to $STATE_DIR"
  mkdir -p "$STATE_DIR"
  chmod 700 "$STATE_DIR"

  if [[ -f "$DEST/daemon/config.json" && ! -f "$STATE_DIR/roonstate.json" ]]; then
    # config.json nested the token under .roonstate; the state file is the
    # persisted-state object itself.
    node -e '
      const fs = require("fs");
      const cfg = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
      fs.writeFileSync(
        process.argv[2],
        JSON.stringify(cfg.roonstate || {}, null, 2) + "\n",
        { mode: 0o600 }
      );
    ' "$DEST/daemon/config.json" "$STATE_DIR/roonstate.json"
    echo "    pairing token -> $STATE_DIR/roonstate.json"
  fi

  if [[ -f "$DEST/daemon/last-core.json" && ! -f "$STATE_DIR/last-core.json" ]]; then
    install -m600 "$DEST/daemon/last-core.json" "$STATE_DIR/last-core.json"
    echo "    address cache -> $STATE_DIR/last-core.json"
  fi

  rm -f "$DEST/daemon/config.json" "$DEST/daemon/last-core.json"
fi

echo "==> Installing systemd user unit to $UNIT"
mkdir -p "$(dirname "$UNIT")"
sed "s|%h/.local/share/mise/shims/node|$(command -v node)|" \
  "$SRC/systemd/omarchy-roon.service" > "$UNIT"

systemctl --user daemon-reload
systemctl --user enable --now omarchy-roon.service

cat <<MSG

Done.

Next steps:
  1. Open Roon on any remote: Settings -> Extensions, and enable "Omarchy Bar".
  2. Add the widget to your bar:
       omarchy bar put $PLUGIN_ID --section right
  3. Watch it connect:
       journalctl --user -u omarchy-roon -f

If your Core is not found automatically, set its address in $UNIT:
       Environment=ROON_HOST=192.168.1.10
then: systemctl --user restart omarchy-roon
MSG
