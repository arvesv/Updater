BeforeAll {
    . "$PSScriptRoot\..\Update-PC.ps1"
}

Describe 'Windows updates' {
    BeforeEach {
        $script:update = [pscustomobject]@{
            Title = 'Test update'
            EulaAccepted = $false
        }
        $script:update | Add-Member ScriptMethod AcceptEula { $this.EulaAccepted = $true }
        $script:searchResult = [pscustomobject]@{ ResultCode = 2; Updates = @($script:update) }
        $script:searcher = [pscustomobject]@{ Result = $script:searchResult }
        $script:searcher | Add-Member ScriptMethod Search { param($criteria) $this.Result }
        $script:downloader = [pscustomobject]@{
            Updates = $null
            Result = [pscustomobject]@{ ResultCode = 2; HResult = 0 }
            Called = $false
        }
        $script:downloader | Add-Member ScriptMethod Download { $this.Called = $true; $this.Result }
        $script:installer = [pscustomobject]@{
            Updates = $null
            Result = [pscustomobject]@{ ResultCode = 2; HResult = 0; RebootRequired = $false }
            Called = $false
        }
        $script:installer | Add-Member ScriptMethod Install { $this.Called = $true; $this.Result }
        $script:session = [pscustomobject]@{
            Searcher = $script:searcher
            Downloader = $script:downloader
            Installer = $script:installer
        }
        $script:session | Add-Member ScriptMethod CreateUpdateSearcher { $this.Searcher }
        $script:session | Add-Member ScriptMethod CreateUpdateDownloader { $this.Downloader }
        $script:session | Add-Member ScriptMethod CreateUpdateInstaller { $this.Installer }
        Mock New-Object {
            switch ($ComObject) {
                'Microsoft.Update.Session' { return $script:session }
                'Microsoft.Update.UpdateColl' { return ,([System.Collections.ArrayList]::new()) }
                default { throw "Unexpected COM object: $ComObject" }
            }
        } -ParameterFilter { $ComObject }
    }

    It 'checks without accepting licenses or installing' {
        Invoke-WindowsUpdates -Install $false
        $script:update.EulaAccepted | Should -BeFalse
        $script:downloader.Called | Should -BeFalse
        $script:installer.Called | Should -BeFalse
    }

    It 'accepts the license, downloads and installs when requested' {
        Invoke-WindowsUpdates -Install $true
        $script:update.EulaAccepted | Should -BeTrue
        $script:downloader.Called | Should -BeTrue
        $script:installer.Called | Should -BeTrue
        $script:installer.Updates.Count | Should -Be 1
    }

    It 'stops before installation when a download partially fails' {
        $script:downloader.Result.ResultCode = 3
        { Invoke-WindowsUpdates -Install $true } | Should -Throw '*download did not succeed*'
        $script:installer.Called | Should -BeFalse
    }

    It 'reports an installation failure' {
        $script:installer.Result.ResultCode = 4
        { Invoke-WindowsUpdates -Install $true } | Should -Throw '*installation did not succeed*'
    }

    It 'does not download when no updates are available' {
        $script:searchResult.Updates = @()
        Invoke-WindowsUpdates -Install $true
        $script:downloader.Called | Should -BeFalse
    }

    It 'reports an incomplete search' {
        $script:searchResult.ResultCode = 3
        { Invoke-WindowsUpdates -Install $false } | Should -Throw '*search did not succeed*'
        $script:downloader.Called | Should -BeFalse
    }
}

Describe 'Application updates' {
    BeforeEach {
        Mock winget { $global:LASTEXITCODE = 0 }
    }

    It 'only lists upgrades when checking' {
        Invoke-AppUpdates -Install $false
        Should -Invoke winget -Times 1 -ParameterFilter {
            $args -contains 'upgrade' -and $args -notcontains '--all'
        }
    }

    It 'upgrades all eligible packages without allowing a reboot' {
        Invoke-AppUpdates -Install $true
        Should -Invoke winget -Times 1 -ParameterFilter {
            $args -contains '--all' -and
            $args -contains '--accept-package-agreements' -and
            $args -notcontains '--allow-reboot'
        }
    }

    It 'reports winget failures' {
        Mock winget { $global:LASTEXITCODE = 1 }
        { Invoke-AppUpdates -Install $true } | Should -Throw '*winget failed with exit code 1*'
    }
}

