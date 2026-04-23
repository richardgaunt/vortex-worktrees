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
