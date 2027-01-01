#!/bin/bash
# Builds the image the linux runners in .cirun.global.yml boot: starts a VM from Ubuntu 24.04, runs provision.sh on it over SSH with its output streamed here, stops it, saves its disk as nsgo-ci-ubuntu-2404-<date> in the nsgo-ci-runners-hz project (image family nsgo-ci-ubuntu-2404) and deletes the VM. Point their machine_image at the printed name afterwards.
#
#   image/build.sh            # needs gcloud signed in with access to nsgo-ci-runners-hz
set -euo pipefail

project=nsgo-ci-runners-hz
zone=us-central1-a
dir=$(cd "$(dirname "$0")" && pwd)
stamp=$(date -u +%Y%m%d%H%M)
vm=image-build-$stamp
image=nsgo-ci-ubuntu-2404-$stamp
gc() { gcloud "$@" --project=$project; }

packages=$(curl -fsSL https://raw.githubusercontent.com/nsgo-dev/nsgo/main/.github/actions/apt/packages.txt | tr '\n' ' ')
trap 'gc compute instances delete "$vm" --zone=$zone --quiet >/dev/null 2>&1 || true' EXIT

# block-project-ssh-keys keeps gcloud compute ssh's key in this VM's metadata, away from the project's, which every runner VM would inherit.
gc compute instances create "$vm" --zone=$zone \
  --machine-type=e2-standard-4 --image-family=ubuntu-2404-lts-amd64 --image-project=ubuntu-os-cloud \
  --boot-disk-size=30GB --boot-disk-type=pd-balanced --no-service-account --no-scopes \
  --metadata=block-project-ssh-keys=true

for _ in $(seq 30); do
  gc compute ssh "$vm" --zone=$zone --quiet --command true >/dev/null 2>&1 && break
  sleep 10
done

{ printf 'NSGO_PACKAGES=%q\n' "$packages"; cat "$dir/provision.sh"; } |
  timeout 1800 gcloud compute ssh "$vm" --project=$project --zone=$zone --quiet --command 'sudo bash -s' 2>&1 | tee "$dir/provision.log"
grep -q NSGO_PROVISION_OK "$dir/provision.log"

gc compute instances stop "$vm" --zone=$zone --quiet
gc compute images create "$image" --source-disk="$vm" --source-disk-zone=$zone \
  --family=nsgo-ci-ubuntu-2404 --storage-location=us-central1
echo "image: $project:$image"
