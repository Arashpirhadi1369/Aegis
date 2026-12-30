#!/usr/bin/env bash
# Aegis installer. Latest main commit by default; optional explicit GitHub release.
# Download and inspect before running as root.
set -Eeuo pipefail
umask 077
REPO=Arashpirhadi1369/Aegis
AEGIS_VERSION=latest
MODE=install
LOCAL_ROOT=""
usage(){ cat <<'HELP'
Aegis VPS installer (Debian 12/13 and Ubuntu 22.04/24.04/26.04, systemd)
  bash install.sh [install|upgrade|check|status|logs|backup|restart|panel|panel-url|certificate] [--version latest|vX.Y.Z]
  bash install.sh check
  sudo aegis panel       # choose public HTTPS or SSH, port, login path
  sudo aegis panel-url   # show current URL
  sudo aegis certificate # adopt a Certbot certificate for auto-renewal
  bash install.sh install --local-root /path/to/aegis
  bash install.sh upgrade --local-root /path/to/aegis
Default: latest commit on main, pinned for every downloaded file (no Aegis Release required).
Use --version vX.Y.Z for a particular published release instead.
check verifies downloads without installing or modifying the host.
Installation and upgrade require root and are interactive. No firewall changes.
HELP
}
die(){ echo "ERROR: $*" >&2; exit 1; }
[[ $# == 0 || "$1" == -* ]] || { MODE="$1"; shift; }
while [[ $# -gt 0 ]]; do
 case "$1" in
  --version) [[ $# -ge 2 ]] || die 'Missing version'; AEGIS_VERSION="$2"; shift 2;;
  --local-root) [[ $# -ge 2 ]] || die 'Missing local root'; LOCAL_ROOT="$2"; shift 2;;
  -h|--help) usage; exit 0;;
  *) die "Unknown option: $1";;
 esac
done
[[ "$AEGIS_VERSION" == latest || "$AEGIS_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'Use latest or a stable numeric version tag (vX.Y.Z).'
case "$MODE" in install|upgrade|check|status|logs|backup|restart|panel|panel-url|certificate) ;; *) usage; exit 2;; esac
if [[ "$MODE" != check ]]; then
 [[ $(id -u) == 0 ]] || die 'Run with sudo/root on a dedicated Linux VPS.'
 command -v systemctl >/dev/null && [[ -d /run/systemd/system ]] || die 'A running systemd Linux host is required.'
 [[ ! -L /etc/aegis-node && ! -L /var/lib/aegis-node ]] || die 'Unexpected symlink in installation paths.'
 mkdir -p /run/lock
 command -v flock >/dev/null || die "Install util-linux (flock) first."
 exec 8>/run/lock/aegis-installer.lock
 flock -n 8 || die 'Aegis maintenance is already running.'
fi
unit=aegis-node.service
BIN=/usr/local/bin/aegis-node
CONF=/etc/aegis-node/node.json
UNIT=/etc/systemd/system/aegis-node.service
DATA=/var/lib/aegis-node
DEPLOY=/etc/aegis-node
HOOK=/etc/letsencrypt/renewal-hooks/deploy/aegis-node
backup(){
 [[ -f "$BIN" && -f "$CONF" && -f "$UNIT" && -d "$DATA" ]] || die 'No complete standard installation.'
 local dir="/var/backups/aegis-node"
 install -d -m 0700 "$dir"
 BACKUP="$(mktemp -p "$dir" "aegis-$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX.tar.gz")"
 local extra=()
 [[ ! -d /etc/aegis-acme ]] || extra+=(etc/aegis-acme)
 tar -czf "$BACKUP" -C / etc/aegis-node var/lib/aegis-node usr/local/bin/aegis-node etc/systemd/system/aegis-node.service "${extra[@]}" || return 1
 chmod 0600 "$BACKUP"
 echo "Backup: $BACKUP (contains private credentials; protect it)."
}
# Local commands use installed, root-owned helper files, never download code.
case "$MODE" in
 panel|panel-url|certificate)
  [[ -x "$BIN" && -f "$CONF" && -d "$DATA" && -f "$UNIT" && -s "$DEPLOY/panel-access.sh" && ! -L "$DEPLOY/panel-access.sh" ]] || die 'Upgrade to Aegis 0.4.0+ first.'
  source "$DEPLOY/panel-access.sh"
  if [[ "$MODE" == panel-url ]]; then show_panel "$CONF"; exit; fi
  standard_panel_config "$CONF" || die 'Custom layout; manual configuration required.'
  if [[ "$MODE" == certificate ]]; then
   [[ -s "$DEPLOY/renew-certificate.sh" && ! -L "$DEPLOY/renew-certificate.sh" ]] || die 'Missing renewal helper.'
   echo "Current hostname: $(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["public_host"])' "$CONF")"
   echo "Use an existing Certbot lineage (sudo certbot certificates)."
   read -r -p "Certbot live path (e.g. /etc/letsencrypt/live/node.example.com): " cert_lineage </dev/tty
   read -r -p "Adopt certificate and enable auto-renewal? Connections may restart. [y/N]: " answer </dev/tty
   [[ "$answer" =~ ^[yY]$ ]] || exit 0
   # Renewal helper takes its own lock; release ours first.
   flock -u 8; exec 8>&-
   bash "$DEPLOY/renew-certificate.sh" --adopt "$cert_lineage"
   systemctl enable --now certbot.timer || echo "Warning: verify Certbot renewal scheduler manually."
   exit
  fi
  for c in python3 openssl ss runuser; do command -v "$c" >/dev/null || die "Missing prerequisite: $c"; done
  current="$(python3 -I - "$CONF" <<'PY2'
import json,sys
c=json.load(open(sys.argv[1]));print("2" if c.get("panel_certificate") else "1");print(c["listen"].rsplit(":",1)[1]);print(c.get("panel_path",""))
PY2
  )" || die 'Cannot read current panel settings.'
  mapfile -t current_parts <<< "$current"
  current_mode="${current_parts[0]}"; current_port="${current_parts[1]}"; current_path="${current_parts[2]:-}"
  show_panel "$CONF"
  choose_panel "$current_mode" "$current_port" "$current_path" </dev/tty || die 'Panel change cancelled or invalid.'
  panel_port_available "$CONF" "$DATA/state.json" || die 'Panel port conflicts with a configured inbound or API.'
  if [[ "$panel_port" != "$current_port" ]] || ! systemctl is-active --quiet "$unit"; then
   [[ -z "$(ss -H -ltn "sport = :$panel_port")" ]] || die 'Selected TCP port is already in use.'
  fi
  NEW="$(mktemp "$DEPLOY/.panel-XXXXXX")"
  trap 'rm -f -- "$NEW"' EXIT
  panel_json "$CONF" "$NEW"
  chown root:aegis-node "$NEW"; chmod 0640 "$NEW"
  if cmp -s "$NEW" "$CONF"; then show_panel "$CONF"; exit; fi
  read -r -p "Apply panel settings? Xray connections will briefly restart. [y/N]: " answer </dev/tty
  [[ "$answer" =~ ^[yY]$ ]] || exit 0
  OLD="$(mktemp "$DEPLOY/.panel-old-XXXXXX")"
  trap 'rm -f -- "$NEW" "$OLD"' EXIT
  cp -p "$CONF" "$OLD"
  was_active=0
  if systemctl is-active --quiet "$unit"; then was_active=1; systemctl stop "$unit"; fi
  if ! backup; then if [[ "$was_active" == 1 ]]; then systemctl start "$unit"; fi; die 'Backup failed; no replacement performed.'; fi
  panel_rollback(){
   echo 'Panel change failed; restoring previous settings.' >&2
   systemctl stop "$unit" || true
   mv -f "$OLD" "$CONF" || die "Restore failed. Backup: $BACKUP"
   if [[ "$was_active" == 1 ]]; then systemctl start "$unit" || die "Old service could not restart. Backup: $BACKUP"; fi
   die "Panel change rolled back. Review journalctl -u $unit."
  }
  if ! runuser -u aegis-node -- "$BIN" check -config "$NEW" || ! mv -f "$NEW" "$CONF" || ! systemctl start "$unit"; then panel_rollback; fi
  ok=0
  for _ in {1..20}; do
   if systemctl is-active --quiet "$unit" && "$BIN" health -config "$CONF" >/dev/null 2>&1; then ok=1; break; fi
   sleep 1
  done
  [[ "$ok" == 1 ]] || panel_rollback
  show_panel "$CONF"
  [[ -f "$DEPLOY/acme-lineage" ]] || echo "Certificate is external; use sudo aegis certificate to attach a Certbot lineage for automatic renewal."
  exit;;
 status) "$BIN" version; systemctl status "$unit" --no-pager; exit;;
 logs) journalctl -u "$unit" -n 100 --no-pager; exit;;
 restart) systemctl restart "$unit"; systemctl status "$unit" --no-pager; exit;;
 backup)
  [[ -f "$CONF" && -f "$BIN" && -d "$DATA" && -f "$UNIT" ]] || die 'No complete standard installation.'
  read -r -p "Stop node briefly to create a consistent private backup? [y/N] " confirm </dev/tty
  [[ "$confirm" == y || "$confirm" == Y ]] || exit 0
  was_active=0
  if systemctl is-active --quiet "$unit"; then was_active=1; systemctl stop "$unit"; fi
  trap 'if [[ "$was_active" == 1 ]]; then systemctl start "$unit"; fi' EXIT
  backup; exit;;
