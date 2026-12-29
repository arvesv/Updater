[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('check', 'install')]
    [string]$Action = 'check',

    [ValidateSet('All', 'Windows', 'Apps')]
    [string]$Scope = 'All'
)

function Test-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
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
        Write-Host "  $($update.Title)"
        [void]$updates.Add($update)
    }
    if ($updates.Count -eq 0) {
        Write-Host 'No Windows software updates found.'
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
        throw "Windows Update download did not succeed (result code $($download.ResultCode), HRESULT $($download.HResult))."
    }

    Write-Host 'Installing Windows updates...'
    $installer = $session.CreateUpdateInstaller()
    $installer.Updates = $updates
    $result = $installer.Install()
    if ($result.ResultCode -ne 2) {
        throw "Windows Update installation did not succeed (result code $($result.ResultCode), HRESULT $($result.HResult)). Some updates may already be installed."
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
        throw "winget failed with exit code $LASTEXITCODE."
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
    if ($Scope -ne 'Windows' -and -not (Get-Command winget -ErrorAction SilentlyContinue)) {
        throw 'winget was not found. Install App Installer or use -Scope Windows.'
    }
    if ($Action -eq 'install' -and $Scope -ne 'Apps' -and -not (Test-Administrator)) {
        throw 'Installing Windows updates requires an administrator PowerShell terminal.'
    }

    if ($Scope -ne 'Apps') {
        Invoke-WindowsUpdates -Install ($Action -eq 'install')
    }
    if ($Scope -ne 'Windows') {
        Invoke-AppUpdates -Install ($Action -eq 'install')
        if ($Action -eq 'install') {
            Invoke-StoreUpdateScan
        }
        else {
            Write-Host 'Microsoft Store app updates are not included in this preview.'
        }
    }

    $systemInfo = New-Object -ComObject Microsoft.Update.SystemInfo
    if ($systemInfo.RebootRequired) {
        Write-Host 'Windows Update reports that a restart is required. Restart manually when convenient.'
    }
    else {
        Write-Host 'Windows Update does not report a pending restart.'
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
