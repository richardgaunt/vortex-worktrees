# Local Docker Registry

A small `docker compose` stack that runs a private Docker registry with a web
UI. Used by the civictheme worktree fast-path (and any other Drupal monorepo
that wants to cache prebuilt `cli` + `db` images).

Access:

- Registry API: `https://registry.docker.amazee.io` (pygmy-routed; self-signed
  cert trusted via `insecure-registries`).
- UI: `http://drevops-registry.docker.amazee.io` (pygmy-routed).

Both hostnames resolve to 127.0.0.1 via pygmy's dnsmasq, so this setup is
entirely localhost-bound — nothing is reachable from the network.

See `PLAN.md` for the larger plan this fits into.

## Requirements

**Host tools:**

- Docker + Docker Compose v2
- [pygmy](https://github.com/pygmystack/pygmy) running (provides the
  `amazeeio-network`, dnsmasq for `*.docker.amazee.io`, and haproxy TLS
  termination — everything is pygmy-routed, nothing works without it)
- `jq` (used by `install.sh` / `uninstall.sh`)
- `sudo` (one-time, to edit `/etc/docker/daemon.json`)

**Target project shape** — `setup-project-for-local-registry.sh` expects a
[DrevOps / Vortex](https://github.com/drevops/vortex)-based Drupal project:

- `.ahoy.yml` with the standard Vortex commands: `build`, `up`, `stop`, `cli`,
  `composer`, `drush`, `provision`, `fei`, `fe`. The setup script appends
  `worktree:` and `image-publish:` entries.
- `docker-compose.yml` with services named `cli`, `mariadb`, `nginx`, `php`.
- The `mariadb` service builds from a Dockerfile that takes a base image as a
  build-arg, e.g.
  `IMAGE: "${DREVOPS_DB_DOCKER_IMAGE:-uselagoon/mysql-8.0:...}"`. The
  fast-path overrides `DREVOPS_DB_DOCKER_IMAGE` per-worktree to point at the
  published DB image.
- The `cli` image based on `uselagoon/php-*-cli-drupal` (so `drush` +
  `composer` work inside the container).
- DrevOps' `x-user` convention (`user: '1000'`). The DB publish step bakes
  data as UID 1000 so compose can read it at runtime.
- A `.env` (committed project config) and `.env.local` (gitignored). The
  registry/namespace and `WORKTREE_*` overrides are written to `.env.local`
  so they never ship to Lagoon.

A non-Vortex project can still work as long as the above contracts are met,
but you'll need to wire the ahoy commands manually rather than relying on
Vortex's scaffolding.

## Layout

```
.
├── docker-compose.yml                       # registry + UI services
├── config/
│   └── registry.yml                         # registry daemon config (delete enabled, CORS)
├── data/                                    # persistent storage (gitignored)
├── .env                                     # REGISTRY_PORT / REGISTRY_HOSTNAME / REGISTRY_UI_HOSTNAME
├── install.sh                               # one-time host setup (daemon.json insecure-registries)
├── uninstall.sh                             # reverse of install.sh
├── fix-docker-address-pools.sh              # widen Docker's default network pool
├── setup-project-for-local-registry.sh      # wire a DrevOps project into this registry
├── template/                                # files copied into target projects
│   ├── .ahoy.worktree.yml
│   └── scripts/worktrees/
│       ├── worktree.sh
│       └── image-publish.sh
└── README.md
```

## First-time setup

1. Host config (once per machine):
   ```sh
   ./install.sh
   ```
   Adds `registry.docker.amazee.io` to Docker's `insecure-registries` in
   `/etc/docker/daemon.json` and restarts Docker. Needed because pygmy's
   haproxy terminates TLS with a self-signed cert. Idempotent — skips if
   already configured. On macOS it prints instructions for the Docker Desktop
   UI.

   Pygmy must be running for the `registry.docker.amazee.io` hostname to
   resolve and route correctly.

   To reverse: `./uninstall.sh` (removes the daemon.json entry).

2. Start the registry:
   ```sh
   docker compose up -d
   ```

3. Verify:
   ```sh
   curl -sk https://registry.docker.amazee.io/v2/_catalog
   # → {"repositories":[]}
   ```
   Open the UI at http://drevops-registry.docker.amazee.io.

## Usage

The registry stores images under any namespace you push to. Convention for
Drupal projects (see PLAN.md):

```
registry.docker.amazee.io/<project>/<artifact>:<ref>
  e.g. registry.docker.amazee.io/civictheme-mono/cli:develop
       registry.docker.amazee.io/civictheme-mono/db:develop
```

## Wiring a DrevOps project into this registry

For the full publish/fast-up workflow (snapshot base branch → pull from
worktrees), each DrevOps project needs a small amount of scaffolding: the
worktree script, the ahoy dispatcher file, and two env vars in `.env`.

The `setup-project-for-local-registry.sh` script does all of that:

```sh
./setup-project-for-local-registry.sh /path/to/your/drevops-project
```

What it does (all idempotent — safe to re-run for upgrades):

| Change                                        | Effect                                          |
|-----------------------------------------------|-------------------------------------------------|
| Copy `template/scripts/worktrees/*.sh`         | → `<project>/scripts/worktrees/`                |
| Copy `template/.ahoy.worktree.yml`             | → `<project>/.ahoy.worktree.yml`                |
| Append `worktree:` dispatcher to `.ahoy.yml`   | enables `ahoy worktree <subcommand>`            |
| Append `image-publish:` to `.ahoy.yml`         | enables `ahoy image-publish [<tag>]`            |
| Add `DREVOPS_IMAGE_REGISTRY` to `.env.local`   | default: `registry.docker.amazee.io`            |
| Add `DREVOPS_IMAGE_NAMESPACE` to `.env.local`  | default: project directory basename             |

Once the project has been set up, from inside it:

```sh
ahoy up                           # normal DrevOps stack up
ahoy image-publish                # snapshot cli + db to the registry
ahoy worktree fast-up <branch>    # new worktree spins up from the snapshot
ahoy worktree ls                  # see all instances of this project
```

### Project identity / overrides

The worktree script auto-derives project identity from the main repo's
directory name. Override in the project's `.env.local` if needed:

| Env var                     | Purpose                               | Default                          |
|-----------------------------|---------------------------------------|----------------------------------|
| `WORKTREE_INSTANCE_PREFIX`  | container + compose project prefix    | dir basename                     |
| `WORKTREE_DIRNAME`          | sibling dir where worktrees live      | `<prefix>-worktrees`             |
| `WORKTREE_CACHE_NAMESPACE`  | prefix for per-project cache volumes  | `<prefix>` (dashes → underscores)|

The cache volumes are **per-project** — two different Drupal projects get
separate `_composer_cache` / `_npm_cache` volumes. Shared across all worktrees
of the same project.

### Push an image (manually, without the ahoy wrappers)

```sh
docker tag my-local-image registry.docker.amazee.io/demo/hello:latest
docker push registry.docker.amazee.io/demo/hello:latest
```

### Pull an image

```sh
docker pull registry.docker.amazee.io/demo/hello:latest
```

### List what's in the registry

```sh
curl -sk https://registry.docker.amazee.io/v2/_catalog
curl -sk https://registry.docker.amazee.io/v2/demo/hello/tags/list
```

Or via the UI at http://drevops-registry.docker.amazee.io.

### Delete an image

The UI supports image delete (the config enables it). Manual CLI:

```sh
# Get the digest
digest=$(curl -sI -H 'Accept: application/vnd.docker.distribution.manifest.v2+json' \
  https://registry.docker.amazee.io/v2/demo/hello/manifests/latest | awk '/Docker-Content-Digest/ {print $2}' | tr -d '\r')
# Delete by digest
curl -skX DELETE "https://registry.docker.amazee.io/v2/demo/hello/manifests/${digest}"
```

Delete only removes the manifest reference; storage is freed by GC (below).

## Maintenance

### Garbage-collect unreferenced blobs

Run periodically (or after bulk deletes) to reclaim disk:

```sh
docker compose exec registry bin/registry garbage-collect /etc/docker/registry/config.yml
```

Add `--delete-untagged` to also drop untagged manifests.

### Check disk usage

```sh
du -sh data/registry
```

### Wipe everything

```sh
docker compose down
rm -rf data/registry
docker compose up -d
```

### Shared composer / npm caches across worktrees

The civictheme worktree tooling (`ahoy worktree build | fast-up | up`) mounts
two named external Docker volumes into each worktree's `cli` container so
composer and npm downloads are reused across every worktree + the main stack:

| Volume                        | Mount                      | Set via                             |
|-------------------------------|----------------------------|-------------------------------------|
| `civictheme_composer_cache`   | `/tmp/.composer/cache`     | `COMPOSER_CACHE_DIR` (from image)   |
| `civictheme_npm_cache`        | `/tmp/npm-cache`           | `NPM_CONFIG_CACHE` (override sets)  |

The worktree scripts handle this automatically:

1. `docker volume create` each volume if missing (idempotent).
2. Write a `docker-compose.override.yml` into each worktree that declares the
   volumes as `external: true` and mounts them into the `cli` service.
3. Compose auto-loads `docker-compose.override.yml`, so no flag plumbing is
   required — every `ahoy up` in a worktree picks it up.

First composer/npm install still downloads fresh. Second worktree onward reads
from cache, which typically cuts `composer install` from minutes to ~10-30
seconds.

**Reset the caches** (e.g. corrupted download, composer.lock schema change):

```sh
# in civictheme
ahoy worktree stop <branch>      # or stop any stack that mounts the cache
ahoy worktree clear-cache        # removes the volumes
ahoy worktree up <branch>        # recreates empty volumes, repopulates them
```

`clear-cache` fails if any running container still has the volume mounted —
stop the stack first.

### Docker network address pool exhaustion

Every compose stack on the machine creates its own bridge network. Docker's
default address pool is small (~30 subnets), and networks **persist across
daemon restarts and reboots**. Running many Drupal projects + worktrees + this
registry can exhaust the pool and surface as:

```
failed to create network foo_default:
  Error response from daemon: all predefined address pools have been fully subnetted
```

**Short-term fix:** clear unused networks.

```sh
docker network prune -f
```

**Permanent fix:** run `./fix-docker-address-pools.sh`. It adds
`{ "base": "10.200.0.0/16", "size": 24 }` to `default-address-pools` in
`/etc/docker/daemon.json` (256 × /24 subnets instead of ~30), backs up the
existing config, restarts the Docker daemon. Idempotent. On macOS it prints
manual instructions for the Docker Desktop UI.

see: https://forums.docker.com/t/error-response-from-daemon-all-predefined-address-pools-have-been-fully-subnetted/146938

Existing networks keep their current subnets; new networks draw from the
expanded pool.

## Troubleshooting

**`http: server gave HTTP response to HTTPS client`** — Docker hasn't been
told that `registry.docker.amazee.io` is an insecure registry. Run
`./install.sh` (or reconfigure Docker Desktop on macOS) and restart Docker.

**`x509: certificate signed by unknown authority` when pulling from
`registry.docker.amazee.io`** — same cause as above. Pygmy's haproxy presents
a self-signed cert; the hostname needs to be in `insecure-registries`.

**`no such host: registry.docker.amazee.io`** — Pygmy isn't running, so its
dnsmasq isn't resolving `*.docker.amazee.io`. Start pygmy and retry.

**UI shows "Server not found"** — the registry container isn't reachable. Check
`docker compose ps` and `docker compose logs registry`.
