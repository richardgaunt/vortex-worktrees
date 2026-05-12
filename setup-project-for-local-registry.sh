#!/usr/bin/env bash
#
# Wire a Drupal project into the local Docker registry worktree workflow.
#
# Two flavours of Drupal scaffold are supported:
#
#   --type=vortex   DrevOps/Vortex projects (cli + mariadb, .env.local convention)
#   --type=quant    quant-drupal-scaffold projects (app + mysql, single .env)
#
# When --type is omitted the script auto-detects from the target project's
# layout. Ambiguous projects must declare a type explicitly.
#
# Both flavours:
#   - copy the appropriate template/<type>/* into the project
#   - append `worktree` + `image-publish` dispatcher entries to .ahoy.yml
#   - seed registry/namespace env vars (idempotent)
#
# Re-running upgrades an existing install without clobbering user-owned files.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATE_DIR="$SCRIPT_DIR/template"

DEFAULT_REGISTRY="registry.docker.amazee.io"

usage() {
  cat <<EOF
Usage: $(basename "$0") [--type=vortex|quant] <project-root>

Wires a Drupal project into the local Docker registry worktree workflow.

Flags:
  --type=vortex|quant   Target scaffold. If omitted, the script auto-detects:
                          - vortex: DREVOPS_/VORTEX_ env vars OR cli/mariadb services
                          - quant:  scripts/quant/ dir OR QUANT_ env vars OR app/db services
                        Ambiguous projects must declare --type explicitly.
  -h, --help            Show this help.

After running:
  ahoy up                              # bring the stack up
  ahoy image-publish                   # publish base images to the registry
  ahoy worktree spinup <branch>       # (vortex) spin up a worktree from images
  ahoy worktree new <branch>           # (quant)  spin up a fresh worktree
EOF
}

# ---------------------------------------------------------------------------
# Arg parsing
# ---------------------------------------------------------------------------

TYPE=""
PROJECT_INPUT=""
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help)    usage; exit 0 ;;
    --type)       TYPE="${2:-}"; shift ;;
    --type=*)     TYPE="${1#--type=}" ;;
    --)           shift; PROJECT_INPUT="${1:-}"; break ;;
    -*)           echo "error: unknown flag: $1" >&2; usage >&2; exit 2 ;;
    *)            PROJECT_INPUT="$1" ;;
  esac
  shift || true
done

if [ -z "$PROJECT_INPUT" ]; then
  usage >&2
  exit 2
fi
if [ ! -d "$PROJECT_INPUT" ]; then
  echo "error: '$PROJECT_INPUT' is not a directory" >&2
  exit 1
fi
PROJECT="$(cd "$PROJECT_INPUT" && pwd)"

if [ ! -f "$PROJECT/.ahoy.yml" ]; then
  echo "error: $PROJECT/.ahoy.yml not found — is this a Drupal scaffold project?" >&2
  exit 1
fi
if [ ! -f "$PROJECT/docker-compose.yml" ]; then
  echo "error: $PROJECT/docker-compose.yml not found — is this a Drupal scaffold project?" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# Auto-detect project type
# ---------------------------------------------------------------------------

detect_type() {
  local p="$1"
  local is_vortex=0 is_quant=0

  if grep -qE '^(DREVOPS_|VORTEX_)' "$p/.env" 2>/dev/null \
     || grep -qE '^(DREVOPS_|VORTEX_)' "$p/.env.local" 2>/dev/null; then
    is_vortex=1
  fi
  if grep -qE '^[[:space:]]*(cli|mariadb):' "$p/docker-compose.yml" 2>/dev/null; then
    is_vortex=1
  fi

  if [ -d "$p/scripts/quant" ]; then
    is_quant=1
  fi
  if grep -qE '^QUANT_' "$p/.env" 2>/dev/null; then
    is_quant=1
  fi
  # The quant compose has `app:` AND `db:` services — match both, since `app:`
  # alone is too generic and `db:` alone matches some Vortex variants.
  if grep -qE '^[[:space:]]*app:' "$p/docker-compose.yml" 2>/dev/null \
     && grep -qE '^[[:space:]]*db:' "$p/docker-compose.yml" 2>/dev/null; then
    is_quant=1
  fi

  if [ "$is_vortex" -eq 1 ] && [ "$is_quant" -eq 1 ]; then
    echo "ambiguous"
  elif [ "$is_vortex" -eq 1 ]; then
    echo "vortex"
  elif [ "$is_quant" -eq 1 ]; then
    echo "quant"
  else
    echo "unknown"
  fi
}

