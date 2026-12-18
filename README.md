# Centvise Manager Infrastructure

Docker Compose deployment configuration for the `centvise-app` frontend and
backend. The non-production deployment is enabled for `sandbox` and uses
PostgreSQL 18.7 in Compose under rootless Docker. The dedicated PostgreSQL
production infrastructure is described below. The legacy sections document
the earlier MongoDB deployment configuration.

See the [rootless sandbox VPS runbook](ROOTLESS_SANDBOX_DEPLOYMENT.md) for the
service account, Docker setup, and LiteSpeed routing.

## Production deployment (PostgreSQL)

Production uses a separate checkout of this repository at
`/srv/centvise-prod/infra`, a separate data root at `/srv/centvise-prod/data`,
and the dedicated `centvise-prod` rootless Docker account. The older
MongoDB instructions later in this README document the historical deployment
configuration and must not be used for the PostgreSQL production release.

New production infrastructure:

- `scripts/deploy-prod.sh` deploys the approved release as `centvise-prod`.
- `scripts/restart-prod.sh` with `--backend`, `--frontend` or `--all` restarts existing
  production containers, with the same operation lock and health checks.
- `scripts/launch-prod.sh` is the source of the system launcher, installed by
  root at `/usr/local/sbin/centvise-deploy-prod`.
- `docker/compose.prod.yml` and `docker/prod-postgres-init.sql` define a
  separate production PostgreSQL stack.
- `environments/prod-example/` and `production-release.example.env` provide
  templates. Real `environments/prod/*.env` and
  `production-release.env` are ignored by Git.

The application production workflow publishes both images with
`prod-<commit-sha>` and `prod-latest`. Verify both digests for the approved
commit-specific tag, and record the full digest references, source commit and
matching release ID in root-owned `production-release.env`. The release file
must be readable by `centvise-prod`, for example root:centvise-prod mode 0640.
The production deployment script validates and pulls that exact digest pair.

On the VPS, after rootless Docker, production secrets and mapped storage have
been prepared, install the launcher and log directory from the production
checkout:

```bash
cd /srv/centvise-prod/infra
sudo install -d -o centvise-prod -g centvise-prod -m 0700 /var/log/centvise-prod
sudo install -o root -g root -m 0755 scripts/launch-prod.sh /usr/local/sbin/centvise-deploy-prod
```

Before a release, verify the database/file backup and migration recovery plan,
and arrange a maintenance window. The production deployment stops existing
application containers before applying migrations. The new launcher uses an
initial 60-minute timeout; review this against production rehearsal timings.

```bash
sudo -H -u centvise-prod -- /usr/local/sbin/centvise-deploy-prod
sudo -H -u centvise-prod -- bash scripts/restart-prod.sh --backend
```

The first command deploys production, the second restarts the existing
backend without pulling or recreating it. Production deployment/restart
requires the dedicated account and the production checkout path. Keep the
shared non-production MCP account outside production authorization.

Check the configured frontend loopback port and production HTTPS
`/api/health` after deploying. Detailed launcher logs are under
`/var/log/centvise-prod/`. These files do not automate production backups
or an existing-data conversion; those require the reviewed operational
procedures described in the production deployment plan.

## Deployment model

- `scripts/deploy-nonprod.sh --env sandbox` uses `docker/compose.nonprod.yml`.
- `scripts/deploy-ghcr.sh` and `docker/docker-compose.yml` serve the existing
  MongoDB deployments during the transition.
- A deployment always checks GHCR, pulls both tags, and force-recreates both
  containers from the pulled images.
- No release file, version argument, or application source checkout is needed
  on the VPS.

The environments use independent Compose project names, ports, networks,
configuration files, and persistent file roots.

## VPS layout

```text
/opt/centvise-manager/                 # non-Git manager root
├── data/                              # persistent data; never in Git
│   ├── stag/backend-files/
│   ├── sandbox/backend-files/
│   └── prod/backend-files/
└── infra/                             # the only Git repository
    ├── docker/
    ├── environments/
    └── scripts/
```

Run the commands from the Manager `infra` directory for the environment.

`docker.env` contains only values consumed by Docker Compose or the deployment
script; it is not passed into the application container. `backend.env` contains
only values read by the Centvise backend for the enabled production features.
Optional debug flags, migration switches, Firebase migration settings, contact
email overrides, and Google Cloud Storage credentials are intentionally omitted.

The backend resolves runtime-generated files below
`CENTVISE_STORAGE_ROOT=/var/lib/centvise`. The database holds relative logical
paths, so the VPS source directory can move later without rewriting database
records.

## Configure the existing MongoDB deployments

For staging or production, create the environment files from the example:

```bash
cp -R environments/example environments/stag
# Or, for production:
cp -R environments/example environments/prod
```

Edit `environments/<env>/docker.env`:

- Set `ENV_NAME` to `stag` or `prod`.
- Set `PROJECT_ROOT` to the absolute manager directory on the VPS, such as
  `/opt/centvise-manager`. It points to the parent of `infra/` and `data/`.