esac
if [[ "$MODE" != check ]]; then
 [[ -r /etc/os-release ]] || die 'Cannot identify Linux distribution.'
 # os-release defines VERSION and other shell variables. Keep them out of
 # installer scope; the Aegis release selector must never be overwritten.
 if ! (
  # shellcheck disable=SC1091
  . /etc/os-release || exit 1
  case "${ID:-}:${VERSION_ID:-}" in
   debian:12|debian:13|ubuntu:22.04|ubuntu:24.04|ubuntu:26.04) exit 0;;
   *) exit 1;;
  esac
 ); then
  die 'Supported: Debian 12/13, Ubuntu 22.04/24.04/26.04.'
 fi
fi
case "$(uname -m)" in x86_64) arch=amd64;; aarch64|arm64) arch=arm64;; *) die 'Unsupported CPU';; esac
if [[ "$MODE" == install ]]; then
 for p in "$CONF" /etc/aegis-node "$DATA" "$BIN" "$UNIT" /usr/local/lib/aegis-node; do [[ ! -e "$p" && ! -L "$p" ]] || die 'Existing installation or partial install; never overwrite. Use upgrade or inspect.'; done
 ! id aegis-node >/dev/null 2>&1 || die 'Existing aegis-node service account.'
 ! systemctl cat "$unit" >/dev/null 2>&1 || die 'Existing systemd unit; inspect instead.'
