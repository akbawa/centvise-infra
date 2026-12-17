#!/usr/bin/env bash

# Never trace registry tokens or application passwords.
set +x
set -Eeuo pipefail
umask 077

INFRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

usage() { printf 'Usage: %s --env sandbox\n' "${0##*/}"; }
log() { printf '=> %s\n' "$1"; }
error() { printf 'ERROR: %s\n' "$1" >&2; exit 1; }

case "${1:-}" in
  --env) [[ $# == 2 ]] || error "Pass one environment with --env."; environment="$2" ;;
  --env=*) [[ $# == 1 ]] || error "Pass one environment with --env."; environment="${1#--env=}" ;;
  -h|--help) usage; exit 0 ;;
  *) usage >&2; exit 1 ;;
esac
[[ "$environment" == sandbox ]] || error "Only sandbox is enabled for this deployment command."

deploy_user=centvise-nonprod
if [[ "$(id -un)" != "$deploy_user" ]]; then
  exec sudo -H -u "$deploy_user" -- env -u XDG_RUNTIME_DIR \
    bash "$INFRA_DIR/scripts/deploy-nonprod.sh" --env "$environment"
fi

# The API launcher reserves fd 3 for progress. Manual deploys keep their usual output.
progress() {
  if [[ "${CENTVISE_DEPLOY_PROGRESS:-}" == 1 ]]; then
    # A disconnected status consumer must not interrupt a deployment.
    (trap '' PIPE; printf 'STEP %s\n' "$*" >&3) 2>/dev/null || :
  fi
}

progress preflight start "Validate sandbox configuration and Docker access"
env_dir="$INFRA_DIR/environments/$environment"
docker_env="$env_dir/docker.env"
backend_env="$env_dir/backend.env"
postgres_env="$env_dir/postgres.env"

read_setting() {
  awk -v key="$2" 'index($0, key "=") == 1 { value = substr($0, length(key) + 2); sub(/\r$/, "", value); print value; exit }' "$1"
}

for env_file in "$docker_env" "$backend_env" "$postgres_env"; do
  [[ -f "$env_file" ]] || error "Missing configuration file: $env_file"
  mode="$(stat -c '%a' "$env_file" 2>/dev/null || stat -f '%Lp' "$env_file")"
  [[ "$mode" == 600 || "$mode" == 400 ]] || error "$env_file must have mode 600 or 400."
done

[[ "$(read_setting "$docker_env" ENV_NAME)" == "$environment" ]] || \
  error "ENV_NAME in $docker_env must be $environment."

registry="$(read_setting "$docker_env" CONTAINER_REGISTRY)"
registry_user="$(read_setting "$docker_env" CONTAINER_REGISTRY_USER)"
pull_token="$(read_setting "$docker_env" GHCR_PULL_TOKEN)"
[[ -n "$registry" && -n "$registry_user" && -n "$pull_token" && "$pull_token" != replace-* ]] || \
  error "Set CONTAINER_REGISTRY, CONTAINER_REGISTRY_USER, and GHCR_PULL_TOKEN in $docker_env."

frontend_port="$(read_setting "$docker_env" FRONTEND_HOST_PORT)"
[[ "$frontend_port" =~ ^[0-9]{4,5}$ ]] && (( 10#$frontend_port >= 1024 && 10#$frontend_port <= 65535 )) || \
  error "Set FRONTEND_HOST_PORT in $docker_env to an unused port from 1024 to 65535."

for setting in HOST=0.0.0.0 PORT=4000 CENTVISE_STORAGE_ROOT=/var/lib/centvise \
  DATABASE_ENGINE=postgres PGHOST=db PGPORT=5432 PGDATABASE=centvise PGUSER=centvise; do
  [[ "$(read_setting "$backend_env" "${setting%%=*}")" == "${setting#*=}" ]] || \
    error "Set $setting in $backend_env."
done

app_password="$(read_setting "$backend_env" PGPASSWORD)"
postgres_password="$(read_setting "$postgres_env" POSTGRES_PASSWORD)"
[[ -n "$postgres_password" && "$postgres_password" != replace-* && -n "$app_password" && \
   "$app_password" != replace-* && "$postgres_password" != "$app_password" ]] || \
  error "Set distinct PostgreSQL admin and app passwords."
[[ "$(read_setting "$postgres_env" CENTVISE_DB_PASSWORD)" == "$app_password" ]] || \
  error "Match CENTVISE_DB_PASSWORD in postgres.env to PGPASSWORD in backend.env."
unset app_password postgres_password

runtime_dir="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
socket="$runtime_dir/docker.sock"
[[ -d "$runtime_dir" && -O "$runtime_dir" && -S "$socket" && -O "$socket" ]] || \
  error "Rootless Docker socket unavailable or owned by another user: $socket"
unset DOCKER_CONTEXT
export XDG_RUNTIME_DIR="$runtime_dir"
export DOCKER_HOST="unix://$socket"
security_options="$(docker info --format '{{range .SecurityOptions}}{{println .}}{{end}}' 3>&-)"
grep -Fxq 'name=rootless' <<< "$security_options" || error "The selected Docker daemon did not report rootless mode."

# Only one deployment can migrate this environment at a time.
exec 9>"$runtime_dir/centvise-${environment}.lock"
flock -n 9 || error "Another deployment for $environment is running, or flock is unavailable."

project="$(read_setting "$docker_env" PROJECT_NAME)"
export ENV_NAME="$environment" FRONTEND_HOST_PORT="$frontend_port" PROJECT_NAME="${project:-centvise}"
for key in BACKEND_IMAGE_REPOSITORY BACKEND_IMAGE_TAG FRONTEND_IMAGE_REPOSITORY FRONTEND_IMAGE_TAG; do
  value="$(read_setting "$docker_env" "$key")"
  [[ -n "$value" ]] || error "Set $key in $docker_env."
  export "$key=$value"
done
dc() {
  docker compose --project-name "$PROJECT_NAME-$environment" --env-file "$docker_env" \
    -f "$INFRA_DIR/docker/compose.nonprod.yml" "$@" 3>&-
}

docker_config_dir="$(mktemp -d /tmp/centvise-docker-config.XXXXXX)"
cleanup() { rm -rf -- "$docker_config_dir"; }
trap cleanup EXIT
export DOCKER_CONFIG="$docker_config_dir"

dc config --quiet
progress preflight ok

progress images start "Pull backend and frontend images"
log "Pulling $environment app images"
if ! printf '%s\n' "$pull_token" | docker login "$registry" -u "$registry_user" --password-stdin >/dev/null 2>&1 3>&-; then
  error "Container registry login failed (output suppressed)."
fi
unset pull_token
dc pull --policy always backend frontend
progress images ok

progress storage start "Check backend file storage"
log "Checking the backend file mount"
dc run --rm -T --no-deps --pull never backend sh -ec \
  'test -r /var/lib/centvise && test -w /var/lib/centvise && test -x /var/lib/centvise' || \
  error "The backend cannot access /var/lib/centvise. Check the bind mount and rootless UID/GID mapping."
progress storage ok

progress database start "Start PostgreSQL and verify health"
log "Starting PostgreSQL and waiting for health"
dc up -d --wait --wait-timeout 180 db
progress database ok

progress migrations start "Apply pending PostgreSQL migrations"
log "Applying pending PostgreSQL migrations"
dc run --rm -T --no-deps --pull never backend \
  node ./node_modules/typeorm/cli.js -d ./dist/db/typeorm.config.js migration:run
progress migrations ok

log "Starting the backend and frontend"
progress backend start "Recreate backend and verify health"
dc up -d --wait --wait-timeout 180 --no-deps --pull never --force-recreate backend
progress backend ok

progress frontend start "Recreate frontend and verify health"
dc up -d --wait --wait-timeout 180 --no-deps --pull never --force-recreate frontend
progress frontend ok
log "Deployment completed for $environment"
