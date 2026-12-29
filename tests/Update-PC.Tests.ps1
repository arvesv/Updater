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
        $script:downloader.Result | Add-Member ScriptMethod GetUpdateResult {
            param($index)
            $this.UpdateResults[$index]
        }
        $script:downloader.Result | Add-Member NoteProperty UpdateResults @(
            [pscustomobject]@{ ResultCode = 2; HResult = 0 }
        )
        $script:downloader | Add-Member ScriptMethod Download { $this.Called = $true; $this.Result }
        $script:installer = [pscustomobject]@{
            Updates = $null
            Result = [pscustomobject]@{ ResultCode = 2; HResult = 0; RebootRequired = $false }
            Called = $false
        }
        $script:installer.Result | Add-Member ScriptMethod GetUpdateResult {
            param($index)
            $this.UpdateResults[$index]
        }
        $script:installer.Result | Add-Member NoteProperty UpdateResults @(
            [pscustomobject]@{ ResultCode = 2; HResult = 0 }
        )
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
        $script:downloader.Result.UpdateResults[0] = [pscustomobject]@{ ResultCode = 4; HResult = -2145124329 }
        { Invoke-WindowsUpdates -Install $true } | Should -Throw '*download did not succeed*Test update*0x80240017 (-2145124329)*'
        $script:installer.Called | Should -BeFalse
    }

    It 'reports an installation failure' {
        $script:installer.Result.ResultCode = 4
        $script:installer.Result.UpdateResults[0] = [pscustomobject]@{ ResultCode = 4; HResult = -2147467259 }
        { Invoke-WindowsUpdates -Install $true } |
            Should -Throw '*installation did not succeed*Test update*0x80004005 (-2147467259)*'
    }

    It 'does not download when no updates are available' {
        $script:searchResult.Updates = @()
        Invoke-WindowsUpdates -Install $true
        $script:downloader.Called | Should -BeFalse
    }

    It 'skips updates that require user input during install' {
        $script:update | Add-Member NoteProperty InstallationBehavior ([pscustomobject]@{ CanRequestUserInput = $true })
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
        { Invoke-AppUpdates -Install $true } | Should -Throw '*winget failed with exit code 0x00000001 (1)*'
    }
}

