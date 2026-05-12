#!/usr/bin/env bash
#
# Publish the current stack's app + DB images to the local Docker registry.
#
# Two subcommands:
#   all [tag]   tag + push the app image, then snapshot the DB into an image
#   db  [tag]   DB snapshot only (used by `ahoy db:save`)
#
# DB snapshot approach mirrors the vortex tooling: dump the running DB via
# drush, restore into a custom mysql:8.4 seeder image whose datadir lives at
# /home/db-data (outside the inherited VOLUME — see db-seeder/Dockerfile),
# clean-shutdown, COPY the resulting datadir into a new image layer, push.
#
# The seeder image itself is lazy-built and cached at <registry>/_seeder/mysql-8.4
# so every project shares the build cost.
#
# Env:
#   QUANT_IMAGE_REGISTRY    registry host (default: registry.docker.amazee.io)
#   QUANT_IMAGE_NAMESPACE   required — project namespace under the registry
#   COMPOSE_PROJECT_NAME    used to locate the running app image
#   KEEP_DUMP=1             keep .data/image-publish-<tag>.sql.gz after publish

set -euo pipefail

REGISTRY="${QUANT_IMAGE_REGISTRY:-registry.docker.amazee.io}"
NAMESPACE="${QUANT_IMAGE_NAMESPACE:-}"
PROJECT="${COMPOSE_PROJECT_NAME:-${PROJECT_NAME:-${PWD##*/}}}"

SEED_REPO="${REGISTRY}/_seeder/mysql-8.4"
SEED_TAG="latest"
SEED_IMAGE="${SEED_REPO}:${SEED_TAG}"

# The official mysql:8.4 image runs mysqld as UID 999 (the `mysql` user). We
# chown the seed data dir to that UID so mysqld can read its own datadir at
# runtime regardless of what UID the host happens to be using.
MYSQL_UID=999
MYSQL_GID=999

SUB="${1:-}"
case "$SUB" in
  all|db) shift ;;
  ""|help|-h|--help)
    cat <<EOF
Usage: $(basename "$0") <subcommand> [tag]

Subcommands:
  all [tag]   Publish app + db images (default tag = current branch).
  db  [tag]   Publish db image only.

Env: QUANT_IMAGE_REGISTRY, QUANT_IMAGE_NAMESPACE (required), COMPOSE_PROJECT_NAME.
EOF
    exit 0
    ;;
  *) echo "error: unknown subcommand '$SUB' (expected: all | db)" >&2; exit 2 ;;
esac

TAG="${1:-}"
if [ -z "$TAG" ]; then
  TAG="$(git rev-parse --abbrev-ref HEAD)"
fi
TAG="$(printf '%s' "$TAG" | sed -E 's#[^a-zA-Z0-9._-]+#-#g; s#^[-.]+##; s#[-.]+$##')"

[ -n "$NAMESPACE" ] || { echo "error: QUANT_IMAGE_NAMESPACE is not set (add to .env)" >&2; exit 1; }
[ -n "$TAG" ]       || { echo "error: empty tag after sanitization" >&2; exit 1; }

echo "[publish] registry:     $REGISTRY"
echo "[publish] namespace:    $NAMESPACE"
echo "[publish] project:      $PROJECT"
echo "[publish] tag:          $TAG"
echo "[publish] subcommand:   $SUB"
echo

# ---------------------------------------------------------------------------
# Preamble checks
# ---------------------------------------------------------------------------

echo "[publish] verifying registry is reachable at http://${REGISTRY}/v2/ ..."
if ! curl -sf "http://${REGISTRY}/v2/" >/dev/null; then
  echo "error: registry ${REGISTRY} is not reachable." >&2
  echo "       start it with: (cd <path-to>/vortex-worktrees && docker compose up -d)" >&2
  exit 1
fi

echo "[publish] verifying stack is running..."
APP_CID="$(docker compose ps -q app 2>/dev/null || true)"
if [ -z "$APP_CID" ]; then
  echo "error: app container is not running — run 'ahoy up' first" >&2
  exit 1