Describe 'Microsoft Store update scan' {
    BeforeEach {
        Mock Get-CimInstance {
            [Microsoft.Management.Infrastructure.CimInstance]::new(
                'MDM_EnterpriseModernAppManagement_AppManagement01', 'root\cimv2\mdm\dmmap')
        }
        Mock Invoke-CimMethod { [pscustomobject]@{ ReturnValue = 0 } }
    }

    It 'requests a scan through the app-management provider' {
        Invoke-StoreUpdateScan
        Should -Invoke Get-CimInstance -Times 1 -ParameterFilter {
            $Namespace -eq 'root\cimv2\mdm\dmmap' -and
            $ClassName -eq 'MDM_EnterpriseModernAppManagement_AppManagement01'
        }
        Should -Invoke Invoke-CimMethod -Times 1 -ParameterFilter { $MethodName -eq 'UpdateScanMethod' }
    }

    It 'fails when the app-management provider has no instances' {
        Mock Get-CimInstance {}
        { Invoke-StoreUpdateScan } | Should -Throw '*scan is unavailable*'
        Should -Invoke Invoke-CimMethod -Times 0
    }

    It 'reports a failed scan request' {
        Mock Invoke-CimMethod { [pscustomobject]@{ ReturnValue = 5 } }
        { Invoke-StoreUpdateScan } | Should -Throw '*return value 5*'
    }

    It 'reports provider errors with guidance' {
        Mock Get-CimInstance { throw [Microsoft.Management.Infrastructure.CimException]::new('Access denied') }
        { Invoke-StoreUpdateScan } | Should -Throw '*Access denied*administrator terminal*'
        Should -Invoke Invoke-CimMethod -Times 0
    }
}

Describe 'CLI preflight' {
    BeforeEach {
        Mock Test-Administrator { $false }
        Mock Get-Command { [pscustomobject]@{ Name = 'winget' } } -ParameterFilter { $Name -eq 'winget' }
        Mock Invoke-WindowsUpdates {}
        Mock Invoke-AppUpdates {}
        Mock Invoke-StoreUpdateScan {}
        Mock New-Object { [pscustomobject]@{ RebootRequired = $true } } -ParameterFilter {
            $ComObject -eq 'Microsoft.Update.SystemInfo'
        }
    }

    It 'fails before changing anything when Windows installation is not elevated' {
        { & { $Action = 'install'; $Scope = 'All'; Main } } | Should -Throw '*administrator*'
        Should -Invoke Invoke-WindowsUpdates -Times 0
        Should -Invoke Invoke-AppUpdates -Times 0
    }

    It 'does not block application installs at the Windows update preflight' {
        & { $Action = 'install'; $Scope = 'Apps'; Main }
        Should -Invoke Invoke-WindowsUpdates -Times 0
        Should -Invoke Invoke-AppUpdates -Times 1 -ParameterFilter { $Install }
        Should -Invoke Invoke-StoreUpdateScan -Times 1
        Should -Invoke Test-Administrator -Times 0
    }

    It 'does not request a Store scan when checking' {
        & { $Action = 'check'; $Scope = 'Apps'; Main }
        Should -Invoke Invoke-AppUpdates -Times 1 -ParameterFilter { -not $Install }
        Should -Invoke Invoke-StoreUpdateScan -Times 0
    }

    It 'does not request a Store scan for Windows-only installs' {
        Mock Test-Administrator { $true }
        & { $Action = 'install'; $Scope = 'Windows'; Main }
        Should -Invoke Invoke-StoreUpdateScan -Times 0
    }
}
