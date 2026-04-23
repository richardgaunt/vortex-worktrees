#!/usr/bin/env bash
#
# Expand Docker's default network address pool so busy dev machines can
# create more concurrent compose networks.
#
# Docker's default pool yields ~30 subnets; with many running Drupal stacks
# + worktrees + pygmy + registry, creating a new network fails with:
#
#   "all predefined address pools have been fully subnetted"
#
# This script adds a default-address-pools entry to /etc/docker/daemon.json
# yielding 256 × /24 subnets from 10.200.0.0/16. Idempotent — safe to re-run.
#
# Note: this only affects NEW networks. Existing networks keep their current
# subnets until removed (e.g. via `docker network prune` or `docker compose down`).

set -euo pipefail

POOL_BASE="10.200.0.0/16"
POOL_SIZE=24

uname_s="$(uname -s)"

case "$uname_s" in
  Linux)
    DAEMON_JSON="/etc/docker/daemon.json"

    if ! command -v jq >/dev/null 2>&1; then
      echo "error: jq is required. Install with:" >&2
      echo "  sudo apt-get install -y jq   # Debian/Ubuntu" >&2
      echo "  sudo dnf install -y jq       # Fedora/RHEL" >&2
      exit 1
    fi

    if [ -f "$DAEMON_JSON" ]; then
      current="$(sudo cat "$DAEMON_JSON")"
    else
      current="{}"
    fi

    if echo "$current" | jq -e --arg base "$POOL_BASE" '
      (.["default-address-pools"] // []) | map(.base) | index($base)
    ' >/dev/null 2>&1; then
      echo "[fix-pools] ${POOL_BASE} already present in default-address-pools — nothing to do."
      exit 0
    fi

    echo "[fix-pools] adding default-address-pools entry to ${DAEMON_JSON} (requires sudo):"
    echo "  base: ${POOL_BASE}"
    echo "  size: ${POOL_SIZE}"
    sudo mkdir -p "$(dirname "$DAEMON_JSON")"

    if [ -f "$DAEMON_JSON" ]; then
      backup="${DAEMON_JSON}.bak.$(date +%s)"
      sudo cp "$DAEMON_JSON" "$backup"
      echo "[fix-pools] backed up existing config to ${backup}"
    fi

    updated="$(echo "$current" | jq \
      --arg base "$POOL_BASE" \
      --argjson size "$POOL_SIZE" \
      '. + {"default-address-pools": ((.["default-address-pools"] // []) + [{"base": $base, "size": $size}])}')"

    echo "$updated" | sudo tee "$DAEMON_JSON" >/dev/null
    echo "[fix-pools] wrote updated daemon.json:"
    echo "$updated" | sed 's/^/    /'

    echo "[fix-pools] restarting Docker daemon..."
    if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet docker; then
      sudo systemctl restart docker
    else
      echo "[fix-pools] WARNING: could not auto-restart Docker — restart it manually" >&2
    fi

    echo "[fix-pools] done."
    echo "[fix-pools] tip: 'docker network prune -f' to reclaim slots from already-dead stacks."
    ;;

  Darwin)
    cat <<EOF
[fix-pools] macOS detected. Docker Desktop manages daemon.json via its UI.
  1. Open Docker Desktop → Settings → Docker Engine
  2. Merge this into the JSON (add to existing keys, don't replace them):
       {
         "default-address-pools": [
           { "base": "${POOL_BASE}", "size": ${POOL_SIZE} }
         ]
       }
  3. Click "Apply & Restart".
EOF
    ;;

  *)
    echo "error: unsupported platform: $uname_s" >&2
    exit 1
    ;;
esac
