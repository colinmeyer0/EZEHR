#!/usr/bin/env bash
# CI's only way in to the NUC (.github/workflows/deploy.yml): the forced command of the deploy key, which logs in as
# ezehr-deploy, the user that owns the checkout. The commit arrives as the SSH command, which is checked and never run:
#
#   ssh -p 2222 -i <deploy key> ezehr-deploy@colin-nuc.tail51bf60.ts.net <commit sha>
#
# Port 2222 because Tailscale SSH owns port 22 on the tailnet and would ignore this key's forced command.
#
# What runs is the root-owned copy nuc-setup.sh installs in /usr/local/lib/ezehr (with the @...@ values filled in),
# never this file in the checkout, so a commit can't change what a deploy does. A deploy brings the checkout up to a
# commit already on main, publishes it and restarts the app. The commit's own code runs only as ezehr-deploy (the
# build) and ezehr (the app), and the one thing ezehr-deploy may do as root is restart ezehr.service. So pushing to
# main can't get root here. Changes to the setup (nuc-setup.sh, these scripts) take effect only when someone runs
# `sudo scripts/nuc-setup.sh` on the NUC; a deploy warns when that's due.
set -euo pipefail

REPO_DIR=@REPO_DIR@
DNS_NAME=@DNS_NAME@
DOTNET=@DOTNET@
LIB=/usr/local/lib/ezehr

commit=${SSH_ORIGINAL_COMMAND:-}
if [[ ! "$commit" =~ ^[0-9a-f]{40}$ ]]; then
  echo "expected a full commit sha, got '$commit'" >&2
  exit 1
fi
cd "$REPO_DIR"

# The public URL, so the fetch needs no GitHub credentials on this machine.
git fetch --quiet https://github.com/colinmeyer0/EZEHR.git main
if ! git merge-base --is-ancestor "$commit" FETCH_HEAD; then
  echo "$commit isn't on main" >&2
  exit 1
fi
# Fails, and deploys nothing, if this checkout has local commits or changes that are in the way.
git merge --quiet --ff-only "$commit"
echo "deploying $(git log -1 --format='%h %s')"

# Published next to the running copy, so a failed publish (set -e) leaves the old version serving. Publish, not build:
# see nuc-setup.sh.
PUBLISH_DIR=$REPO_DIR/bin/nuc
rm -rf "$PUBLISH_DIR.next" "$PUBLISH_DIR.old"
"$DOTNET" publish EZEHR.csproj -c Release -o "$PUBLISH_DIR.next" -nologo -v q
if [[ -d "$PUBLISH_DIR" ]]; then
  mv "$PUBLISH_DIR" "$PUBLISH_DIR.old"
fi
mv "$PUBLISH_DIR.next" "$PUBLISH_DIR"
sudo -n /usr/bin/systemctl restart ezehr.service
rm -rf "$PUBLISH_DIR.old"

echo "waiting for https://$DNS_NAME ..."
status=000
for _ in $(seq 1 60); do
  status=$(curl -s -o /dev/null -w '%{http_code}' "https://$DNS_NAME/" || true)
  [[ "$status" != "000" ]] && break
  sleep 2
done
if [[ "$status" == "000" ]]; then
  echo "the site didn't come up; on the NUC: journalctl -u ezehr -n 50" >&2
  exit 1
fi
echo "deployed: https://$DNS_NAME"

# The setup this deploy ran under is the one from the commit nuc-setup.sh last ran at. Say so if it has changed since.
setup_commit=$(cat "$LIB/setup-commit" 2>/dev/null || true)
if [[ -z "$setup_commit" ]] || ! git diff --quiet "$setup_commit" HEAD -- scripts/nuc-setup.sh scripts/nuc-deploy.sh \
    scripts/nuc-renew-cert.sh; then
  echo "::warning title=Run nuc-setup.sh on the NUC::The NUC setup changed since it last ran (${setup_commit:0:7}); this deploy didn't apply it. On the NUC: sudo $REPO_DIR/scripts/nuc-setup.sh"
fi