fi

echo "[publish] verifying drush bootstrap..."
if docker compose exec -T app /opt/drupal/bin/drush status --field=bootstrap 2>/dev/null | grep -q "Successful"; then
  echo "[publish] drush bootstrap OK"
else
  echo "[publish] WARNING: drush reports site is not bootstrapped — continuing anyway" >&2
fi
echo

# ---------------------------------------------------------------------------
# Seeder image: lazy build + push if not in the registry.
# ---------------------------------------------------------------------------

ensure_seeder_image() {
  echo "[publish] checking for seeder image $SEED_IMAGE"
  if docker manifest inspect "$SEED_IMAGE" >/dev/null 2>&1; then
    echo "[publish] seeder image already in registry — pulling locally"
    docker pull "$SEED_IMAGE"
    return
  fi

  local ctx="$(dirname "$0")/db-seeder"
  [ -f "$ctx/Dockerfile" ] || { echo "error: seeder context not found at $ctx" >&2; exit 1; }

  echo "[publish] seeder image absent — building from $ctx"
  docker build -t "$SEED_IMAGE" "$ctx"
  echo "[publish] pushing $SEED_IMAGE"
  docker push "$SEED_IMAGE"
}

# ---------------------------------------------------------------------------
# App publish — tag + push the running app image.
# ---------------------------------------------------------------------------

publish_app() {
  local app_src app_dst
  app_dst="${REGISTRY}/${NAMESPACE}/app:${TAG}"

  app_src="$(docker inspect --format '{{.Config.Image}}' "$APP_CID" 2>/dev/null || true)"
  if [ -z "$app_src" ]; then
    echo "error: could not resolve app image from running container $APP_CID" >&2
    exit 1
  fi
  echo "[publish] app image (running): $app_src"

  if ! docker image inspect "$app_src" >/dev/null 2>&1; then
    echo "error: local app image '$app_src' not found — run 'ahoy build' first" >&2
    exit 1
  fi

  echo "[publish] tagging app image: $app_src → $app_dst"
  docker tag "$app_src" "$app_dst"

  echo "[publish] pushing $app_dst"
  docker push "$app_dst"
}

# ---------------------------------------------------------------------------
# DB publish — drush dump → restore into seeder → bake → push.
# ---------------------------------------------------------------------------