Describe 'Developer-tool updates' {
    BeforeEach {
        Mock Get-Command { [pscustomobject]@{ Source = 'C:\tools\dotnet.exe' } } -ParameterFilter { $Name -eq 'dotnet' }
        Mock Get-Command { [pscustomobject]@{ Source = 'C:\tools\aspire.exe' } } -ParameterFilter { $Name -eq 'aspire' }
        Mock Get-Command { [pscustomobject]@{ Source = 'C:\tools\npm.cmd' } } -ParameterFilter { $Name -eq 'npm.cmd' }
        Mock Get-Command { [pscustomobject]@{ Source = 'C:\tools\gh.exe' } } -ParameterFilter { $Name -eq 'gh' }
        Mock Invoke-ToolCommand {
            if ($Name -eq 'dotnet' -and $Arguments[0] -eq '--list-sdks') {
                '10.0.100 [C:\dotnet\sdk]'
            }
        }
    }

    It 'updates installed workloads, Aspire itself, global npm packages and GitHub CLI extensions' {
        Invoke-DeveloperToolUpdates
        Should -Invoke Invoke-ToolCommand -Times 1 -ParameterFilter {
            $Name -eq 'dotnet' -and ($Arguments -join ' ') -eq 'workload update'
        }
        Should -Invoke Invoke-ToolCommand -Times 1 -ParameterFilter {
            $Name -eq 'aspire' -and ($Arguments -join ' ') -eq 'update --self --yes --non-interactive'
        }
        Should -Invoke Invoke-ToolCommand -Times 1 -ParameterFilter {
            $Name -eq 'npm.cmd' -and ($Arguments -join ' ') -eq 'update --global'
        }
        Should -Invoke Invoke-ToolCommand -Times 1 -ParameterFilter {
            $Name -eq 'gh' -and ($Arguments -join ' ') -eq 'extension upgrade --all'
        }
    }

    It 'skips commands that are not installed' {
        Mock Get-Command {} -ParameterFilter { $Name -in @('dotnet', 'aspire', 'npm.cmd', 'gh') }
        Invoke-DeveloperToolUpdates
        Should -Invoke Invoke-ToolCommand -Times 0
    }

    It 'skips workload updates when dotnet has no SDK' {
        Mock Invoke-ToolCommand {}
        Invoke-DeveloperToolUpdates
        Should -Invoke Invoke-ToolCommand -Times 0 -ParameterFilter {
            $Name -eq 'dotnet' -and $Arguments[0] -eq 'workload'
        }
        Should -Invoke Invoke-ToolCommand -Times 1 -ParameterFilter { $Name -eq 'aspire' }
        Should -Invoke Invoke-ToolCommand -Times 1 -ParameterFilter { $Name -eq 'npm.cmd' }
    }

    It 'updates the default .NET global Aspire tool with dotnet' {
        Mock Get-Command {
            [pscustomobject]@{ Source = (Join-Path $env:USERPROFILE '.dotnet\tools\aspire.exe') }
        } -ParameterFilter { $Name -eq 'aspire' }
        Invoke-DeveloperToolUpdates
        Should -Invoke Invoke-ToolCommand -Times 1 -ParameterFilter {
            $Name -eq 'dotnet' -and ($Arguments -join ' ') -eq 'tool update --global Aspire.Cli'
        }
        Should -Invoke Invoke-ToolCommand -Times 0 -ParameterFilter { $Name -eq 'aspire' }
    }

    It 'reports when the .NET global Aspire tool cannot be updated without an SDK' {
        Mock Get-Command {
            [pscustomobject]@{ Source = (Join-Path $env:USERPROFILE '.dotnet\tools\aspire.exe') }
        } -ParameterFilter { $Name -eq 'aspire' }
        Mock Invoke-ToolCommand {}
        { Invoke-DeveloperToolUpdates } | Should -Throw '*requires an installed .NET SDK*'
        Should -Invoke Invoke-ToolCommand -Times 1 -ParameterFilter { $Name -eq 'npm.cmd' }
    }

    It 'reports a tool failure and continues with other independent tool updates' {
        Mock Invoke-ToolCommand {
            if ($Arguments[0] -eq '--list-sdks') { '10.0.100 [C:\dotnet\sdk]' }
            elseif ($Name -eq 'dotnet') { throw 'dotnet failed with exit code 1.' }
        }
        { Invoke-DeveloperToolUpdates } | Should -Throw '*dotnet failed with exit code 1*'
        Should -Invoke Invoke-ToolCommand -Times 1 -ParameterFilter { $Name -eq 'aspire' }
        Should -Invoke Invoke-ToolCommand -Times 1 -ParameterFilter { $Name -eq 'npm.cmd' }
        Should -Invoke Invoke-ToolCommand -Times 1 -ParameterFilter { $Name -eq 'gh' }
    }

    It 'reports a GitHub CLI extension failure and continues with other independent tool updates' {
        Mock Invoke-ToolCommand {
            if ($Name -eq 'dotnet' -and $Arguments[0] -eq '--list-sdks') {
                '10.0.100 [C:\dotnet\sdk]'
            }
            elseif ($Name -eq 'gh') {
                throw 'gh failed with exit code 1.'
            }
        }
        { Invoke-DeveloperToolUpdates } | Should -Throw '*gh failed with exit code 1*'
        Should -Invoke Invoke-ToolCommand -Times 1 -ParameterFilter { $Name -eq 'aspire' }
        Should -Invoke Invoke-ToolCommand -Times 1 -ParameterFilter { $Name -eq 'npm.cmd' }
    }

}

Describe 'Developer-tool command failures' {
    It 'reports nonzero exit codes from native commands' {
        Mock winget { $global:LASTEXITCODE = 5 }
        { Invoke-ToolCommand -Name 'winget' -Arguments @('upgrade') } |
            Should -Throw '*winget failed with exit code 0x00000005 (5)*'
    }
}