- Set unused host ports and a non-conflicting private Docker subnet.
- Set `BACKEND_UID` and `BACKEND_GID` to the numeric identity that owns the
  persistent files. The application containers still run as non-root.
- Set the GHCR username and `GHCR_PULL_TOKEN`.
- Set both `BACKEND_IMAGE_TAG` and `FRONTEND_IMAGE_TAG` to `staging-latest`
  for `stag` or `latest` for `prod`.

`GHCR_PULL_TOKEN` must be a GitHub container-registry token or PAT allowed to
read the private packages (`read:packages`). An SSH deploy key cannot
authenticate `docker login`. Keep this token pull-only and do not grant package
write or delete permissions.

Edit `environments/<env>/backend.env` and replace all sample URLs, MongoDB
credentials, and application secrets. Keep these container values unchanged:

```dotenv
HOST=0.0.0.0
PORT=4000
STORAGE_MODE=local
CENTVISE_STORAGE_ROOT=/var/lib/centvise
```

`STORAGE_MODE=local` is required by the current backend. Its PDF storage code
defaults to Google Cloud Storage when this value is absent, while `local` makes
it read and write through the persistent `/var/lib/centvise` bind mount.

Use `host.docker.internal` in `MONGO_URI`. Compose maps that name to the Docker
host on Linux. MongoDB must listen on an interface reachable from the Docker
network; restrict it with the VPS firewall and a least-privilege MongoDB user.

Protect both files because they contain credentials:

```bash
chmod 600 environments/stag/docker.env environments/stag/backend.env
chmod 600 environments/prod/docker.env environments/prod/backend.env
```

Real environment `.env` files are ignored by the infrastructure repository.
The `data/` directory is outside that repository and must never be initialized
as a Git repository or committed.
The GHCR pull token is used by the deployment script only; it is not injected
into either application container.

## Configure a non-production environment on the VPS

Install a separate Manager checkout under `centvise-nonprod`, for example
`/home/centvise-nonprod/centvise-manager/infra`. Use Docker Compose v2 with
`up --wait` support. Set up the account's [rootless Docker daemon](https://docs.docker.com/engine/security/rootless/)
with its own subordinate UID/GID ranges and enable lingering so its daemon can
start at boot. As `centvise-nonprod`, enable the Docker user service.

From that checkout, create the sandbox configuration if it doesn't already
exist:

```bash
cp -R environments/nonprod-example environments/sandbox
chmod 600 environments/sandbox/*.env
```

In `environments/sandbox/docker.env`, set `FRONTEND_HOST_PORT` to an unused
port and set the GHCR pull credentials and image repositories. Use matching
backend and frontend tags from a build that includes PostgreSQL, such as the
two `sandbox-<commit-sha>` images for the first sandbox deployment.

The `backend.env` example already includes these database and storage settings:

```dotenv
DATABASE_ENGINE=postgres
PGHOST=db
PGPORT=5432
PGDATABASE=centvise
PGUSER=centvise
PGPASSWORD=<sandbox app password>
PGSSL=false
CENTVISE_STORAGE_ROOT=/var/lib/centvise
```

Keep `HOST=0.0.0.0` and `PORT=4000`. Fill in the environment's application
secrets and Firebase settings. Set `CLIENT_URL` and `WHITELISTED_DOMAIN` to its
HTTPS origin and register its `/api/auth/google/gmail/callback` URL in
Google. Use that URL for `GMAIL_OAUTH_REDIRECT_URI`.

Set `environments/<env>/postgres.env` with two independently generated
passwords, using `openssl rand -hex 32` for each. Set `CENTVISE_DB_PASSWORD` to
the app password used for `PGPASSWORD` and `POSTGRES_PASSWORD` to the admin
password. Set mode `600` on all three `.env` files. The administrator
credential belongs only to the database service. The first startup initializes
the named volume and creates the non-superuser `centvise` database owner.
After initialization, rotate role passwords in PostgreSQL and update the
corresponding files together. Editing an env file alone does not rotate a role.

Create `data/<env>/backend-files` beside the Manager `infra` directory. Set its
owner on the host to the UID and GID that the rootless daemon maps to container
`10001:10001`, and set mode `700`. With Docker's default rootless mapping,
add `10000` to the account's subordinate range start in each of `/etc/subuid`
and `/etc/subgid`. Keep the parent directories traversable by the daemon.
The deploy script checks the mount from inside the backend before migrating.

Run the non-production deploy to start PostgreSQL, wait for readiness, apply
pending TypeORM migrations from the pulled backend image, and start the app.
The database uses an internal network shared with the backend and a separate
named volume at `/var/lib/postgresql`. The HTTPS proxy should target the
frontend at `127.0.0.1:<FRONTEND_HOST_PORT>`.

Before switching the existing proxy, confirm `/api/health` returns HTTP 200,
enter the 2026 CPP and EI rates, and verify a generated pay stub can be
downloaded after the app containers are recreated. Back up PostgreSQL and the
backend files together when taking a sandbox backup. Keep the old sandbox
available until the new one passes these checks.

