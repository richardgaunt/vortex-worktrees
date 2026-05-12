#!/usr/bin/env bash
#
# Manage ahoy worktree instances for a quant-drupal-scaffold project.
#
# Each instance is a git worktree (created via `git gtr new`) with its own
# docker-compose stack, routed by pygmy to a dedicated *.docker.amazee.io URL.
# Worktree creation, file copying, and registration are delegated to gtr —
# this script wires the docker / ahoy / cache plumbing around it.
#
# Dispatched by .ahoy.worktree.yml — end users invoke through
# `ahoy worktree <subcommand>` rather than calling this script directly.
#
# Project identity is read from the main worktree's .env (PROJECT_NAME).
# Override via environment variables (set in the project's .env if desired):
#
#   WORKTREE_INSTANCE_PREFIX   prefix used for container/compose names
#                              (default: PROJECT_NAME from main's .env)
#   WORKTREE_CACHE_NAMESPACE   namespace used to name shared cache volumes
#                              (default: <prefix> with non-word chars → "_")

set -euo pipefail

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

main_worktree_path() {
  git worktree list --porcelain | awk '/^worktree /{print $2; exit}'
}

_read_env_var() {
  # Read KEY from a .env-style file, last definition wins, strip quotes.
  local key="$1" file="$2"
  [ -f "$file" ] || return 0
  grep -E "^${key}=" "$file" 2>/dev/null | tail -n 1 | cut -d= -f2- | tr -d '"' | tr -d "'"
}

read_main_env_var() {
  local key="$1" main val
  main="$(main_worktree_path)"
  val="$(_read_env_var "$key" "$main/.env")"
  if [ -z "$val" ]; then
    # Fallback: project basename (matches the registry setup script's default).
    if [ "$key" = "PROJECT_NAME" ] || [ "$key" = "COMPOSE_PROJECT_NAME" ]; then
      val="$(basename "$main")"
    fi
  fi
  printf '%s' "$val"
}

_volume_safe() {
  printf '%s' "$1" | sed -E 's#[^A-Za-z0-9]+#_#g; s#^_+##; s#_+$##'
}

sanitize() {
  # Lowercase, non-alnum → `-`, collapse, trim. Caps at 32 chars to match the
  # postcreate hook's identical sanitize so URL/project tokens line up.
  printf '%s' "$1" \
    | tr '[:upper:]' '[:lower:]' \
    | sed -E 's#[^a-z0-9]+#-#g; s#^-+##; s#-+$##' \
    | cut -c1-32 \
    | sed -E 's#-+$##'
}

INSTANCE_PREFIX="${WORKTREE_INSTANCE_PREFIX:-$(read_main_env_var PROJECT_NAME)}"
if [ -z "$INSTANCE_PREFIX" ]; then
  INSTANCE_PREFIX="$(basename "$(main_worktree_path)")"
fi
CACHE_NS="${WORKTREE_CACHE_NAMESPACE:-$(_volume_safe "$INSTANCE_PREFIX")}"
CACHE_VOLUMES=("${CACHE_NS}_composer_cache" "${CACHE_NS}_npm_cache")

usage() {
  cat <<EOF
Usage: ahoy worktree <subcommand> [args]

Subcommands:
  new <branch>                    Create a worktree via 'git gtr new', then run the full first-time
                                  build chain (compose up --build + composer install + provision).
  build <branch>                  Run the full first-time build chain for an existing worktree
                                  (idempotent — re-runs composer install + provision).
  spinup <branch> [--from=<t>]   Create a worktree and spin it up from prebuilt app + db images
                                  in the local registry. Default --from tag is the main repo's
                                  current branch.
  ls                              List all worktree instances and their status.
  up <branch>                     Start the docker stack for <branch> (no build, no provision).
  stop <branch>                   Stop the docker stack for <branch>.
  provision <branch>              Run 'ahoy provision' inside the worktree for <branch>.
  composer <branch> <args...>     Run 'ahoy composer <args...>' inside the worktree for <branch>.
  db-load <branch> <tag>          Pull a prebuilt DB image and restart the db service from it.
  clear-cache                     Remove this project's composer + npm cache volumes.
  rm <branch>                     Tear the stack down and remove the worktree for <branch>.

Project identity (auto-derived — override via env vars if needed):
  instance prefix:  ${INSTANCE_PREFIX}
  cache volumes:    ${CACHE_VOLUMES[0]}, ${CACHE_VOLUMES[1]}

Instance URLs are http://<prefix>-<safe-branch>.docker.amazee.io (set by the
postcreate hook — see scripts/worktrees/worktree-postcreate.sh).
EOF
}

