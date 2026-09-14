# dh-env

一键本地环境部署器：**MongoDB 6.0.3**、**Redis 7.4.8**（均装为 Windows 原生服务）以及 **.NET 运行时 6 / 8 / 10（x64）**。

![Platform](https://img.shields.io/badge/Platform-Windows%2010%2F11%20x64-blue)
![License](https://img.shields.io/badge/License-MIT-green.svg)

## 使用

```powershell
# 仅检测（不改动任何东西）
.\deploy.ps1

# 预演 + 安装
.\deploy.ps1 -Action install -WhatIf
.\deploy.ps1 -Action install

# 校验 / 卸载
.\deploy.ps1 -Action verify
.\deploy.ps1 -Action uninstall -Only redis
.\deploy.ps1 -Action uninstall -PurgeData
```

双击 `run-deploy.cmd` 可自动提权运行。单文件安装包在本地构建：

```powershell
.\build-bundle.ps1        # 校验物料 SHA-256 并复制到 payload/
.\build-installer.ps1     # → dist\dh-env-<日期>.exe
```

## 安全规则

- 无参数 = 只读检测；`-WhatIf` 只打印将要执行的命令，不执行
- 任何被修改的文件先备份（`*.bak`，统一放在 `%ProgramData%\dh-env\backup\`）
- 数据目录除非 `-PurgeData` 否则永不删除
- **只报告，不动别人的环境**：端口被占用时只列出占用者并询问；不会终止进程、不会执行 `docker stop`、不会 `wsl --shutdown`
- 不是 dh-env 安装的服务/软件绝不删除
- 只有服务的映像路径属于 dh-env 安装路径时才会停服务

## 卸载

本工具**不注册自己的卸载项**：MongoDB 用它官方自带的，Redis 用我们注册的 `Redis 7.4.8 (DH)`，dh-env 本体直接删目录（详见 [指南](docs/guide.md#卸载)）。

## 文档

[指南](docs/guide.md) — 命令、端口、路径、退出码
