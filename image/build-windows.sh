#!/bin/bash
# Builds the image the windows runner in .cirun.global.yml boots: starts a VM in the nsgo-ci-runners-qq project from GCP's latest Windows Server 2025 Datacenter image, which runs provision-windows.ps1 as its startup script to install the CJK language capabilities nsgo's windows job needs (about 30 to 60 minutes of that job otherwise), Git for Windows and the WebView2 Runtime, and to set up the console autologon the runner's interactive mode needs, waits on its serial port output until the script has run GCESysprep and the VM has shut down, saves the disk as nsgo-ci-windows-2025-<date> (image family nsgo-ci-windows-2025) with the source image's guest OS features, then deletes the VM. Point the windows runner's machine_image at the printed name afterwards.
#
#   image/build-windows.sh    # needs gcloud signed in with access to nsgo-ci-runners-qq
#
# NSGO_GCLOUD_ACCOUNT, when set, picks the gcloud account for every call instead of the active one.
# NSGO_WINDOWS_SOURCE_IMAGE, when set, starts from that image (project:name, such as an earlier nsgo-ci-windows-2025 image) instead of the windows-2025 family; provision-windows.ps1 skips what the image already has, so starting from an image with the language capabilities saves the 50 minutes they take to install.
set -euo pipefail

project=nsgo-ci-runners-qq
zone=us-central1-a
dir=$(cd "$(dirname "$0")" && pwd)
stamp=$(date -u +%Y%m%d%H%M)
vm=image-build-windows-$stamp
image=nsgo-ci-windows-2025-$stamp
gc() { gcloud "$@" --project=$project ${NSGO_GCLOUD_ACCOUNT:+--account=$NSGO_GCLOUD_ACCOUNT}; }

trap 'gc compute instances delete "$vm" --zone=$zone --quiet >/dev/null 2>&1 || true' EXIT

# The current image of the windows-2025 family (Datacenter with Desktop Experience; windows-2025-core has no desktop for the native window tests).
if [[ ${NSGO_WINDOWS_SOURCE_IMAGE:-} ]]; then
  source_image=projects/${NSGO_WINDOWS_SOURCE_IMAGE%%:*}/global/images/${NSGO_WINDOWS_SOURCE_IMAGE#*:}
else
  source_image=$(gc compute images list --filter='family~^windows-2025$' --uri)
  [[ $source_image == https://* && $source_image != *$'\n'* ]] || { echo "unexpected windows-2025 images: $source_image" >&2; exit 1; }
fi
features=$(gc compute images describe "$source_image" --format='value[delimiter=","](guestOsFeatures[].type)')
echo "source: $source_image ($features)"

# The startup script is instance metadata, which an image does not carry, so runner VMs booted from the image never run it. block-project-ssh-keys keeps the project's SSH keys off the VM.
gc compute instances create "$vm" --zone=$zone \
  --machine-type=n2-standard-8 --image="$source_image" \
  --boot-disk-size=128GB --boot-disk-type=pd-balanced --no-service-account --no-scopes \
  --metadata=block-project-ssh-keys=true \
  --metadata-from-file=windows-startup-script-ps1="$dir/provision-windows.ps1"

# Streams the serial port until the VM stops after NSGO_PROVISION_OK, giving up on NSGO_PROVISION_FAILED or after two and a half hours.
log="$dir/provision-windows.log"
: >"$log"
next=0
ok=
deadline=$((SECONDS + 9000))
while ((SECONDS < deadline)); do
  sleep 30
  if out=$(gc compute instances get-serial-port-output "$vm" --zone=$zone --port=1 --start="$next" 2>"$log.err"); then
    printf '%s\n' "$out" | tee -a "$log" | grep -E 'NSGO_PROVISION|Instance setup finished|GCESysprep|sysprep' || true
    next=$(grep -o 'start=[0-9]*' "$log.err" | tail -1 | cut -d= -f2) || true
    next=${next:-0}
  fi
  grep -q NSGO_PROVISION_FAILED "$log" && { echo 'provisioning failed' >&2; exit 1; }
  grep -q NSGO_PROVISION_OK "$log" && ok=1
  status=$(gc compute instances describe "$vm" --zone=$zone --format='value(status)')
  if [[ $status == TERMINATED ]]; then
    [[ $ok ]] || { echo 'VM stopped before NSGO_PROVISION_OK' >&2; exit 1; }
    break
  fi
done
rm -f "$log.err"
[[ $status == TERMINATED ]] || { echo 'timed out waiting for provisioning' >&2; exit 1; }

gc compute instances remove-metadata "$vm" --zone=$zone --keys=windows-startup-script-ps1
gc compute images create "$image" --source-disk="$vm" --source-disk-zone=$zone \
  --guest-os-features="$features" \
  --family=nsgo-ci-windows-2025 --storage-location=us-central1
echo "image: $project:$image"
