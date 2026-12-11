# Provisions the windows runner image: build-windows.sh passes this file as the build VM's windows-startup-script-ps1, so the GCE agent runs it as SYSTEM on every boot and copies its output to serial port 1. It installs the language capabilities nsgo's windows job adds in its "Install CJK IME input profiles" step (that step skips capabilities already installed), Git for Windows with its bin directory on the machine PATH (shell: bash steps, as on GitHub's hosted images) and the WebView2 Evergreen Runtime, sets the console display to 1024x768 at logon as on GitHub's hosted images, reboots while Windows has servicing work pending, then prepares the interactive desktop and runs GCESysprep, which generalizes the disk, and shuts the VM down for imaging. Any failure prints NSGO_PROVISION_FAILED and leaves the VM running for the build script to see and delete.
#
# The interactive desktop: nsgo's native window, focus, WebView2, screen capture and IME tests need a logged-on desktop session, but Cirun's default Windows bootstrap registers the GitHub runner as a service, whose jobs run in session 0 with no desktop. The windows runner in .cirun.global.yml therefore sets extra_config run_as: interactive and runner_user: runner, which makes Cirun's bootstrap start the runner from a scheduled task that fires at the logon of that user, after waiting up to 100 seconds for an active session. This script provides that session: it creates the local administrator runner and installs C:\ProgramData\nsgo\autologon.ps1, and after GCESysprep it puts a call to that script at the top of the SetupComplete.cmd GCESysprep writes. Windows runs SetupComplete.cmd as SYSTEM once, on each VM's first boot after setup and before the logon screen, where the script gives runner a new random password, stores it only as the LSA DefaultPassword secret and turns on AutoAdminLogon, so Winlogon logs runner on to the console while Cirun's bootstrap is still registering the runner. The password is never printed, written to a file or kept in the image, and differs on every VM.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$capabilities = @(
  'Language.Basic~~~ja-JP~0.0.1.0',
  'Language.Basic~~~zh-CN~0.0.1.0',
  'Language.Basic~~~ko-KR~0.0.1.0'
)
$state = 'C:\nsgo-provision'
$runnerUser = 'runner'
$autologonDir = 'C:\ProgramData\nsgo'
$webView2Client = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'

