# dh-env

One-file local environment deployer: **MongoDB 6.0.3** and **Redis 7.4.8** as native Windows services, plus the **.NET 6 / 8 / 10 (x64) runtimes**.

![Platform](https://img.shields.io/badge/Platform-Windows%2010%2F11%20x64-blue)
![License](https://img.shields.io/badge/License-MIT-green.svg)

## Usage

```powershell
# inspect only (never changes anything)
.\deploy.ps1

# plan and install
.\deploy.ps1 -Action install -WhatIf
.\deploy.ps1 -Action install

# verify / remove
.\deploy.ps1 -Action verify
.\deploy.ps1 -Action uninstall -Only redis
.\deploy.ps1 -Action uninstall -PurgeData
```

Double-click `run-deploy.cmd` for an elevated run. A single-file setup can be built locally:

```powershell
.\build-bundle.ps1        # verify materials (SHA-256) and copy them into payload/
.\build-installer.ps1     # → dist\dh-env-<date>.exe
```

## Safety rules

- no arguments → read-only check; `-WhatIf` prints the exact commands without running them
- every modified file is backed up first (into `%ProgramData%\dh-env\backup\`)
- data directories are never deleted unless `-PurgeData`
- **report only, never touch other environments**: occupied ports are listed with their owner and you are asked whether to continue; the tool never kills processes, never runs `docker stop`, never runs `wsl --shutdown`
- installations not created by dh-env are never removed
- a service is stopped only when its image path belongs to the dh-env install path

## Uninstall

This tool does **not** register an uninstall entry of its own: MongoDB uses its official one, Redis uses the `Redis 7.4.8 (DH)` entry we register, and the dh-env folder itself is just scripts (delete it). See the [guide](docs/guide.md).

## Docs

[Guide](docs/guide.md) — commands, ports, paths, exit codes
