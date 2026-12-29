# Updater

A PowerShell CLI for checking and installing Windows software updates and
upgrading installed applications with Windows Package Manager (`winget`).

## Requirements

- Windows 10 or 11, with Windows PowerShell 5.1 or PowerShell 7.
- `winget` (provided by [App Installer](https://learn.microsoft.com/windows/package-manager/winget/))
  for application updates.
- An administrator terminal to install Windows updates. Checking for updates
  does not require administrator privileges. The Store app-management scan
  requested when installing application updates requires an administrator
  terminal; a non-elevated `install -Scope Apps` skips that scan. Individual
  application installers may also request elevation.
- An internet connection and working Windows Update and winget sources.

## Usage

From the repository directory, run:

```powershell
# Preview available updates (the default).
.\Update-PC.ps1

# Install Windows updates and upgrade applications.
.\Update-PC.ps1 install

# Limit either action to Windows or applications.
.\Update-PC.ps1 check -Scope Windows
.\Update-PC.ps1 install -Scope Apps
.\Update-PC.ps1 install -Scope Wsl
```

If script execution is blocked, follow your organization's PowerShell execution
policy or run `powershell.exe -ExecutionPolicy Bypass -File .\Update-PC.ps1`
from a trusted copy of this repository.

Windows updates are searched using the machine's configured Windows Update
service and policies. The CLI installs available, non-hidden software updates;
drivers and hidden updates are excluded. It accepts update license agreements
when installing, and skips updates marked as requiring user input. Some updates
may only become available after another update or restart, so check again
afterwards.

Application checks and upgrades use the current user's configured winget
sources. The CLI accepts winget source agreements even when checking, and
package agreements when installing. It upgrades only packages eligible for
`winget upgrade --all`: pinned packages and packages with unknown versions are
not included by default. Some applications may not be managed by winget.

For `All` and `Apps` installs, the CLI also updates installed .NET workloads,
the Aspire CLI, global npm packages, and GitHub CLI extensions when their
respective tools are on `PATH`. It skips .NET workloads if no SDK is
installed. Workload updates use the SDK and NuGet configuration selected from
the current directory; npm uses the current global prefix and can update
packages to new major versions or downgrade versions newer than the `latest`
tag. These commands may require
additional permissions. The `check` action does not preview these updates.

Aspire installed as a .NET global tool in its default location is updated with
`dotnet tool update --global Aspire.Cli`. Other installations use
`aspire update --self`; package-managed installations may print instructions
instead of updating themselves. Global npm installations are also covered by
the npm update step. Custom-path or local .NET tool installations may need
their own package-manager update.

On install runs, the CLI also checks WSL distributions for Debian-family
operating systems. For each Debian-based distribution, it runs `apt update`
and `apt upgrade -y`, updates global npm packages when Node.js/npm are
installed, updates .NET workloads, updates the Aspire CLI or its .NET global
tool, and upgrades GitHub CLI extensions with `gh extension upgrade --all`.
These commands run without interactive prompts. The `Wsl` scope limits the run
to WSL distributions, while `All` and `Apps` include WSL updates. The `check`
action detects Debian-based distributions but does not preview package or tool
versions. Ubuntu distributions are included. If a distribution cannot be
started or identified, the CLI reports the detection failure and continues
checking the others.

When installing application updates, the CLI also requests an app-management
update scan intended to trigger Microsoft Store app updates. This is a
best-effort request, not confirmation that updates were found or installed.
The Windows management interface is documented for Pro, Enterprise, Education,
and IoT Enterprise editions and may be unavailable due to Windows configuration
or permissions. If the scan request fails, the command reports an error after
attempting the other update steps; use Microsoft Store to check for updates
instead.
The `check` action does not scan or preview Store app updates. See
[Microsoft's app-management documentation](https://learn.microsoft.com/windows/client-management/mdm/enterprisemodernappmanagement-csp).

The CLI never requests a restart. It reports whether Windows Update reports a
restart is required; restart manually when convenient and run the check again.
Individual third-party installers are outside the CLI's control and may have
their own restart behavior. A failed step does not prevent independent update
steps or the pending-reboot check from running; failures are summarized and
return a nonzero exit code. Updates already installed are not rolled back.

## Tests

The test suite requires Pester 6.3.0. Run it on Windows with either supported
PowerShell edition:

```powershell
Import-Module Pester -RequiredVersion 6.3.0
Invoke-Pester -Path .\tests\Update-PC.Tests.ps1 -CI
```

GitHub Actions runs the suite with Windows PowerShell 5.1 and PowerShell 7.
