[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('check', 'install')]
    [string]$Action = 'check',

    [ValidateSet('All', 'Windows', 'Apps', 'Wsl')]
    [string]$Scope = 'All'
)

function Test-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Format-HResult {
    param([int]$Value)

    $unsignedValue = [BitConverter]::ToUInt32([BitConverter]::GetBytes($Value), 0)
    return ('0x{0:X8} ({1})' -f $unsignedValue, $Value)
}

function Add-UpdateFailure {
    param(
        [System.Collections.Generic.List[string]]$Failures,
        [string]$Name,
        [System.Management.Automation.ErrorRecord]$ErrorRecord
    )

    $failure = "$Name`: $($ErrorRecord.Exception.Message)"
    [void]$Failures.Add($failure)
    Write-Warning $failure
}

function Invoke-UpdateStep {
    param(
        [string]$Name,
        [scriptblock]$Step,
        [System.Collections.Generic.List[string]]$Failures
    )

    try {
        & $Step
    }
    catch {
        Add-UpdateFailure -Failures $Failures -Name $Name -ErrorRecord $_
    }
}

function Get-UpdateResultFailureDetails {
    param(
        $Result,
        $Updates,
        [string]$Operation
    )

    $details = [System.Collections.Generic.List[string]]::new()
    $i = -1
    foreach ($update in $Updates) {
        $i++
        try {
            $updateResult = $Result.GetUpdateResult($i)
            if ($updateResult.ResultCode -ne 2) {
                [void]$details.Add("$($update.Title) (result code $($updateResult.ResultCode), HRESULT $(Format-HResult $updateResult.HResult))")
            }
        }
        catch {
            [void]$details.Add("Update $($i + 1) result unavailable: $($_.Exception.Message)")
        }
    }

    if ($details.Count -gt 0) {
        return " $Operation update results: $($details -join '; ')."
    }
    return ''
}

function Invoke-WindowsUpdates {
    param([bool]$Install)

    Write-Host 'Checking for Windows software updates...'
    $session = New-Object -ComObject Microsoft.Update.Session
    $searcher = $session.CreateUpdateSearcher()
    $search = $searcher.Search("IsInstalled=0 and IsHidden=0 and Type='Software'")
    if ($search.ResultCode -ne 2) {
        throw "Windows Update search did not succeed (result code $($search.ResultCode))."
    }

    $updates = New-Object -ComObject Microsoft.Update.UpdateColl
    foreach ($update in $search.Updates) {
        if ($Install -and $update.InstallationBehavior.CanRequestUserInput) {
            Write-Warning "Skipping update that requires user input: $($update.Title)"
            continue
        }
        Write-Host "  $($update.Title)"
        [void]$updates.Add($update)
    }
    if ($updates.Count -eq 0) {
        Write-Host 'No eligible Windows software updates found.'
        return
    }
    if (-not $Install) {
        return
    }

    foreach ($update in $updates) {
        if (-not $update.EulaAccepted) {
            $update.AcceptEula()
        }
    }

    Write-Host 'Downloading Windows updates...'
    $downloader = $session.CreateUpdateDownloader()
    $downloader.Updates = $updates
    $download = $downloader.Download()
    if ($download.ResultCode -ne 2) {
        $details = Get-UpdateResultFailureDetails -Result $download -Updates $updates -Operation 'Download'
        throw "Windows Update download did not succeed (result code $($download.ResultCode), HRESULT $(Format-HResult $download.HResult)).$details"
    }

    Write-Host 'Installing Windows updates...'
    $installer = $session.CreateUpdateInstaller()
    $installer.Updates = $updates
    $result = $installer.Install()
    if ($result.ResultCode -ne 2) {
        $details = Get-UpdateResultFailureDetails -Result $result -Updates $updates -Operation 'Installation'
        throw "Windows Update installation did not succeed (result code $($result.ResultCode), HRESULT $(Format-HResult $result.HResult)). Some updates may already be installed.$details"
    }
    Write-Host 'Windows updates installed.'
    if ($result.RebootRequired) {
        Write-Host 'Windows Update reports that a restart is required.'
    }
}

function Invoke-AppUpdates {
    param([bool]$Install)

    $arguments = @('upgrade', '--accept-source-agreements', '--disable-interactivity')
    if ($Install) {
        $arguments += @('--all', '--accept-package-agreements')
        Write-Host 'Upgrading applications with winget...'
    }
    else {
        Write-Host 'Checking for application updates with winget...'
    }
    & winget @arguments
    if ($LASTEXITCODE -ne 0) {
        throw "winget failed with exit code $(Format-HResult $LASTEXITCODE)."
    }
}