function Test-RebootPending {
  (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
  (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
}

# Downloads an installer into the state directory and refuses it unless its Authenticode signature is valid and its signer's subject matches $signer.
function Get-SignedInstaller([string]$uri, [string]$name, [string]$signer) {
  $path = Join-Path $state $name
  Invoke-WebRequest -UseBasicParsing -Uri $uri -OutFile $path
  $sig = Get-AuthenticodeSignature -FilePath $path
  if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch $signer) {
    throw "$name from $uri has signature $($sig.Status) by $($sig.SignerCertificate.Subject)"
  }
  Write-Host "NSGO_PROVISION downloaded $name, signed by $($sig.SignerCertificate.Subject)"
  $path
}

function Install-Git {
  $bin = 'C:\Program Files\Git\bin'
  if (-not (Test-Path "$bin\bash.exe")) {
    $release = Invoke-RestMethod -UseBasicParsing -Uri 'https://api.github.com/repos/git-for-windows/git/releases/latest'
    $asset = $release.assets | Where-Object { $_.name -match '^Git-[0-9.]+-64-bit\.exe$' } | Select-Object -First 1
    if (-not $asset) { throw "no 64-bit installer in Git for Windows $($release.tag_name)" }
    $installer = Get-SignedInstaller $asset.browser_download_url $asset.name 'Johannes Schindelin'
    $p = Start-Process -FilePath $installer -ArgumentList '/VERYSILENT', '/NORESTART', '/NOCANCEL', '/SP-', '/SUPPRESSMSGBOXES' -Wait -PassThru
    if ($p.ExitCode -ne 0) { throw "Git for Windows installer exited with $($p.ExitCode)" }
  }
  # The installer's default PATH option adds only Git\cmd; GitHub's hosted images also put Git\bin on PATH, which is where shell: bash finds bash.
  $path = [Environment]::GetEnvironmentVariable('Path', 'Machine')
  if (($path -split ';') -notcontains $bin) {
    [Environment]::SetEnvironmentVariable('Path', "$path;$bin", 'Machine')
  }
  Write-Host "NSGO_PROVISION $(& "$bin\bash.exe" --version | Select-Object -First 1)"
}

function Install-WebView2 {
  if (-not (Get-ItemProperty $webView2Client -ErrorAction SilentlyContinue).pv) {
    $installer = Get-SignedInstaller 'https://go.microsoft.com/fwlink/p/?LinkId=2124703' 'MicrosoftEdgeWebview2Setup.exe' 'Microsoft Corporation'
    $p = Start-Process -FilePath $installer -ArgumentList '/silent', '/install' -Wait -PassThru
    if ($p.ExitCode -ne 0) { throw "WebView2 installer exited with $($p.ExitCode)" }
  }
  $version = (Get-ItemProperty $webView2Client).pv
  if (-not $version) { throw 'WebView2 Runtime is not registered after installing' }
  Write-Host "NSGO_PROVISION WebView2 Runtime $version"
}

# Creates the autologon user. Its password here is random and thrown away: autologon.ps1 replaces it on every VM.
function New-RunnerUser {
  if (-not (Get-LocalUser -Name $runnerUser -ErrorAction SilentlyContinue)) {
    $bytes = New-Object byte[] 30
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    $secure = ConvertTo-SecureString -AsPlainText ('Nsgo-' + [Convert]::ToBase64String($bytes) + '-9a') -Force
    New-LocalUser -Name $runnerUser -Password $secure -AccountNeverExpires -PasswordNeverExpires -Description 'GitHub Actions runner (console autologon)' | Out-Null
    Add-LocalGroupMember -Group 'Administrators' -Member $runnerUser
  }
  Set-LocalUser -Name $runnerUser -PasswordNeverExpires $true

  # Creating the profile now keeps it at C:\Users\runner: otherwise Cirun's bootstrap creates that directory before the first logon and Windows puts the profile in C:\Users\runner.<COMPUTERNAME>.
  Add-Type -Namespace Nsgo -Name Userenv -MemberDefinition '[DllImport("userenv.dll", CharSet = CharSet.Unicode)] public static extern int CreateProfile(string sid, string user, System.Text.StringBuilder path, uint size);'
  $sid = (Get-LocalUser -Name $runnerUser).SID.Value
  $profilePath = New-Object System.Text.StringBuilder 260
  $hr = [Nsgo.Userenv]::CreateProfile($sid, $runnerUser, $profilePath, 260)
  # 0x800700B7: the profile already exists.
  if ($hr -ne 0 -and $hr -ne -2147024713) { throw ('CreateProfile failed with 0x{0:X8}' -f $hr) }
  $profileDir = (Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$sid").ProfileImagePath
  Write-Host "NSGO_PROVISION user $runnerUser, profile $profileDir"

  # No screen saver for the user: the tests read pixels from and send input to the console desktop.
  reg.exe load 'HKU\NsgoRunner' "$profileDir\NTUSER.DAT" | Out-Null
  try {
    $desktop = 'Registry::HKEY_USERS\NsgoRunner\Control Panel\Desktop'
    Set-ItemProperty -Path $desktop -Name ScreenSaveActive -Value '0'
    Set-ItemProperty -Path $desktop -Name ScreenSaverIsSecure -Value '0'
    Set-ItemProperty -Path $desktop -Name ScreenSaveTimeOut -Value '0'
  } finally {
    [GC]::Collect()
    reg.exe unload 'HKU\NsgoRunner' | Out-Null
  }
}

# Keeps the console session usable by tests: nothing opens a window over theirs at logon, the display never sleeps, the session never locks, and crashing processes do not wait on an error dialog.
function Set-DesktopPolicy {
  $sm = 'HKLM:\SOFTWARE\Microsoft\ServerManager'
  Set-ItemProperty -Path $sm -Name DoNotOpenServerManagerAtLogon -Value 1 -Type DWord
  Set-ItemProperty -Path $sm -Name DoNotPopWACConsoleAtSMLaunch -Value 1 -Type DWord
  Get-ScheduledTask -TaskPath '\Microsoft\Windows\Server Manager\' -TaskName ServerManager -ErrorAction SilentlyContinue | Disable-ScheduledTask | Out-Null
  New-Item -Force -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Network\NewNetworkWindowOff' | Out-Null
  $system = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
  Set-ItemProperty -Path $system -Name EnableFirstLogonAnimation -Value 0 -Type DWord
  Set-ItemProperty -Path $system -Name InactivityTimeoutSecs -Value 0 -Type DWord
  $personalization = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Personalization'
  New-Item -Force -Path $personalization | Out-Null
  Set-ItemProperty -Path $personalization -Name NoLockScreen -Value 1 -Type DWord
  $wer = 'HKLM:\SOFTWARE\Microsoft\Windows\Windows Error Reporting'
  Set-ItemProperty -Path $wer -Name DontShowUI -Value 1 -Type DWord
  powercfg.exe /change monitor-timeout-ac 0
  powercfg.exe /change standby-timeout-ac 0
  Write-Host 'NSGO_PROVISION desktop policy set'
}

# The script SetupComplete.cmd runs on each VM's first boot; it holds no secret.
function Install-AutologonScript {
  New-Item -ItemType Directory -Force -Path $autologonDir | Out-Null
  $script = @'
# Runs from SetupComplete.cmd as SYSTEM on the VM's first boot, before the logon screen: a new random password for runner, kept only in the LSA DefaultPassword secret that Winlogon reads, and AutoAdminLogon. Its log is autologon.log beside it.
$ErrorActionPreference = 'Stop'
$log = Join-Path $PSScriptRoot 'autologon.log'
try {
  Add-Type -TypeDefinition @"
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
public static class NsgoLsa {
  [StructLayout(LayoutKind.Sequential)] struct UnicodeString { public ushort Length; public ushort MaximumLength; public IntPtr Buffer; }
  [StructLayout(LayoutKind.Sequential)] struct ObjectAttributes { public int Length; public IntPtr RootDirectory; public IntPtr ObjectName; public uint Attributes; public IntPtr SecurityDescriptor; public IntPtr SecurityQualityOfService; }
  [DllImport("advapi32.dll")] static extern uint LsaOpenPolicy(IntPtr system, ref ObjectAttributes attributes, uint access, out IntPtr policy);
  [DllImport("advapi32.dll")] static extern uint LsaStorePrivateData(IntPtr policy, ref UnicodeString key, ref UnicodeString data);
  [DllImport("advapi32.dll")] static extern uint LsaClose(IntPtr policy);
  [DllImport("advapi32.dll")] static extern int LsaNtStatusToWinError(uint status);
  static UnicodeString Str(string s) { UnicodeString u; u.Buffer = Marshal.StringToHGlobalUni(s); u.Length = (ushort)(s.Length * 2); u.MaximumLength = (ushort)(s.Length * 2 + 2); return u; }
  public static void Store(string name, string value) {
    ObjectAttributes attributes = new ObjectAttributes();
    attributes.Length = Marshal.SizeOf(attributes);
    IntPtr policy;
    uint status = LsaOpenPolicy(IntPtr.Zero, ref attributes, 0x000F0FFF, out policy);
    if (status != 0) throw new Win32Exception(LsaNtStatusToWinError(status));
    UnicodeString key = Str(name), data = Str(value);
    try {
      status = LsaStorePrivateData(policy, ref key, ref data);
      if (status != 0) throw new Win32Exception(LsaNtStatusToWinError(status));
    } finally {
      LsaClose(policy);
      Marshal.FreeHGlobal(key.Buffer);
      Marshal.ZeroFreeGlobalAllocUnicode(data.Buffer);
    }
  }
}
"@
  $bytes = New-Object byte[] 30
  [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
  $password = 'Nsgo-' + [Convert]::ToBase64String($bytes) + '-9a'
  Set-LocalUser -Name 'runner' -Password (ConvertTo-SecureString -AsPlainText $password -Force)
  [NsgoLsa]::Store('DefaultPassword', $password)
  $winlogon = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
  Remove-ItemProperty -Path $winlogon -Name DefaultPassword, AutoLogonCount -ErrorAction SilentlyContinue
  Set-ItemProperty -Path $winlogon -Name DefaultUserName -Value 'runner'
  Set-ItemProperty -Path $winlogon -Name DefaultDomainName -Value $env:COMPUTERNAME
  Set-ItemProperty -Path $winlogon -Name AutoAdminLogon -Value '1'
  "$(Get-Date -Format o) autologon configured for runner" | Add-Content -Path $log
} catch {
  "$(Get-Date -Format o) autologon failed: $_" | Add-Content -Path $log
}
'@
  Set-Content -Path "$autologonDir\autologon.ps1" -Value $script -Encoding UTF8
  Write-Host "NSGO_PROVISION installed $autologonDir\autologon.ps1"
}

# GCE's console display comes up at 640x480 in the logged-on session; GitHub's hosted Windows runners have 1024x768, which nsgo's window placement tests assume room for. Display modes are per session, so a machine Run entry sets the mode at each logon of runner, before the runner, which starts at the same logon, takes a job.
function Install-DisplayMode {
  New-Item -ItemType Directory -Force -Path $autologonDir | Out-Null
  $script = @'
# Runs at the logon of runner from HKLM\...\Run: sets the console display to 1024x768. Its log is nsgo-display.log in the user's local app data.
$log = Join-Path $env:LOCALAPPDATA 'nsgo-display.log'
try {
  Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class NsgoDisplay {
  [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
  struct DevMode {
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string DeviceName;
    public short SpecVersion, DriverVersion, Size, DriverExtra;
    public int Fields, PositionX, PositionY, DisplayOrientation, DisplayFixedOutput;
    public short Color, Duplex, YResolution, TTOption, Collate;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string FormName;
    public short LogPixels;
    public int BitsPerPel, PelsWidth, PelsHeight, DisplayFlags, DisplayFrequency, ICMMethod, ICMIntent, MediaType, DitherType, Reserved1, Reserved2, PanningWidth, PanningHeight;
  }
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool EnumDisplaySettings(string device, int mode, ref DevMode dm);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int ChangeDisplaySettings(ref DevMode dm, int flags);
  public static string Set(int width, int height) {
    DevMode dm = new DevMode();
    dm.Size = (short)Marshal.SizeOf(dm);
    if (!EnumDisplaySettings(null, -1, ref dm)) return "EnumDisplaySettings failed";
    string was = dm.PelsWidth + "x" + dm.PelsHeight;
    if (dm.PelsWidth == width && dm.PelsHeight == height) return "already " + was;
    dm.PelsWidth = width;
    dm.PelsHeight = height;
    dm.Fields = 0x80000 | 0x100000;
    int result = ChangeDisplaySettings(ref dm, 1);
    return was + " -> " + width + "x" + height + ", ChangeDisplaySettings returned " + result;
  }
}
"@
  "$(Get-Date -Format o) $([NsgoDisplay]::Set(1024, 768))" | Add-Content -Path $log
} catch {
  "$(Get-Date -Format o) failed: $_" | Add-Content -Path $log
}
'@
  Set-Content -Path "$autologonDir\display.ps1" -Value $script -Encoding UTF8
  Set-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' -Name NsgoDisplayMode -Value "powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$autologonDir\display.ps1`""
  Write-Host "NSGO_PROVISION installed $autologonDir\display.ps1 at logon"
}

# GCESysprep has just written SetupComplete.cmd to start GCE's instance setup, whose first step deletes that file; the autologon line goes above it so it runs first.
function Add-AutologonToSetupComplete {
  $setupComplete = "$env:WinDir\Setup\Scripts\SetupComplete.cmd"
  if (-not (Test-Path $setupComplete)) { throw "GCESysprep wrote no $setupComplete" }
  $line = "$PSHome\powershell.exe -NoProfile -NoLogo -ExecutionPolicy Bypass -File `"$autologonDir\autologon.ps1`""
  Set-Content -Path $setupComplete -Value (@($line) + (Get-Content -Path $setupComplete)) -Encoding ASCII
  Write-Host 'NSGO_PROVISION SetupComplete.cmd:'
  Get-Content -Path $setupComplete | ForEach-Object { Write-Host "  $_" }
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

  Install-Git
  Install-WebView2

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

  Set-DesktopPolicy
  New-RunnerUser
  Install-AutologonScript
  Install-DisplayMode

  Remove-Item -Recurse -Force -Path $state
  $sysprep = (Get-Command GCESysprep).Source
  & $sysprep -no_shutdown
  if ($LASTEXITCODE -ne 0) { throw "GCESysprep exited with $LASTEXITCODE" }
  Add-AutologonToSetupComplete
  Write-Host 'NSGO_PROVISION_OK'
  # build-windows.sh reads the serial port every 30 seconds and cannot read it once the VM has stopped, so the marker needs time to be read.
  Start-Sleep -Seconds 90
  Stop-Computer -Force
} catch {
  Write-Host "NSGO_PROVISION_FAILED: $_"
  exit 1
}
