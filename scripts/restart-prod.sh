#!/usr/bin/env bash
set +x
set -Eeuo pipefail

if [[ $# != 1 ]]; then
  printf 'Usage: %s (--backend | --frontend | --all)\n' "${0##*/}" >&2
  exit 1
fi
case "$1" in
  --backend) services=(backend) ;;
  --frontend) services=(frontend) ;;
  --all) services=(backend frontend) ;;
  -h|--help) printf 'Usage: %s (--backend | --frontend | --all)\n' "${0##*/}"; exit 0 ;;
  *) printf 'ERROR: Select --backend, --frontend or --all.\n' >&2; exit 1 ;;
esac

source "$(dirname "${BASH_SOURCE[0]}")/common-prod.sh"
prepare_production

# Verify all selected containers exist before restarting any of them.
for service in "${services[@]}"; do
  [[ -n "$(dc ps -q "$service")" ]] || error "$service is not running; inspect the deployment before restarting."
done

for service in "${services[@]}"; do
  progress "$service" start "Restart $service and verify health"
  log "Restarting production $service"
  dc restart --no-deps "$service"
  wait_for_health "$service"
  progress "$service" ok
done
verify_gateway
log "Production restart completed."