function Invoke-ToolCommand {
    param(
        [string]$Name,
        [string[]]$Arguments
    )

    & $Name @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "$Name failed with exit code $(Format-HResult $LASTEXITCODE)."
    }
}

function Invoke-DeveloperToolUpdates {
    param([System.Collections.Generic.List[string]]$Failures)

    $ownsFailures = $null -eq $Failures
    if ($ownsFailures) {
        $Failures = [System.Collections.Generic.List[string]]::new()
    }

    $dotnet = Get-Command dotnet -ErrorAction SilentlyContinue
    $hasSdk = $false
    if ($dotnet) {
        $sdks = @(Invoke-UpdateStep -Name '.NET SDK detection' -Failures $Failures -Step {
            Invoke-ToolCommand -Name 'dotnet' -Arguments @('--list-sdks')
        })
        $hasSdk = @($sdks | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }).Count -gt 0
        if ($hasSdk) {
            Write-Host 'Updating installed .NET workloads...'
            Invoke-UpdateStep -Name '.NET workload update' -Failures $Failures -Step {
                Invoke-ToolCommand -Name 'dotnet' -Arguments @('workload', 'update')
            }
        }
        else {
            Write-Host 'No .NET SDK found; skipping workload updates.'
        }
    }
    else {
        Write-Host '.NET not found; skipping workload updates.'
    }

    $aspire = Get-Command aspire -ErrorAction SilentlyContinue
    if ($aspire) {
        Write-Host 'Updating the Aspire CLI...'
        $globalAspire = Join-Path $env:USERPROFILE '.dotnet\tools\aspire.exe'
        Invoke-UpdateStep -Name 'Aspire CLI update' -Failures $Failures -Step {
            if ($aspire.Source -eq $globalAspire) {
                if (-not $hasSdk) {
                    throw 'Updating the Aspire .NET global tool requires an installed .NET SDK.'
                }
                Invoke-ToolCommand -Name 'dotnet' -Arguments @('tool', 'update', '--global', 'Aspire.Cli')
            }
            else {
                Invoke-ToolCommand -Name 'aspire' -Arguments @('update', '--self', '--yes', '--non-interactive')
            }
        }
    }
    else {
        Write-Host 'Aspire CLI not found; skipping its update.'
    }

    if (Get-Command npm.cmd -ErrorAction SilentlyContinue) {
        Write-Host 'Updating global npm packages...'
        Invoke-UpdateStep -Name 'Global npm update' -Failures $Failures -Step {
            Invoke-ToolCommand -Name 'npm.cmd' -Arguments @('update', '--global')
        }
    }
    else {
        Write-Host 'npm not found; skipping global npm package updates.'
    }

    $gh = Get-Command gh -ErrorAction SilentlyContinue
    if ($gh) {
        Write-Host 'Updating GitHub CLI extensions...'
        Invoke-UpdateStep -Name 'GitHub CLI extension update' -Failures $Failures -Step {
            Invoke-ToolCommand -Name 'gh' -Arguments @('extension', 'upgrade', '--all')
        }
    }
    else {
        Write-Host 'GitHub CLI not found; skipping extension updates.'
    }

    if ($ownsFailures -and $Failures.Count -gt 0) {
        throw "Developer-tool updates failed: $($Failures -join '; ')"
    }
}

function Invoke-WslCommand {
    param(
        [string]$Distribution,
        [string]$Command
    )

    $output = & wsl.exe --distribution $Distribution --exec /bin/bash -lc $Command.Replace("`r`n", "`n")
    if ($LASTEXITCODE -ne 0) {
        throw "WSL command failed in '$Distribution' with exit code $(Format-HResult $LASTEXITCODE)."
    }
    return $output
}

function Get-WslDistributions {
    if (-not (Get-Command wsl.exe -ErrorAction SilentlyContinue)) {
        return @()
    }

    $previousEncoding = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = [System.Text.Encoding]::Unicode
        $output = & wsl.exe --list --quiet
        if ($LASTEXITCODE -ne 0) {
            throw "WSL distribution discovery failed with exit code $(Format-HResult $LASTEXITCODE)."
        }
    }
    finally {
        [Console]::OutputEncoding = $previousEncoding
    }

    return @($output | ForEach-Object {
        ([string]$_).Trim()
    } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
}

