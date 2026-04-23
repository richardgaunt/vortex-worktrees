#!/usr/bin/env bash
#
# Wire a DrevOps project into the local Docker registry workflow.
#
# Copies the worktree tooling from this repo's template/ dir into the target
# project, adds the `worktree` + `image-publish` dispatchers to the project's
# .ahoy.yml, and seeds DREVOPS_IMAGE_REGISTRY / DREVOPS_IMAGE_NAMESPACE in
# .env (if not already there).
#
# Idempotent: safe to re-run to upgrade an existing install.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATE_DIR="$SCRIPT_DIR/template"

DEFAULT_REGISTRY="registry.docker.amazee.io"

usage() {
  cat <<EOF
Usage: $(basename "$0") <project-root>

Wires a DrevOps project into the local Docker registry workflow:
  - copies scripts/worktrees/ (worktree.sh + image-publish.sh) into <project>
  - copies .ahoy.worktree.yml into <project>
  - appends 'worktree' + 'image-publish' dispatchers to <project>/.ahoy.yml
  - adds DREVOPS_IMAGE_REGISTRY + DREVOPS_IMAGE_NAMESPACE to <project>/.env.local
    (NOT .env — these are local-only dev settings that shouldn't ship to Lagoon)

The project is expected to be a DrevOps-based repo (has .ahoy.yml and
docker-compose.yml at its root).

After running this, from the project:
  ahoy up                              # get a stack running
  ahoy image-publish                   # snapshot cli + db to the registry
  ahoy worktree fast-up <branch>       # spin up a new branch from the snapshot
EOF
}

if [ $# -lt 1 ] || [ "$1" = "-h" ] || [ "$1" = "--help" ]; then
  usage
  [ $# -lt 1 ] && exit 2 || exit 0
fi

PROJECT_INPUT="$1"
if [ ! -d "$PROJECT_INPUT" ]; then
  echo "error: '$PROJECT_INPUT' is not a directory" >&2
  exit 1
fi
PROJECT="$(cd "$PROJECT_INPUT" && pwd)"

if [ ! -f "$PROJECT/.ahoy.yml" ]; then
  echo "error: $PROJECT/.ahoy.yml not found — is this a DrevOps project?" >&2
  exit 1
fi
if [ ! -f "$PROJECT/docker-compose.yml" ]; then
  echo "error: $PROJECT/docker-compose.yml not found — is this a DrevOps project?" >&2
  exit 1
fi
if [ ! -d "$TEMPLATE_DIR" ]; then
  echo "error: template directory not found at $TEMPLATE_DIR" >&2
  exit 1
fi

NAMESPACE="$(basename "$PROJECT")"

echo "[setup] project:       $PROJECT"
echo "[setup] namespace:     $NAMESPACE"
echo "[setup] registry:      $DEFAULT_REGISTRY"
echo

# 1. Copy scripts/worktrees/* (always refreshes the core scripts).
mkdir -p "$PROJECT/scripts/worktrees"
cp "$TEMPLATE_DIR/scripts/worktrees/"*.sh "$PROJECT/scripts/worktrees/"
chmod +x "$PROJECT/scripts/worktrees/"*.sh
echo "[setup] copied core scripts → $PROJECT/scripts/worktrees/"

# Seed the custom/ subdir only on first install — once it exists, the user
# owns it (their hook scripts live here, we don't want to clobber them).
if [ ! -d "$PROJECT/scripts/worktrees/custom" ]; then
  cp -r "$TEMPLATE_DIR/scripts/worktrees/custom" "$PROJECT/scripts/worktrees/"
  chmod +x "$PROJECT/scripts/worktrees/custom/"*.sh 2>/dev/null || true
  echo "[setup] seeded scripts/worktrees/custom/ with example hook"
else
  echo "[setup] scripts/worktrees/custom/ already exists — leaving user hooks alone"
fi

# 2. Copy .ahoy.worktree.yml
cp "$TEMPLATE_DIR/.ahoy.worktree.yml" "$PROJECT/.ahoy.worktree.yml"
echo "[setup] copied .ahoy.worktree.yml"

# 3. Insert 'worktree' + 'image-publish' commands into .ahoy.yml.
#
# The new commands belong INSIDE the top-level `commands:` map. Many DrevOps
# .ahoy.yml files also have a top-level `entrypoint:` section *after* commands,
# so a naive append-to-end would place the new blocks outside commands (YAML
# error). Insert before the `entrypoint:` line if present, else append.
insert_command_block() {
  local file="$1" marker="$2" block="$3" label="$4"
  if grep -qE "^[[:space:]]*${marker}:[[:space:]]*\$" "$file"; then
    echo "[setup] '$label' command already present in .ahoy.yml — skipping"
    return
  fi

  if grep -qE '^entrypoint:[[:space:]]*$' "$file"; then
    local tmp; tmp="$(mktemp)"
    awk -v block="$block" '
      !inserted && /^entrypoint:[[:space:]]*$/ { print block; print ""; inserted=1 }
      { print }
    ' "$file" > "$tmp"
    mv "$tmp" "$file"
  else
    printf '\n%s\n' "$block" >> "$file"
  fi
  echo "[setup] added '$label' command to .ahoy.yml"
}

WORKTREE_BLOCK='  worktree:
    usage: Manage parallel worktree instances. Run `ahoy worktree` to list subcommands.
    cmd: |
      if [ -f .ahoy.worktree.yml ]; then
        ahoy -f ".ahoy.worktree.yml" "$@"
      else
        echo ".ahoy.worktree.yml does not exist."
      fi'

IMAGE_PUBLISH_BLOCK='  image-publish:
    usage: Publish the current stack (cli + DB images) to the local Docker registry.
    cmd: ./scripts/worktrees/image-publish.sh "$@"'

insert_command_block "$PROJECT/.ahoy.yml" worktree      "$WORKTREE_BLOCK"      worktree
insert_command_block "$PROJECT/.ahoy.yml" image-publish "$IMAGE_PUBLISH_BLOCK" image-publish

# 5. Ensure DREVOPS_IMAGE_REGISTRY + DREVOPS_IMAGE_NAMESPACE in .env.local.
#    .env.local is gitignored — these registry/namespace vars are purely a
#    local-dev concern and should never be deployed to Lagoon.
if [ ! -f "$PROJECT/.env.local" ]; then
  : > "$PROJECT/.env.local"
  echo "[setup] created empty .env.local"
fi

added_env=0
# If they live in .env from an older setup, leave them there but warn — the
# user should migrate them to .env.local.
if grep -qE '^DREVOPS_IMAGE_(REGISTRY|NAMESPACE)=' "$PROJECT/.env" 2>/dev/null; then
  echo "[setup] WARNING: DREVOPS_IMAGE_REGISTRY/NAMESPACE found in .env — move them to .env.local" >&2
  echo "                 (they shouldn't be committed to the repo / shipped to Lagoon)" >&2
fi
if ! grep -qE '^DREVOPS_IMAGE_REGISTRY=' "$PROJECT/.env.local"; then
  printf '\nDREVOPS_IMAGE_REGISTRY=%s\n' "$DEFAULT_REGISTRY" >> "$PROJECT/.env.local"
  echo "[setup] added DREVOPS_IMAGE_REGISTRY=$DEFAULT_REGISTRY to .env.local"
  added_env=1
fi
if ! grep -qE '^DREVOPS_IMAGE_NAMESPACE=' "$PROJECT/.env.local"; then
  printf 'DREVOPS_IMAGE_NAMESPACE=%s\n' "$NAMESPACE" >> "$PROJECT/.env.local"
  echo "[setup] added DREVOPS_IMAGE_NAMESPACE=$NAMESPACE to .env.local"
  added_env=1
fi
if [ "$added_env" -eq 0 ]; then
  echo "[setup] DREVOPS_IMAGE_REGISTRY + DREVOPS_IMAGE_NAMESPACE already set in .env.local — skipping"
fi

echo
echo "[setup] DONE."
echo
echo "Next steps:"
echo "  1. If you haven't already, in this registry app:"
echo "       cd $SCRIPT_DIR"
echo "       ./install.sh                 # add registry.docker.amazee.io to insecure-registries"
echo "       ./fix-docker-address-pools.sh   # optional but recommended for dev machines"
echo "       docker compose up -d"
echo "  2. In $PROJECT:"
echo "       ahoy up                      # get a stack running"
echo "       ahoy image-publish           # snapshot cli + db to the registry"
echo "       ahoy worktree fast-up <branch>   # spin up a new branch from the snapshot"
