#!/usr/bin/env bash
# Install a durable bastion TCP forward to hub Perses (MetalLB Service).
# Requires: ncat, systemd, root.
#
# Usage:
#   LISTEN_ADDR=<bastion-ip> \
#   UPSTREAM_ADDR=<perses-lb-ip> \
#   ./docs/lab/manifests/apply-perses-bastion-forward.sh
#
# Optional: LISTEN_PORT (default 18443), UPSTREAM_PORT (default 443),
#           ENV_FILE, UNIT_DST.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
ENV_FILE=${ENV_FILE:-/etc/ai-grid/perses-bastion-forward.env}
UNIT_DST=${UNIT_DST:-/etc/systemd/system/perses-bastion-forward.service}
LISTEN_PORT=${LISTEN_PORT:-18443}
UPSTREAM_PORT=${UPSTREAM_PORT:-443}

: "${LISTEN_ADDR:?set LISTEN_ADDR to the bastion address clients will dial}"
: "${UPSTREAM_ADDR:?set UPSTREAM_ADDR to the Perses LoadBalancer IP}"

command -v ncat >/dev/null || { echo "ncat required" >&2; exit 1; }

install -d -m 0755 "$(dirname "$ENV_FILE")"
umask 027
cat >"$ENV_FILE" <<EOF
LISTEN_ADDR=${LISTEN_ADDR}
LISTEN_PORT=${LISTEN_PORT}
UPSTREAM_ADDR=${UPSTREAM_ADDR}
UPSTREAM_PORT=${UPSTREAM_PORT}
EOF
chmod 0640 "$ENV_FILE"

# Materialize unit: EnvironmentFile supplies vars; ExecStart uses shell form via ncat --sh-exec.
install -m 0644 "$ROOT/docs/lab/manifests/perses-bastion-forward.service.in" "$UNIT_DST"

systemctl daemon-reload
systemctl enable --now perses-bastion-forward.service
systemctl --no-pager --full status perses-bastion-forward.service || true

echo "Forward listening on ${LISTEN_ADDR}:${LISTEN_PORT} -> ${UPSTREAM_ADDR}:${UPSTREAM_PORT}"
echo "OSAC console: hostAlias Perses Service DNS -> ${LISTEN_ADDR}; PERSES_URL https://<perses-svc-dns>:${LISTEN_PORT}"
