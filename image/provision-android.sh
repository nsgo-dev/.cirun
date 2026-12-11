#!/bin/bash
# Adds what nsgo's Android emulator jobs expect from GitHub's ubuntu-24.04 image on top of the Linux runner image (image/provision.sh): a JDK, the Android SDK at /usr/local/lib/android/sdk with ANDROID_HOME and ANDROID_SDK_ROOT pointing at it, the packages reactivecircus/android-emulator-runner installs for nsgo's jobs (so it finds them instead of downloading them), the emulator's shared libraries and a udev rule opening /dev/kvm to every user. build-android.sh runs it as root over SSH and turns the disk into an image afterwards.
set -euxo pipefail
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a

sdk=/usr/local/lib/android/sdk
# Keep in step with the action's commandlinetools URL and BUILD_TOOLS_VERSION, and with the api-level, target, arch and ndk nsgo's android-emulator jobs pass it.
cmdline_tools=https://dl.google.com/android/repository/commandlinetools-linux-14742923_latest.zip
packages=(
  "build-tools;37.0.0"
  platform-tools
  "platforms;android-35"
  emulator
  "system-images;android-35;google_apis;x86_64"
  "ndk;27.2.12479018"
)

apt-get update
# cpu-checker provides kvm-ok; the libraries are the ones the emulator loads even when started with -no-window.
apt-get install -y --no-install-recommends \
  openjdk-17-jdk-headless cpu-checker \
  libpulse0 libnss3 libxcomposite1 libxcursor1 libxdamage1 libxi6 libxtst6 libxrandr2 libxkbfile1 \
  libasound2t64 libgl1 libegl1 libgbm1 libdbus-1-3 libbz2-1.0 libncurses6 libtinfo6
apt-get clean
rm -rf /var/lib/apt/lists/*
java_home=$(dirname "$(dirname "$(readlink -f "$(command -v javac)")")")

install -d -m 0755 "$sdk/cmdline-tools"
curl -fsSL -o /tmp/cmdline-tools.zip "$cmdline_tools"
unzip -q /tmp/cmdline-tools.zip -d "$sdk/cmdline-tools"
mv "$sdk/cmdline-tools/cmdline-tools" "$sdk/cmdline-tools/latest"
rm /tmp/cmdline-tools.zip

export JAVA_HOME=$java_home ANDROID_HOME=$sdk ANDROID_SDK_ROOT=$sdk
# yes dies of SIGPIPE once sdkmanager stops reading, which pipefail would otherwise turn into a failure.
{ yes || true; } | "$sdk/cmdline-tools/latest/bin/sdkmanager" --licenses >/dev/null
"$sdk/cmdline-tools/latest/bin/sdkmanager" --install "${packages[@]}" >/dev/null
# The job's user installs and updates packages here too (the action runs sdkmanager as that user), as it can on GitHub's image.
chmod -R a+rwX "$sdk"

cat >> /etc/environment <<ENV
JAVA_HOME=$java_home
ANDROID_HOME=$sdk
ANDROID_SDK_ROOT=$sdk
ENV
cat > /etc/profile.d/android-sdk.sh <<ENV
export JAVA_HOME=$java_home ANDROID_HOME=$sdk ANDROID_SDK_ROOT=$sdk
export PATH=\$PATH:$sdk/cmdline-tools/latest/bin:$sdk/platform-tools:$sdk/emulator
ENV

# The rule GitHub's image ships, so the job's user opens /dev/kvm without being in the kvm group.
echo 'KERNEL=="kvm", GROUP="kvm", MODE="0666", OPTIONS+="static_node=kvm"' > /etc/udev/rules.d/99-kvm4all.rules

"$sdk/cmdline-tools/latest/bin/sdkmanager" --list_installed
"$sdk/emulator/emulator" -version | head -1
du -sh "$sdk"
df -h /
# Drop this VM's identity so every runner booted from the image generates its own.
cloud-init clean --logs --machine-id
echo NSGO_PROVISION_OK
