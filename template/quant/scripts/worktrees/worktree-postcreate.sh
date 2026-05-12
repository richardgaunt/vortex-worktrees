#!/usr/bin/env bash
#
# Post-create hook for `git gtr new`, run automatically inside the freshly
# created worktree (cwd = worktree path).
#
# Responsibilities:
#   1. Derive SAFE_BRANCH from the worktree's current branch.
#   2. Rewrite the worktree's .env so PROJECT_NAME=<parent>-<safe-branch> —
#      this is what pygmy uses for the *.docker.amazee.io route AND what
#      docker compose uses for COMPOSE_PROJECT_NAME (so container + network
#      names track the worktree).
#   3. Warn if any `{{PROJECT_NAME}}` placeholders survived a botched install.
#   4. Hand control back to the orchestrator: `ahoy worktree build <branch>`
#      (run from the main worktree) — that wires up cache volumes + compose
#      overrides and then runs the full quant build cycle. Skipped when
#      --no-build / WORKTREE_POSTCREATE_NO_BUILD=1 is set (used by
#      `ahoy worktree spinup`, which writes a richer override first).
#
# Non-zero exit → gtr does not declare the worktree ready.

set -euo pipefail

NO_BUILD=0
case "${1:-}" in
  --no-up|--no-build) NO_BUILD=1 ;;
esac
if [ "${WORKTREE_POSTCREATE_NO_BUILD:-${WORKTREE_POSTCREATE_NO_UP:-0}}" = "1" ]; then
  NO_BUILD=1
fi

# ---------------------------------------------------------------------------
# Sanitize a string for use as a docker compose project / hostname token.
# Lowercase, replace non-alnum with hyphen, collapse runs, trim, cap at 32.
# Matches gtr's own folder-name sanitization rules.
# ---------------------------------------------------------------------------
sanitize() {
  printf '%s' "$1" \
    | tr '[:upper:]' '[:lower:]' \
    | sed -E 's#[^a-z0-9]+#-#g; s#^-+##; s#-+$##' \
    | cut -c1-32 \
    | sed -E 's#-+$##'
}

BRANCH="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
if [ -z "$BRANCH" ] || [ "$BRANCH" = "HEAD" ]; then
  echo "[postcreate] error: could not resolve a branch name from $(pwd)" >&2
  exit 1
fi

SAFE_BRANCH="$(sanitize "$BRANCH")"
[ -n "$SAFE_BRANCH" ] || { echo "[postcreate] error: empty branch name after sanitize ('$BRANCH')" >&2; exit 1; }

ENV_FILE=".env"
if [ ! -f "$ENV_FILE" ]; then
  echo "[postcreate] error: $ENV_FILE missing — was it included in gtr.copy.include?" >&2
  exit 1
fi

# Pull PROJECT_NAME from the just-copied .env (still the parent's value).
PARENT_PROJECT="$(grep -E '^PROJECT_NAME=' "$ENV_FILE" | tail -n 1 | cut -d= -f2- | tr -d '"' | tr -d "'")"
if [ -z "$PARENT_PROJECT" ]; then
  echo "[postcreate] error: PROJECT_NAME not set in $ENV_FILE" >&2
  exit 1
fi

# Idempotency guard: if PROJECT_NAME already ends in "-${SAFE_BRANCH}", leave it.
case "$PARENT_PROJECT" in
  *"-$SAFE_BRANCH")
    WT_PROJECT="$PARENT_PROJECT"
    echo "[postcreate] PROJECT_NAME already scoped to '$SAFE_BRANCH' — leaving as-is"
    ;;
  *)
    WT_PROJECT="${PARENT_PROJECT}-${SAFE_BRANCH}"
    echo "[postcreate] rewriting PROJECT_NAME: $PARENT_PROJECT → $WT_PROJECT"
    ;;
esac

# Rewrite PROJECT_NAME in-place. Use a portable sed (BSD + GNU friendly).
tmp="$(mktemp)"
awk -v new="$WT_PROJECT" '
  BEGIN { written = 0 }
  /^PROJECT_NAME=/ { print "PROJECT_NAME=" new; written = 1; next }
  { print }
  END { if (!written) print "PROJECT_NAME=" new }
' "$ENV_FILE" > "$tmp"
mv "$tmp" "$ENV_FILE"

# Write COMPOSE_PROJECT_NAME as a literal (the resolved $WT_PROJECT), not
# `${PROJECT_NAME}` — docker-compose's .env loader doesn't reliably expand
# var-against-var references inside .env across all v2 minor versions, and
# we already know the value at this point.
tmp="$(mktemp)"
awk -v new="$WT_PROJECT" '
  BEGIN { written = 0 }
  /^COMPOSE_PROJECT_NAME=/ { print "COMPOSE_PROJECT_NAME=" new; written = 1; next }
  { print }
  END { if (!written) print "COMPOSE_PROJECT_NAME=" new }
' "$ENV_FILE" > "$tmp"
mv "$tmp" "$ENV_FILE"

# Sanity check: surfacing unresolved template placeholders that the installer
# was supposed to replace. A `{{...}}` left over here means the worktree will
# boot with bad config.
if grep -rIln '{{PROJECT_NAME}}\|{{INSTALL_PROFILE}}\|{{PHP_VERSION}}\|{{TITLE}}' \
     --exclude-dir=.git --exclude-dir=node_modules --exclude-dir=vendor 2>/dev/null \
  | head -n 5 \
  | grep -q .; then
  echo "[postcreate] WARNING: unresolved template placeholders survived in the worktree:" >&2
  grep -rIln '{{PROJECT_NAME}}\|{{INSTALL_PROFILE}}\|{{PHP_VERSION}}\|{{TITLE}}' \
       --exclude-dir=.git --exclude-dir=node_modules --exclude-dir=vendor 2>/dev/null \
    | head -n 5 >&2
  echo "[postcreate] continuing, but the stack may misbehave — investigate the parent install" >&2
fi

echo "[postcreate] worktree ready at $(pwd)"
echo "[postcreate]   PROJECT_NAME = $WT_PROJECT"
echo "[postcreate]   URL          = http://${WT_PROJECT}.docker.amazee.io"

if [ "$NO_BUILD" -eq 1 ]; then
  echo "[postcreate] --no-build set — caller (likely 'ahoy worktree spinup') will drive the stack up"
  exit 0
fi

# Hand off to the orchestrator. `ahoy worktree build` (run from the main
# worktree) wires cache volumes + compose overrides, then runs the full quant
# build chain (`ahoy build` = `docker compose up --build` + `composer install`
# + `ahoy provision`). This is the equivalent of vortex's `ahoy worktree build`.
MAIN="$(git worktree list --porcelain | awk '/^worktree /{print $2; exit}')"
if [ -z "$MAIN" ]; then
  echo "[postcreate] error: could not locate the main worktree" >&2
  exit 1
fi

echo "[postcreate] running 'ahoy worktree build $BRANCH' from $MAIN"
(cd "$MAIN" && ahoy worktree build "$BRANCH")