Describe 'WSL distribution discovery' {
    BeforeEach {
        Mock Get-Command { [pscustomobject]@{ Name = 'wsl.exe' } } -ParameterFilter { $Name -eq 'wsl.exe' }
        Mock wsl.exe {
            $global:LASTEXITCODE = 0
            if ([Console]::OutputEncoding.CodePage -eq [System.Text.Encoding]::Unicode.CodePage) {
                return @('Ubuntu-24.04', 'Ubuntu-26.04', "Ubuntu-$([char]0xE4)")
            }
            throw 'WSL output was not decoded as UTF-16.'
        }
    }

    It 'decodes distribution names as UTF-16 and restores the console encoding' {
        $encoding = [Console]::OutputEncoding
        $distributions = @(Get-WslDistributions)
        $distributions | Should -Be @('Ubuntu-24.04', 'Ubuntu-26.04', "Ubuntu-$([char]0xE4)")
        [Console]::OutputEncoding.CodePage | Should -Be $encoding.CodePage
    }

    It 'restores the console encoding when discovery fails' {
        Mock wsl.exe { $global:LASTEXITCODE = 1 }
        $encoding = [Console]::OutputEncoding
        { Get-WslDistributions } | Should -Throw '*WSL distribution discovery failed*'
        [Console]::OutputEncoding.CodePage | Should -Be $encoding.CodePage
    }
}

Describe 'WSL OS detection' {
    It 'recognizes Debian-family and other distributions' -TestCases @(
        @{ Result = 'debian'; Expected = $true }
        @{ Result = 'other'; Expected = $false }
    ) {
        param($Result, $Expected)
        Mock Invoke-WslCommand { $Result }
        Test-DebianWslDistribution -Distribution 'Ubuntu-24.04' | Should -Be $Expected
    }

    It 'reports failed or invalid detection instead of treating it as another OS' {
        Mock Invoke-WslCommand { throw 'WSL failed to start' }
        { Test-DebianWslDistribution -Distribution 'Ubuntu-24.04' } | Should -Throw '*WSL failed to start*'
        Mock Invoke-WslCommand { 'unexpected' }
        { Test-DebianWslDistribution -Distribution 'Ubuntu-24.04' } | Should -Throw '*Unexpected OS detection output*'
    }
}

Describe 'WSL command execution' {
    It 'converts Windows line endings before passing a script to bash' {
        Mock wsl.exe { $global:LASTEXITCODE = 0 }
        Invoke-WslCommand -Distribution 'Ubuntu' -Command "first`r`nsecond"
        Should -Invoke wsl.exe -Times 1 -ParameterFilter {
            $args[-1] -ceq "first`nsecond"
        }
    }
}

