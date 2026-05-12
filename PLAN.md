# Local Docker registry for fast Drupal worktree spin-up

## Problem

Every `ahoy worktree up <branch>` in civictheme repeats expensive work: building the
`cli` image (system deps, shipshape, npm globals), `composer install`, downloading
the DB dump, and full provisioning. For branches that share a base (e.g. `develop`),
the results are nearly identical — we're burning time rebuilding the same artifacts.

Goal: publish the heavy, reusable artifacts (cli image + DB-in-image) once from the
base branch, then let worktrees pull + drop code + do a light provision (`drush
deploy`, `npm run build`, `drush cr`).

The implementation must be **project-agnostic** — the registry itself is a shared
piece of infrastructure used by multiple Drupal monorepos.

## What's already in our favour

- DrevOps already supports DB-in-docker-image via `DREVOPS_DB_DOCKER_IMAGE`.
  `scripts/drevops/export-db-docker.sh` snapshots the running mariadb container to
  an image; `download-db-docker-registry.sh` pulls from a registry; `docker-compose.yml`
  uses that image as the mariadb build base.
- The `cli` image is built from `.docker/cli.dockerfile` via `docker compose build`.
  At runtime `/app` is bind-mounted from the host, so the image only needs to carry
  system deps / tooling — not per-branch code. This makes it highly reusable across
  branches built from the same base.
- Pygmy routes by `LAGOON_ROUTE`, independent of image source — no changes needed
  there.

## Architecture

```
                    ┌─────────────────────────────────┐
                    │ local-docker-registry (this app)│
                    │  - registry:2 on :5000          │
                    │  - registry-ui on :5001         │
                    │  - persistent volume            │
                    └────────────────┬────────────────┘
                                     │
     ┌───────────────────────────────┼───────────────────────────────┐
     │                               │                               │
     ▼                               ▼                               ▼
civictheme (base push)         another-drupal-project        worktrees (pull)
ahoy image-publish            ahoy image-publish             ahoy worktree spinup <br>
  → cli:develop                 → cli:main                     → pull + drop code
  → db:develop                  → db:main                      → drush deploy

Tags scheme: registry.docker.amazee.io/<project>/<artifact>:<ref>
  e.g.  registry.docker.amazee.io/civictheme-mono/cli:develop
        registry.docker.amazee.io/civictheme-mono/db:develop
```

## Phase 1 — Registry app (generic)

Deliverables in `~/work/consulting/apps/local-docker-registry/`:

1. **`docker-compose.yml`** — two services:
   - `registry`: `registry:2`, port `5000:5000`, volume `./data/registry` → `/var/lib/registry`
   - `ui` (optional but useful): `joxit/docker-registry-ui:main`, port `5001:80`, env to point at `registry:5000`
2. **`.env`** — registry config (storage path override, delete enabled, GC settings).
3. **`config.yml`** for registry — enable delete, schedule GC, set storage dir.
4. **`README.md`** — setup + ops (bring up, GC, insecure-registry config).
5. **Install script** — idempotent: creates `data/` dirs, writes `/etc/docker/daemon.json`
   insecure-registries entry (with `sudo`, backing up existing config), restarts docker
   daemon. Skip daemon changes if already present.
6. **systemd user unit** (optional) — `local-docker-registry.service` that runs
   `docker compose up -d` at login, so the registry survives reboots without manual
   ops. Alternative: a `restart: unless-stopped` in compose + just trust Docker's own
   restart policy.

**Decision point before implementing:** pygmy-routed HTTPS on
`registry.docker.amazee.io` (self-signed cert, trusted via
`insecure-registries`) vs. a public HTTPS setup with a real cert. The
pygmy-only path is what we've taken — 127.0.0.1-bound via pygmy's dnsmasq, no
external exposure.

## Phase 2 — Publish workflow (per-project)

Add to civictheme (and any future Drupal project that wants in):

