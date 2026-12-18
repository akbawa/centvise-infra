#!/usr/bin/env bash
set +x
set -Eeuo pipefail

case "${1:-}" in
  -h|--help) printf 'Usage: run %s as centvise-prod with no arguments.\n' "${0##*/}"; exit 0 ;;
esac
[[ $# == 0 ]] || { printf 'ERROR: The production deploy accepts no arguments.\n' >&2; exit 1; }

source "$(dirname "${BASH_SOURCE[0]}")/common-prod.sh"

progress preflight start "Validate production configuration and Docker access"
prepare_production
registry="$(read_setting "$DOCKER_ENV" CONTAINER_REGISTRY)"
registry_user="$(read_setting "$DOCKER_ENV" CONTAINER_REGISTRY_USER)"
pull_token="$(read_setting "$DOCKER_ENV" GHCR_PULL_TOKEN)"
[[ "$registry" == ghcr.io && -n "$registry_user" && "$registry_user" != replace-* && \
   -n "$pull_token" && "$pull_token" != replace-* ]] || error "Configure a pull-only GHCR credential."
log "Approved production release: $RELEASE_ID"
progress preflight ok

progress images start "Pull approved backend and frontend images"
if ! printf '%s\n' "$pull_token" | docker_cmd login "$registry" -u "$registry_user" --password-stdin >/dev/null 2>&1; then
  error "Production GHCR login failed (output suppressed)."
fi
unset pull_token
dc pull --policy always backend frontend
progress images ok

progress storage start "Check production backend file storage"
dc run --rm -T --no-deps --pull never backend sh -ec \
  'test -r /var/lib/centvise && test -w /var/lib/centvise && test -x /var/lib/centvise' || \
  error "Check the production storage mount and rootless UID/GID mapping."
progress storage ok

progress database start "Start PostgreSQL and verify health"
# Existing database containers are preserved. Database upgrades are separate operations.
dc up -d --no-recreate --pull missing --wait --wait-timeout 180 db
progress database ok

# An administrator must verify the backup/recovery checkpoint before deployment.
# Stop application writers before the schema migration.
progress migrations start "Stop application writers and apply PostgreSQL migrations"
dc stop frontend backend
dc run --rm -T --no-deps --pull never backend \
  node ./node_modules/typeorm/cli.js -d ./dist/db/typeorm.config.js migration:run
progress migrations ok

progress backend start "Recreate backend and verify approved image and health"
dc up -d --wait --wait-timeout 180 --no-deps --pull never --force-recreate backend
verify_running_image backend "$BACKEND_IMAGE"
progress backend ok

progress frontend start "Recreate frontend and verify approved image and health"
dc up -d --wait --wait-timeout 180 --no-deps --pull never --force-recreate frontend
verify_running_image frontend "$FRONTEND_IMAGE"
[[ "$(dc port frontend 8080)" == "127.0.0.1:$FRONTEND_HOST_PORT" ]] || error "Production frontend port does not match configuration."
verify_gateway
progress frontend ok

log "Production deployment completed: $RELEASE_ID"
