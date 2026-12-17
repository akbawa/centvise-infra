# Centvise sandbox deployment on a VPS

This runbook covers the sandbox deployment on a systemd-based Linux VPS. The
commands use an example checkout path, hostname, and port. Replace them with the
values for the target VPS. Keep live configuration and credentials in the
server's private environment files.

## How the deployment is wired

- The `centvise-nonprod` Linux service account runs its own rootless Docker daemon.
  Administrators sign in with their own account. The deployment script switches
  to `centvise-nonprod` via `sudo`. The service account needs neither an SSH key
  nor membership in `wheel`, `sudo`, or `docker`.
- [`deploy-nonprod.sh`](scripts/deploy-nonprod.sh) accepts `--env sandbox` and uses
  [`compose.nonprod.yml`](docker/compose.nonprod.yml). The existing deployment
  commands serve staging and production while those environments use MongoDB.
- The sandbox frontend, backend, and `postgres:18.7` run in the same Compose
  project. The backend reaches PostgreSQL at `db:5432` on a private network.
  LiteSpeed terminates HTTPS and sends both frontend and `/api` requests to the
  frontend's loopback port. The frontend forwards `/api` over the app network to
  the backend. The backend and database have no published host ports.
- The backend mounts one host directory for generated files. PostgreSQL stores
  its data in a separate named volume mounted at `/var/lib/postgresql`. Keep
  both when redeploying. They are separate from the container images.

## 1. Set up the service account and rootless Docker

Run the VPS commands as an administrator. The Manager checkout can live in a
shared deployment tree if `centvise-nonprod` can traverse its parent directories
and read the sandbox deployment files. Keep this checkout layout:

```text
<manager-root>/
├── data/sandbox/backend-files/
└── infra/
    ├── docker/compose.nonprod.yml
    ├── environments/sandbox/
    └── scripts/deploy-nonprod.sh
```

```bash
sandbox_user=centvise-nonprod
infra_dir=/path/to/manager/infra

getent passwd "$sandbox_user" >/dev/null ||
  sudo useradd --create-home --user-group --shell /bin/bash "$sandbox_user"

id "$sandbox_user"
sudo grep "^${sandbox_user}:" /etc/subuid /etc/subgid
```