require_branch_arg() {
  if [ -z "${1:-}" ]; then
    echo "error: branch name required" >&2
    usage >&2
    exit 2
  fi
}

resolve_safe_name() {
  local safe
  safe="$(sanitize "$1")"
  if [ -z "$safe" ]; then
    echo "error: branch name is empty after sanitization: '$1'" >&2
    exit 2
  fi
  echo "$safe"
}

# Look up the path of an existing worktree by branch name. Robust against
# gtr's folder-naming choices (we don't depend on knowing the path layout —
# we ask git directly).
worktree_dir_for_branch() {
  local branch="$1" main
  main="$(main_worktree_path)"
  git -C "$main" worktree list --porcelain | awk -v b="refs/heads/$branch" '
    $1 == "worktree" { p = $2 }
    $1 == "branch" && $2 == b { print p; found = 1; exit }
    END { if (!found) exit 1 }
  '
}

project_name_for_worktree() {
  # Read the worktree's actual COMPOSE_PROJECT_NAME/PROJECT_NAME after the
  # postcreate hook has rewritten it. Falls back to "<prefix>-<safe>" if .env
  # is missing — which would indicate a half-created worktree.
  local wt="$1" safe="$2"
  local val
  val="$(_read_env_var COMPOSE_PROJECT_NAME "$wt/.env")"
  if [ -z "$val" ] || [ "$val" = '${PROJECT_NAME}' ]; then
    val="$(_read_env_var PROJECT_NAME "$wt/.env")"
  fi
  if [ -z "$val" ]; then
    val="${INSTANCE_PREFIX}-${safe}"
  fi
  printf '%s' "$val"
}

url_for_project() {
  printf 'http://%s.docker.amazee.io' "$1"
}

ensure_cache_volumes() {
  for v in "${CACHE_VOLUMES[@]}"; do
    if ! docker volume inspect "$v" >/dev/null 2>&1; then
      echo "[worktree] creating shared cache volume: $v"
      docker volume create "$v" >/dev/null
    fi
  done
}

# Cache override: mounts shared composer + npm caches into the `app` service.
# Quant's app container runs apache+php, with composer installed at
# /opt/drupal/composer; composer's default cache lives at ~/.composer/cache.
# We pin COMPOSER_CACHE_DIR + NPM_CONFIG_CACHE to dedicated paths so the
# mount is unambiguous.
write_cache_override() {
  local wt="$1"
  cat > "$wt/docker-compose.override.local.yml" <<EOF
# Generated by ahoy worktree — do not edit.
# Mounts per-project shared cache volumes so composer/npm downloads are reused
# across worktrees of this project. To reset: ahoy worktree clear-cache

services:
  app:
    environment:
      COMPOSER_CACHE_DIR: /tmp/composer-cache
      NPM_CONFIG_CACHE: /tmp/npm-cache
    volumes:
      - ${CACHE_VOLUMES[0]}:/tmp/composer-cache
      - ${CACHE_VOLUMES[1]}:/tmp/npm-cache

volumes:
  ${CACHE_VOLUMES[0]}:
    external: true
  ${CACHE_VOLUMES[1]}:
    external: true
EOF
}

