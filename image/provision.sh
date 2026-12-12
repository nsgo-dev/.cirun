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
apt-get clean
rm -rf /var/lib/apt/lists/*

node --version
gcc --version | head -1
google-chrome --version
# Drop this VM's identity so every runner booted from the image generates its own.
cloud-init clean --logs --machine-id
echo NSGO_PROVISION_OK
