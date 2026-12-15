<#
.SYNOPSIS
    Updates the Adobe applications that Creative Cloud installed, with Adobe Remote Update Manager.

.DESCRIPTION
    Runs RemoteUpdateManager.exe with no arguments: it downloads and installs the available
    updates. Run as administrator or SYSTEM. Exit code: the Remote Update Manager exit code,
    or 2 when Remote Update Manager is not installed.
#>
# Get Remote Update Manager from the Adobe Admin Console (sign-in required):
#   https://adminconsole.adobe.com  >  Packages  >  Tools  >  Remote Update Manager
# A package from the Admin Console with Remote Update Manager enabled also installs it.
# Adobe documentation:
#   https://helpx.adobe.com/enterprise/using/using-remote-update-manager.html
$rum = "${env:ProgramFiles(x86)}\Common Files\Adobe\OOBE_Enterprise\RemoteUpdateManager\RemoteUpdateManager.exe"
if (-not (Test-Path -LiteralPath $rum)) { Write-Warning "Not found: $rum"; exit 2 }
& $rum
exit $LASTEXITCODE