function Test-DebianWslDistribution {
    param([string]$Distribution)

    $script = @'
if [ -r /etc/os-release ]; then
  . /etc/os-release
  case " $ID_LIKE " in
    *" debian "*|*" ubuntu "*) printf 'debian\n'; exit 0 ;;
  esac
  case "$ID" in
    debian|ubuntu|linuxmint|pop|raspbian|kali) printf 'debian\n'; exit 0 ;;
  esac
fi
printf 'other\n'
'@

    $output = @(Invoke-WslCommand -Distribution $Distribution -Command $script)
    if ($output.Count -eq 0 -or $output[-1] -notin @('debian', 'other')) {
        throw "Unexpected OS detection output from WSL distribution '$Distribution'."
    }
    return $output[-1] -eq 'debian'
}

function Invoke-DebianWslUpdates {
    param(
        [string]$Distribution,
        [System.Collections.Generic.List[string]]$Failures
    )

    $ownsFailures = $null -eq $Failures
    if ($ownsFailures) {
        $Failures = [System.Collections.Generic.List[string]]::new()
    }

    Write-Host "Updating Debian-based WSL distribution '$Distribution'..."

    Invoke-UpdateStep -Name "WSL apt update ($Distribution)" -Failures $Failures -Step {
        Invoke-WslCommand -Distribution $Distribution -Command 'sudo -n apt update'
    }
    Invoke-UpdateStep -Name "WSL apt upgrade ($Distribution)" -Failures $Failures -Step {
        Invoke-WslCommand -Distribution $Distribution -Command 'sudo -n env DEBIAN_FRONTEND=noninteractive apt upgrade -y'
    }
    Invoke-UpdateStep -Name "WSL global npm update ($Distribution)" -Failures $Failures -Step {
        Invoke-WslCommand -Distribution $Distribution -Command 'if command -v node >/dev/null 2>&1 && command -v npm >/dev/null 2>&1; then npm update -g; fi'
    }
    Invoke-UpdateStep -Name "WSL .NET workload update ($Distribution)" -Failures $Failures -Step {
        Invoke-WslCommand -Distribution $Distribution -Command 'if command -v dotnet >/dev/null 2>&1 && dotnet --list-sdks 2>/dev/null | grep -q .; then dotnet workload update; fi'
    }
    Invoke-UpdateStep -Name "WSL Aspire CLI update ($Distribution)" -Failures $Failures -Step {
        Invoke-WslCommand -Distribution $Distribution -Command 'if command -v aspire >/dev/null 2>&1; then aspire update --self --yes --non-interactive; elif command -v dotnet >/dev/null 2>&1 && dotnet tool list --global 2>/dev/null | grep -qi "Aspire.Cli"; then dotnet tool update --global Aspire.Cli; fi'
    }
    Invoke-UpdateStep -Name "WSL GitHub CLI extension update ($Distribution)" -Failures $Failures -Step {
        Invoke-WslCommand -Distribution $Distribution -Command 'if command -v gh >/dev/null 2>&1; then gh extension upgrade --all; fi'
    }

    if ($ownsFailures -and $Failures.Count -gt 0) {
        throw "WSL updates failed: $($Failures -join '; ')"
    }
}

function Invoke-WslUpdates {
    param(
        [bool]$Install,
        [System.Collections.Generic.List[string]]$Failures
    )

    $ownsFailures = $null -eq $Failures
    if ($ownsFailures) {
        $Failures = [System.Collections.Generic.List[string]]::new()
    }

    try {
        $distributions = @(Get-WslDistributions)
    }
    catch {
        Add-UpdateFailure -Failures $Failures -Name 'WSL discovery' -ErrorRecord $_
        if ($ownsFailures -and $Failures.Count -gt 0) {
            throw "WSL updates failed: $($Failures -join '; ')"
        }
        return
    }

    if ($distributions.Count -eq 0) {
        Write-Host 'No WSL distributions found.'
        return
    }

    $foundDebian = $false
    $detectionFailed = $false
    foreach ($distribution in $distributions) {
        try {
            $isDebian = Test-DebianWslDistribution -Distribution $distribution
        }
        catch {
            $detectionFailed = $true
            Add-UpdateFailure -Failures $Failures -Name "WSL OS detection ($distribution)" -ErrorRecord $_
            continue
        }
        if ($isDebian) {
            $foundDebian = $true
            if ($Install) {
                Invoke-DebianWslUpdates -Distribution $distribution -Failures $Failures
            }
            else {
                Write-Host "Debian-based WSL distribution '$distribution' would be updated."
            }
        }
    }
    if (-not $foundDebian -and -not $detectionFailed) {
        Write-Host 'No Debian-based WSL distributions found.'
    }

    if ($ownsFailures -and $Failures.Count -gt 0) {
        throw "WSL updates failed: $($Failures -join '; ')"
    }
}

