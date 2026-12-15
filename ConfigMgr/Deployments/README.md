# Deployments

Bulk scripts for application deployments and content. They need the ConfigMgr console. The `remove-*`, `switch-*` and `set-*` scripts change a site. Run them on a lab site first.

## Contents

| File | Purpose |
|------|---------|
| `deploy-allapps.ps1` | Creates a Required Install deployment for every application on a target collection. Lab and first-pass helper. It has no guard against a broad collection, so point it at a small test collection. |
| `deploy-undeployedapps.ps1` | Creates a Required Install deployment only for applications that have no deployment anywhere. Safe to run again. |
| `distribute-allcontent.ps1` | Distributes the content of every application to a distribution point group. Optional `-NamePattern` filter. "Already targeted" is not an error. |
| `remove-allapps.ps1` | Removes every application in the site. Refuses to run while any application still has a deployment. |
| `remove-alldeployments.ps1` | Removes every application deployment in the site, on all collections. Destructive. For lab resets. |
| `remove-appdeployments.ps1` | Removes all deployments of one application, after a review and a confirmation. |
| `remove-deploymentsbypattern.ps1` | Removes every deployment of pattern-matched applications on one collection. Creates nothing new. |
| `set-availabledeployment.ps1` | Switches pattern-matched applications from any existing deployment to an Available deployment on a collection. |
| `switch-deploymentstouninstall.ps1` | For every application in the site, removes any existing deployment on a collection and creates a Required Uninstall deployment there. `-KeepInstalledPattern` skips applications such as system dependencies and runtimes. |