1. **`.env` additions:**
   ```
   DREVOPS_IMAGE_REGISTRY=registry.docker.amazee.io
   DREVOPS_IMAGE_NAMESPACE=civictheme-mono
   ```
2. **`scripts/custom/image-publish.sh`** — takes a `<tag>` arg (e.g. `develop`):
   - Verify stack is running and healthy (nginx returns 200, drush status ok).
   - Tag + push `cli` image:
     ```
     docker tag ${COMPOSE_PROJECT_NAME} \
       ${DREVOPS_IMAGE_REGISTRY}/${DREVOPS_IMAGE_NAMESPACE}/cli:${tag}
     docker push ${DREVOPS_IMAGE_REGISTRY}/${DREVOPS_IMAGE_NAMESPACE}/cli:${tag}
     ```
   - Snapshot DB and push:
     ```
     DREVOPS_DB_EXPORT_DOCKER_IMAGE=${NAMESPACE}/db \
     DREVOPS_DB_EXPORT_DOCKER_REGISTRY=${REGISTRY} \
       ./scripts/drevops/export-db-docker.sh
     docker push ${REGISTRY}/${NAMESPACE}/db:${tag}
     ```
   - Record manifest (branch, commit SHA, timestamp, composer.lock hash, package-lock
     hash) into a small JSON blob tagged `:${tag}-manifest` — lets `spinup` detect
     when the prebuilt image is stale vs. the worktree's checkout.
3. **Ahoy wrapper** in `.ahoy.yml`:
   ```yaml
   image-publish:
     usage: Publish the current stack (cli image + DB) to the local registry.
     cmd: ./scripts/custom/image-publish.sh "$@"
   ```
4. **Cadence.** Start manual — you run `ahoy image-publish develop` whenever you want
   to refresh. Later: a cron or git hook on `develop` push.

## Phase 3 — Worktree fast-path

Extend `scripts/custom/worktree.sh` with a new subcommand:

```
ahoy worktree spinup <branch> [--from=develop]
```

Behaviour:

1. Create git worktree (same as existing `up`/`build`).
2. Sync `.env.local` (same).
3. **Override** docker image sources in the worktree's `.env.local`:
   ```
   DREVOPS_DB_DOCKER_IMAGE=registry.docker.amazee.io/civictheme-mono/db:develop
   ```
   and pull the cli image explicitly, tagging it as `${COMPOSE_PROJECT_NAME}` so
   `docker compose up` finds a matching local image and skips the build:
   ```
   docker pull registry.docker.amazee.io/civictheme-mono/cli:develop
   docker tag ... civictheme-mono--<branch>
   ```
4. `docker compose up -d` (no `--build`, no `docker compose build`).
5. Light provision inside cli:
   ```
   composer install --no-dev-check-for-now
   drush deploy      # config import + updb + cache rebuild
   ahoy fe           # npm run build (optional, if FE changes expected)
   drush cr
   ```
6. Compare manifest (composer.lock / package-lock hashes from the image vs. worktree).
   If mismatch, warn and suggest a full `ahoy worktree build <branch>` — the prebuilt
   image is too stale for this branch.

Keep the existing `ahoy worktree build` path untouched as the "full rebuild" escape
hatch.

## Phase 4 — Cross-project reuse

Once the civictheme side is solid:

1. Extract `image-publish.sh` and the worktree `spinup` logic into a **small
   shared toolkit** — candidate locations: a dedicated repo in
   `~/work/consulting/apps/`, or live it in the registry app dir itself as
   `scripts/drupal-image-tools/` that each project symlinks or copies in.
2. Each project sets its own `DREVOPS_IMAGE_NAMESPACE` in `.env`. The toolkit code
   is namespace-agnostic.
3. Registry UI at `drevops-registry.docker.amazee.io` lists all projects' images in one view.

## Open questions

