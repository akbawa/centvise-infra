#!/bin/bash -p
set -euo pipefail
umask 077

[[ $# -eq 0 && "$(/usr/bin/id -un)" == centvise-prod ]] || exit 64
cd /srv/centvise-prod/infra
prod_home=~centvise-prod
log=$(/usr/bin/mktemp /var/log/centvise-prod/deploy.XXXXXXXX)

# The initial 60-minute ceiling must be reviewed against the migration rehearsal.
exec /usr/bin/env -i "HOME=$prod_home" USER=centvise-prod LOGNAME=centvise-prod \
  PATH=/usr/bin:/bin:/usr/local/bin LANG=C CENTVISE_DEPLOY_PROGRESS=1 \
  /usr/bin/timeout --kill-after=10s 3600s /bin/bash \
  /srv/centvise-prod/infra/scripts/deploy-prod.sh </dev/null 3>&1 >"$log" 2>&1