The account needs a dedicated, non-overlapping subordinate range of at least
65,536 IDs in each file. Check that `dockerd-rootless-setuptool.sh`, `newuidmap`,
`newgidmap`, and `flock` are installed, Docker Compose supports `up --wait`, and
`stat -fc %T /sys/fs/cgroup` reports `cgroup2fs`. Use the Docker Engine package
repository configured for the VPS if you need the rootless extras. [Docker rootless prerequisites](https://docs.docker.com/engine/security/rootless/)

Enable lingering so the user service can start at boot. Define this helper in
your admin shell for commands that need the account's runtime directory and
Docker socket:

```bash
sudo loginctl enable-linger "$sandbox_user"
sandbox_uid=$(id -u "$sandbox_user")
sandbox_runtime="/run/user/$sandbox_uid"

as_sandbox() {
  sudo -u "$sandbox_user" -H env -u DOCKER_CONTEXT \
    XDG_RUNTIME_DIR="$sandbox_runtime" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=$sandbox_runtime/bus" \
    DOCKER_HOST="unix://$sandbox_runtime/docker.sock" "$@"
}

as_sandbox systemctl --user show --property=Version
as_sandbox dockerd-rootless-setuptool.sh install --force
as_sandbox systemctl --user is-enabled docker.service
as_sandbox docker info --format '{{json .SecurityOptions}}'
```

`--force` lets the rootless installer run alongside an existing system Docker
daemon. Docker should report `name=rootless`. If the user service manager is
unavailable, check `sudo systemctl status "user@$sandbox_uid.service"` and
`sudo ls -l "$sandbox_runtime/bus"`. A local systemd login via `machinectl shell`
is another way to establish the session if needed. [Docker rootless installation](https://docs.docker.com/engine/security/rootless/#install) · [Docker rootless troubleshooting](https://docs.docker.com/engine/security/rootless/troubleshoot/)

## 2. Prepare sandbox settings and storage

Use the [non-production examples](environments/nonprod-example/) to create the
three private files in `environments/sandbox/` inside the Manager checkout. If
the directory already contains a sandbox configuration, use the examples as a
reference and preserve the sandbox values you still need. The account must own
these files. Set the directory to mode `700` and each file to `600`.

| File | Settings |
| --- | --- |
| `docker.env` | `ENV_NAME=sandbox`, an unused numeric `FRONTEND_HOST_PORT` such as `18080`, GHCR image repositories, a pull-only token, and matching frontend and backend tags from a PostgreSQL-capable build. Prefer the immutable `sandbox-<commit-sha>` tags for a cutover. |
| `backend.env` | Keep `HOST=0.0.0.0`, `PORT=4000`, `CENTVISE_STORAGE_ROOT=/var/lib/centvise`, `DATABASE_ENGINE=postgres`, `PGHOST=db`, `PGPORT=5432`, `PGDATABASE=centvise`, `PGUSER=centvise`, and `PGSSL=false` from the example. Fill in the sandbox application credentials. Set `CLIENT_URL` and `WHITELISTED_DOMAIN` to the actual sandbox HTTPS origin and configure the Google callback for that origin. |
| `postgres.env` | Generate separate app and database-admin passwords. Use the app password as `PGPASSWORD` in `backend.env` and `CENTVISE_DB_PASSWORD` here. Use the admin password as `POSTGRES_PASSWORD`. |

Generate each database password with `openssl rand -hex 32`. The PostgreSQL
image applies those initial credentials when it initializes an empty volume.
For an existing volume, change the roles' passwords in PostgreSQL as part of
rotation and update the corresponding files. [Official PostgreSQL image](https://hub.docker.com/_/postgres)

Create `<manager-root>/data/sandbox/backend-files` for the new sandbox. If an
older backend already uses that directory, stop that sandbox and decide how to
handle its files before preparing ownership. The new backend runs as container
UID/GID `10001:10001`. Under the default single-range rootless mapping, the host
owner is the first subordinate UID and GID for the account plus `10000` in each
case. Set mode `700` on the directory. Make sure the parent directories remain
traversable by the daemon. The deploy script tests access from inside the
backend container before running migrations. [Rootless UID/GID mapping](https://docs.docker.com/engine/security/rootless/uid-gid-mapping/)

For a fresh directory, use the subordinate ranges checked in step 1:

```bash
sandbox_files="$(dirname "$infra_dir")/data/sandbox/backend-files"
subuid=$(awk -F: -v user="$sandbox_user" '$1 == user { print $2; exit }' /etc/subuid)
subgid=$(awk -F: -v user="$sandbox_user" '$1 == user { print $2; exit }' /etc/subgid)

if [ -n "$subuid" ] && [ -n "$subgid" ] && ! sudo test -e "$sandbox_files"; then
  sudo install -d -m 700 -o "$((subuid + 10000))" -g "$((subgid + 10000))" \
    "$sandbox_files"
else
  echo 'Check the subordinate ranges and the existing storage path before proceeding.'
fi
```

## 3. Deploy and verify

From your VPS admin shell, run:

```bash
cd "$infra_dir" && ./scripts/deploy-nonprod.sh --env sandbox
```

The script uses the service account's rootless Docker daemon, pulls both app
images, checks the file mount, starts PostgreSQL, and waits for it to be healthy.
It runs pending TypeORM migrations from the compiled backend image. After those succeed,
the script recreates the backend and frontend and waits for both to pass their
health checks. `No services to build` is expected because the app images come
from GHCR.

Use the configured frontend port for the local health check:

```bash
frontend_port=18080
curl -fsS "http://127.0.0.1:$frontend_port/api/health"
```

Configure the sandbox LiteSpeed vhost to send requests to the frontend on
`127.0.0.1:<frontend-port>`. If the vhost has a separate `/api` rewrite, send it
to the same frontend upstream and preserve the `/api` prefix. For example, when
the existing frontend proxy is named `sandbox_frontend`:

```apache
RewriteRule ^/api/(.*)$ http://sandbox_frontend/api/$1 [P,L]
```

Apply the vhost change with LiteSpeed's graceful restart. Verify the frontend
and API through the actual HTTPS domain:

```bash
sandbox_origin=https://sandbox.example.com
curl -fsS -o /dev/null -w 'Frontend HTTP %{http_code}\n' "$sandbox_origin/"
curl -fsS "$sandbox_origin/api/health"
```

Both checks should return HTTP 200, with `"status":"ok"` in the API response.
If the local check works and the public frontend is up but the public API returns
503, check for a separate `/api` rule still pointing to a previous backend port.
[LiteSpeed proxy configuration](https://docs.litespeedtech.com/lsws/cp/cpanel/rewrite-proxy/) · [LiteSpeed control commands](https://docs.litespeedtech.com/lsws/commands/)

## Troubleshooting rootless container startup

If images pull but every container fails with a cgroup scope error such as
`Interactive authentication required`, check the service account's D-Bus
service with `as_sandbox systemctl --user status dbus.service`. Also check the
host's `/proc` mount with `findmnt -no OPTIONS /proc`. An older `runc` can fail
to identify the session bus owner when `/proc` uses `hidepid=invisible` or
`hidepid=2`. [Docker rootless troubleshooting](https://docs.docker.com/engine/security/rootless/troubleshoot/) · [runc issue #3124](https://github.com/opencontainers/runc/issues/3124)

On AlmaLinux 9, this deployment worked with the distribution's `crun` package
selected only in the rootless daemon. Use this workaround if the failure above
matches your host. Install `crun` with `sudo dnf install crun`. If a retired
PostgreSQL repository blocks DNF, disable that repository for this install only.
Merge the following settings into the service account's Docker daemon config at
`~/.config/docker/daemon.json`, keeping any existing settings:

```json
{
  "default-runtime": "crun",
  "runtimes": {
    "crun": { "path": "/usr/bin/crun" }
  }
}
```

Run `as_sandbox systemctl --user restart docker.service`, then confirm the
default runtime and start a small test container before retrying deployment.
[Docker alternative runtimes](https://docs.docker.com/engine/daemon/alternative-runtimes/)

```bash
as_sandbox docker info --format '{{.DefaultRuntime}}'
as_sandbox docker run --rm hello-world
```