Describe 'WSL updates' {
    BeforeEach {
        Mock Get-WslDistributions { @('Debian', 'Ubuntu') }
        Mock Test-DebianWslDistribution { $Distribution -eq 'Debian' }
        Mock Invoke-WslCommand {}
    }

    It 'updates Debian distributions only' {
        Invoke-WslUpdates -Install $true
        Should -Invoke Invoke-WslCommand -Times 6 -ParameterFilter { $Distribution -eq 'Debian' }
        Should -Invoke Invoke-WslCommand -Times 0 -ParameterFilter { $Distribution -eq 'Ubuntu' }
    }

    It 'checks distributions without running updates' {
        Invoke-WslUpdates -Install $false
        Should -Invoke Invoke-WslCommand -Times 0
    }

    It 'reports discovery failures' {
        Mock Get-WslDistributions { throw 'WSL is unavailable.' }
        { Invoke-WslUpdates -Install $true } | Should -Throw '*WSL discovery*WSL is unavailable*'
        Should -Invoke Invoke-WslCommand -Times 0
    }

    It 'reports detection failures while continuing with other distributions' {
        Mock Test-DebianWslDistribution {
            if ($Distribution -eq 'Ubuntu') { throw 'WSL failed to start' }
            return $true
        }
        { Invoke-WslUpdates -Install $true } | Should -Throw '*WSL OS detection (Ubuntu)*WSL failed to start*'
        Should -Invoke Invoke-WslCommand -Times 6 -ParameterFilter { $Distribution -eq 'Debian' }
    }

    It 'runs apt, npm, dotnet, Aspire and gh updates in Debian WSL' {
        Invoke-DebianWslUpdates -Distribution 'Debian'
        Should -Invoke Invoke-WslCommand -Times 1 -ParameterFilter {
            $Command -eq 'sudo -n apt update'
        }
        Should -Invoke Invoke-WslCommand -Times 1 -ParameterFilter {
            $Command -like '*apt upgrade -y*'
        }
        Should -Invoke Invoke-WslCommand -Times 1 -ParameterFilter {
            $Command -like '*npm update -g*'
        }
        Should -Invoke Invoke-WslCommand -Times 1 -ParameterFilter {
            $Command -like '*dotnet workload update*'
        }
        Should -Invoke Invoke-WslCommand -Times 1 -ParameterFilter {
            $Command -like '*Aspire.Cli*'
        }
        Should -Invoke Invoke-WslCommand -Times 1 -ParameterFilter {
            $Command -like '*gh extension upgrade --all*'
        }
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
        Mock Invoke-DeveloperToolUpdates {}
        Mock Invoke-StoreUpdateScan {}
        Mock Invoke-WslUpdates {}
        Mock New-Object { [pscustomobject]@{ RebootRequired = $true } } -ParameterFilter {
            $ComObject -eq 'Microsoft.Update.SystemInfo'
        }
    }

    It 'fails before changing anything when Windows installation is not elevated' {
        { & { $Action = 'install'; $Scope = 'All'; Main } } | Should -Throw '*administrator*'
        Should -Invoke Invoke-WindowsUpdates -Times 0
        Should -Invoke Invoke-AppUpdates -Times 0
    }

    It 'allows non-elevated application installs and skips the Store scan' {
        & { $Action = 'install'; $Scope = 'Apps'; Main }
        Should -Invoke Invoke-WindowsUpdates -Times 0
        Should -Invoke Invoke-AppUpdates -Times 1 -ParameterFilter { $Install }
        Should -Invoke Invoke-DeveloperToolUpdates -Times 1
        Should -Invoke Invoke-StoreUpdateScan -Times 0
        Should -Invoke Invoke-WslUpdates -Times 1 -ParameterFilter { $Install }
        Should -Invoke Test-Administrator -Times 1
    }

    It 'supports a WSL-only install without elevation or winget' {
        Mock Get-Command {} -ParameterFilter { $Name -eq 'winget' }
        & { $Action = 'install'; $Scope = 'Wsl'; Main }
        Should -Invoke Invoke-WindowsUpdates -Times 0
        Should -Invoke Invoke-AppUpdates -Times 0
        Should -Invoke Invoke-DeveloperToolUpdates -Times 0
        Should -Invoke Invoke-WslUpdates -Times 1 -ParameterFilter { $Install }
        Should -Invoke Test-Administrator -Times 0
    }

    It 'does not request a Store scan when checking' {
        & { $Action = 'check'; $Scope = 'Apps'; Main }
        Should -Invoke Invoke-AppUpdates -Times 1 -ParameterFilter { -not $Install }
        Should -Invoke Invoke-DeveloperToolUpdates -Times 0
        Should -Invoke Invoke-StoreUpdateScan -Times 0
    }

    It 'does not request a Store scan for Windows-only installs' {
        Mock Test-Administrator { $true }
        & { $Action = 'install'; $Scope = 'Windows'; Main }
        Should -Invoke Invoke-DeveloperToolUpdates -Times 0
        Should -Invoke Invoke-StoreUpdateScan -Times 0
    }

    It 'continues independent steps and checks reboot status after a failure' {
        Mock Invoke-WindowsUpdates { throw 'Windows Update failed.' }
        { & { $Action = 'check'; $Scope = 'All'; Main } } | Should -Throw '*Windows Update: Windows Update failed.*'
        Should -Invoke Invoke-AppUpdates -Times 1
        Should -Invoke New-Object -Times 1 -ParameterFilter { $ComObject -eq 'Microsoft.Update.SystemInfo' }
    }

    It 'continues developer and Store updates after an application update failure' {
        Mock Test-Administrator { $true }
        Mock Invoke-AppUpdates { throw 'winget failed.' }
        { & { $Action = 'install'; $Scope = 'Apps'; Main } } | Should -Throw '*Application updates: winget failed.*'
        Should -Invoke Invoke-DeveloperToolUpdates -Times 1
        Should -Invoke Invoke-StoreUpdateScan -Times 1
        Should -Invoke New-Object -Times 1 -ParameterFilter { $ComObject -eq 'Microsoft.Update.SystemInfo' }
    }
}