if [ -z "$TYPE" ]; then
  TYPE="$(detect_type "$PROJECT")"
  case "$TYPE" in
    vortex|quant)
      echo "[setup] auto-detected project type: $TYPE"
      ;;
    ambiguous)
      echo "error: project at $PROJECT matches BOTH vortex and quant heuristics — pass --type=vortex|quant explicitly" >&2
      exit 1
      ;;
    *)
      echo "error: could not auto-detect project type for $PROJECT — pass --type=vortex|quant explicitly" >&2
      exit 1
      ;;
  esac
fi

case "$TYPE" in
  vortex|quant) ;;
  *) echo "error: --type must be vortex or quant (got: $TYPE)" >&2; exit 2 ;;
esac

TYPE_TEMPLATE="$TEMPLATE_DIR/$TYPE"
if [ ! -d "$TYPE_TEMPLATE" ]; then
  echo "error: template directory not found at $TYPE_TEMPLATE" >&2
  exit 1
fi

NAMESPACE="$(basename "$PROJECT")"

echo "[setup] type:          $TYPE"
echo "[setup] project:       $PROJECT"
echo "[setup] namespace:     $NAMESPACE"
echo "[setup] registry:      $DEFAULT_REGISTRY"
echo

# ---------------------------------------------------------------------------
# Shared helpers
# ---------------------------------------------------------------------------

