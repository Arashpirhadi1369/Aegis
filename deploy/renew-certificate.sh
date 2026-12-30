#!/usr/bin/env bash
# Certbot deploy hook; can also explicitly adopt a verified Certbot lineage.
set -Eeuo pipefail
umask 077
export LC_ALL=C
D=/etc/aegis-node
BIN=/usr/local/bin/aegis-node
[[ $(id -u) == 0 && -r "$D/node.json" ]] || exit 0
adopt=0
if [[ "${1:-}" == --adopt && $# == 2 ]]; then
 adopt=1; requested="$2"
elif [[ $# != 0 ]]; then
 echo "Invalid renewal hook arguments" >&2; exit 2
else
 [[ -r "$D/acme-lineage" && -n "${RENEWED_LINEAGE:-}" ]] || exit 0
 requested="$RENEWED_LINEAGE"
 [[ "$requested" == "$(cat "$D/acme-lineage")" ]] || exit 0
fi
exec 8>/run/lock/aegis-installer.lock
flock -w 30 8
if [[ "$adopt" == 0 ]]; then
 [[ -r "$D/acme-lineage" && "$requested" == "$(cat "$D/acme-lineage")" ]] || exit 0
fi
[[ "$requested" =~ ^/etc/letsencrypt/live/([A-Za-z0-9._-]+)$ ]] || { echo "Invalid Certbot lineage" >&2; exit 1; }
name="${BASH_REMATCH[1]}"
[[ "$name" != . && "$name" != .. && -f "/etc/letsencrypt/renewal/$name.conf" ]] || { echo "No Certbot renewal configuration for $name" >&2; exit 1; }
lineage="$requested"
host="$(python3 -I - "$D/node.json" <<'PY'
import json,sys
c=json.load(open(sys.argv[1]))
if c.get("certificate")!="/etc/aegis-node/fullchain.pem" or c.get("private_key")!="/etc/aegis-node/privkey.pem": raise SystemExit("custom TLS paths")
print(c["public_host"])
PY
)"
openssl x509 -in "$lineage/fullchain.pem" -checkend 0 -noout
openssl x509 -in "$lineage/fullchain.pem" -checkhost "$host" -noout | grep -q 'does match certificate'
diff -q <(openssl x509 -in "$lineage/fullchain.pem" -pubkey -noout) <(openssl pkey -in "$lineage/privkey.pem" -pubout) >/dev/null
tmp="$(mktemp -d "$D/.renew-XXXXXX")"
trap 'rm -rf -- "$tmp"' EXIT
cp -p "$D/fullchain.pem" "$tmp/old-cert"
cp -p "$D/privkey.pem" "$tmp/old-key"
install -o root -g aegis-node -m 0640 "$lineage/fullchain.pem" "$tmp/new-cert"
install -o root -g aegis-node -m 0640 "$lineage/privkey.pem" "$tmp/new-key"
if [[ "$adopt" == 1 ]]; then
 printf '%s\n' "$lineage" > "$tmp/lineage"
 chmod 0600 "$tmp/lineage"
 install -d -m 0755 /etc/letsencrypt/renewal-hooks/deploy
 install -o root -g root -m 0755 "$D/renew-certificate.sh" /etc/letsencrypt/renewal-hooks/deploy/aegis-node
fi
# Avoid restart if the PEMs already match, e.g. attaching a preexisting lineage.
if cmp -s "$tmp/old-cert" "$tmp/new-cert" && cmp -s "$tmp/old-key" "$tmp/new-key"; then
 if [[ "$adopt" == 1 ]]; then mv -f "$tmp/lineage" "$D/acme-lineage"; fi
 echo "Aegis certificate already current."
 exit 0
fi
# Stop so no config-validation or restart can observe mismatched PEM files.
was_active=0
if systemctl is-active --quiet aegis-node.service; then
 was_active=1
 systemctl stop aegis-node.service
fi
rollback() {
 echo 'Aegis certificate update failed; restoring previous files.' >&2
 systemctl stop aegis-node.service || true
 mv -f "$tmp/old-cert" "$D/fullchain.pem"
 mv -f "$tmp/old-key" "$D/privkey.pem"
 if [[ "$was_active" == 1 ]]; then systemctl start aegis-node.service; fi
 exit 1
}
if ! mv -f "$tmp/new-cert" "$D/fullchain.pem" || ! mv -f "$tmp/new-key" "$D/privkey.pem"; then rollback; fi
if ! runuser -u aegis-node -- "$BIN" check -config "$D/node.json"; then rollback; fi
if [[ "$was_active" == 1 ]]; then
 if ! systemctl start aegis-node.service; then rollback; fi
 ok=0
 for _ in {1..20}; do
  if systemctl is-active --quiet aegis-node.service && "$BIN" health -config "$D/node.json" >/dev/null 2>&1; then ok=1; break; fi
  sleep 1
 done
 [[ "$ok" == 1 ]] || rollback
fi
if [[ "$adopt" == 1 ]] && ! mv -f "$tmp/lineage" "$D/acme-lineage"; then rollback; fi
echo 'Aegis certificate updated.'
