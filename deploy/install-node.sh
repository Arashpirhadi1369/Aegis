#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
export LC_ALL=C
[[ $(id -u) == 0 ]] || { echo "Run the installer as root on a dedicated Linux VPS."; exit 1; }
for c in systemctl useradd runuser install python3 realpath openssl curl; do command -v "$c" >/dev/null || { echo "Missing: $c"; exit 1; }; done
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=panel-access.sh
source "$ROOT/deploy/panel-access.sh"
DEST=/etc/aegis-node
DATA=/var/lib/aegis-node
BIN=/usr/local/bin/aegis-node
UNIT=/etc/systemd/system/aegis-node.service
if [[ -e "$DEST" || -e "$DATA" || -e "$UNIT" || -e "$BIN" ]] || id aegis-node >/dev/null 2>&1; then echo "Existing node installation detected. Refusing to overwrite. Follow upgrade instructions."; exit 1; fi
case "$(uname -m)" in x86_64) arch=amd64;; aarch64|arm64) arch=arm64;; *) echo "Unsupported CPU"; exit 1;; esac
SRC="$ROOT/dist/aegis-node-linux-$arch"
if [[ ! -x "$SRC" ]]; then command -v go >/dev/null || { echo "Provide Go 1.24+ or the released binary."; exit 1; }; SRC="$(mktemp)"; (cd "$ROOT/node" && CGO_ENABLED=0 go build -buildvcs=false -trimpath -o "$SRC" ./cmd/aegis-node); fi
read -r -p "Node display name: " name
[[ -n "$name" && "${#name}" -le 100 ]] || { echo "Invalid node name"; exit 1; }
read -r -p "Public TLS hostname (certificate SAN must match): " host
managed="${AEGIS_MANAGED_XRAY:-}"
if [[ -n "$managed" ]]; then
 [[ -x "$managed" && -f "$managed" && ! -e /usr/local/lib/aegis-node ]] || { echo "Invalid managed Xray"; exit 1; }
 xray="$managed"
else
 read -r -p "Absolute path to Xray executable: " xray
