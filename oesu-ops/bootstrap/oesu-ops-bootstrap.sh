#!/usr/bin/env bash
# =======================================================================
#  oesu-ops-bootstrap.sh   version 1.0 (2026-12-17)
#
#  Turns a fresh Ubuntu Server 24.04 LTS install into the OESU ops host:
#  Docker, the OESU Vault backup worker (timer installed but OFF), QNAP
#  NFS mount, firewall, SSH hardening, automatic security updates.
#
#  Runs automatically on first boot from the autoinstall seed, and is safe
#  to run again by hand at any time (every step checks before it changes):
#      sudo /usr/local/sbin/oesu-ops-bootstrap.sh
#
#  Settings come from /etc/oesu-ops/settings.env (written by the seed).
#  Log: /var/log/oesu-ops-bootstrap.log
# =======================================================================
set -euo pipefail

SETTINGS=/etc/oesu-ops/settings.env
LOG=/var/log/oesu-ops-bootstrap.log
exec > >(tee -a "$LOG") 2>&1
echo "=== oesu-ops-bootstrap $(date -Is) ==="

[[ $EUID -eq 0 ]] || { echo "run as root"; exit 1; }
[[ -f $SETTINGS ]] || { echo "missing $SETTINGS"; exit 1; }
# shellcheck disable=SC1090
source "$SETTINGS"
: "${ADMIN_USER:?}" "${TECH_SUBNETS:?}"
QNAP_NFS="${QNAP_NFS:-}"
REPO_URL="${REPO_URL:-https://github.com/iDewsCooli/oesu-scripts.git}"
REPO_BRANCH="${REPO_BRANCH:-main}"
VAULT_UID=10001

step() { echo; echo "--- $*"; }

step "Base packages"
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y -q ca-certificates curl gnupg git jq nfs-common ufw chrony \
  unattended-upgrades smartmontools htop rsync keepalived

step "Docker Engine from Docker's own repository"
if ! command -v docker >/dev/null; then
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  . /etc/os-release
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update -q
  apt-get install -y -q docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi
mkdir -p /etc/docker
if [[ ! -f /etc/docker/daemon.json ]]; then
  cat > /etc/docker/daemon.json <<'JSON'
{
  "log-driver": "json-file",
  "log-opts": { "max-size": "20m", "max-file": "5" },
  "live-restore": true,
  "userland-proxy": false
}
JSON
  systemctl restart docker
fi
systemctl enable --now docker
# The admin is NOT added to the docker group on purpose: docker group equals root.
# Use sudo docker ... so every container action is logged by sudo.

step "SSH: keys only, no root login"
cat > /etc/ssh/sshd_config.d/60-oesu.conf <<'SSH'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
X11Forwarding no
MaxAuthTries 3
SSH
systemctl reload ssh || systemctl reload sshd || true

step "Firewall: deny inbound except SSH from the tech network"
ufw --force default deny incoming
ufw --force default allow outgoing
for net in $TECH_SUBNETS; do
  ufw allow from "$net" to any port 22 proto tcp comment "SSH from tech network"
done
ufw --force enable

step "Automatic security updates (no automatic reboot: a backup may be mid-run)"
cat > /etc/apt/apt.conf.d/52oesu-unattended <<'APT'
Unattended-Upgrade::Allowed-Origins {
  "${distro_id}:${distro_codename}-security";
  "${distro_id}ESMApps:${distro_codename}-apps-security";
  "${distro_id}ESM:${distro_codename}-infra-security";
  "Docker:${distro_codename}";
};
Unattended-Upgrade::Automatic-Reboot "false";
APT
echo 'APT::Periodic::Update-Package-Lists "1"; APT::Periodic::Unattended-Upgrade "1";' \
  > /etc/apt/apt.conf.d/20auto-upgrades

step "Folders for OESU Vault"
install -d -m 0755 /srv/oesu-vault
for d in data kopia kopia-cache gyb; do install -d -o $VAULT_UID -g $VAULT_UID -m 0750 /srv/oesu-vault/$d; done
install -d -o $VAULT_UID -g $VAULT_UID -m 0700 /srv/oesu-vault/secrets

step "QNAP NFS mount for the backup working copy"
if [[ -n $QNAP_NFS ]]; then
  if ! grep -q " /srv/oesu-vault/data " /etc/fstab; then
    echo "$QNAP_NFS /srv/oesu-vault/data nfs4 rw,hard,_netdev,nofail,noatime,x-systemd.automount 0 0" >> /etc/fstab
    systemctl daemon-reload
  fi
  mount /srv/oesu-vault/data 2>/dev/null || echo "NOTE: QNAP mount not reachable yet; it will mount when available"
else
  echo "QNAP_NFS not set: staging stays on local disk under /srv/oesu-vault/data"
fi

step "Code: $REPO_URL ($REPO_BRANCH) -> /opt/oesu-vault"
if [[ -d /opt/oesu-vault/.git ]]; then
  git -C /opt/oesu-vault fetch -q origin "$REPO_BRANCH" && git -C /opt/oesu-vault checkout -q "$REPO_BRANCH" \
    && git -C /opt/oesu-vault pull -q --ff-only origin "$REPO_BRANCH" || echo "NOTE: could not update repo"
elif GIT_TERMINAL_PROMPT=0 git clone -q --branch "$REPO_BRANCH" "$REPO_URL" /opt/oesu-vault; then
  echo "cloned"
else
  echo "NOTE: clone failed (private repo needs a read-only token). Later run:"
  echo "  sudo git clone --branch $REPO_BRANCH https://<token>@github.com/iDewsCooli/oesu-scripts.git /opt/oesu-vault"
fi

step "OESU Vault timer installed, left OFF until the pilot is signed off"
APP=/opt/oesu-vault/oesu-vault/gws-backup
if [[ -d $APP ]]; then
  install -m 0644 "$APP/systemd/oesu-vault.service" /etc/systemd/system/oesu-vault.service
  install -m 0644 "$APP/systemd/oesu-vault.timer" /etc/systemd/system/oesu-vault.timer
  systemctl daemon-reload
  [[ -f $APP/config.yaml ]] || { cp "$APP/config.example.yaml" "$APP/config.yaml"; chmod 0640 "$APP/config.yaml"; }
  docker compose -f "$APP/docker-compose.yml" build -q || echo "NOTE: image build failed; rerun later"
fi

step "keepalived installed but not configured (shared n8n address comes later)"
systemctl disable --now keepalived 2>/dev/null || true

step "Health summary"
echo "host:      $(hostname)  $(. /etc/os-release; echo "$PRETTY_NAME")"
echo "ip:        $(hostname -I)"
echo "docker:    $(docker --version)"
echo "compose:   $(docker compose version --short)"
echo "ufw:       $(ufw status | head -1)"
echo "vault dir: $(ls -ld /srv/oesu-vault/data)"
findmnt /srv/oesu-vault/data >/dev/null && echo "qnap:      mounted" || echo "qnap:      not mounted"
touch /etc/oesu-ops/bootstrap.done
echo "=== done. Next: README 'After first boot'. ==="