function Invoke-StoreUpdateScan {
    Write-Host 'Requesting a Microsoft Store app-management update scan...'
    try {
        $instances = @(Get-CimInstance -Namespace 'root\cimv2\mdm\dmmap' `
            -ClassName 'MDM_EnterpriseModernAppManagement_AppManagement01' -ErrorAction Stop)
        if ($instances.Count -eq 0) {
            throw 'Microsoft Store app-management scan is unavailable. Use Microsoft Store to check for updates.'
        }

        foreach ($instance in $instances) {
            $result = Invoke-CimMethod -InputObject $instance -MethodName UpdateScanMethod -ErrorAction Stop
            if ($null -eq $result.ReturnValue -or $result.ReturnValue -ne 0) {
                throw "Microsoft Store app-management scan request failed (return value $($result.ReturnValue))."
            }
        }
    }
    catch [Microsoft.Management.Infrastructure.CimException] {
        throw "Microsoft Store app-management scan failed: $($_.Exception.Message) Run in an administrator terminal or use Microsoft Store to check for updates."
    }
    Write-Host 'App-management scan requested. This does not confirm that Store updates completed.'
}

function Main {
    if ($env:OS -ne 'Windows_NT') {
        throw 'This script requires Windows.'
    }
    if ($Scope -in @('All', 'Apps') -and -not (Get-Command winget -ErrorAction SilentlyContinue)) {
        throw 'winget was not found. Install App Installer or use -Scope Windows.'
    }
    if ($Action -eq 'install' -and $Scope -notin @('Apps', 'Wsl') -and -not (Test-Administrator)) {
        throw 'Installing Windows updates requires an administrator PowerShell terminal.'
    }

    $failures = [System.Collections.Generic.List[string]]::new()
    try {
        if ($Scope -notin @('Apps', 'Wsl')) {
            Invoke-UpdateStep -Name 'Windows Update' -Failures $failures -Step {
                Invoke-WindowsUpdates -Install ($Action -eq 'install')
            }
        }

        if ($Scope -in @('All', 'Apps')) {
            Invoke-UpdateStep -Name 'Application updates' -Failures $failures -Step {
                Invoke-AppUpdates -Install ($Action -eq 'install')
            }
            if ($Action -eq 'install') {
                Invoke-DeveloperToolUpdates -Failures $failures
                if ($Scope -eq 'Apps' -and -not (Test-Administrator)) {
                    Write-Warning 'Skipping the administrator-only Microsoft Store scan; run the install from an administrator terminal or check for Store updates manually.'
                }
                else {
                    Invoke-UpdateStep -Name 'Microsoft Store scan' -Failures $failures -Step {
                        Invoke-StoreUpdateScan
                    }
                }
            }
            else {
                Write-Host 'Microsoft Store app updates are not included in this preview.'
                Write-Host 'Developer-tool updates are not included in this preview.'
            }
        }

        if ($Scope -in @('All', 'Apps', 'Wsl')) {
            Invoke-UpdateStep -Name 'WSL updates' -Failures $failures -Step {
                Invoke-WslUpdates -Install ($Action -eq 'install') -Failures $failures
            }
        }
    }
    finally {
        Invoke-UpdateStep -Name 'Pending-reboot check' -Failures $failures -Step {
            $systemInfo = New-Object -ComObject Microsoft.Update.SystemInfo
            if ($systemInfo.RebootRequired) {
                Write-Host 'Windows Update reports that a restart is required. Restart manually when convenient.'
            }
            else {
                Write-Host 'Windows Update does not report a pending restart.'
            }
        }
    }

    if ($failures.Count -gt 0) {
        throw "Update run completed with failures: $($failures -join '; ')"
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    try {
        $ErrorActionPreference = 'Stop'
        Main
    }
    catch {
        Write-Error -ErrorRecord $_ -ErrorAction Continue
        exit 1
    }
}