elif [[ "$MODE" == upgrade ]]; then
 [[ -x "$BIN" && -f "$CONF" && -d "$DATA" && -f "$UNIT" ]] || die 'Upgrade requires a complete standard installation.'
fi
# Explicit consent for apt changes. Never run dist-upgrade or modify firewall.
missing=()
if [[ "$MODE" == check ]]; then
 needed=(curl python3 sha256sum)
else
 needed=(curl python3 openssl tar unzip useradd runuser sha256sum flock ss)
fi
for command in "${needed[@]}"; do command -v "$command" >/dev/null || missing+=("$command"); done
if [[ ${#missing[@]} -gt 0 ]]; then
 echo "Missing prerequisites: ${missing[*]}"
 [[ "$MODE" != check ]] || die 'Install missing tools manually; check never changes packages.' 
 read -r -p "Install required Debian/Ubuntu packages? [y/N] " consent </dev/tty
 [[ "$consent" =~ ^[yY]$ ]] || die 'Cancelled.'
 apt-get update
 DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates curl python3 openssl tar unzip passwd util-linux iproute2
fi
WORK="$(mktemp -d)"
trap 'rm -rf -- "$WORK"' EXIT
download(){ curl --proto '=https' --proto-redir '=https' --tlsv1.2 --fail --location --retry 2 --connect-timeout 15 --max-time 300 --silent --show-error "$1" -o "$2"; }
CHANNEL=release
if [[ -n "$LOCAL_ROOT" ]]; then
 CHANNEL=local
 ROOT="$(realpath "$LOCAL_ROOT")"
 [[ -f "$ROOT/deploy/install-node.sh" && -f "$ROOT/deploy/aegis-node.service" ]] || die 'Invalid local source root.'
elif [[ "$AEGIS_VERSION" == latest ]]; then
 CHANNEL=main
 # Resolve main once. All subsequent files use the exact same immutable commit.
 if download "https://api.github.com/repos/$REPO/commits/main" "$WORK/commit.json"; then
  commit="$(python3 -I - "$WORK/commit.json" <<'PY'
import json,re,sys
sha=json.load(open(sys.argv[1])).get('sha','')
if not isinstance(sha,str) or not re.fullmatch(r'[0-9a-f]{40}',sha): raise SystemExit('invalid GitHub commit')
print(sha)
PY
  )" || die 'Invalid GitHub response for main.'
 elif command -v git >/dev/null; then
  commit="$(git ls-remote --exit-code "https://github.com/$REPO.git" refs/heads/main | awk 'NR==1 {print $1}')"
 else
  die 'Could not resolve main. Check GitHub access or try again (API rate limit).'
 fi
 [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || die 'Invalid commit identifier.'
 echo "Latest main commit: $commit"
 ROOT="$WORK/main"
 mkdir -p "$ROOT/dist" "$ROOT/deploy"
 raw="https://raw.githubusercontent.com/$REPO/$commit"
 # Download only the selected architecture and required installer resources.
 for file in dist/SHA256SUMS "dist/aegis-node-linux-$arch" deploy/install-node.sh deploy/aegis-node.service deploy/renew-certificate.sh deploy/panel-access.sh dist/VERSION deploy/domain-agent.py deploy/install-domains.sh deploy/aegis-domains.service deploy/aegis-domains.timer; do
  download "$raw/$file" "$ROOT/$file" || die "Missing/unavailable $file at commit $commit. Publish all distribution files."
 done
 chmod 0700 "$ROOT/dist/aegis-node-linux-$arch"
else
 archive="aegis-node-$AEGIS_VERSION-linux-$arch.tar.gz"
 base="https://github.com/$REPO/releases/download/$AEGIS_VERSION"
 download "$base/SHA256SUMS" "$WORK/SHA256SUMS" || die "Release $AEGIS_VERSION is not published or network unavailable. Publish the release first."
 download "$base/$archive" "$WORK/$archive"
 # A strict manifest entry for this exact asset, not arbitrary filenames.
 python3 -I - "$WORK" "$archive" <<'PY'
import hashlib,pathlib,re,sys
d=pathlib.Path(sys.argv[1]);name=sys.argv[2]
rows=[m.group(1) for line in (d/'SHA256SUMS').read_text().splitlines() if (m:=re.fullmatch(r'([a-f0-9]{64}) [ *]'+re.escape(name),line))]
if len(rows)!=1 or (d/name).stat().st_size>100*1024*1024 or hashlib.sha256((d/name).read_bytes()).hexdigest()!=rows[0]: raise SystemExit('archive checksum mismatch')
PY
 # Extract only the expected regular files; do not honor symlinks, traversal or archive ownership.
 python3 -I - "$WORK" "$archive" "$arch" <<'PY'
import pathlib,tarfile,sys
d=pathlib.Path(sys.argv[1]);name=sys.argv[2];arch=sys.argv[3]
allowed={'dist/aegis-node-linux-'+arch,'dist/SHA256SUMS','deploy/install-node.sh','deploy/aegis-node.service','deploy/renew-certificate.sh','deploy/panel-access.sh','deploy/domain-agent.py','deploy/install-domains.sh','deploy/aegis-domains.service','deploy/aegis-domains.timer','dist/VERSION','install.sh'}
with tarfile.open(d/name,'r:gz') as t:
    members=t.getmembers()
    if {m.name for m in members}!=allowed or len(members)!=len(allowed): raise SystemExit('unexpected archive paths')
    for m in members:
        if not m.isfile() or not 0<m.size<100*1024*1024: raise SystemExit('invalid archive member')
        p=d/'release'/m.name;p.parent.mkdir(parents=True,exist_ok=True)
        with t.extractfile(m) as src,p.open('wb') as dst: dst.write(src.read())
        p.chmod(0o700 if m.name.startswith('dist/aegis-node') or m.name.endswith('.sh') else 0o600)
PY
 ROOT="$WORK/release"
fi
# Validate only the matching executable: a main download deliberately omits the other architecture.
src="$ROOT/dist/aegis-node-linux-$arch"
[[ -f "$src" && ! -L "$src" ]] || die 'Aegis binary missing or invalid.'
python3 -I - "$ROOT/dist/SHA256SUMS" "$src" <<'PY'
import hashlib,pathlib,re,sys
manifest,binary=map(pathlib.Path,sys.argv[1:])
rows=[m.group(1).lower() for line in manifest.read_text().splitlines() if (m:=re.fullmatch(r'([a-fA-F0-9]{64}) [ *]'+re.escape(binary.name),line))]
if len(rows)!=1 or not 0<binary.stat().st_size<=100*1024*1024 or hashlib.sha256(binary.read_bytes()).hexdigest()!=rows[0]:
    raise SystemExit('Aegis binary SHA256 mismatch or missing/duplicate manifest entry')
print('Aegis binary SHA256: OK')
PY
[[ -x "$src" ]] || die 'Aegis binary is not executable.'
if [[ "$AEGIS_VERSION" == latest ]]; then
 [[ -f "$ROOT/dist/VERSION" && ! -L "$ROOT/dist/VERSION" ]] || die 'Missing public distribution version.'
 version="$(cat "$ROOT/dist/VERSION")"
 [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'Invalid distribution version.'
 AEGIS_VERSION="v$version"
fi
[[ "$("$src" version)" == "Aegis Node ${AEGIS_VERSION#v}" ]] || die 'Binary does not match the requested/source version. Rebuild and commit dist files.'
for f in deploy/install-node.sh deploy/aegis-node.service deploy/renew-certificate.sh deploy/panel-access.sh deploy/domain-agent.py deploy/install-domains.sh deploy/aegis-domains.service deploy/aegis-domains.timer; do
 [[ -s "$ROOT/$f" && ! -L "$ROOT/$f" ]] || die "Missing deployment file: $f"
done
bash -n "$ROOT/deploy/install-node.sh" || die 'Invalid deployment script syntax.'
bash -n "$ROOT/deploy/renew-certificate.sh" || die 'Invalid renewal hook syntax.'
bash -n "$ROOT/deploy/panel-access.sh" || die 'Invalid panel helper syntax.'
python3 -I - "$ROOT" <<'PYVERIFY'
import hashlib,pathlib,re,sys
root=pathlib.Path(sys.argv[1]);m=(root/'dist/SHA256SUMS').read_text().splitlines()
for name in ['deploy/install-node.sh','deploy/aegis-node.service','deploy/renew-certificate.sh','deploy/panel-access.sh','deploy/domain-agent.py','deploy/install-domains.sh','deploy/aegis-domains.service','deploy/aegis-domains.timer','dist/VERSION']:
 p=root/name;rows=[x.group(1) for line in m if (x:=re.fullmatch(r'([a-f0-9]{64}) [ *]'+re.escape(name),line))]
 if len(rows)!=1 or not p.is_file() or p.is_symlink() or hashlib.sha256(p.read_bytes()).hexdigest()!=rows[0]:raise SystemExit('distribution checksum mismatch: '+name)
PYVERIFY
echo "Verified Aegis $AEGIS_VERSION ($arch, $CHANNEL)."
if [[ "$MODE" == check ]]; then
 echo 'Download and verification successful. Nothing was installed or modified.'
 exit 0
fi
if ! command -v certbot >/dev/null; then
 read -r -p "Install Certbot for managed domain TLS certificates? [y/N]: " consent </dev/tty
 [[ "$consent" =~ ^[yY]$ ]] || die 'Certbot required for domain management.'
 apt-get update
 DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends certbot
fi
# Keep the latest-capable bootstrap itself as the management command; do not copy an old
# remote install.sh from a legacy release/commit over it. Snapshot before replacing itself.
[[ -f "${BASH_SOURCE[0]}" ]] || die 'Download install.sh to a regular file, then execute it with bash.'
cp -- "${BASH_SOURCE[0]}" "$WORK/installer.sh"
install_cli() {
 if [[ ! -e /usr/local/bin/aegis || -f /etc/aegis-node/managed-cli ]]; then
  install -m 0755 "$WORK/installer.sh" /usr/local/bin/aegis
  touch /etc/aegis-node/managed-cli; chmod 0600 /etc/aegis-node/managed-cli
 fi
}
# Geo files are extracted only from the same independently hash-pinned Xray archive.
xver=v26.12.22
fetch_xray() {
 if [[ -s "$WORK/xray.zip" ]]; then return 0; fi
 if [[ "$arch" == amd64 ]]; then xa=Xray-linux-64.zip; sum=70d9c5eaee8950b117c1a00ee118ae1e65d3bfd4217c7447a4b37b0cb9d7d34e
 else xa=Xray-linux-arm64-v8a.zip; sum=8285bb6947cd549abdee391ec022860bdf1230a410b4fc57bd2ecbedbe9c4bd6; fi
 download "https://github.com/XTLS/Xray-core/releases/download/$xver/$xa" "$WORK/xray.zip"
 printf '%s  %s\n' "$sum" "$WORK/xray.zip" | sha256sum -c -
}
geo_valid() {
 [[ -d "$DEPLOY/geo" && ! -L "$DEPLOY/geo" && -f "$DEPLOY/geo/geo.version" && "$(cat "$DEPLOY/geo/geo.version")" == "$xver" ]] &&
 [[ -s "$DEPLOY/geo/geoip.dat" && -s "$DEPLOY/geo/geosite.dat" ]] &&
 (cd "$DEPLOY/geo" && sha256sum -c SHA256SUMS >/dev/null 2>&1)
}
prepare_geo() {
 fetch_xray
 mkdir -p "$WORK/geo"
 for f in geoip.dat geosite.dat; do unzip -p "$WORK/xray.zip" "$f" > "$WORK/geo/$f"; [[ -s "$WORK/geo/$f" ]] || die "Missing $f in verified Xray archive."; done
 printf '%s\n' "$xver" > "$WORK/geo/geo.version"
 (cd "$WORK/geo" && sha256sum geoip.dat geosite.dat > SHA256SUMS)
}
install_geo() {
 [[ ! -L "$DEPLOY/geo" ]] || return 1
 install -d -o root -g aegis-node -m 0750 "$DEPLOY/geo" || return 1
 for f in geoip.dat geosite.dat geo.version SHA256SUMS; do
  install -o root -g aegis-node -m 0640 "$WORK/geo/$f" "$DEPLOY/geo/.$f.new" && mv -fT "$DEPLOY/geo/.$f.new" "$DEPLOY/geo/$f" || return 1
 done
}
if [[ "$MODE" == install ]]; then
 prepare_geo
 unzip -p "$WORK/xray.zip" xray > "$WORK/xray"
 chmod 0700 "$WORK/xray"
 "$WORK/xray" version | head -1
 AEGIS_GEO_DIR="$WORK/geo" AEGIS_MANAGED_XRAY="$WORK/xray" bash "$ROOT/deploy/install-node.sh" </dev/tty
else
 old="$("$BIN" version | awk '{print $NF}')"
 python3 -I - "$old" "${AEGIS_VERSION#v}" <<'PY'
import re,sys
if not all(re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+',s) for s in sys.argv[1:]): raise SystemExit('unsupported version')
if tuple(map(int,sys.argv[2].split('.'))) < tuple(map(int,sys.argv[1].split('.'))): raise SystemExit("Refusing to downgrade the installed version")
PY
 if geo_valid && cmp -s "$src" "$BIN" && cmp -s "$ROOT/deploy/aegis-node.service" "$UNIT" && cmp -s "$ROOT/deploy/panel-access.sh" "$DEPLOY/panel-access.sh" && cmp -s "$ROOT/deploy/renew-certificate.sh" "$DEPLOY/renew-certificate.sh" && { [[ ! -f "$DEPLOY/acme-lineage" ]] || cmp -s "$ROOT/deploy/renew-certificate.sh" "$HOOK"; }; then
  bash "$ROOT/deploy/install-domains.sh" || die "Could not enable domain worker."
  install_cli
  echo "Already up to date ($AEGIS_VERSION); management command refreshed. No restart."
  exit 0
 fi
 # Existing 0.3.x installations are kept in local HTTP mode until explicit opt-in.
 source "$ROOT/deploy/panel-access.sh"
 standard_panel_config "$CONF" || die 'Custom panel configuration; follow manual upgrade guide.'
 echo "Upgrade $old → ${AEGIS_VERSION#v}. Back up and upgrade Central first if connected."
 read -r -p 'Continue? Xray connections will restart. [y/N] ' consent </dev/tty
 [[ "$consent" =~ ^[yY]$ ]] || exit 0
 if ! geo_valid; then prepare_geo; fi
 systemctl stop "$unit"
 if ! backup; then systemctl start "$unit"; die 'Backup failed; no replacement performed.'; fi
 rollback(){
   echo 'Upgrade failed; restoring immediate pre-upgrade snapshot.' >&2
   systemctl stop "$unit" || true
   tar -xzf "$BACKUP" -C / || die "Restore failed. Backup: $BACKUP"
   systemctl daemon-reload && systemctl start "$unit" || die "Old service could not restart. Backup: $BACKUP"
   die "Upgrade rolled back. Review journalctl -u $unit."
 }
 if [[ -d "$WORK/geo" ]] && ! install_geo; then rollback; fi
 if ! install -m 0755 "$src" "$BIN" || ! install -m 0644 "$ROOT/deploy/aegis-node.service" "$UNIT" ||
    ! runuser -u aegis-node -- "$BIN" check -config "$CONF" || ! systemctl daemon-reload || ! systemctl start "$unit"; then rollback; fi
 ok=0
 for _ in {1..20}; do
   if systemctl is-active --quiet "$unit" && "$BIN" health -config "$CONF" >/dev/null 2>&1; then ok=1; break; fi
   sleep 1
 done
 [[ "$ok" == 1 ]] || rollback
 # New management helpers are installed only after validating the service.
 if ! install -o root -g root -m 0600 "$ROOT/deploy/panel-access.sh" "$DEPLOY/panel-access.sh" ||
    ! install -o root -g root -m 0700 "$ROOT/deploy/renew-certificate.sh" "$DEPLOY/renew-certificate.sh"; then rollback; fi
 if [[ -f "$DEPLOY/acme-lineage" ]]; then
  install -d -m 0755 "$(dirname "$HOOK")" || die 'Upgrade completed; could not create Certbot hook directory. Run upgrade again.'
  # Atomic replacement; an old hook cannot see a half-written new script.
  hook_tmp="$(mktemp "$(dirname "$HOOK")/.aegis-hook-XXXXXX")"
  if ! install -o root -g root -m 0755 "$ROOT/deploy/renew-certificate.sh" "$hook_tmp" || ! mv -f "$hook_tmp" "$HOOK"; then
   rm -f "$hook_tmp"; die 'Upgrade completed; could not refresh Certbot hook. Run upgrade again.'
  fi
  systemctl enable --now certbot.timer || echo "Warning: verify Certbot renewal scheduler manually."
 fi
 echo "Node upgraded successfully; previous binary and state kept in $BACKUP"
fi
bash "$ROOT/deploy/install-domains.sh" || die "Node installed/upgraded; domain worker could not be enabled. Check systemd and retry."
# Retain a convenience management command; do not overwrite another command's file.
install_cli
echo 'Manage: sudo aegis status | logs | backup | restart | upgrade | panel | panel-url | certificate'
echo 'To enable or change direct HTTPS access on an existing node: sudo aegis panel'
