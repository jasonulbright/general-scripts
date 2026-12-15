# General Scripts

A collection of PowerShell utility scripts in five folders.

## Repository layout

Each folder has a `README.md` that lists its subfolders and files and says what each one is for.

| Entry | Purpose |
|---|---|
| [ConfigMgr/](ConfigMgr/) | Configuration Manager: applications, baselines, collections, deployments, OSD, client tools. |
| [Windows/](Windows/) | Check and repair scripts for Windows, driver store and registry tools. |
| [Software/](Software/) | Update, uninstall and repair installed applications, and read installer metadata. |
| [Dev/](Dev/) | PowerShell, WPF and .NET developer tools. |
| [Tools/](Tools/) | Elevated launcher, file, Hyper-V, Office and Teams tools. |
| [CHANGELOG.md](CHANGELOG.md) | History of the changes, newest first. |
| [LICENSE](LICENSE) | MIT license. |
| [.coderabbit.yaml](.coderabbit.yaml) | Settings for the CodeRabbit pull request review. |
| [.github/](.github/) | `FUNDING.yml` (the GitHub Sponsors button). It has no `README.md` on purpose: GitHub would show that file in place of this one. |

## Prerequisites

| Requirement | Details |
|---|---|
| **PowerShell** | 5.1+ |
| **ConfigMgr scripts** | ConfigurationManager module (ConfigMgr console installed) where noted |
| **Tools/Office/Sign-ExcelMacros** | Microsoft Office Subject Interface Packages (SIP) registered for the PowerShell bitness |
| **Tools/Teams/New-TeamsChatRoom** | Auto-installs Microsoft.Graph.* + MicrosoftTeams (or preinstall + `-SkipModuleInstall`); delegated `User.Read` / `Chat.Create` / `Team.Create`; optional RSAT ActiveDirectory |

## License

MIT
