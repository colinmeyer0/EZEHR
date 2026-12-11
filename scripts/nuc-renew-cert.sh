#!/usr/bin/env bash
# Renews the app's TLS certificate (Let's Encrypt, through `tailscale cert`; 90 days) once it's over 60 days old, and
# restarts the app so Kestrel loads it. As root, daily, from ezehr-cert.timer; nuc-setup.sh installs both, and runs it
# itself to get the first certificate.
set -euo pipefail
CONFIG_DIR=/etc/ezehr

if [[ -f "$CONFIG_DIR/tls.crt" && -z $(find "$CONFIG_DIR/tls.crt" -mtime +60) ]]; then
  exit 0
fi
# The first DNSName in the status is this machine's own ("Self" comes before the peers).
dns_name=$(tailscale status --json | grep -m1 '"DNSName"' | cut -d'"' -f4 | sed 's/\.$//')
tailscale cert --cert-file "$CONFIG_DIR/tls.crt" --key-file "$CONFIG_DIR/tls.key" "$dns_name"
chown root:ezehr "$CONFIG_DIR/tls.crt" "$CONFIG_DIR/tls.key"
chmod 644 "$CONFIG_DIR/tls.crt"
chmod 640 "$CONFIG_DIR/tls.key"
systemctl try-restart ezehr.service
echo "renewed the certificate for $dns_name"
