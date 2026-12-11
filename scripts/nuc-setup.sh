#!/usr/bin/env bash
# Runs EZEHR on this machine (the NUC) from this checkout, as a systemd service, at https://<machine>.<tailnet>.ts.net,
# open to the internet through Tailscale Funnel.
# Run it from the checkout, as your own user with sudo:
#
#   sudo scripts/nuc-setup.sh
#
# It runs as root and runs the checkout's code, so read what changed before running it. CI never runs it: every push to
# main is deployed by scripts/nuc-deploy.sh, as the unprivileged ezehr-deploy user, which only publishes and restarts
# the app. So run this again yourself when the setup itself changes (this script, the deploy scripts, the unit or the
# app's settings); a deploy warns when that's due. It creates only what's missing: the users, the TLS certificate, the
# secrets, the SQL Server container and the tailnet port for SQL.
#
# Users: ezehr-deploy owns the checkout and builds it (MSBuild runs the repo's code), and may run exactly one command as
# root, `systemctl restart ezehr.service`. ezehr runs the app. Neither is in sudo or docker, so code from a commit
# never runs as root or as you.
#
# Kestrel serves HTTPS itself, on 127.0.0.1:8443, with a `tailscale cert` certificate. `tailscale funnel --tcp 443`
# passes raw TCP from the internet (and the tailnet) to it without decrypting, because the network door needs each
# organization's client certificate on the TLS connection, which a TLS-terminating proxy would end. So every caller
# reaches Kestrel from 127.0.0.1. SQL Server listens on 127.0.0.1 only; `tailscale serve --tcp` passes tailnet port
# 1433 to it, for the laptop's tools (demo reset, patient status, demo stage's lookup of Sam), and never the internet.
# The app runs as its own system user, ezehr, not as you: it's open to the internet, and your user can usually do
# far more (sudo, docker, your keys and files). ezehr can read the app and its TLS key and write only /var/lib/ezehr
# (ASP.NET's data protection keys, which sign the login cookies). So the checkout must be somewhere ezehr can read,
# such as /opt/ezehr, not your home folder.
# Needs: the .NET 11 SDK (installed system-wide, so ezehr can run it), docker, and HTTPS and Funnel enabled on the
# tailnet (the first funnel run prints a link to turn it on).
set -euo pipefail

if [[ $EUID -ne 0 || -z "${SUDO_USER:-}" ]]; then
  echo "run it as your own user with sudo: sudo $0" >&2
  exit 1
fi
cd "$(dirname "$0")/.."
REPO_DIR=$(pwd)
BUILD_AS=ezehr-deploy   # owns the checkout and builds it; CI logs in as it
BUILD_HOME=/var/lib/$BUILD_AS
SERVICE_USER=ezehr      # runs the app
STATE_DIR=/var/lib/$SERVICE_USER
LIB=/usr/local/lib/ezehr   # root-owned copies of the deploy scripts, which the checkout can't change
CONFIG_DIR=/etc/ezehr
CONTAINER=ezehr-sql
# Dr. Rivera's Entra tenant: Riverside's clinicians sign in through it.
RIVERSIDE_TENANT_ID=fd4e23f3-7ba3-49f1-bdcd-3f3c55d42f0d

for tool in tailscale docker curl; do
  command -v "$tool" >/dev/null || { echo "$tool isn't installed" >&2; exit 1; }
done
DOTNET=$(command -v dotnet || true)
if [[ -z "$DOTNET" ]]; then
  echo "the .NET 11 SDK isn't installed system-wide" >&2
  exit 1
fi

# --- The users. ezehr's home is STATE_DIR, where ASP.NET keeps its data protection keys. ezehr-deploy's holds its
# NuGet cache and, root-owned, the deploy key; it needs a real shell for SSH to run the key's forced command.
if ! getent passwd "$SERVICE_USER" >/dev/null; then
  useradd --system --user-group --home-dir "$STATE_DIR" --no-create-home --shell /usr/sbin/nologin "$SERVICE_USER"
