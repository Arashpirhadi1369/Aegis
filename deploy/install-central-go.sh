#!/usr/bin/env bash
# Fresh installation of the Laravel Go Central preview (not a PHP database migration).
set -Eeuo pipefail
umask 077
[[ $(id -u) == 0 ]] || { echo "Run with sudo";exit 1; }
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
case "$(uname -m)" in x86_64) arch=amd64;; aarch64|arm64) arch=arm64;; *) echo "Unsupported CPU";exit 1;; esac
SRC="$ROOT/dist/aegis-central-linux-$arch"
[[ -x "$SRC" && ! -L "$SRC" ]] || { echo "Missing Central executable";exit 1; }
(cd "$ROOT/dist"; grep -E "^[a-f0-9]{64}  aegis-central-linux-$arch$" SHA256SUMS | sha256sum -c -)
[[ "$("$SRC" version)" == "Aegis Central $(cat "$ROOT/dist/VERSION")" ]] || { echo "Version mismatch";exit 1; }
[[ ! -e /etc/aegis-central-go && ! -e /var/lib/aegis-central-go && ! -e /etc/systemd/system/aegis-central-go.service ]] || { echo "Existing Central Go installation; do not overwrite.";exit 1; }
read -r -p "Central TLS hostname: " host
[[ "$host" =~ ^[A-Za-z0-9][A-Za-z0-9.-]{1,251}[A-Za-z0-9]$ && "$host" != *..* ]] || exit 1
read -r -p "HTTPS TCP port [8443]: " port;port="${port:-8443}"
[[ "$port" =~ ^[1-9][0-9]{0,4}$ && "$port" -le 65535 ]] || exit 1
[[ -z "$(ss -H -ltn "sport = :$port")" ]] || { echo "Port occupied";exit 1; }
read -r -p "Fullchain PEM path: " cert
read -r -p "Private key PEM path: " key
[[ -f "$cert" && -f "$key" && "$cert" = /* && "$key" = /* ]] || exit 1
openssl x509 -in "$cert" -checkend 0 -noout
openssl x509 -in "$cert" -checkhost "$host" -noout | grep -q 'does match certificate'
diff -q <(openssl x509 -in "$cert" -pubkey -noout) <(openssl pkey -in "$key" -pubout)
read -r -s -p "Admin password (14+ bytes): " pass;echo
read -r -s -p "Repeat password: " again;echo
[[ "$pass" == "$again" && "${#pass}" -ge 14 && "${#pass}" -le 256 ]] || exit 1
useradd --system --no-create-home --shell /usr/sbin/nologin aegis-central-go
install -d -o root -g aegis-central-go -m 0750 /etc/aegis-central-go
install -d -o aegis-central-go -g aegis-central-go -m 0700 /var/lib/aegis-central-go
install -o root -g root -m 0755 "$SRC" /usr/local/bin/aegis-central
install -o root -g aegis-central-go -m 0640 "$cert" /etc/aegis-central-go/fullchain.pem
install -o root -g aegis-central-go -m 0640 "$key" /etc/aegis-central-go/privkey.pem
printf '%s\n' "$pass" | runuser -u aegis-central-go -- /usr/local/bin/aegis-central init -data /var/lib/aegis-central-go
unset pass again
cat > /etc/systemd/system/aegis-central-go.service <<UNIT
[Unit]
Description=Aegis Central (Laravel Go preview)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=aegis-central-go
Group=aegis-central-go
WorkingDirectory=/var/lib/aegis-central-go
ExecStart=/usr/local/bin/aegis-central run -data /var/lib/aegis-central-go -listen 0.0.0.0:$port -host $host -cert /etc/aegis-central-go/fullchain.pem -key /etc/aegis-central-go/privkey.pem
Restart=on-failure
UMask=0077
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=/var/lib/aegis-central-go
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable --now aegis-central-go.service
echo "Central preview: https://$host:$port/ (user admin)"
echo "Central certificate renewal is managed by the host; replace PEM files and restart service after renewal."
