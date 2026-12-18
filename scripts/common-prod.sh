#!/usr/bin/env bash

# Shared production preflight for deploy-prod.sh and restart-prod.sh.
# Never trace registry or database credentials.
set +x
set -Eeuo pipefail
umask 077
export PATH=/usr/bin:/bin:/usr/local/bin

INFRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
ENV_DIR="$INFRA_DIR/environments/prod"
DOCKER_ENV="$ENV_DIR/docker.env"
BACKEND_ENV="$ENV_DIR/backend.env"
POSTGRES_ENV="$ENV_DIR/postgres.env"
RELEASE_FILE="$INFRA_DIR/production-release.env"

log() { printf '=> %s\n' "$1"; }
error() { printf 'ERROR: %s\n' "$1" >&2; exit 1; }

progress() {
  if [[ "${CENTVISE_DEPLOY_PROGRESS:-}" == 1 ]]; then
    (trap '' PIPE; printf 'STEP %s\n' "$*" >&3) 2>/dev/null || :
  fi
}

read_setting() {
  awk -v key="$2" 'index($0, key "=") == 1 { value = substr($0, length(key) + 2); sub(/\r$/, "", value); print value; exit }' "$1"
}

docker_cmd() {
  # Only the selected production socket, temporary config and approved Compose inputs.
  env -i HOME="$PROD_HOME" PATH="$PATH" LANG=C \
    XDG_RUNTIME_DIR="$RUNTIME_DIR" DOCKER_HOST="unix://$SOCKET" \
    DOCKER_CONFIG="$DOCKER_CONFIG_DIR" BACKEND_IMAGE="$BACKEND_IMAGE" \
    FRONTEND_IMAGE="$FRONTEND_IMAGE" FRONTEND_HOST_PORT="$FRONTEND_HOST_PORT" \
    POSTGRES_IMAGE="$POSTGRES_IMAGE" docker "$@" 3>&-
}

dc() {
  docker_cmd compose --project-name centvise-prod --env-file /dev/null \
    -f "$INFRA_DIR/docker/compose.prod.yml" "$@"
}

