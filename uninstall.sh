#!/usr/bin/env bash
#
# Reverse of install.sh: remove this registry's hostnames from Docker's
# insecure-registries in /etc/docker/daemon.json.
#
# Idempotent: safe to re-run; makes no change if the entries are already absent.
# Does NOT stop/remove the registry containers — use `docker compose down` for
# that separately.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="$SCRIPT_DIR/.env"

REGISTRY_HOSTNAME="registry.docker.amazee.io"
if [ -f "$ENV_FILE" ]; then
  # shellcheck disable=SC1090
  . "$ENV_FILE"
fi
HOSTS=("${REGISTRY_HOSTNAME}")

uname_s="$(uname -s)"

case "$uname_s" in
  Linux)
    DAEMON_JSON="/etc/docker/daemon.json"

    if [ ! -f "$DAEMON_JSON" ]; then
      echo "[uninstall] ${DAEMON_JSON} does not exist — nothing to clean up."
      exit 0
    fi

    needs_update=0
    for h in "${HOSTS[@]}"; do
      if grep -q "\"${h}\"" "$DAEMON_JSON"; then
        needs_update=1; break
      fi
    done

    if [ "$needs_update" -eq 0 ]; then
      echo "[uninstall] none of the following are present in ${DAEMON_JSON} — nothing to do:"
      printf '  - %s\n' "${HOSTS[@]}"
      exit 0
    fi

    if ! command -v jq >/dev/null 2>&1; then
      echo "error: jq is required but not installed." >&2
      exit 1
    fi

    echo "[uninstall] removing insecure-registries entries from ${DAEMON_JSON} (requires sudo):"
    printf '  - %s\n' "${HOSTS[@]}"

    backup="${DAEMON_JSON}.bak.$(date +%s)"
    sudo cp "$DAEMON_JSON" "$backup"
    echo "[uninstall] backed up existing config to ${backup}"

    current="$(sudo cat "$DAEMON_JSON")"

    # Remove the hosts from the array; drop the key entirely if the array
    # ends up empty, so we don't leave a noisy "insecure-registries": [] behind.
    updated="$(echo "$current" | jq \
      --args \
      '
        . as $root
        | ($root["insecure-registries"] // []) as $existing
        | ($existing - $ARGS.positional) as $remaining
        | if ($remaining | length) == 0
            then del(.["insecure-registries"])
            else . + {"insecure-registries": $remaining}
          end
      ' \
      -- "${HOSTS[@]}")"

    echo "$updated" | sudo tee "$DAEMON_JSON" >/dev/null
    echo "[uninstall] wrote updated daemon.json:"
    echo "$updated" | sed 's/^/    /'

    echo "[uninstall] restarting Docker daemon..."
    if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet docker; then
      sudo systemctl restart docker
    else
      echo "[uninstall] WARNING: could not auto-restart Docker — restart it manually" >&2
    fi

    echo "[uninstall] done."
    echo "[uninstall] to also stop the registry containers: (cd ${SCRIPT_DIR} && docker compose down)"
    ;;

  Darwin)
    cat <<EOF
[uninstall] macOS detected. Docker Desktop manages daemon.json via its UI.
  1. Open Docker Desktop → Settings → Docker Engine
  2. Remove these from the "insecure-registries" array:
$(printf '       - "%s"\n' "${HOSTS[@]}")
  3. Click "Apply & Restart".
  4. To also stop the registry: (cd $SCRIPT_DIR && docker compose down)
EOF
    ;;

  *)
    echo "error: unsupported platform: $uname_s" >&2
    exit 1
    ;;
esac