publish_db() {
  ensure_seeder_image

  local db_dst="${REGISTRY}/${NAMESPACE}/db:${TAG}"
  local dump_rel=".data/image-publish-${TAG}.sql.gz"
  local dump_host="${PWD}/${dump_rel}"
  local side_name="image-publish-seed-${NAMESPACE//[^a-zA-Z0-9_.-]/_}-${TAG//[^a-zA-Z0-9_.-]/_}-$$"
  local build_ctx="$(mktemp -d)"

  cleanup() {
    if [ -z "${KEEP_DUMP:-}" ]; then
      rm -f "$dump_host" 2>/dev/null || true
    fi
    [ -d "$build_ctx" ] && rm -rf "$build_ctx" 2>/dev/null || true
    if docker inspect "$side_name" >/dev/null 2>&1; then
      docker rm -f "$side_name" >/dev/null 2>&1 || true
    fi
  }
  trap cleanup EXIT

  mkdir -p "$(dirname "$dump_host")"
  rm -f "$dump_host"

  # /import is mounted read-only in quant's override, so we dump to stdout
  # inside the container and gzip on the host. drush sql:dump without
  # --result-file streams to stdout. --extra-dump tames mysqldump for the
  # mysql 8.4 / mariadb seeder interplay.
  echo "[publish] dumping DB via 'drush sql:dump' → $dump_rel (can take a minute)"
  if ! docker compose exec -T app /opt/drupal/bin/drush sql:dump \
         --extra-dump='--no-tablespaces --skip-ssl' \
       | gzip > "$dump_host"; then
    echo "error: drush sql:dump failed" >&2
    exit 1
  fi
  if [ ! -s "$dump_host" ]; then
    echo "error: SQL dump is empty or missing at $dump_host" >&2
    exit 1
  fi
  echo "[publish] dump size: $(du -h "$dump_host" | cut -f1)"

  local seed_data_dir="$build_ctx/mysql-data"
  local seed_data_path_in_container="/home/db-data"
  mkdir -p "$seed_data_dir"
  chmod 0777 "$seed_data_dir"

  echo "[publish] starting seeder side container: $side_name (datadir bind-mounted to host)"
  docker run -d --name "$side_name" \
    -v "${seed_data_dir}:${seed_data_path_in_container}" \
    -e MYSQL_DATABASE=drupal \
    -e MYSQL_USER=drupal \
    -e MYSQL_PASSWORD=drupal \
    -e MYSQL_ROOT_PASSWORD=drupal \
    "$SEED_IMAGE" >/dev/null

  echo "[publish] waiting for seeder mysql to accept connections..."
  local ready=0
  for _ in $(seq 1 60); do
    if docker exec "$side_name" sh -c 'mysqladmin ping -h 127.0.0.1 -udrupal -pdrupal --silent >/dev/null 2>&1'; then
      ready=1; break
    fi
    sleep 2
  done
  if [ "$ready" -ne 1 ]; then
    echo "error: seeder mysql did not become ready within 120s" >&2
    docker logs --tail 40 "$side_name" >&2 || true
    exit 1
  fi
  echo "[publish] seeder mysql is ready"

  echo "[publish] restoring dump into seeder (this can take a few minutes for big DBs)"
  gunzip -c "$dump_host" \
    | docker exec -i "$side_name" mysql -udrupal -pdrupal drupal

  echo "[publish] clean-shutting down seeder mysql so data is flushed to disk"
  docker stop -t 180 "$side_name" >/dev/null

  # The seeder ran as UID 999 (mysql), so the host-side bind mount now has files
  # owned by 999:999. That happens to be exactly what the consumer's mysqld
  # needs, but mode bits can be tight (700 on data files); normalize permissively
  # so any compose USER override on the consumer side can still read.
  echo "[publish] normalizing perms on seed dir (uid=${MYSQL_UID}, gid=${MYSQL_GID}, mode=a+rwX)"
  docker run --rm -v "${seed_data_dir}:/data" alpine sh -c \
    "chown -R ${MYSQL_UID}:${MYSQL_GID} /data && chmod -R a+rwX /data"

  echo "[publish] seeded data dir size: $(du -sh "$seed_data_dir" | cut -f1)"
  if [ "$(du -sk "$seed_data_dir" | cut -f1)" -lt 100 ]; then
    echo "error: seed data dir is suspiciously small — restore likely failed" >&2
    ls -la "$seed_data_dir" >&2 || true
    exit 1
  fi

  cat > "$build_ctx/Dockerfile" <<EOF
FROM ${SEED_IMAGE}
USER root
COPY --chown=${MYSQL_UID}:${MYSQL_GID} mysql-data ${seed_data_path_in_container}
USER mysql
CMD ["mysqld", "--datadir=${seed_data_path_in_container}"]
EOF

  echo "[publish] building $db_dst (FROM $SEED_IMAGE, data baked into ${seed_data_path_in_container})"
  docker build -t "$db_dst" "$build_ctx"

  echo "[publish] pushing $db_dst"
  docker push "$db_dst"
}

# ---------------------------------------------------------------------------
# Dispatch
# ---------------------------------------------------------------------------

case "$SUB" in
  all)
    publish_app
    publish_db
    ;;
  db)
    publish_db
    ;;
esac

echo
echo "[publish] DONE. Images pushed:"
case "$SUB" in
  all) echo "  ${REGISTRY}/${NAMESPACE}/app:${TAG}"; echo "  ${REGISTRY}/${NAMESPACE}/db:${TAG}" ;;
  db)  echo "  ${REGISTRY}/${NAMESPACE}/db:${TAG}" ;;
esac
echo
echo "View: http://drevops-registry.docker.amazee.io"