- **Registry GC cadence.** DB images can be multiple GB; we'll accrue them fast.
  Manual `docker exec registry bin/registry garbage-collect /etc/docker/registry/config.yml`
  works but needs scheduling. Decide: nightly cron? Per-project retention (e.g., keep
  last 3 tags per project)?
- **Secrets in cli image.** Our `cli.dockerfile` takes `GITHUB_TOKEN` as a build arg
  and sets it as ENV. Pushing that image to a *local* registry is fine; if we ever
  publish externally we'd need to strip this. Probably worth a pre-push sanity check
  (inspect image env, fail if it contains the literal token string).
- **composer.lock drift detection.** Storing the manifest as a separate image tag is
  one option; a simple text file pushed alongside (or labels on the image) is
  another. Labels are simpler to inspect (`docker image inspect`).
- **macOS vs. Linux.** On macOS, Docker Desktop's "insecure registries" is configured
  in the Docker Desktop UI, not `/etc/docker/daemon.json`. The install script needs
  a platform branch — or we document the manual step in the README.

## Phased rollout (suggested order)

1. **Phase 1** (this week) — registry app running locally, verified with a manual
   push/pull cycle of a dummy alpine image.
2. **Phase 2** (publish) — `ahoy image-publish develop` from civictheme succeeds,
   cli + db images visible in registry UI.
3. **Phase 3** (worktree spinup) — end-to-end: create a branch, `spinup`, hit the
   site in a browser under a minute from the pull.
4. **Phase 4** (genericise) — second Drupal project using the same registry with its
   own namespace.

Each phase is usable on its own — if we stop after Phase 2, the registry is still
useful as a manual cache.

---

## Phase 5 — Quant scaffold support

### Context