fi
if ! getent passwd "$BUILD_AS" >/dev/null; then
  useradd --system --user-group --home-dir "$BUILD_HOME" --no-create-home --shell /bin/bash "$BUILD_AS"
fi
install -d -m 750 -o "$BUILD_AS" -g "$BUILD_AS" "$BUILD_HOME"
# The checkout is ezehr-deploy's, apart from .pki (yours: the SQL password for the laptop's tools).
find "$REPO_DIR" -path "$REPO_DIR/.pki" -prune -o ! -user "$BUILD_AS" -exec chown -h "$BUILD_AS:$BUILD_AS" {} +
if ! sudo -u "$BUILD_AS" -H "$DOTNET" --list-sdks | grep -q '^11\.'; then
  echo "$BUILD_AS can't use the .NET 11 SDK at $DOTNET" >&2
  exit 1
fi
if ! sudo -u "$SERVICE_USER" "$DOTNET" --list-runtimes >/dev/null 2>&1; then
  echo "$SERVICE_USER can't run $DOTNET; install .NET system-wide" >&2
  exit 1
fi

# The first DNSName in the status is this machine's own ("Self" comes before the peers).
DNS_NAME=$(tailscale status --json | grep -m1 '"DNSName"' | cut -d'"' -f4 | sed 's/\.$//')
# The same values the laptop's Development run uses, so the two never drift.
json_value() {
  grep -o "\"$1\": *\"[^\"]*\"" appsettings.Development.json | cut -d'"' -f4
}
PLATFORM_THUMBPRINT=$(json_value PlatformCertificateThumbprint)
ENTRA_CLIENT_ID=$(json_value ClientId)
mkdir -p "$CONFIG_DIR"

# --- The deploy: root-owned copies of the scripts, the one root command ezehr-deploy may run, and CI's key.
install -d -m 755 "$LIB"
sed -e "s#@REPO_DIR@#$REPO_DIR#" -e "s#@DNS_NAME@#$DNS_NAME#" -e "s#@DOTNET@#$DOTNET#" scripts/nuc-deploy.sh \
  > "$LIB/nuc-deploy.sh"
chmod 755 "$LIB/nuc-deploy.sh"
install -m 755 scripts/nuc-renew-cert.sh "$LIB/nuc-renew-cert.sh"
sudoers=$(mktemp)
printf '# EZEHR deploys (%s/nuc-deploy.sh, as %s) may restart the app, and do nothing else as root.\n%s ALL=(root) NOPASSWD: /usr/bin/systemctl restart ezehr.service\n' \
  "$LIB" "$BUILD_AS" "$BUILD_AS" > "$sudoers"
visudo -cqf "$sudoers"
install -m 440 "$sudoers" /etc/sudoers.d/ezehr-deploy
rm -f "$sudoers"
# CI's public key, one line ("ssh-ed25519 AAAA... ezehr-ci"), put in place by hand; its private half is the
# NUC_DEPLOY_SSH_KEY secret. Usable only from tailnet addresses, and only to run the deploy.
install -d -m 755 -o root -g root "$BUILD_HOME/.ssh"
if [[ -f "$CONFIG_DIR/ci-deploy.pub" ]]; then
  printf 'from="100.64.0.0/10,fd7a:115c:a1e0::/48",command="%s/nuc-deploy.sh",restrict %s\n' "$LIB" \
    "$(head -n1 "$CONFIG_DIR/ci-deploy.pub")" > "$BUILD_HOME/.ssh/authorized_keys"
  chmod 644 "$BUILD_HOME/.ssh/authorized_keys"
else
  echo "no $CONFIG_DIR/ci-deploy.pub: CI can't deploy until it's there and this has run again" >&2
fi

# --- TLS certificate for the tailnet name, renewed daily by ezehr-cert.timer once it's over 60 days old.
"$LIB/nuc-renew-cert.sh"
cat > /etc/systemd/system/ezehr-cert.service <<EOF
[Unit]
Description=Renew EZEHR's TLS certificate when it's over 60 days old