# Insert a YAML command block into <project>/.ahoy.yml's `commands:` map.
# Many ahoy.yml files have a trailing `entrypoint:` section; appending to EOF
# would put the new block outside `commands:` (YAML error). Insert before
# `entrypoint:` if present, else append.
insert_command_block() {
  local file="$1" marker="$2" block="$3" label="$4"
  if grep -qE "^[[:space:]]*${marker}:" "$file"; then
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

ensure_env_var() {
  local file="$1" key="$2" value="$3"
  if [ ! -f "$file" ]; then
    : > "$file"
  fi
  if grep -qE "^${key}=" "$file"; then
    return 1
  fi
  printf '%s=%s\n' "$key" "$value" >> "$file"
  return 0
}

# ---------------------------------------------------------------------------
# Vortex flow
# ---------------------------------------------------------------------------

setup_vortex_project() {
  mkdir -p "$PROJECT/scripts/worktrees"
  cp "$TYPE_TEMPLATE/scripts/worktrees/"*.sh "$PROJECT/scripts/worktrees/"
  chmod +x "$PROJECT/scripts/worktrees/"*.sh
  echo "[setup] copied core scripts → $PROJECT/scripts/worktrees/"

  if [ ! -d "$PROJECT/scripts/worktrees/custom" ]; then
    cp -r "$TYPE_TEMPLATE/scripts/worktrees/custom" "$PROJECT/scripts/worktrees/"
    chmod +x "$PROJECT/scripts/worktrees/custom/"*.sh 2>/dev/null || true
    echo "[setup] seeded scripts/worktrees/custom/ with example hook"
  else
    echo "[setup] scripts/worktrees/custom/ already exists — leaving user hooks alone"
  fi

  cp "$TYPE_TEMPLATE/.ahoy.worktree.yml" "$PROJECT/.ahoy.worktree.yml"
  echo "[setup] copied .ahoy.worktree.yml"

  local worktree_block='  worktree:
    usage: Manage parallel worktree instances. Run `ahoy worktree` to list subcommands.
    cmd: |
      if [ -f .ahoy.worktree.yml ]; then
        ahoy -f ".ahoy.worktree.yml" "$@"
      else
        echo ".ahoy.worktree.yml does not exist."
      fi'

  local image_publish_block='  image-publish:
    usage: Publish the current stack (cli + DB images) to the local Docker registry.
    cmd: ./scripts/worktrees/image-publish.sh "$@"'

  insert_command_block "$PROJECT/.ahoy.yml" worktree      "$worktree_block"      worktree
  insert_command_block "$PROJECT/.ahoy.yml" image-publish "$image_publish_block" image-publish

  if [ ! -f "$PROJECT/.env.local" ]; then
    : > "$PROJECT/.env.local"
    echo "[setup] created empty .env.local"
  fi

  if grep -qE '^DREVOPS_IMAGE_(REGISTRY|NAMESPACE)=' "$PROJECT/.env" 2>/dev/null; then
    echo "[setup] WARNING: DREVOPS_IMAGE_REGISTRY/NAMESPACE found in .env — move them to .env.local" >&2
    echo "                 (they shouldn't be committed to the repo / shipped to Lagoon)" >&2
  fi

  local added=0
  if ensure_env_var "$PROJECT/.env.local" DREVOPS_IMAGE_REGISTRY  "$DEFAULT_REGISTRY"; then
    echo "[setup] added DREVOPS_IMAGE_REGISTRY=$DEFAULT_REGISTRY to .env.local"
    added=1
  fi
  if ensure_env_var "$PROJECT/.env.local" DREVOPS_IMAGE_NAMESPACE "$NAMESPACE"; then
    echo "[setup] added DREVOPS_IMAGE_NAMESPACE=$NAMESPACE to .env.local"
    added=1
  fi
  [ "$added" -eq 0 ] && echo "[setup] DREVOPS_IMAGE_REGISTRY + DREVOPS_IMAGE_NAMESPACE already set in .env.local — skipping"
}

# ---------------------------------------------------------------------------
# Quant flow
# ---------------------------------------------------------------------------

setup_quant_project() {
  mkdir -p "$PROJECT/scripts/worktrees"

  cp "$TYPE_TEMPLATE/scripts/worktrees/"*.sh "$PROJECT/scripts/worktrees/"
  chmod +x "$PROJECT/scripts/worktrees/"*.sh
  echo "[setup] copied core scripts → $PROJECT/scripts/worktrees/"

  # Lazy-loaded seeder Dockerfile + context for the mysql data image.
  mkdir -p "$PROJECT/scripts/worktrees/db-seeder"
  cp "$TYPE_TEMPLATE/scripts/worktrees/db-seeder/Dockerfile" "$PROJECT/scripts/worktrees/db-seeder/Dockerfile"
  echo "[setup] copied db-seeder/Dockerfile → $PROJECT/scripts/worktrees/db-seeder/"

  cp "$TYPE_TEMPLATE/.ahoy.worktree.yml" "$PROJECT/.ahoy.worktree.yml"
  echo "[setup] copied .ahoy.worktree.yml"

  cp "$TYPE_TEMPLATE/.gtr.yml" "$PROJECT/.gtr.yml"
  echo "[setup] copied .gtr.yml"

  local worktree_block='  worktree:
    usage: Manage parallel worktree instances. Run `ahoy worktree` to list subcommands.
    cmd: |
      if [ -f .ahoy.worktree.yml ]; then
        ahoy -f ".ahoy.worktree.yml" "$@"
      else
        echo ".ahoy.worktree.yml does not exist."
      fi'

  local image_publish_block='  image-publish:
    usage: Publish the current stack (app + DB images) to the local Docker registry.
    cmd: ./scripts/worktrees/image-publish.sh all "$@"'

  local db_save_block='  db:save:
    usage: Snapshot the current DB into a pre-warmed image and push to the local registry.
    cmd: ./scripts/worktrees/image-publish.sh db "$@"'

  local db_load_block='  db:load:
    usage: Pull a pre-warmed DB image for <tag> and restart the db service from it.
    cmd: ./scripts/worktrees/worktree.sh db-load "$@"'

  insert_command_block "$PROJECT/.ahoy.yml" worktree      "$worktree_block"      worktree
  insert_command_block "$PROJECT/.ahoy.yml" image-publish "$image_publish_block" image-publish
  insert_command_block "$PROJECT/.ahoy.yml" "db:save"     "$db_save_block"       db:save
  insert_command_block "$PROJECT/.ahoy.yml" "db:load"     "$db_load_block"       db:load

  # Quant has no .env.local convention — registry / namespace go in .env.
  local added=0
  if ensure_env_var "$PROJECT/.env" QUANT_IMAGE_REGISTRY  "$DEFAULT_REGISTRY"; then
    echo "[setup] added QUANT_IMAGE_REGISTRY=$DEFAULT_REGISTRY to .env"
    added=1
  fi
  if ensure_env_var "$PROJECT/.env" QUANT_IMAGE_NAMESPACE "$NAMESPACE"; then
    echo "[setup] added QUANT_IMAGE_NAMESPACE=$NAMESPACE to .env"
    added=1
  fi
  # Quant ships PROJECT_NAME but not COMPOSE_PROJECT_NAME — write it as a
  # literal (read from the parent's PROJECT_NAME). Some compose minor versions
  # don't reliably expand `${PROJECT_NAME}` inside .env, and we already know
  # the value here.
  if ! grep -qE '^COMPOSE_PROJECT_NAME=' "$PROJECT/.env"; then
    local parent_project
    parent_project="$(grep -E '^PROJECT_NAME=' "$PROJECT/.env" | tail -n 1 | cut -d= -f2- | tr -d '"' | tr -d "'")"
    [ -n "$parent_project" ] || parent_project="$NAMESPACE"
    printf 'COMPOSE_PROJECT_NAME=%s\n' "$parent_project" >> "$PROJECT/.env"
    echo "[setup] added COMPOSE_PROJECT_NAME=$parent_project to .env"
    added=1
  fi
  [ "$added" -eq 0 ] && echo "[setup] QUANT_IMAGE_REGISTRY / NAMESPACE / COMPOSE_PROJECT_NAME already set in .env — skipping"

  # The worktree spinup path layers a generated docker-compose.worktree.yml in;
  # keep it out of git so it's worktree-local.
  if [ -f "$PROJECT/.gitignore" ] && ! grep -qE '^docker-compose\.worktree\.yml$' "$PROJECT/.gitignore"; then
    printf '\n# Worktree-local compose layer (generated by ahoy worktree spinup)\ndocker-compose.worktree.yml\n' >> "$PROJECT/.gitignore"
    echo "[setup] added docker-compose.worktree.yml to .gitignore"
  fi
}

case "$TYPE" in
  vortex) setup_vortex_project ;;
  quant)  setup_quant_project ;;
esac

echo
echo "[setup] DONE."
echo
echo "Next steps:"
echo "  1. If you haven't already, in this registry app:"
echo "       cd $SCRIPT_DIR"
echo "       ./install.sh                    # add registry.docker.amazee.io to insecure-registries"
echo "       ./fix-docker-address-pools.sh   # optional but recommended for dev machines"
echo "       docker compose up -d"
echo "  2. In $PROJECT:"
echo "       ahoy up                         # bring the stack up"
echo "       ahoy image-publish              # snapshot app + db to the registry"
if [ "$TYPE" = "vortex" ]; then
  echo "       ahoy worktree spinup <branch>   # spin up a new branch from the snapshot"
else
  echo "       ahoy worktree new <branch>      # fresh worktree (slow path)"
  echo "       ahoy worktree spinup <branch>   # fast worktree from prebuilt images"
fi
