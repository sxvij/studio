#!/usr/bin/env bash
# Deploy the studio to CT 114 from this checkout (run on CT 200). Idempotent: also does the first-time setup.
# Steps: snapshot, stage and test in the container, install (user, dirs, Python venv with onnxruntime, cut-out model,
# firewall, units, nginx), restart, check that the gate refuses Cloudflare requests without a token.
# The Centre AI token is not in the repo: the first time, pass it on stdin with ./deploy.sh <reason> --token < file
# (it lands in /etc/studio/env, root:studio 0640).
# Usage: ./deploy.sh <snapshot-reason> [--token]
set -euo pipefail
CT=114
HOST=${PVE_HOST_ALIAS:-pve}
reason=${1:?usage: ./deploy.sh <snapshot-reason> [--token]}
[[ $reason =~ ^[a-z0-9-]+$ ]] || { echo "snapshot reason: lowercase letters, digits and dashes only" >&2; exit 1; }
cd "$(dirname "$0")"
if [[ -n $(git status --porcelain) ]]; then echo "Commit your changes first." >&2; exit 1; fi
rev=$(git rev-parse --short HEAD)

if [[ ${2:-} == --token ]]; then
  echo "== Centre AI token"
  grep -E '^AI_TOKEN=cai_[A-Za-z0-9_-]+$' | head -1 | ssh "$HOST" "pct exec $CT -- bash -c 'install -d -m 0755 /etc/studio && t=\$(cat) && test -n \"\$t\" && printf \"AI_URL=http://192.168.1.193:11500\n%s\n\" \"\$t\" > /etc/studio/env.new && mv /etc/studio/env.new /etc/studio/env && echo token saved'"
fi

echo "== snapshot claude-$(date +%Y%m%d)-$reason"
ssh "$HOST" pct snapshot "$CT" "claude-$(date +%Y%m%d)-$reason" >/dev/null

echo "== stage and test $rev"
git archive --format=tar HEAD app server tests | ssh "$HOST" "pct exec $CT -- bash -c 'rm -rf /root/studio-stage && mkdir /root/studio-stage && tar -C /root/studio-stage -xf - && cd /root/studio-stage && python3 -B -W ignore tests/test_studio.py 2>&1 | tail -3'"

echo "== install"
ssh "$HOST" "pct exec $CT -- bash -s" <<EOS
set -e
S=/root/studio-stage
id studio >/dev/null 2>&1 || useradd --system --home-dir /var/lib/studio --shell /usr/sbin/nologin studio
install -d -o studio -g studio -m 0750 /var/lib/studio /var/lib/studio/tmp /var/lib/studio/models
install -d -m 0755 /opt/studio /etc/studio
if [ ! -x /opt/studio/venv/bin/python ]; then
  python3 -m venv --system-site-packages /opt/studio/venv
  /opt/studio/venv/bin/pip install -q onnxruntime numpy
fi
M=/var/lib/studio/models/isnet-general-use.onnx
if [ ! -f \$M ]; then
  curl -sSfL --retry 3 -o \$M.part https://github.com/danielgatis/rembg/releases/download/v0.0.0/isnet-general-use.onnx
  echo "fc16ebd8b0c10d971d3513d564d01e29  \$M.part" | md5sum -c --quiet && mv \$M.part \$M && chown studio:studio \$M
fi
rm -rf /opt/studio/app.new
cp -r \$S/app /opt/studio/app.new
rm -rf /opt/studio/app.old
[ -d /opt/studio/app ] && mv /opt/studio/app /opt/studio/app.old
mv /opt/studio/app.new /opt/studio/app
chmod -R a+rX /opt/studio/app
echo "$rev" > /opt/studio/REVISION
rm -f /etc/studio/gate.env   # the Cloudflare Access gate went with the cut (2026-12-17)
[ -f /etc/studio/env ] || printf 'AI_URL=http://192.168.1.193:11500\nAI_TOKEN=\n' > /etc/studio/env
chown root:studio /etc/studio/env && chmod 0640 /etc/studio/env
if ! cmp -s \$S/server/nftables.conf /etc/nftables.conf; then
  nft -c -f \$S/server/nftables.conf && cp -p /etc/nftables.conf /etc/nftables.conf.bak-\$(date +%Y%m%d%H%M) 2>/dev/null || true
  install -m 644 \$S/server/nftables.conf /etc/nftables.conf && systemctl enable --now nftables >/dev/null 2>&1 && nft -f /etc/nftables.conf
fi
# the cut (2026-12-17): the Access route on :8120 (nginx, studio-gate, cloudflared-studio) is stopped and removed here
systemctl disable --now studio-gate cloudflared-studio nginx >/dev/null 2>&1 || true
rm -f /etc/systemd/system/studio-gate.service /etc/systemd/system/cloudflared-studio.service
rm -f /etc/nginx/sites-enabled/studio /etc/nginx/sites-available/studio
rm -rf /opt/studio/gate /opt/studio/www /opt/studio/www.old
install -m 644 \$S/server/studio.service /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now studio >/dev/null 2>&1; systemctl restart studio
grep -q '^AI_TOKEN=cai_' /etc/studio/env || echo "WARNING: no Centre AI token in /etc/studio/env (deploy once with --token)"
sleep 2
systemctl is-active studio | tr '\n' ' '; echo
curl -s -o /dev/null -w "from CT 114 itself, no gate (refused, want 403) %{http_code}\n" http://192.168.1.200:8122/api/config
rm -rf \$S
EOS
# the gateway on CT 113 is the only caller: with the portal secret 200, without it 403 (read in the container; never printed)
with_secret=$(ssh "$HOST" "pct exec 113 -- sh -c 'f=\$(mktemp); umask 077; printf \"X-Portal-Gate: %s\\n\" \"\$(cat /etc/portal/studio.secret)\" > \$f; curl -s -o /dev/null -w %{http_code} -H @\$f http://192.168.1.200:8122/api/config; rm -f \$f'")
without=$(ssh "$HOST" "pct exec 113 -- curl -s -o /dev/null -w %{http_code} http://192.168.1.200:8122/api/config")
echo "from CT 113 with the portal secret $with_secret (want 200); without it $without (want 403)"
echo "== deployed $rev"
