# Aegis Control — public distribution
This repository distributes compiled Linux packages, installer resources and SHA256 checksums. Application source is maintained separately.
Inspect the installer first. A dedicated Ubuntu 22.04/24.04 or compatible systemd VPS, a valid hostname, and TLS are required.

```bash
curl -fL https://raw.githubusercontent.com/Arashpirhadi1369/Aegis/main/install.sh -o install-aegis.sh
less install-aegis.sh
sudo bash install-aegis.sh install
```

For previous installations download the new bootstrap first, then `sudo bash install-aegis.sh upgrade`. Back up state. The old bootstrap expects a public source version file and therefore cannot perform the first 0.6 upgrade automatically.
Run `sudo aegis panel-url` to see the panel URL. Under **Domains**, add a fully qualified hostname and ACME email, select auto-renewal. HTTP-01 needs public DNS and free TCP 80. Check `sudo journalctl -u aegis-domains.service` on errors. Once Ready, choose it in a new inbound or change an existing inbound's connection domain. Changing the domain changes connection URLs; import new links. The original primary certificate remains managed by its previous installation settings and `sudo aegis certificate`.
Each extra domain uses an isolated Certbot config and renewal timer. No wildcard/DNS-01 in this preview. Automatic renewals may briefly restart Xray if a bound certificate changes. Keep private .env, keys and state outside Git.