fi
[[ "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ && "$host" == *.* && "$host" != *..* ]] || { echo "Use a real DNS hostname."; exit 1; }
read -r -p "Certificate: 1=existing PEM files, 2=Let's Encrypt via Certbot [1]: " cert_mode
cert_mode="${cert_mode:-1}"
lineage=""
case "$cert_mode" in
  1) read -r -p "Absolute path to fullchain PEM: " cert; read -r -p "Absolute path to private key PEM: " key
     if [[ "$cert" =~ ^/etc/letsencrypt/live/([A-Za-z0-9._-]+)/fullchain\.pem$ ]]; then
      name_candidate="${BASH_REMATCH[1]}"
      if [[ "$name_candidate" != . && "$name_candidate" != .. && "$key" == "/etc/letsencrypt/live/$name_candidate/privkey.pem" && -f "/etc/letsencrypt/renewal/$name_candidate.conf" ]]; then
       lineage="/etc/letsencrypt/live/$name_candidate"
      fi
     fi;;
  2)
   echo "Requires DNS pointing at this VPS and publicly reachable TCP 80, with no listener on that port. No firewall rules will be changed."
   command -v ss >/dev/null || { echo "Install iproute2 first."; exit 1; }
   [[ -z "$(ss -H -ltn 'sport = :80')" ]] || { echo "TCP 80 is already in use; select existing certificate instead."; exit 1; }
   read -r -p "Email for Let's Encrypt: " email
   [[ "$email" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || { echo "Invalid email"; exit 1; }
   read -r -p "Obtain production certificate and accept Let's Encrypt terms? [y/N]: " agree
   [[ "$agree" =~ ^[yY]$ ]] || exit 1
   if ! command -v certbot >/dev/null; then
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends certbot
   fi
   certname="aegis-$host"
   certbot certonly --standalone --non-interactive --agree-tos --email "$email" --cert-name "$certname" -d "$host"
   lineage="/etc/letsencrypt/live/$certname"; cert="$lineage/fullchain.pem"; key="$lineage/privkey.pem"
   ;;
  *) echo "Invalid certificate mode"; exit 1;;
esac
# Direct HTTPS is offered by default, but requires explicit confirmation.
choose_panel 2 8787 ""
[[ "$panel_port" != 19090 ]] || { echo "Panel cannot use Xray API port 19090"; exit 1; }
command -v ss >/dev/null || { echo "Install iproute2 first."; exit 1; }
[[ -z "$(ss -H -ltn "sport = :$panel_port")" ]] || { echo "Panel TCP port is already in use"; exit 1; }
read -r -p "Central HTTPS URL (empty for standalone): " central
token=""
if [[ -n "$central" ]]; then [[ "$central" == https://* ]] || { echo "Central must use HTTPS"; exit 1; }; read -r -s -p "Central enrollment token: " token; echo; [[ "$token" =~ ^[a-f0-9]{64}$ ]] || { echo "Invalid token"; exit 1; }; fi
read -r -s -p "Admin password (14–256 bytes): " pass; echo
read -r -s -p "Repeat password: " again; echo
[[ "$pass" == "$again" && "${#pass}" -ge 14 && "${#pass}" -le 256 ]] || { echo "Password mismatch or length invalid"; exit 1; }
[[ "$xray" = /* && -x "$xray" && "$cert" = /* && -f "$cert" && "$key" = /* && -f "$key" && -n "$host" && -n "$name" ]] || { echo "Invalid paths or hostname"; exit 1; }
openssl x509 -in "$cert" -checkend 0 -noout >/dev/null
openssl x509 -in "$cert" -checkhost "$host" -noout | grep -q 'does match certificate'
diff -q <(openssl x509 -in "$cert" -pubkey -noout) <(openssl pkey -in "$key" -pubout) >/dev/null || { echo "Certificate and private key do not match"; exit 1; }
xray="$(realpath "$xray")"
if [[ -n "$managed" ]]; then
 install -d -o root -g root -m 0755 /usr/local/lib/aegis-node
 install -m 0755 "$xray" /usr/local/lib/aegis-node/xray
 xray=/usr/local/lib/aegis-node/xray
else
 [[ "$xray" != /root/* && "$xray" != /home/* ]] || { echo "Xray must be in a system path accessible to the service."; exit 1; }
fi
# Never overwrite a preexisting service or change firewall rules. A failed install is intentionally retained for diagnosis.
useradd --system --no-create-home --shell /usr/sbin/nologin aegis-node
install -d -o root -g aegis-node -m 0750 "$DEST"
install -d -o aegis-node -g aegis-node -m 0700 "$DATA"
if [[ -n "${AEGIS_GEO_DIR:-}" ]]; then
 (cd "$AEGIS_GEO_DIR" && sha256sum -c SHA256SUMS)
 install -d -o root -g aegis-node -m 0750 "$DEST/geo"
 for f in geoip.dat geosite.dat geo.version SHA256SUMS; do install -o root -g aegis-node -m 0640 "$AEGIS_GEO_DIR/$f" "$DEST/geo/$f"; done
else
 echo "Geo data not supplied; use the standard Aegis installer to provision country routing."
fi
install -m 0755 "$SRC" "$BIN"
install -o root -g aegis-node -m 0640 "$cert" "$DEST/fullchain.pem"
install -o root -g aegis-node -m 0640 "$key" "$DEST/privkey.pem"
NODE_NAME="$name" NODE_HOST="$host" XRAY_PATH="$xray" CENTRAL_URL="$central" CENTRAL_TOKEN="$token" PANEL_MODE="$panel_mode" PANEL_PORT="$panel_port" PANEL_PATH="$panel_path" python3 - <<'PY' > "$DEST/node.json"
import json,os
c=dict(node_name=os.environ["NODE_NAME"], public_host=os.environ["NODE_HOST"], xray_binary=os.environ["XRAY_PATH"], data_dir="/var/lib/aegis-node", listen="127.0.0.1:"+os.environ["PANEL_PORT"], xray_api="127.0.0.1:19090", certificate="/etc/aegis-node/fullchain.pem", private_key="/etc/aegis-node/privkey.pem", central_url=os.environ["CENTRAL_URL"], central_token=os.environ["CENTRAL_TOKEN"])
if os.environ["PANEL_MODE"]=="2":
 c.update(listen=":"+os.environ["PANEL_PORT"],panel_certificate=c["certificate"],panel_key=c["private_key"],panel_path=os.environ["PANEL_PATH"])
print(json.dumps(c,ensure_ascii=False,indent=2))
PY
chown root:aegis-node "$DEST/node.json"; chmod 0640 "$DEST/node.json"
install -o root -g root -m 0600 "$ROOT/deploy/panel-access.sh" "$DEST/panel-access.sh"
install -o root -g root -m 0700 "$ROOT/deploy/renew-certificate.sh" "$DEST/renew-certificate.sh"
unset token again
printf '%s\n' "$pass" | runuser -u aegis-node -- "$BIN" init -config "$DEST/node.json"
unset pass
install -m 0644 "$ROOT/deploy/aegis-node.service" "$UNIT"
systemctl daemon-reload
systemctl enable --now aegis-node.service
ok=0
for _ in {1..20}; do
 if systemctl is-active --quiet aegis-node.service && "$BIN" health -config "$DEST/node.json" >/dev/null 2>&1; then ok=1; break; fi
 sleep 1
done
[[ "$ok" == 1 ]] || { echo "Service not healthy; retained for diagnosis. Run journalctl -u aegis-node."; exit 1; }
if [[ -n "$lineage" ]]; then
 printf '%s\n' "$lineage" > "$DEST/acme-lineage"
 chmod 0600 "$DEST/acme-lineage"
 install -d -m 0755 /etc/letsencrypt/renewal-hooks/deploy
 install -o root -g root -m 0755 "$ROOT/deploy/renew-certificate.sh" /etc/letsencrypt/renewal-hooks/deploy/aegis-node
 # Certbot package normally provides a timer or cron. Confirm explicitly.
 systemctl enable --now certbot.timer || echo "Warning: enable Certbot's renewal scheduler manually."
fi
show_panel "$DEST/node.json"
if [[ -z "$lineage" ]]; then echo "External PEM certificate: renewal is managed externally. Attach a Certbot lineage later with sudo aegis certificate."; fi
echo "Check systemctl status aegis-node and the panel before opening your selected client port in the firewall (Hysteria2: UDP; Shadowsocks: TCP/UDP; TLS/REALITY: TCP)."