Phases 1–4 above target [Vortex/DrevOps](https://github.com/drevops/vortex)
Drupal projects. The user is now scaffolding new projects with
[`quant-drupal-scaffold`](../quant-drupal-scaffold) — same goal (fast parallel
worktrees with prebuilt DB + app images), different topology:

| Concept                  | Vortex                                       | Quant                                              |
|--------------------------|----------------------------------------------|----------------------------------------------------|
| App service              | `cli`                                        | `app`                                              |
| Web service              | `nginx` + `php`                              | (rolled into `app`, apache)                        |
| DB service / image       | `mariadb` (custom build, takes `IMAGE` arg)  | `db` (stock `mysql:8.4`)                           |
| Provision verb           | `drush deploy`                               | `scripts/quant/provision.sh` (profile or DB mode)  |
| Composer token env       | `PACKAGE_TOKEN` / `GITHUB_TOKEN`             | `GITHUB_TOKEN`                                     |
| Drush path               | (on `$PATH`)                                 | `/opt/drupal/bin/drush`                            |
| Source mount             | (project root → `/app`)                      | `./src` → `/opt/drupal`                            |
| Project name env         | `COMPOSE_PROJECT_NAME` set by Vortex         | only `PROJECT_NAME`; no `COMPOSE_PROJECT_NAME`     |
| Local env files          | `.env` + `.env.local`                        | `.env` only (`env: .env` in `.ahoy.yml`)           |
| Pygmy URL substitution   | derived from `COMPOSE_PROJECT_NAME`          | hardcoded `{{PROJECT_NAME}}.docker.amazee.io` in compose-override (installer-replaced) |

The obsidian ticket `quant-drupal-scaffold/refining/Create git worktrees model.md`
frames this work and proposes `git gtr` as the canonical worktree creator with
ahoy as a thin wrapper.

User-confirmed decisions (asked during planning):
- **Repo shape:** single setup script with a `--type=vortex|quant` flag
  (default: auto-detect). Templates live under `template/vortex/` and
  `template/quant/`.
- **DB image format:** pre-warmed mysql image (data baked into the datadir) —
  same fast-spinup strategy as the existing vortex flow, applied to mysql.
- **Entrypoint UX:** `git gtr` + ahoy hybrid — `git gtr` drives worktree
  creation (with `.gtr.yml` declaring `copy.include` and `hook.postCreate`);
  ahoy commands wrap it for muscle-memory parity with the vortex side
  (`ahoy worktree:new`, `worktree:up`, `worktree:rm`, `worktree:ls`,
  `db:save`, `db:load`, `image-publish`).

### Repo restructure (in `vortex-worktrees/`)

```
template/
├── vortex/                                    ← move existing files here (git mv)
│   ├── .ahoy.worktree.yml
│   └── scripts/worktrees/
│       ├── worktree.sh
│       ├── image-publish.sh
│       └── custom/                            (seed-only on install)
└── quant/                                     ← new
    ├── .ahoy.worktree.yml                     (worktree:new|up|rm|ls|spinup, db:save|load, image-publish)
    ├── .gtr.yml                               (gtr.copy.include + gtr.hook.postCreate)
    └── scripts/worktrees/
        ├── worktree.sh                        (quant-aware: app/db service names, COMPOSE_PROJECT_NAME injection)
        ├── image-publish.sh                   (mysql pre-warmed seeder)
        ├── worktree-postcreate.sh             (gtr postCreate hook)
        └── db-seeder/Dockerfile               (mysql:8.4 with datadir moved off the VOLUME)
```

Reason for the seeder Dockerfile: stock `mysql:8.4` declares
`VOLUME /var/lib/mysql`, so `docker commit` and `COPY` both discard the
datadir. Vortex avoids this with `drevops/mariadb-drupal-data` (real datadir
at `/home/db-data` — no VOLUME there). We need the same property for mysql.
Build once at `image-publish` time, cache in the local registry as
`<registry>/_seeder/mysql-8.4:latest`.

### Setup script changes — `setup-project-for-local-registry.sh`

- Add `--type=vortex|quant` (default: auto-detect).
- Auto-detect:
  - **vortex** ← any of: `grep -q 'DREVOPS_\|VORTEX_' <project>/.env*`, or
    `cli`/`mariadb` services in `<project>/docker-compose.yml`.
  - **quant** ← any of: `[ -d <project>/scripts/quant ]`,
    `grep -q '^QUANT_' <project>/.env*`, or `app`/`db` services in compose.
  - Ambiguous → require explicit `--type`.
- Dispatch to existing vortex flow (rename internal function to
  `setup_vortex_project`) or new `setup_quant_project`. Both:
  - Copy `template/<type>/` files into the project.
  - Append `worktree` + `image-publish` dispatchers to `<project>/.ahoy.yml`
    (reuse the existing `insert_command_block()` helper).
  - Seed env vars (see below) idempotently.
- Quant env-var seeding lands in **`.env`** (quant has no `.env.local`):
  - `QUANT_IMAGE_REGISTRY=registry.docker.amazee.io` (reuse vortex's hostname —
    pygmy already routes it; avoids re-running `./install.sh` on host).
  - `QUANT_IMAGE_NAMESPACE=<project-basename>`.
  - `COMPOSE_PROJECT_NAME=${PROJECT_NAME}` (currently missing in quant — needed
    so docker compose image/container names track `PROJECT_NAME` predictably).

### Quant template internals

#### `template/quant/.ahoy.worktree.yml`

Dispatcher matching the obsidian ticket's verb naming:

```yaml
ahoyapi: v2
commands:
  new:        cmd: ./scripts/worktrees/worktree.sh new "$@"       # wraps `git gtr new <branch>`
  up:         cmd: ./scripts/worktrees/worktree.sh up "$@"
  spinup:    cmd: ./scripts/worktrees/worktree.sh spinup "$@"   # pull prebuilt images, light provision
  rm:         cmd: ./scripts/worktrees/worktree.sh rm "$@"        # tear down stack, `git gtr rm`
  ls:         cmd: ./scripts/worktrees/worktree.sh ls
  clear-cache: cmd: ./scripts/worktrees/worktree.sh clear-cache
```

Top-level `.ahoy.yml` additions (the setup script inserts):

```yaml
  worktree:
    usage: Manage parallel worktree instances.
    cmd: |
      if [ -f .ahoy.worktree.yml ]; then ahoy -f ".ahoy.worktree.yml" "$@"; fi
  db:save:
    cmd: ./scripts/worktrees/image-publish.sh db "$@"
  db:load:
    cmd: ./scripts/worktrees/worktree.sh db-load "$@"
  image-publish:
    cmd: ./scripts/worktrees/image-publish.sh all "$@"
```

#### `template/quant/.gtr.yml`

```yaml
copy:
  include:
    - .env
    - .data/
hook:
  postCreate: scripts/worktrees/worktree-postcreate.sh
```

`.env` carries `PROJECT_NAME` + `GITHUB_TOKEN`; `.data/` carries any active
`db.sql` (kept out of git).

#### `template/quant/scripts/worktrees/worktree-postcreate.sh`

Runs inside the freshly-created worktree. Responsibilities:

1. Derive `SAFE_BRANCH` from current branch (`lower`, `[^a-z0-9-]→-`, max 32 chars).
2. Compute `WT_PROJECT="${PROJECT_NAME}-${SAFE_BRANCH}"`.
3. Rewrite `.env`:
   - `PROJECT_NAME=$WT_PROJECT`
   - Ensure `COMPOSE_PROJECT_NAME=${PROJECT_NAME}` line present.
4. Verify no unresolved `{{PROJECT_NAME}}` placeholders survived from the
   parent (`grep -RIn '{{PROJECT_NAME}}' .`); warn if any.
5. `cd "$(git rev-parse --show-toplevel)" && ahoy worktree up`.

Non-zero exit → gtr does not declare the worktree ready.

#### `template/quant/scripts/worktrees/worktree.sh`

Same shape as the vortex one (`sanitize`, `_volume_safe`, `main_worktree_path`,
`ensure_cache_volumes`, `write_cache_override`, `cmd_ls`, etc. — reuse
verbatim). Quant-specific deltas:

- `INSTANCE_PREFIX` from `PROJECT_NAME` in main `.env` (not `.env.local`).
- Cache override mounts `/tmp/composer-cache` on the **`app`** service (not
  `cli`); export `COMPOSER_CACHE_DIR=/tmp/composer-cache` in the override env.
- `cmd_new` → `git gtr new <branch>` (gtr's postCreate handles the rest).
- `cmd_up` → ensures cache volumes + override, then `docker compose up -d`.
- `cmd_spinup` → mirrors vortex's logic:
  - `docker pull <registry>/<ns>/app:<tag>` → retag locally as
    `${COMPOSE_PROJECT_NAME}-app:latest` so compose uses it without rebuild.
  - `docker pull <registry>/<ns>/db:<tag>`.
  - Write a `docker-compose.worktree.yml` into the worktree that overrides
    `db.image: <registry>/<ns>/db:<tag>` (since stock quant compose hardcodes
    `mysql:8.4`). Set `COMPOSE_FILE` in `.env` so it layers in.
  - `ahoy up`, then `ahoy provision` in database mode if `.data/db.sql` exists,
    otherwise rely on the baked DB + `safe_deploy`.
- `cmd_rm` → `cd <worktree> && ahoy down:force; cd ..; git gtr rm <branch>`.
- `cmd_db_load <tag>` → pulls pre-warmed db image, writes the override
  snippet, restarts db service.

Pygmy URL: `http://${WT_PROJECT}.docker.amazee.io` (the existing
`docker-compose.override.yml` interpolates `${PROJECT_NAME}` into
`LAGOON_LOCALDEV_URL` at compose time, so no extra work needed once
`PROJECT_NAME` is rewritten).

#### `template/quant/scripts/worktrees/image-publish.sh`

Two subcommands, sharing a preamble:

- `image-publish.sh all [tag]` — app + db (called via `ahoy image-publish`).
- `image-publish.sh db [tag]` — DB only (called via `ahoy db:save`).

Preamble: load `.env`, verify registry reachable, verify stack running
(`docker compose ps -q app`), default `tag` = current branch (sanitized).

**App publish** (mirrors vortex):

```
src="$(docker inspect --format '{{.Config.Image}}' "$(docker compose ps -q app)")"
docker tag "$src" "$REGISTRY/$NAMESPACE/app:$TAG"
docker push "$REGISTRY/$NAMESPACE/app:$TAG"
```

**DB publish** (mysql pre-warmed, paralleling vortex's mariadb flow):

1. Lazy-build the seeder image if absent: `docker build -t <registry>/_seeder/mysql-8.4:latest scripts/worktrees/db-seeder/` then push. Dockerfile:
   ```dockerfile
   FROM mysql:8.4
   ENV MYSQL_DATABASE=drupal MYSQL_USER=drupal MYSQL_PASSWORD=drupal MYSQL_ROOT_PASSWORD=drupal
   RUN mkdir -p /home/db-data && chown -R mysql:mysql /home/db-data
   RUN { echo '[mysqld]'; echo 'datadir = /home/db-data'; } > /etc/mysql/conf.d/datadir.cnf
   # /var/lib/mysql VOLUME is inherited from upstream — we ignore it by running
   # mysqld with --datadir=/home/db-data. The datadir under /home/db-data has
   # no VOLUME above it, so COPY-into-image works.
   CMD ["mysqld", "--datadir=/home/db-data"]
   ```
2. Dump live DB into the worktree's `.data/`:
   ```
   docker compose exec -T app /opt/drupal/bin/drush sql:dump \
     --gzip --result-file=/import/image-publish-<tag>.sql.gz \
     --extra-dump='--no-tablespaces --skip-ssl'
   ```
   Quant binds `./.data` → `/import` in the app container.
3. Side container with host bind mount on `/home/db-data`:
   ```
   docker run -d --name "$SIDE_NAME" \
     -v "$BUILD_CTX/mysql-data:/home/db-data" \
     -e MYSQL_*=drupal "<registry>/_seeder/mysql-8.4:latest" \
     --datadir=/home/db-data
   ```
4. Wait `mysqladmin ping` ready (60s budget).
5. Restore: `gunzip -c <dump> | docker exec -i $SIDE_NAME mysql -udrupal -pdrupal drupal`.
6. Clean shutdown: `docker stop -t 180 $SIDE_NAME` (flush to disk).
7. Normalize perms: `docker run --rm -v $BUILD_CTX/mysql-data:/data alpine sh -c 'chown -R mysql:mysql /data && chmod -R a+rwX /data'`.
8. Build data image:
   ```dockerfile
   FROM <registry>/_seeder/mysql-8.4:latest
   USER root
   COPY --chown=mysql:mysql mysql-data /home/db-data
   USER mysql
   CMD ["mysqld", "--datadir=/home/db-data"]
   ```
9. `docker push <registry>/<namespace>/db:<tag>`.
10. Cleanup dump unless `KEEP_DUMP=1`.

Lifts the structure of vortex's `image-publish.sh` (well-tested) — only the
seeder image and mysql command-line tweaks differ.

### Quant scaffold changes (in `quant-drupal-scaffold` repo — separate PR)

Not delivered by this repo but required for the flow to work end-to-end:

1. `.env.example` — add `QUANT_IMAGE_REGISTRY=`, `QUANT_IMAGE_NAMESPACE=`, `COMPOSE_PROJECT_NAME=${PROJECT_NAME}`.
2. `docker-compose.yml` — change `db.image: mysql:8.4` → `db.image: ${QUANT_DB_DOCKER_IMAGE:-mysql:8.4}` so worktrees can override without sidecar compose files. Default preserves current behavior.
3. `.gitignore` — ignore `docker-compose.worktree.yml` and `docker-compose.override.local.yml` (cache override).

All three are minimal, backwards-compatible.

### Files to modify

In `vortex-worktrees/`:

- `setup-project-for-local-registry.sh` — `--type` flag, auto-detect, dispatch.
- `template/vortex/…` ← move existing `template/.ahoy.worktree.yml` + `template/scripts/worktrees/` here via `git mv` (preserves history).
- `template/quant/.ahoy.worktree.yml` — new (~50 lines).
- `template/quant/.gtr.yml` — new (~10 lines).
- `template/quant/scripts/worktrees/worktree.sh` — new (~600 lines, parallels vortex).
- `template/quant/scripts/worktrees/image-publish.sh` — new (~250 lines, parallels vortex).
- `template/quant/scripts/worktrees/worktree-postcreate.sh` — new (~60 lines).
- `template/quant/scripts/worktrees/db-seeder/Dockerfile` — new (~15 lines).
- `README.md` — add "Quant scaffold support" section.

### Reuse opportunities

- `setup-project-for-local-registry.sh:insert_command_block()` — reuse for the
  new quant ahoy commands (`worktree`, `db:save`, `db:load`, `image-publish`).
- `template/scripts/worktrees/worktree.sh`:`sanitize()`, `_volume_safe()`,
  `ensure_cache_volumes()`, `write_cache_override()` — copy verbatim; swap
  service name `cli` → `app` and cache mountpoint `/tmp/.composer/cache` →
  `/tmp/composer-cache`.
- `template/scripts/worktrees/image-publish.sh` — the side-container restore +
  bind-mount + chown trick. Same shape; swap mariadb → mysql, drush path, dump
  location, seeder image source.

### Open questions (carried from the obsidian ticket)

None block writing the plan; each needs a one-liner before merge:

1. **Default `--from` tag for `worktree:spinup`** — replicate vortex (main repo's
   current branch). Recommendation: replicate.
2. **Port allocation** — quant binds `8080:80` on `app`; only one worktree can
   hold it. Recommendation: strip the host port in the worktree override, rely
   on pygmy DNS.
3. **Composer cache scope** — per-project (matches vortex default). User can
   override via `WORKTREE_CACHE_NAMESPACE`.
4. **Registry auth** — localhost-only, no auth. Fine.
5. **xdebug** — unchanged; `ahoy debug` still works inside a worktree.

### Verification (end-to-end smoke)

1. `cd vortex-worktrees && docker compose up -d` (registry running).
2. From a fresh quant scaffold install at `~/tmp/quant-demo/`:
   ```
   cd ~/tmp/quant-demo && ahoy up && ahoy install
   /path/to/vortex-worktrees/setup-project-for-local-registry.sh . --type=quant
   ahoy image-publish main
   ```
3. New worktree:
   ```
   ahoy worktree new feature/test
   # expect: ../quant-demo-worktrees/feature-test/ exists, stack running,
   #         http://quant-demo-feature-test.docker.amazee.io serves the site.
   ```
4. Isolation check: code change in worktree is invisible to main; `composer
   require` in worktree doesn't pollute main's `composer.lock`.
5. `ahoy worktree rm feature/test` — stack + worktree gone; cache volume
   survives; next `worktree new` is fast.
6. `ahoy worktree spinup feature/another` under 60s on warm caches (ticket target).
7. Re-run setup script — idempotent (no duplicate ahoy commands).
8. Regression check: run setup script against a vortex project with no `--type`
   — auto-detects vortex, behavior identical to pre-change.

Rollback: `git checkout -- .` in this repo (no irreversible state); on the
target project, setup-script changes are all additive — `git diff` shows them
all.

### Effort estimate

**Large**, ~3–5 days. Worktree wiring is straightforward (vortex template is a
strong starting point); the mysql seeder + first-time bring-up of the DB image
flow is the bulk of the risk.