# Ensure the worktree's COMPOSE_FILE includes our cache override (and the
# spinup worktree-compose override, if present). Splices into any existing
# value the user / quant scaffold already set — compose merges in order, so
# our overrides must come LAST to take effect.
ensure_compose_file_env() {
  local wt="$1"
  local env_file="$wt/.env"
  local must_have=("docker-compose.override.local.yml")
  if [ -f "$wt/docker-compose.worktree.yml" ]; then
    must_have+=("docker-compose.worktree.yml")
  fi

  local existing
  existing="$(_read_env_var COMPOSE_FILE "$env_file")"

  if [ -z "$existing" ]; then
    local files="docker-compose.yml:docker-compose.override.yml"
    local layer
    for layer in "${must_have[@]}"; do
      files="${files}:${layer}"
    done
    printf '\n# Added by ahoy worktree — layers cache + worktree overrides on top of the base compose stack.\nCOMPOSE_FILE=%s\n' "$files" >> "$env_file"
    return 0
  fi

  # Splice missing layers onto whatever the user already had.
  local appended="$existing"
  local layer added=0
  for layer in "${must_have[@]}"; do
    case ":${appended}:" in
      *":${layer}:"*) ;;
      *) appended="${appended}:${layer}"; added=1 ;;
    esac
  done

  if [ "$added" -eq 0 ]; then
    return 0
  fi

  local tmp; tmp="$(mktemp)"
  awk -v new="$appended" '
    /^COMPOSE_FILE=/ { print "COMPOSE_FILE=" new; replaced = 1; next }
    { print }
  ' "$env_file" > "$tmp"
  mv "$tmp" "$env_file"
  echo "[worktree] spliced worktree compose layers into existing COMPOSE_FILE"
}

# ---------------------------------------------------------------------------
# Custom hook runner — mirrors the vortex side so users get an extension point.
# ---------------------------------------------------------------------------

