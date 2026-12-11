# Provisions the windows runner image: build-windows.sh passes this file as the build VM's windows-startup-script-ps1, so the GCE agent runs it as SYSTEM on every boot and copies its output to serial port 1. It installs the language capabilities nsgo's windows job adds in its "Install CJK IME input profiles" step (that step skips capabilities already installed), reboots while Windows has servicing work pending, then prints NSGO_PROVISION_OK and runs GCESysprep, which generalizes the disk and shuts the VM down for imaging. Any failure prints NSGO_PROVISION_FAILED and leaves the VM running for the build script to see and delete.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$capabilities = @(
  'Language.Basic~~~ja-JP~0.0.1.0',
  'Language.Basic~~~zh-CN~0.0.1.0',
  'Language.Basic~~~ko-KR~0.0.1.0'
)
$state = 'C:\nsgo-provision'

function Test-RebootPending {
  (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
  (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
}

try {
  New-Item -ItemType Directory -Force -Path $state | Out-Null
  $boot = 1 + [int](Get-Content "$state\boots" -ErrorAction SilentlyContinue)
  Set-Content -Path "$state\boots" -Value $boot
  Write-Host "NSGO_PROVISION boot $boot"
  # A capability that still wants a restart after several boots will not settle by itself.
  if ($boot -gt 5) { throw "still not done after $($boot - 1) boots" }

  foreach ($cap in $capabilities) {
    $info = Get-WindowsCapability -Online -Name $cap
    if ($info.State -eq 'Installed') {
      Write-Host "NSGO_PROVISION $cap already installed"
      continue
    }
    Write-Host "NSGO_PROVISION installing $cap (state $($info.State))"
    $started = Get-Date
    # Add-WindowsCapability prints nothing while it downloads and stages, so it runs as a job and this loop reports that it is alive.
    $job = Start-Job -ArgumentList $cap -ScriptBlock { param($name) Add-WindowsCapability -Online -Name $name }
    while (-not (Wait-Job $job -Timeout 60)) {
      Write-Host ("NSGO_PROVISION still installing {0}, {1:N0} min" -f $cap, ((Get-Date) - $started).TotalMinutes)
    }
    $result = Receive-Job $job
    Remove-Job $job
    Write-Host ("NSGO_PROVISION installed {0} in {1:N1} min, RestartNeeded={2}" -f $cap, ((Get-Date) - $started).TotalMinutes, $result.RestartNeeded)
  }

  # Sysprep refuses a system with servicing operations still waiting for a restart; the next boot runs this script again.
  if (Test-RebootPending) {
    Write-Host 'NSGO_PROVISION restarting to finish pending servicing'
    Restart-Computer -Force
    exit 0
  }

  foreach ($cap in $capabilities) {
    $info = Get-WindowsCapability -Online -Name $cap
    if ($info.State -ne 'Installed') { throw "$cap is $($info.State) after installing" }
  }
  Write-Host 'NSGO_PROVISION installed language capabilities:'
  Get-WindowsCapability -Online | Where-Object { $_.Name -like 'Language.*' -and $_.State -eq 'Installed' } | ForEach-Object { Write-Host "  $($_.Name)" }

  Remove-Item -Recurse -Force -Path $state
  $sysprep = (Get-Command GCESysprep).Source
  Write-Host 'NSGO_PROVISION_OK'
  & $sysprep
} catch {
  Write-Host "NSGO_PROVISION_FAILED: $_"
  exit 1
}
