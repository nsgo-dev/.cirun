# Provisions the windows runner image: build-windows.sh passes this file as the build VM's windows-startup-script-ps1, so the GCE agent runs it as SYSTEM on every boot and copies its output to serial port 1. It installs the language capabilities nsgo's windows job adds in its "Install CJK IME input profiles" step (that step skips capabilities already installed), Git for Windows with its bin directory on the machine PATH (shell: bash steps, as on GitHub's hosted images) and the WebView2 Evergreen Runtime, reboots while Windows has servicing work pending, then prepares the interactive desktop and runs GCESysprep, which generalizes the disk, and shuts the VM down for imaging. Any failure prints NSGO_PROVISION_FAILED and leaves the VM running for the build script to see and delete.
#
# The interactive desktop: nsgo's native window, focus, WebView2, screen capture and IME tests need a logged-on desktop session, but Cirun's default Windows bootstrap registers the GitHub runner as a service, whose jobs run in session 0 with no desktop. The windows runner in .cirun.global.yml therefore sets extra_config run_as: interactive and runner_user: runner, which makes Cirun's bootstrap start the runner from a scheduled task that fires at the logon of that user, after waiting up to 100 seconds for an active session. This script provides that session: it creates the local administrator runner with a random password that is generated here and never printed or stored outside the image, and passes GCESysprep an answer file whose oobeSystem pass turns on AutoLogon for runner, so every VM booted from the image logs runner on to the console as Windows setup finishes. The answer file is deleted before the VM shuts down; Windows setup removes the password from its cached copy after using it.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$capabilities = @(
  'Language.Basic~~~ja-JP~0.0.1.0',
  'Language.Basic~~~zh-CN~0.0.1.0',
  'Language.Basic~~~ko-KR~0.0.1.0'
)
$state = 'C:\nsgo-provision'
$runnerUser = 'runner'
$answerFile = 'C:\nsgo-unattend.xml'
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

# Creates the autologon user with a fresh random password (on every run, so a rerun after a reboot still matches the answer file written below) and returns that password.
function Set-RunnerUser {
  $bytes = New-Object byte[] 30
  [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
  $password = 'Nsgo-' + [Convert]::ToBase64String($bytes) + '-9a'
  $secure = ConvertTo-SecureString -AsPlainText $password -Force
  if (Get-LocalUser -Name $runnerUser -ErrorAction SilentlyContinue) {
    Set-LocalUser -Name $runnerUser -Password $secure
  } else {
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
  $password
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

# GCE's own answer file plus AutoLogon for the runner user in the oobeSystem pass.
function Write-AnswerFile([string]$password) {
  $gce = 'C:\Program Files\Google\Compute Engine\sysprep\unattended.xml'
  $ns = 'urn:schemas-microsoft-com:unattend'
  [xml]$xml = Get-Content -Raw -Path $gce
  $m = New-Object System.Xml.XmlNamespaceManager $xml.NameTable
  $m.AddNamespace('u', $ns)
  $shell = $xml.SelectSingleNode("/u:unattend/u:settings[@pass='oobeSystem']/u:component[@name='Microsoft-Windows-Shell-Setup']", $m)
  if (-not $shell) { throw "no oobeSystem Microsoft-Windows-Shell-Setup component in $gce" }
  $auto = $xml.CreateElement('AutoLogon', $ns)
  $pw = $xml.CreateElement('Password', $ns)
  foreach ($kv in @(@('Value', $password), @('PlainText', 'true'))) {
    $e = $xml.CreateElement($kv[0], $ns); $e.InnerText = $kv[1]; [void]$pw.AppendChild($e)
  }
  [void]$auto.AppendChild($pw)
  foreach ($kv in @(@('Enabled', 'true'), @('LogonCount', '999'), @('Username', $runnerUser))) {
    $e = $xml.CreateElement($kv[0], $ns); $e.InnerText = $kv[1]; [void]$auto.AppendChild($e)
  }
  [void]$shell.AppendChild($auto)
  $xml.Save($answerFile)
  Write-Host "NSGO_PROVISION answer file written with AutoLogon for $runnerUser"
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
  Write-AnswerFile (Set-RunnerUser)

  Remove-Item -Recurse -Force -Path $state
  $sysprep = (Get-Command GCESysprep).Source
  & $sysprep -ans_file $answerFile -no_shutdown
  if ($LASTEXITCODE -ne 0) { throw "GCESysprep exited with $LASTEXITCODE" }
  Remove-Item -Force -Path $answerFile
  Write-Host 'NSGO_PROVISION_OK'
  Stop-Computer -Force
} catch {
  # The answer file holds the autologon password; a failed build must not leave it behind for a retry to image.
  Remove-Item -Force -Path $answerFile -ErrorAction SilentlyContinue
  Write-Host "NSGO_PROVISION_FAILED: $_"
  exit 1
}
