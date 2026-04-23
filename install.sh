#!/usr/bin/env bash
#
# One-time host setup for the local Docker registry.
#
# - Adds "localhost:<PORT>" to Docker daemon's insecure-registries so the HTTP
#   registry can be used for push/pull.
# - Idempotent: safe to re-run; makes no change if already configured.
# - On macOS, Docker Desktop manages daemon config separately — this script
#   prints manual instructions instead of editing files.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="$SCRIPT_DIR/.env"

REGISTRY_HOSTNAME="registry.docker.amazee.io"
if [ -f "$ENV_FILE" ]; then
  # shellcheck disable=SC1090
  . "$ENV_FILE"
fi
# The pygmy-routed hostname needs an insecure-registries entry: pygmy's
# haproxy terminates TLS with a self-signed cert, which Docker won't trust by
# default.
HOSTS=("${REGISTRY_HOSTNAME}")

uname_s="$(uname -s)"

case "$uname_s" in
  Linux)
    DAEMON_JSON="/etc/docker/daemon.json"

    needs_update=0
    for h in "${HOSTS[@]}"; do
      if ! { [ -f "$DAEMON_JSON" ] && grep -q "\"${h}\"" "$DAEMON_JSON"; }; then
        needs_update=1; break
      fi
    done

    if [ "$needs_update" -eq 0 ]; then
      echo "[install] all required hosts already present in ${DAEMON_JSON}:"
      printf '  - %s\n' "${HOSTS[@]}"
      echo "[install] nothing to do."
      exit 0
    fi

    if ! command -v jq >/dev/null 2>&1; then
      echo "error: jq is required but not installed. Install with:" >&2
      echo "  sudo apt-get install -y jq   # Debian/Ubuntu" >&2
      echo "  sudo dnf install -y jq       # Fedora/RHEL" >&2
      exit 1
    fi

    echo "[install] adding insecure-registries entries (requires sudo):"
    printf '  - %s\n' "${HOSTS[@]}"
    sudo mkdir -p "$(dirname "$DAEMON_JSON")"

    if [ -f "$DAEMON_JSON" ]; then
      backup="${DAEMON_JSON}.bak.$(date +%s)"
      sudo cp "$DAEMON_JSON" "$backup"
      echo "[install] backed up existing config to ${backup}"
      current="$(sudo cat "$DAEMON_JSON")"
    else
      current="{}"
    fi

    updated="$(echo "$current" | jq \
      --args \
      '. + {"insecure-registries": ((.["insecure-registries"] // []) + $ARGS.positional | unique)}' \
      -- "${HOSTS[@]}")"

    echo "$updated" | sudo tee "$DAEMON_JSON" >/dev/null
    echo "[install] wrote updated daemon.json:"
    echo "$updated" | sed 's/^/    /'

    echo "[install] restarting Docker daemon..."
    if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet docker; then
      sudo systemctl restart docker
    else
      echo "[install] WARNING: could not auto-restart Docker — restart it manually" >&2
    fi

    echo "[install] done. Start the registry with: docker compose up -d"
    echo "[install] NOTE: pygmy must be running for ${REGISTRY_HOSTNAME} to resolve and route."
    ;;

  Darwin)
    cat <<EOF
[install] macOS detected. Docker Desktop manages daemon.json via its UI.
  1. Open Docker Desktop → Settings → Docker Engine
  2. Add these to the "insecure-registries" array:
$(printf '       - "%s"\n' "${HOSTS[@]}")
     e.g.
       {
         "insecure-registries": [$(printf '"%s", ' "${HOSTS[@]}" | sed 's/, $//')]
       }
  3. Click "Apply & Restart".
  4. Then run: docker compose up -d (from $SCRIPT_DIR)
  5. Pygmy must be running for ${REGISTRY_HOSTNAME} to resolve.
EOF
    ;;

  *)
    echo "error: unsupported platform: $uname_s" >&2
    exit 1
    ;;
esac