[Service]
Type=oneshot
ExecStart=$LIB/nuc-renew-cert.sh
EOF
cat > /etc/systemd/system/ezehr-cert.timer <<EOF
[Unit]
Description=Check EZEHR's TLS certificate daily

[Timer]
OnCalendar=daily
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl enable --now ezehr-cert.timer >/dev/null 2>&1

# --- Secrets, made once: the key that wraps every patient's data key, and the SQL password.
if [[ ! -f "$CONFIG_DIR/secrets.env" ]]; then
  key_encryption_key=$(head -c 32 /dev/urandom | base64)
  sql_password="Ez-$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24)9a"
  (umask 077 && printf 'KEY_ENCRYPTION_KEY=%s\nSQL_PASSWORD=%s\n' "$key_encryption_key" \
    "$sql_password" > "$CONFIG_DIR/secrets.env")
  echo "wrote $CONFIG_DIR/secrets.env (back it up: without it the records can't be decrypted)"
fi
# shellcheck source=/dev/null
source "$CONFIG_DIR/secrets.env"

# --- SQL Server, on 127.0.0.1 only, with its data in a named volume.
sql() {
  docker exec "$CONTAINER" /opt/mssql-tools18/bin/sqlcmd -C -S localhost -U sa -P "$SQL_PASSWORD" \
    -d "${2:-master}" -b -Q "SET NOCOUNT ON; SET QUOTED_IDENTIFIER ON; $1"
}
if ! docker ps -a --format '{{.Names}}' | grep -qx "$CONTAINER"; then
  docker run -d --name "$CONTAINER" --restart unless-stopped \
    -e ACCEPT_EULA=Y -e MSSQL_SA_PASSWORD="$SQL_PASSWORD" \
    -e MSSQL_MEMORY_LIMIT_MB=2048 -p 127.0.0.1:1433:1433 \
    -v ezehr-sql:/var/opt/mssql \
    mcr.microsoft.com/mssql/server:2022-latest >/dev/null
  echo "started SQL Server ($CONTAINER)"
fi
docker start "$CONTAINER" >/dev/null
echo "waiting for SQL Server..."
until sql "SELECT 1" >/dev/null 2>&1; do sleep 2; done
sql "IF DB_ID('ezehr') IS NULL CREATE DATABASE ezehr"

# --- Tailnet port 1433 → the container, for the laptop's tools. Tailnet devices only, never the internet.
tailscale serve --bg --tcp 1433 tcp://127.0.0.1:1433 >/dev/null

# --- The app's settings. Rewritten every run, so a changed thumbprint or client id takes effect.
(umask 077 && cat > "$CONFIG_DIR/ezehr.env" <<EOF
ASPNETCORE_ENVIRONMENT=Production
DOTNET_hostBuilder__reloadConfigOnChange=false
Kestrel__Endpoints__Https__Url=https://127.0.0.1:8443
Kestrel__Endpoints__Https__Certificate__Path=$CONFIG_DIR/tls.crt
Kestrel__Endpoints__Https__Certificate__KeyPath=$CONFIG_DIR/tls.key
App__Origin=https://$DNS_NAME
App__KeyWrapper__Mode=Local
App__LocalKekBase64=$KEY_ENCRYPTION_KEY
App__PlatformCertificateThumbprint=$PLATFORM_THUMBPRINT
AzureAd__TenantId=organizations
AzureAd__ClientId=$ENTRA_CLIENT_ID
AZURE_SQL_CONNECTIONSTRING=Server=127.0.0.1,1433;Database=ezehr;User Id=sa;Password=$SQL_PASSWORD;TrustServerCertificate=True
EOF
)

