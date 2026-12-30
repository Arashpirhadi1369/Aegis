# Aegis Control v0.6.1 — public distribution
This repository distributes compiled Linux packages, installer resources and SHA256 checksums. Application source is maintained separately.
Inspect the installer first. A dedicated Ubuntu 22.04/24.04 or compatible systemd VPS, a valid hostname, and TLS are required.

```bash
curl -fL https://raw.githubusercontent.com/Arashpirhadi1369/Aegis/main/install.sh -o install-aegis.sh
less install-aegis.sh
sudo bash install-aegis.sh install
```

For previous installations download the new bootstrap first, then `sudo bash install-aegis.sh upgrade`. Back up state. The old bootstrap expects a public source version file and therefore cannot perform the first 0.6 upgrade automatically.
Run `sudo aegis panel-url` to see the panel URL. Under **Domains**, add a fully qualified hostname and ACME email, select auto-renewal. HTTP-01 needs public DNS and free TCP 80. Check `sudo journalctl -u aegis-domains.service` on errors. Once Ready, choose it in a new inbound or change an existing inbound's connection domain. Changing the domain changes connection URLs; import new links. The primary domain is the first row in Domains; save its ACME email and auto-renew setting or request renewal. Its existing certificate and renewal behavior are kept until you explicitly save new settings. Aegis takes over its active PEM renewal using isolated ACME, with validation and rollback. Shared/old system Certbot lineages are not deleted or changed; the legacy deployment hook no longer replaces the managed primary PEM.
Each managed domain uses an isolated Certbot config and renewal timer. No wildcard/DNS-01 in this preview. Automatic renewals may briefly restart Xray if a bound certificate changes. Keep private .env, keys and state outside Git.

## Optional TCP Brutal v2
This release adds per-inbound server-send TCP Brutal (0 = off). It is not Hysteria over TCP. Requires the official v2 Linux kernel module and access as the service user; no kernel module or global network changes are performed by Aegis. Review the official installer at https://tcp.hy2.sh/ before running it. Run `sudo runuser -u aegis-node -- /usr/local/bin/aegis-node brutal-check`. If OK, set the aggregate Mbps target for VLESS/VMess/Trojan TLS under Inbounds. Start at a conservative rate, based on actual link capacity. Existing client URIs remain unchanged. Hysteria2, Shadowsocks and REALITY are excluded. After module installation/reboot, restart Aegis and check the status. Without module at startup the configured listener uses normal TCP and shows a warning. The kernel module and live ACME issuance need VPS testing.
