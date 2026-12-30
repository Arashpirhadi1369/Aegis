#!/usr/bin/env bash
# Called only by inspected, root-run installer after successful node upgrade.
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
command -v certbot >/dev/null || { echo "Install certbot with apt to enable managed domains." >&2; exit 1; }
install -d -o root -g aegis-node -m 0750 /etc/aegis-node/managed-domains
install -o root -g root -m 0700 "$ROOT/deploy/domain-agent.py" /etc/aegis-node/domain-agent.py
install -o root -g root -m 0644 "$ROOT/deploy/aegis-domains.service" /etc/systemd/system/aegis-domains.service
install -o root -g root -m 0644 "$ROOT/deploy/aegis-domains.timer" /etc/systemd/system/aegis-domains.timer
systemctl daemon-reload
systemctl enable --now aegis-domains.timer