# --- Publish this checkout (on the installed .NET, not self-contained), and run it as a service. Publish, not
# build: MapStaticAssets serves pre-compressed copies (site.css.gz), and only publish puts them next to the app.
# A build leaves them in obj/, where only a Development run looks, so Production served empty gzip responses.
# Published next to the running copy first, so the site is only down for the swap and the app's start, and a failed
# publish (set -e) leaves the old version serving.
PUBLISH_DIR=$REPO_DIR/bin/nuc
sudo -u "$BUILD_AS" rm -rf "$PUBLISH_DIR.next" "$PUBLISH_DIR.old"
sudo -u "$BUILD_AS" -H "$DOTNET" publish EZEHR.csproj -c Release -o "$PUBLISH_DIR.next" -nologo -v q
if ! sudo -u "$SERVICE_USER" test -r "$PUBLISH_DIR.next/EZEHR.dll"; then
  echo "$SERVICE_USER can't read $PUBLISH_DIR; move the checkout out of any home folder, e.g. to /opt/ezehr" >&2
  exit 1
fi
cat > /etc/systemd/system/ezehr.service <<EOF
[Unit]
Description=EZEHR ($REPO_DIR)
After=network-online.target tailscaled.service docker.service
Wants=network-online.target

[Service]
User=$SERVICE_USER
WorkingDirectory=$PUBLISH_DIR
ExecStart=$DOTNET $PUBLISH_DIR/EZEHR.dll
EnvironmentFile=$CONFIG_DIR/ezehr.env
Restart=always
RestartSec=5
# Open to the internet, so a bug gets as little as possible: it can write only $STATE_DIR, sees no home folders, and
# has no privileges. No MemoryDenyWriteExecute: the .NET JIT needs memory it can write and then run.
StateDirectory=$SERVICE_USER
StateDirectoryMode=0700
NoNewPrivileges=yes
CapabilityBoundingSet=
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
ProtectProc=invisible
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
LockPersonality=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
SystemCallArchitectures=native
SystemCallFilter=@system-service
SystemCallFilter=~@privileged
SystemCallErrorNumber=EPERM

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable ezehr >/dev/null 2>&1
systemctl stop ezehr
if [[ -d "$PUBLISH_DIR" ]]; then
  sudo -u "$BUILD_AS" mv "$PUBLISH_DIR" "$PUBLISH_DIR.old"
fi
sudo -u "$BUILD_AS" mv "$PUBLISH_DIR.next" "$PUBLISH_DIR"
systemctl start ezehr
sudo -u "$BUILD_AS" rm -rf "$PUBLISH_DIR.old"

# --- Internet (and tailnet) port 443 → Kestrel, as raw TCP so the client certificate reaches it. Not silenced:
# the first run prints the link that enables Funnel, and waits for it.
tailscale funnel --bg --yes --tcp 443 tcp://127.0.0.1:8443

echo "waiting for https://$DNS_NAME ..."
status=000
for _ in $(seq 1 60); do
  status=$(curl -s -o /dev/null -w '%{http_code}' "https://$DNS_NAME/" || true)
  [[ "$status" != "000" ]] && break
  sleep 2
done
if [[ "$status" == "000" ]]; then
  echo "the site didn't come up; see: journalctl -u ezehr -n 50" >&2
  exit 1
fi

# --- The app made the tables on start. demo reset leaves this row alone, so setting it again is harmless.
sql "UPDATE organizations SET entra_tenant_id = '$RIVERSIDE_TENANT_ID' WHERE uri = 'urn:provider:riverside'" ezehr

# --- For the laptop's tools: scripts/nuc.env reads the SQL password from .pki/nuc-sql-password.
install -d -m 700 -o "$SUDO_USER" .pki
install -m 600 -o "$SUDO_USER" /dev/null .pki/nuc-sql-password
printf '%s' "$SQL_PASSWORD" > .pki/nuc-sql-password

# --- What deploys compare against, to warn when this needs running again.
sudo -u "$BUILD_AS" git -C "$REPO_DIR" rev-parse HEAD > "$LIB/setup-commit"

echo "EZEHR is up at https://$DNS_NAME"
echo "On the laptop: scp $(hostname):$REPO_DIR/.pki/nuc-sql-password .pki/  then  source scripts/nuc.env"