## Deploy

Images must already exist in GHCR under the repositories configured in
`docker.env`. From the deployment-manager directory, run one command:

```bash
./scripts/deploy-ghcr.sh --env stag
./scripts/deploy-ghcr.sh --env prod
```

For sandbox, run the following from your VPS admin account. The script switches
to `centvise-nonprod` via `sudo`:

```bash
./scripts/deploy-nonprod.sh --env sandbox
```

The positional form is also supported:

```bash
./scripts/deploy-ghcr.sh stag
```

For a MongoDB deployment, `deploy-ghcr.sh`:

1. Accepts `stag`, `prod`, or `sandbox`.
2. Reads the pull-only GHCR token from that environment's `docker.env`.
3. Validates Compose and checks access to the persistent storage root.
4. Runs `docker compose pull --policy always` for both images.
5. Force-recreates the backend, waits for health, then force-recreates the
   frontend and waits for health.
6. Logs out of GHCR when it exits.

Docker may reuse unchanged image layers, which is safe and efficient, but it
always checks the registry tag before deployment. Force recreation ensures the
running containers use the resolved image even when the moving tag name did
not change.

The React API URL is compiled into the frontend image with each environment's
`REACT_APP_BASE_URL`. Use
`REACT_APP_BASE_URL=/api` for sandbox to route API traffic through the
frontend container. Set any sandbox Google and Firebase build variables in
the application's GitHub Actions `sandbox` environment.

## Image publication

The application repository's staging GitHub Actions workflow publishes
separate backend and frontend images with `staging-latest`. Both Dockerfiles
run the application as non-root users.

The application's `build-sandbox-images.yaml` workflow builds from the
`sandbox` branch and publishes both images with `sandbox-latest` and
`sandbox-<commit-sha>`. Verify both images for the chosen PostgreSQL-capable
commit exist in GHCR before deploying sandbox.

For the PostgreSQL production deployment, use the commit-specific images from
`build-production-images.yaml` and record the approved backend/frontend digest
pair in `production-release.env`, as described in the production section.

## Persistent files on the VPS

For a manager installed at `/opt/centvise-manager`, files live at:

```text
/opt/centvise-manager/data/stag/backend-files/
/opt/centvise-manager/data/prod/backend-files/
/opt/centvise-manager/data/sandbox/backend-files/
```

Each environment directory is mounted once at `/var/lib/centvise` inside its
backend container. For staging and production, its owner must match
`BACKEND_UID:BACKEND_GID` from that environment's `docker.env`. If necessary,
prepare it once as an administrator:

```bash
sudo mkdir -p /opt/centvise-manager/data/stag/backend-files
sudo chown -R 10001:10001 /opt/centvise-manager/data/stag/backend-files
sudo chmod 700 /opt/centvise-manager/data/stag/backend-files
```

The backend creates its required child directories as UID/GID `10001:10001`.
The deployment user does not require access inside this application-owned
directory. The backend container is read-only except for this bind mount and a
bounded `/tmp` tmpfs. Back up `backend-files` together with MongoDB for a
consistent restore.

For the first production migration, stop the old backend and copy every
existing runtime directory into the production root without renaming its
children. For example:

```bash
rsync -a /path/to/current/server/uploads/ \
  /opt/centvise-manager/data/prod/backend-files/uploads/
rsync -a /path/to/current/server/local_payroll_pdf/ \
  /opt/centvise-manager/data/prod/backend-files/local_payroll_pdf/
rsync -a /path/to/current/server/local_report_pdf/ \
  /opt/centvise-manager/data/prod/backend-files/local_report_pdf/
rsync -a /path/to/current/server/local_support_chat/ \
  /opt/centvise-manager/data/prod/backend-files/local_support_chat/
```

Repeat for `payrollpdfs`, `remittanceReports`, `combined_pdfs`, and
`temp_pdfs` when they exist. No MongoDB path rewrite is required. Keep the old
directories until file viewing, downloading, generation, and chat attachments
have been verified.

## Restart without pulling images

Use this only to restart the currently deployed images:

```bash
./scripts/restart-services.sh --env stag --backend
./scripts/restart-services.sh --env stag --frontend
./scripts/restart-services.sh --env stag --all
```

After changing Compose or environment settings, recreate the current
containers without pulling:

```bash
./scripts/restart-services.sh --env stag --all --force-recreate
```

To deploy newly published images, use `deploy-ghcr.sh`, not the restart script.

For a non-production deployment, run Compose under `centvise-nonprod` against
the same rootless socket and environment file used for deployment:

```bash
DOCKER_HOST="unix://${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/docker.sock" \
  DOCKER_CONTEXT= docker compose --env-file environments/sandbox/docker.env \
  -f docker/compose.nonprod.yml restart --no-deps backend frontend
```

## Useful commands

```bash
docker compose \
  --env-file environments/stag/docker.env \
  -f docker/docker-compose.yml ps

docker compose \
  --env-file environments/stag/docker.env \
  -f docker/docker-compose.yml logs -f
```
