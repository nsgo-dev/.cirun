#!/bin/bash
# Installs what nsgo-dev's jobs expect from GitHub's ubuntu-24.04 image on a fresh Ubuntu 24.04 VM. build.sh runs it as root over SSH, with NSGO_PACKAGES set to nsgo's .github/actions/apt/packages.txt, and turns the disk into an image afterwards.
set -euxo pipefail
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a

apt-get update
apt-get install -y --no-install-recommends ca-certificates curl gnupg

# Node.js 22 LTS from NodeSource, as GitHub's image ships Node and Go's js/wasm test runner execs node.
install -d -m 0755 /etc/apt/keyrings
curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key | gpg --dearmor --yes -o /etc/apt/keyrings/nodesource.gpg
echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_22.x nodistro main" > /etc/apt/sources.list.d/nodesource.list
# Google Chrome stable, as GitHub's image ships it and nsgo's web target (Gallery (web)) drives a headless Chrome, Chromium or Edge.
curl -fsSL https://dl.google.com/linux/linux_signing_key.pub | gpg --dearmor --yes -o /etc/apt/keyrings/google-chrome.gpg
echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/google-chrome.gpg] https://dl.google.com/linux/chrome/deb/ stable main" > /etc/apt/sources.list.d/google-chrome.list
apt-get update

# The toolchain and utilities GitHub's image provides that workflows commonly assume.
apt-get install -y --no-install-recommends \
  build-essential pkg-config git git-lfs wget unzip zip xz-utils zstd jq file rsync \
  python3 python3-pip python3-venv \
  nodejs \
  xvfb dbus-x11 \
  docker.io docker-buildx \
  google-chrome-stable
# nsgo's native test packages, so nsgo apps' Linux jobs install from a warm system instead of downloading them.
# shellcheck disable=SC2086
apt-get install -y $NSGO_PACKAGES

systemctl enable docker

# No apt run of its own at boot. Ubuntu's apt-daily timers and unattended-upgrades start apt-get soon after a VM boots and hold /var/lib/apt/lists/lock, so a job's own apt-get update fails with "Could not get lock" (exit 100), as nsgo's test job did in run 49030135742. GitHub's image disables them for the same reason; the image is rebuilt weekly, so it does not need to update itself.
systemctl disable apt-daily.timer apt-daily-upgrade.timer
systemctl mask apt-daily.service apt-daily-upgrade.service
apt-get purge -y unattended-upgrades

# Give the runner a per-user runtime directory, as GitHub's image does (a lingering runner user with XDG_RUNTIME_DIR=/run/user/<uid>). Cirun installs the runner at boot as the system service actions.runner.<org>-<repo>.<name>.service, which has neither, so GLib falls back to $XDG_CACHE_HOME for the runtime directory and WebKitGTK's sandbox fails to bind its a11y D-Bus proxy (bwrap: Can't find source path .../a11y-proxy-*). The drop-in matches every nsgo-dev runner unit by its actions.runner.nsgo- prefix; %u would name root in a system unit, so the helper reads the unit's User= instead and hands the directory over through an environment file, which systemd reads just before starting the runner.
install -d /usr/local/libexec /etc/systemd/system/actions.runner.nsgo-.service.d
cat > /usr/local/libexec/nsgo-runner-runtime-dir <<'SH'
#!/bin/sh
set -eu
user=$(systemctl show -P User "$1")
[ -n "$user" ] || exit 0
uid=$(id -u "$user")
loginctl enable-linger "$user"
timeout 30 sh -c "until [ -d /run/user/$uid ]; do sleep 0.1; done"
install -d -m 0755 /run/nsgo-runner
printf 'XDG_RUNTIME_DIR=/run/user/%s\n' "$uid" > "/run/nsgo-runner/$1.env"
SH
chmod 0755 /usr/local/libexec/nsgo-runner-runtime-dir
cat > /etc/systemd/system/actions.runner.nsgo-.service.d/runtime-dir.conf <<'CONF'
[Service]
ExecStartPre=+/usr/local/libexec/nsgo-runner-runtime-dir %n
EnvironmentFile=-/run/nsgo-runner/%n.env
CONF
# Power the VM off once its runner has finished. Cirun's runners are ephemeral, one job each, and Cirun normally deletes the VM within minutes of its job; when it misses one, the VM stays up and billed with nothing to do (headless-kiln run 49380672339's VM idled 3.6 hours after a 27-second job, until deleted by hand). A stopped VM bills only its disk, and the VM cannot delete itself, since its service account has no roles. The delay lets the runner's last log upload and Cirun's provisioning script finish.
cat > /etc/systemd/system/actions.runner.nsgo-.service.d/poweroff.conf <<'CONF'
[Service]
ExecStopPost=+/usr/bin/systemd-run --on-active=30 --unit=nsgo-runner-poweroff /usr/bin/systemctl poweroff
CONF
apt-get clean
rm -rf /var/lib/apt/lists/*

node --version
gcc --version | head -1
google-chrome --version
# Drop this VM's identity so every runner booted from the image generates its own.
cloud-init clean --logs --machine-id
echo NSGO_PROVISION_OK
