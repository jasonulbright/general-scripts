# PSFuse tests

| File | Purpose |
|---|---|
| `Test-Fuse.ps1` | Runs each pipeline on the stock engine and through `Invoke-Fused`, and compares the outputs as case-sensitive text. It includes regression cases for the defects that the experiment found. |

```powershell
pwsh -NoProfile -File .\test\Test-Fuse.ps1
```

The last line gives the number of failures and the number of cases.