prepare_production() {
  [[ "$INFRA_DIR" == /srv/centvise-prod/infra ]] || error "Use the production checkout at /srv/centvise-prod/infra."
  [[ "$(id -un)" == centvise-prod ]] || error "Run this command as centvise-prod."

  local mode file setting app_password admin_password security_options
  [[ -d "$ENV_DIR" && ! -L "$ENV_DIR" && -O "$ENV_DIR" && "$(stat -c '%a' "$ENV_DIR")" == 700 ]] || \
    error "The production environment directory must be owned by centvise-prod with mode 700."
  for file in "$DOCKER_ENV" "$BACKEND_ENV" "$POSTGRES_ENV"; do
    [[ -f "$file" && ! -L "$file" && -O "$file" ]] || error "Missing or incorrectly owned production file: $file."
    mode="$(stat -c '%a' "$file")"
    [[ "$mode" == 600 || "$mode" == 400 ]] || error "$file must have mode 600 or 400."
  done

  [[ -f "$RELEASE_FILE" && ! -L "$RELEASE_FILE" ]] || error "Missing approved production release record."
  [[ "$(stat -c '%u' "$RELEASE_FILE")" == 0 ]] || error "The production release record must be owned by root."
  mode="$(stat -c '%a' "$RELEASE_FILE")"
  (( (8#$mode & 8#022) == 0 )) || error "The production release record must be writable only by root."

  [[ "$(read_setting "$DOCKER_ENV" ENV_NAME)" == prod && "$(read_setting "$DOCKER_ENV" PROJECT_NAME)" == centvise ]] || \
    error "Set PROJECT_NAME=centvise and ENV_NAME=prod in $DOCKER_ENV."

  FRONTEND_HOST_PORT="$(read_setting "$DOCKER_ENV" FRONTEND_HOST_PORT)"
  [[ "$FRONTEND_HOST_PORT" =~ ^[1-9][0-9]{3,4}$ ]] && (( FRONTEND_HOST_PORT >= 1024 && FRONTEND_HOST_PORT <= 65535 )) || \
    error "Set FRONTEND_HOST_PORT to an unused port between 1024 and 65535."
  POSTGRES_IMAGE="$(read_setting "$DOCKER_ENV" POSTGRES_IMAGE)"
  [[ "$POSTGRES_IMAGE" =~ ^(docker\.io/library/)?postgres(:18\.[0-9]+|@sha256:[a-f0-9]{64})$ ]] || \
    error "Set POSTGRES_IMAGE to a reviewed PostgreSQL 18 version or digest."

  SOURCE_COMMIT="$(read_setting "$RELEASE_FILE" SOURCE_COMMIT)"
  RELEASE_ID="$(read_setting "$RELEASE_FILE" RELEASE_ID)"
  BACKEND_IMAGE="$(read_setting "$RELEASE_FILE" BACKEND_IMAGE)"
  FRONTEND_IMAGE="$(read_setting "$RELEASE_FILE" FRONTEND_IMAGE)"
  [[ "$SOURCE_COMMIT" =~ ^[a-f0-9]{40}$ && "$RELEASE_ID" == "prod-$SOURCE_COMMIT" ]] || \
    error "The release must identify a full commit and its prod-<commit> release ID."
  [[ "$BACKEND_IMAGE" =~ ^ghcr\.io/[a-z0-9][a-z0-9-]*/centvise-backend@sha256:[a-f0-9]{64}$ ]] || \
    error "Set BACKEND_IMAGE to the approved GHCR backend digest."
  [[ "$FRONTEND_IMAGE" =~ ^ghcr\.io/[a-z0-9][a-z0-9-]*/centvise-frontend@sha256:[a-f0-9]{64}$ ]] || \
    error "Set FRONTEND_IMAGE to the approved GHCR frontend digest."
  [[ "${BACKEND_IMAGE%/*}" == "${FRONTEND_IMAGE%/*}" ]] || error "Both images must belong to the same GHCR owner."

  for setting in HOST=0.0.0.0 PORT=4000 CENTVISE_STORAGE_ROOT=/var/lib/centvise \
    DATABASE_ENGINE=postgres PGHOST=db PGPORT=5432 PGDATABASE=centvise PGUSER=centvise PGSSL=false; do
    [[ "$(read_setting "$BACKEND_ENV" "${setting%%=*}")" == "${setting#*=}" ]] || error "Set $setting in $BACKEND_ENV."
  done

  local client_url jwt_secret
  client_url="$(read_setting "$BACKEND_ENV" CLIENT_URL)"
  jwt_secret="$(read_setting "$BACKEND_ENV" JWT_SECRET)"
  [[ "$client_url" == https://* && "$client_url" != https://production.example.com && \
    "$(read_setting "$BACKEND_ENV" WHITELISTED_DOMAIN)" == "$client_url" ]] || \
    error "Configure the production HTTPS client URL and matching allowed origin."
  [[ -n "$jwt_secret" && "$jwt_secret" != replace-* ]] || error "Configure the production JWT secret."

  app_password="$(read_setting "$BACKEND_ENV" PGPASSWORD)"
  admin_password="$(read_setting "$POSTGRES_ENV" POSTGRES_PASSWORD)"
  [[ -n "$app_password" && "$app_password" != replace-* && -n "$admin_password" && \
    "$admin_password" != replace-* && "$app_password" != "$admin_password" ]] || \
    error "Configure distinct production PostgreSQL application and admin passwords."
  [[ "$(read_setting "$POSTGRES_ENV" CENTVISE_DB_PASSWORD)" == "$app_password" ]] || \
    error "Match the PostgreSQL application password in backend.env and postgres.env."
  unset app_password admin_password

  PROD_HOME="$(getent passwd centvise-prod | cut -d: -f6)"
  [[ -n "$PROD_HOME" && -d "$PROD_HOME" && -O "$PROD_HOME" ]] || error "Production account home is unavailable."
  RUNTIME_DIR="/run/user/$(id -u)"
  SOCKET="$RUNTIME_DIR/docker.sock"
  [[ -d "$RUNTIME_DIR" && -O "$RUNTIME_DIR" && -S "$SOCKET" && -O "$SOCKET" ]] || \
    error "The production rootless Docker socket is unavailable or owned by another account."

  exec 9>"$RUNTIME_DIR/centvise-prod.lock"
  flock -n 9 || error "A production deployment or restart is already running, or flock is unavailable."

  DOCKER_CONFIG_DIR="$(mktemp -d /tmp/centvise-prod-docker.XXXXXX)"
  trap 'rm -rf -- "$DOCKER_CONFIG_DIR"' EXIT
  security_options="$(docker_cmd info --format '{{range .SecurityOptions}}{{println .}}{{end}}')"
  grep -Fxq 'name=rootless' <<< "$security_options" || error "The production Docker daemon did not report rootless mode."
  dc config --quiet
}

verify_running_image() {
  local service="$1" image="$2" container_id running_id approved_id
  container_id="$(dc ps -q "$service")"
  [[ -n "$container_id" ]] || error "$service container is unavailable."
  running_id="$(docker_cmd inspect --format '{{.Image}}' "$container_id")"
  approved_id="$(docker_cmd image inspect --format '{{.Id}}' "$image")"
  [[ "$running_id" == "$approved_id" ]] || error "$service is not running the approved image."
}

wait_for_health() {
  local service="$1" container_id status deadline
  deadline=$((SECONDS + 180))
  while (( SECONDS < deadline )); do
    container_id="$(dc ps -a -q "$service")"
    [[ -n "$container_id" ]] || error "$service container does not exist."
    status="$(docker_cmd inspect --format '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' "$container_id")"
    case "$status" in
      'running healthy') return ;;
      exited*|dead*) error "$service stopped before becoming healthy." ;;
    esac
    sleep 2
  done
  error "Timed out waiting for $service health."
}

verify_gateway() {
  local address
  address="$(dc port frontend 8080)"
  [[ "$address" =~ ^127\.0\.0\.1:[0-9]+$ ]] || error "The production frontend is not published on loopback."
  curl --fail --silent --show-error --max-time 10 \
    "http://$address/api/health" >/dev/null 3>&- || error "Production frontend API health check failed."
}
