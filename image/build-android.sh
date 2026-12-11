#!/bin/bash
# Builds the image the android runner in .cirun.global.yml boots: starts a VM in the nsgo-ci-runners-hz project from the Linux runner image (build.sh's output, passed as the first argument), runs provision-android.sh on it over SSH with its output streamed here, stops it and saves its disk as nsgo-ci-android-2404-<date> (image family nsgo-ci-android-2404) with the enable-vmx license, so N2 VMs booted from it get nested virtualization and /dev/kvm for the Android emulator, then deletes the VM. Point the android runner's machine_image at the printed name afterwards.
#
#   image/build-android.sh nsgo-ci-ubuntu-2404-<date>    # needs gcloud signed in with access to nsgo-ci-runners-hz and roles/compute.imageUser on that image in nsgo-ci-runners
#
# NSGO_GCLOUD_ACCOUNT, when set, picks the gcloud account for every call instead of the active one.
set -euo pipefail

project=nsgo-ci-runners-hz
zone=us-central1-a
source_image=projects/nsgo-ci-runners/global/images/${1:?usage: build-android.sh <nsgo-ci-runners Linux image name>}
dir=$(cd "$(dirname "$0")" && pwd)
stamp=$(date -u +%Y%m%d%H%M)
vm=image-build-android-$stamp
image=nsgo-ci-android-2404-$stamp
gc() { gcloud "$@" --project=$project ${NSGO_GCLOUD_ACCOUNT:+--account=$NSGO_GCLOUD_ACCOUNT}; }

trap 'gc compute instances delete "$vm" --zone=$zone --quiet >/dev/null 2>&1 || true' EXIT

# block-project-ssh-keys keeps gcloud compute ssh's key in this VM's metadata, away from the project's, which every runner VM would inherit.
gc compute instances create "$vm" --zone=$zone \
  --machine-type=e2-standard-4 --image="$source_image" \
  --boot-disk-size=50GB --boot-disk-type=pd-balanced --no-service-account --no-scopes \
  --metadata=block-project-ssh-keys=true

for _ in $(seq 30); do
  gc compute ssh "$vm" --zone=$zone --quiet --command true >/dev/null 2>&1 && break
  sleep 10
done

timeout 2400 gcloud compute ssh "$vm" --project=$project ${NSGO_GCLOUD_ACCOUNT:+--account=$NSGO_GCLOUD_ACCOUNT} --zone=$zone --quiet --command 'sudo bash -s' <"$dir/provision-android.sh" 2>&1 | tee "$dir/provision-android.log"
grep -q NSGO_PROVISION_OK "$dir/provision-android.log"

gc compute instances stop "$vm" --zone=$zone --quiet
gc compute images create "$image" --source-disk="$vm" --source-disk-zone=$zone \
  --licenses=https://www.googleapis.com/compute/v1/projects/vm-options/global/licenses/enable-vmx \
  --guest-os-features=GVNIC,UEFI_COMPATIBLE \
  --family=nsgo-ci-android-2404 --storage-location=us-central1
echo "image: $project:$image"
