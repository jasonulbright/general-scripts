# Client

Scripts that run for one ConfigMgr client.

## Contents

| Entry | Purpose |
|------|---------|
| [`client-check/`](client-check/) | Self-service diagnostic that writes an HTML client health report. |
| `Set-MECMManagementPoint.ps1` | Forces ConfigMgr clients to use one management point. It cleans the cached management point references in the registry, WMI and the client data stores, then restarts `CCMExec`. Supports a batch run over PowerShell remoting. |
