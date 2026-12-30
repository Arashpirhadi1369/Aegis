#!/usr/bin/env bash
# Sourced by the root installer or management CLI; does not execute on its own.
# All callers hold /run/lock/aegis-installer.lock and provide a TTY.
choose_panel() {
 local default_mode="$1" default_port="$2" default_path="$3" answer
 echo "Panel access: 1=SSH tunnel (local HTTP), 2=direct HTTPS (public TCP listener)."
 read -r -p "Mode [$default_mode]: " answer
 panel_mode="${answer:-$default_mode}"
 [[ "$panel_mode" == 1 || "$panel_mode" == 2 ]] || { echo "Invalid access mode" >&2; return 1; }
 read -r -p "Panel TCP port [$default_port]: " answer
 panel_port="${answer:-$default_port}"
 [[ "$panel_port" =~ ^[1-9][0-9]{0,4}$ ]] && ((panel_port >= 1 && panel_port <= 65535)) || { echo "Port must be 1–65535" >&2; return 1; }
 panel_path=""
 if [[ "$panel_mode" == 2 ]]; then
  [[ -n "$default_path" ]] || default_path="/$(openssl rand -hex 16)"
  read -r -p "Private panel path (8–64 letters/digits/_/-, Enter keeps generated/current path; 'random' rotates): " answer
  if [[ "$answer" == random ]]; then answer="/$(openssl rand -hex 16)"; fi
  panel_path="${answer:-$default_path}"
  [[ "$panel_path" == /* ]] || panel_path="/$panel_path"
  [[ "$panel_path" =~ ^/[A-Za-z0-9_-]{8,64}$ ]] || { echo "Invalid panel path" >&2; return 1; }
  echo "HTTPS uses the existing node TLS hostname/certificate. Allow only the chosen TCP port; restrict source IP where possible."
  read -r -p "Enable public HTTPS panel access? [y/N]: " answer
  [[ "$answer" =~ ^[yY]$ ]] || { echo "Cancelled." >&2; return 1; }
 fi
}
panel_json() {
 # Preserve all unrelated fields, including Central token, subscription and routing.
 PANEL_MODE="$panel_mode" PANEL_PORT="$panel_port" PANEL_PATH="$panel_path" python3 -I - "$1" "$2" <<'PY'
import os,json,sys
src,dst=sys.argv[1:]
with open(src) as f: c=json.load(f)
port=os.environ["PANEL_PORT"]
if os.environ["PANEL_MODE"]=="2":
    c.update(listen=":"+port,panel_path=os.environ["PANEL_PATH"],panel_certificate=c["certificate"],panel_key=c["private_key"])
else:
    c["listen"]="127.0.0.1:"+port
    for key in ("panel_path","panel_certificate","panel_key"): c.pop(key,None)
with open(dst,"w") as f: json.dump(c,f,ensure_ascii=False,indent=2);f.write("\n")
PY
}
show_panel() {
 python3 -I - "$1" <<'PY'
import json,sys
c=json.load(open(sys.argv[1]));port=c["listen"].rsplit(":",1)[1]
path=c.get("panel_path","")
if c.get("panel_certificate"):
    print("Panel URL: https://"+c["public_host"]+":"+port+path+"/")
    print("Open TCP "+port+" in firewall/security group (prefer trusted source IPs). Never expose Xray API port.")
else:
    print("SSH tunnel: ssh -N -L "+port+":127.0.0.1:"+port+" USER@SERVER")
    print("Local panel: http://127.0.0.1:"+port+path+"/")
PY
}
standard_panel_config() {
 # Managed layouts only. Do not silently rewrite administrator-customized TLS/listeners.
 python3 -I - "$1" <<'PY'
import json,re,sys
c=json.load(open(sys.argv[1]))
if c.get("data_dir")!="/var/lib/aegis-node" or c.get("certificate")!="/etc/aegis-node/fullchain.pem" or c.get("private_key")!="/etc/aegis-node/privkey.pem":
    raise SystemExit("custom data or certificate paths")
listen=c.get("listen","")
if not re.fullmatch(r"(?:127\.0\.0\.1|0\.0\.0\.0|\[::\]|):[1-9][0-9]{0,4}",listen) or not 1<=int(listen.rsplit(":",1)[1])<=65535:
    raise SystemExit("custom panel listener")
if c.get("panel_certificate") or c.get("panel_key"):
    if (c.get("panel_certificate"),c.get("panel_key"))!=(c["certificate"],c["private_key"]): raise SystemExit("custom panel certificate")
elif not listen.startswith("127.0.0.1:"): raise SystemExit("public HTTP refused")
PY
}
panel_port_available() {
 # Check the API and every configured inbound, even inactive UDP listeners.
 python3 -I - "$1" "$2" "$panel_port" <<'PY'
import json,sys
c=json.load(open(sys.argv[1]));s=json.load(open(sys.argv[2]));p=int(sys.argv[3])
if int(c["xray_api"].rsplit(":",1)[1])==p or any(i["port"]==p for i in (s.get("inbounds") or [])):
    raise SystemExit("Panel port conflicts with Xray API or an existing inbound")
PY
}