run_custom_hooks() {
  local wt="$1" branch="$2" safe="$3"
  local project; project="$(project_name_for_worktree "$wt" "$safe")"
  local url;     url="$(url_for_project "$project")"
  local custom_dir="$wt/scripts/worktrees/custom"

  [ -d "$custom_dir" ] || return 0

  local scripts=()
  local f
  for f in "$custom_dir"/*.sh; do
    [ -f "$f" ] && scripts+=("$f")
  done
  [ "${#scripts[@]}" -gt 0 ] || return 0

  echo "[worktree] running ${#scripts[@]} custom hook(s) from scripts/worktrees/custom/"
  for f in "${scripts[@]}"; do
    [ -x "$f" ] || chmod +x "$f" 2>/dev/null || true
    echo "[worktree] → $(basename "$f")"
    (
      cd "$wt" && \
      WORKTREE_PATH="$wt" \
      WORKTREE_BRANCH="$branch" \
      WORKTREE_SAFE_NAME="$safe" \
      WORKTREE_PROJECT="$project" \
      WORKTREE_URL="$url" \
        bash "$f"
    ) || echo "[worktree] WARN: custom hook '$(basename "$f")' exited non-zero — continuing" >&2
  done
}

# ---------------------------------------------------------------------------
# Subcommands
# ---------------------------------------------------------------------------

cmd_new() {
  require_branch_arg "${1:-}"
  local branch="$1"

  if worktree_dir_for_branch "$branch" >/dev/null 2>&1; then
    local existing; existing="$(worktree_dir_for_branch "$branch")"
    echo "error: worktree for '$branch' already exists at $existing" >&2
    echo "hint: 'ahoy worktree up $branch' to (re)start it, or 'ahoy worktree rm $branch' first" >&2
    exit 1
  fi

  echo "[worktree] creating worktree via 'git gtr new $branch'"
  # gtr runs the .gtr.yml postCreate hook (worktree-postcreate.sh), which:
  #   - rewrites PROJECT_NAME / COMPOSE_PROJECT_NAME in the worktree's .env,
  #   - calls 'ahoy worktree build <branch>' which sets up cache + compose
  #     overrides and runs the full quant build chain (composer install +
  #     ahoy provision).
  git gtr new "$branch" --yes
}

# First-time bring-up of a worktree: wire cache volumes + compose overrides,
# then run quant's `ahoy build` (which itself runs docker compose up --build,
# composer install, and ahoy provision). Idempotent — safe to re-run.
cmd_build() {
  require_branch_arg "${1:-}"
  local branch="$1"
  local wt
  if ! wt="$(worktree_dir_for_branch "$branch")"; then
    echo "[worktree] no worktree for '$branch' — creating it via 'git gtr new' first"
    cmd_new "$branch"
    return
  fi
  local safe; safe="$(resolve_safe_name "$branch")"
  ensure_cache_volumes
  write_cache_override "$wt"
  ensure_compose_file_env "$wt"
  (cd "$wt" && AHOY_CONFIRM_RESPONSE=y ahoy build)
  run_custom_hooks "$wt" "$branch" "$safe"
}

cmd_ls() {
  local main
  main="$(main_worktree_path)"

  printf '%-40s %-60s %-10s %s\n' "BRANCH" "URL" "STATUS" "PATH"
  git -C "$main" worktree list --porcelain | awk '
    $1 == "worktree" { p = $2 }
    $1 == "branch"   { b = $2; sub(/^refs\/heads\//, "", b); print p "\t" b }
  ' | while IFS=$'\t' read -r wt branch; do
    [ "$wt" = "$main" ] && continue
    local safe project url status
    safe="$(sanitize "$branch")"
    project="$(project_name_for_worktree "$wt" "$safe")"
    url="$(url_for_project "$project")"
    status="stopped"
    if stack_is_running "$wt"; then
      status="running"
    fi
    printf '%-40s %-60s %-10s %s\n' "$branch" "$url" "$status" "$wt"
  done
}

stack_is_running() {
  local wt="$1"
  local count
  count="$(cd "$wt" && docker compose ps -q 2>/dev/null | wc -l | tr -d ' ')"
  [ "${count:-0}" -gt 0 ]
}

no_worktree_error() {
  local branch="$1"
  echo "error: no worktree for '$branch' — create it first with 'ahoy worktree new $branch'" >&2
  exit 1
}

cmd_up() {
  require_branch_arg "${1:-}"
  local branch="$1"
  local wt
  if ! wt="$(worktree_dir_for_branch "$branch")"; then
    echo "[worktree] no worktree for '$branch' — run 'ahoy worktree new $branch' first"
    exit 1
  fi
  local safe; safe="$(resolve_safe_name "$branch")"
  ensure_cache_volumes
  write_cache_override "$wt"
  ensure_compose_file_env "$wt"
  (cd "$wt" && ahoy up)
}

cmd_stop() {
  require_branch_arg "${1:-}"
  local wt; wt="$(worktree_dir_for_branch "$1")" || no_worktree_error "$1"
  (cd "$wt" && ahoy stop)
}

cmd_provision() {
  require_branch_arg "${1:-}"
  local wt; wt="$(worktree_dir_for_branch "$1")" || no_worktree_error "$1"
  shift
  (cd "$wt" && ahoy provision "$@")
}

cmd_composer() {
  require_branch_arg "${1:-}"
  local wt; wt="$(worktree_dir_for_branch "$1")" || no_worktree_error "$1"
  shift
  (cd "$wt" && ahoy composer "$@")
}

cmd_clear_cache() {
  local present=()
  for v in "${CACHE_VOLUMES[@]}"; do
    if docker volume inspect "$v" >/dev/null 2>&1; then
      present+=("$v")
    fi
  done
  if [ "${#present[@]}" -eq 0 ]; then
    echo "[worktree] no cache volumes exist for this project — nothing to do"
    return 0
  fi

  echo "[worktree] the following cache volumes will be removed:"
  printf '  - %s\n' "${present[@]}"
  local response="${AHOY_CONFIRM_RESPONSE:-}"
  if [ -z "$response" ]; then
    read -r -p ">> Proceed? [y/N] " response
  fi
  case "$response" in
    y|Y|yes|true) ;;
    *) echo "aborted"; return 1 ;;
  esac

  for v in "${present[@]}"; do
    if docker volume rm "$v" >/dev/null 2>&1; then
      echo "[worktree] removed $v"
    else
      echo "[worktree] ERROR: could not remove $v — is a running container using it?" >&2
      echo "            stop any stack that mounts it (ahoy worktree stop <branch>) and retry" >&2
      return 1
    fi
  done
  echo "[worktree] done. Next build/spinup/up will recreate empty volumes and repopulate them."
}

# Sanitize a string to a valid docker image tag (a..z A..Z 0..9 . _ - allowed).
sanitize_tag() {
  printf '%s' "$1" | sed -E 's#[^a-zA-Z0-9._-]+#-#g; s#^[-.]+##; s#[-.]+$##'
}

# Generate the docker-compose.worktree.yml that:
#   - overrides db.image to a prebuilt mysql data image,
#   - clears the app build (we use a pulled image instead),
#   - re-sets URL env vars using ${PROJECT_NAME} so docker-compose interpolates
#     from the worktree's .env (the base override.yml has the install-time
#     literal which would otherwise pin the URL to the parent project),
#   - strips the 8080:80 host port binding so multiple worktrees can coexist.
#
# Pygmy's haproxy still routes http://<PROJECT_NAME>.docker.amazee.io to the
# container thanks to the lagoon.localdev.* labels (kept from override.yml).
write_worktree_compose_override() {
  local wt="$1" app_image="$2" db_image="$3"
  cat > "$wt/docker-compose.worktree.yml" <<EOF
# Generated by ahoy worktree spinup — do not edit.
# Layers on top of docker-compose.yml + docker-compose.override.yml when
# COMPOSE_FILE includes this file (set in the worktree's .env).

services:
  app:
    image: ${app_image}
    build: !reset null
    ports: !reset []
    environment:
      LAGOON_LOCALDEV_URL: http://\${PROJECT_NAME}.docker.amazee.io
      DRUSH_OPTIONS_URI: http://\${PROJECT_NAME}.docker.amazee.io
      PHP_IDE_CONFIG: serverName=\${PROJECT_NAME}.docker.amazee.io

  db:
    image: ${db_image}
EOF
}

cmd_spinup() {
  require_branch_arg "${1:-}"
  local branch="$1"
  shift || true
  local from_tag=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --from=*) from_tag="${1#--from=}" ;;
      --from)   from_tag="${2:-}"; shift || true ;;
      *)        echo "error: unknown argument: $1" >&2; exit 2 ;;
    esac
    shift || true
  done
  if [ -z "$from_tag" ]; then
    from_tag="$(git -C "$(main_worktree_path)" symbolic-ref --short HEAD 2>/dev/null || echo main)"
    echo "[spinup] --from not specified; defaulting to main repo's current branch: $from_tag"
  fi
  from_tag="$(sanitize_tag "$from_tag")"
  [ -n "$from_tag" ] || { echo "error: could not resolve a base tag" >&2; exit 2; }

  if worktree_dir_for_branch "$branch" >/dev/null 2>&1; then
    local existing; existing="$(worktree_dir_for_branch "$branch")"
    echo "error: worktree already exists at $existing" >&2
    echo "hint: 'ahoy worktree up $branch' to start it normally," >&2
    echo "      or 'ahoy worktree rm $branch' first to re-spinup from a fresh image" >&2
    exit 1
  fi

  local registry namespace
  registry="$(read_main_env_var QUANT_IMAGE_REGISTRY)"
  namespace="$(read_main_env_var QUANT_IMAGE_NAMESPACE)"
  [ -n "$registry" ]  || { echo "error: QUANT_IMAGE_REGISTRY not set in main's .env" >&2; exit 1; }
  [ -n "$namespace" ] || { echo "error: QUANT_IMAGE_NAMESPACE not set in main's .env" >&2; exit 1; }

  local app_remote="${registry}/${namespace}/app:${from_tag}"
  local db_remote="${registry}/${namespace}/db:${from_tag}"

  echo "[spinup] branch:     $branch"
  echo "[spinup] from-tag:   $from_tag"
  echo "[spinup] app image:  $app_remote"
  echo "[spinup] db image:   $db_remote"
  echo

  echo "[spinup] verifying images exist in registry..."
  if ! docker manifest inspect "$app_remote" >/dev/null 2>&1; then
    echo "error: app image '$app_remote' not found in registry" >&2
    echo "hint: publish from the base branch first: 'ahoy image-publish $from_tag'" >&2
    exit 1
  fi
  if ! docker manifest inspect "$db_remote" >/dev/null 2>&1; then
    echo "error: db image '$db_remote' not found in registry" >&2
    echo "hint: publish from the base branch first: 'ahoy image-publish $from_tag'" >&2
    exit 1
  fi

  # Create the worktree WITHOUT running the hook — we need to add the worktree
  # compose override + extra env vars before the postcreate's `ahoy worktree up`
  # would otherwise start the stack with the wrong image.
  echo "[spinup] creating worktree via 'git gtr new --no-hooks $branch'"
  git gtr new "$branch" --no-hooks --yes

  local wt; wt="$(worktree_dir_for_branch "$branch")" || {
    echo "error: gtr created a worktree but git can't see it for branch '$branch'" >&2
    exit 1
  }
  local safe; safe="$(resolve_safe_name "$branch")"

  echo "[spinup] writing docker-compose.worktree.yml override"
  write_worktree_compose_override "$wt" "$app_remote" "$db_remote"

  # Append spinup-specific env vars BEFORE postcreate runs — postcreate rewrites
  # PROJECT_NAME and we want everything in one tidy .env.
  echo "[spinup] recording image refs + COMPOSE_FILE in worktree .env"
  {
    echo ""
    echo "# Added by ahoy worktree spinup"
    echo "QUANT_APP_DOCKER_IMAGE=$app_remote"
    echo "QUANT_DB_DOCKER_IMAGE=$db_remote"
  } >> "$wt/.env"

  ensure_cache_volumes
  write_cache_override "$wt"
  ensure_compose_file_env "$wt"

  echo "[spinup] running postcreate hook with --no-build"
  (cd "$wt" && bash scripts/worktrees/worktree-postcreate.sh --no-build)

  echo "[spinup] pulling $app_remote and $db_remote"
  docker pull "$app_remote"
  docker pull "$db_remote"

  echo "[spinup] bringing stack up"
  (cd "$wt" && ahoy up)

  # Provision step. If a .data/db.sql was copied with the worktree, run the
  # full database-mode provision (which drops + imports + safe_deploy). If not,
  # the baked DB image is the source of truth — just deploy.
  if [ -f "$wt/.data/db.sql" ]; then
    echo "[spinup] .data/db.sql present — running 'ahoy provision' (database mode)"
    (cd "$wt" && QUANT_PROVISION_TYPE=database ahoy provision) || \
      echo "[spinup] WARN: ahoy provision failed — investigate; the baked DB image is still in place." >&2
  else
    echo "[spinup] running 'ahoy drush deploy' against the baked DB"
    (cd "$wt" && ahoy drush deploy -y) || {
      echo "[spinup] WARN: 'ahoy drush deploy' failed (likely empty config sync) — falling back to updb + cr" >&2
      (cd "$wt" && ahoy drush updb -y) || true
      (cd "$wt" && ahoy drush cr) || true
    }
  fi

  run_custom_hooks "$wt" "$branch" "$safe"

  local project; project="$(project_name_for_worktree "$wt" "$safe")"
  echo
  echo "[spinup] DONE. Access at: $(url_for_project "$project")"
}

cmd_db_load() {
  require_branch_arg "${1:-}"
  local branch="$1" tag="${2:-}"
  if [ -z "$tag" ]; then
    echo "error: db-load requires <branch> <tag>" >&2
    exit 2
  fi
  tag="$(sanitize_tag "$tag")"
  local wt; wt="$(worktree_dir_for_branch "$branch")" || no_worktree_error "$branch"

  local registry namespace
  registry="$(read_main_env_var QUANT_IMAGE_REGISTRY)"
  namespace="$(read_main_env_var QUANT_IMAGE_NAMESPACE)"
  [ -n "$registry" ]  || { echo "error: QUANT_IMAGE_REGISTRY not set in main's .env" >&2; exit 1; }
  [ -n "$namespace" ] || { echo "error: QUANT_IMAGE_NAMESPACE not set in main's .env" >&2; exit 1; }

  local db_remote="${registry}/${namespace}/db:${tag}"
  echo "[db-load] target: $db_remote"

  if ! docker manifest inspect "$db_remote" >/dev/null 2>&1; then
    echo "error: db image '$db_remote' not found in registry" >&2
    exit 1
  fi
  docker pull "$db_remote"

  # Make sure the worktree compose override exists and points db at the new tag.
  local app_image
  app_image="$(_read_env_var QUANT_APP_DOCKER_IMAGE "$wt/.env")"
  if [ -z "$app_image" ]; then
    # No app override yet — preserve the build flow. Generate a minimal db-only override.
    cat > "$wt/docker-compose.worktree.yml" <<EOF
# Generated by ahoy worktree db-load — do not edit.
services:
  db:
    image: ${db_remote}
EOF
  else
    write_worktree_compose_override "$wt" "$app_image" "$db_remote"
  fi

  # Update / insert QUANT_DB_DOCKER_IMAGE in the worktree's .env.
  local tmp; tmp="$(mktemp)"
  awk -v new="$db_remote" '
    BEGIN { done = 0 }
    /^QUANT_DB_DOCKER_IMAGE=/ { print "QUANT_DB_DOCKER_IMAGE=" new; done = 1; next }
    { print }
    END { if (!done) print "QUANT_DB_DOCKER_IMAGE=" new }
  ' "$wt/.env" > "$tmp"
  mv "$tmp" "$wt/.env"

  ensure_compose_file_env "$wt"

  echo "[db-load] restarting db service"
  (cd "$wt" && docker compose up -d --force-recreate db)
  echo "[db-load] DONE"
}

cmd_rm() {
  require_branch_arg "${1:-}"
  local branch="$1"
  local wt; wt="$(worktree_dir_for_branch "$branch")" || no_worktree_error "$branch"

  local response="${AHOY_CONFIRM_RESPONSE:-}"
  if [ -z "$response" ]; then
    read -r -p ">> Tear down containers + volumes AND remove worktree at $wt? [y/N] " response
  fi
  case "$response" in
    y|Y|yes|true) ;;
    *) echo "aborted"; exit 1 ;;
  esac

  # `ahoy down:force` (quant) is the non-interactive teardown.
  (cd "$wt" && ahoy down:force) || (cd "$wt" && docker compose down --volumes --remove-orphans) || true

  # Delegate worktree removal to gtr (handles its own bookkeeping + dir cleanup).
  git gtr rm "$branch" --yes --force
  echo "[worktree] removed worktree for '$branch'"
}

# ---------------------------------------------------------------------------
# Dispatch
# ---------------------------------------------------------------------------

sub="${1:-}"
shift || true

case "$sub" in
  new)          cmd_new "$@" ;;
  build)        cmd_build "$@" ;;
  spinup)       cmd_spinup "$@" ;;
  ls)           cmd_ls "$@" ;;
  up)           cmd_up "$@" ;;
  stop)         cmd_stop "$@" ;;
  provision)    cmd_provision "$@" ;;
  composer)     cmd_composer "$@" ;;
  clear-cache)  cmd_clear_cache "$@" ;;
  db-load)      cmd_db_load "$@" ;;
  rm)           cmd_rm "$@" ;;
  ""|help|-h|--help) usage ;;
  *) echo "unknown subcommand: $sub" >&2; usage >&2; exit 2 ;;
esac
