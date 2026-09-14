# 指南

## 使用

```powershell
.\deploy.ps1                                  # 只读检测（默认动作）
.\deploy.ps1 -Action install -WhatIf          # 预演：打印命令，不执行
.\deploy.ps1 -Action install                  # 安装（需管理员）
.\deploy.ps1 -Action verify                   # 校验端口由【本机实例】服务 + 协议 + 项目配置
.\deploy.ps1 -Action status                   # 环境概览
.\deploy.ps1 -Action start|stop|restart       # 服务控制
.\deploy.ps1 -Action config -Apply            # 写入项目配置（默认仅校验）
.\deploy.ps1 -Action uninstall -Only mongo    # 只卸 MongoDB
.\deploy.ps1 -Action uninstall -Only redis    # 只卸 Redis
.\deploy.ps1 -Action uninstall -PurgeData     # 两个都卸并删除数据目录
```

双击入口：`run-deploy.cmd`（自动提权；默认执行 `-Action check`）。

### 常用参数

| 参数 | 说明 |
| --- | --- |
| `-Only mongo,redis,dotnet` | 只处理指定组件 |
| `-MongoPort` / `-RedisPort` | 覆盖端口（默认 9998 / 6379）|
| `-DataRoot` | 数据与日志根目录（默认 `%ProgramData%\dh-env`）|
| `-RedisInstallRoot` | Redis 程序目录（默认 `C:\Program Files\Redis`）|
| `-ProjectRoot` | 项目根目录（可选，见下方「配置文件校验」）|
| `-Yes` / `-NonInteractive` | 自动应答 / 遇决策即失败（供批处理）|
| `-WhatIf` | 预演模式 |

## 卸载

**dh-env 本体不注册卸载项**（避免控制面板 / Geek 里多出一项），安装目录里只有脚本；各组件自带各自的卸载入口：

| 要删的东西 | 去哪里删 |
| --- | --- |
| MongoDB | 控制面板 / Geek：**`MongoDB 6.0.3 ...`**（它官方自带的卸载项）|
| Redis | 控制面板 / Geek：**`Redis 7.4.8 (DH)`**（我们注册的自包含卸载项，顺带清掉自己的条目）|
| .NET 运行时 | 控制面板 / Geek：各自的官方条目（`.NET Runtime 6.0.x (x64)`、`Windows Desktop Runtime 8.0.x (x64)`、`ASP.NET Core Runtime 8.0.x (x64)` 等）|
| dh-env 本体（脚本，约 4 MB）| 直接删除 `C:\Program Files\dh-env` |
| 数据（数据库文件，数百 MB）| `Remove-Item 'C:\ProgramData\dh-env' -Recurse -Force`（需管理员）|

命令行等价方式（需管理员，且在 `{app}\deploy.ps1` 还在时）：

```powershell
.\deploy.ps1 -Action uninstall -Only mongo       # 只卸 MongoDB
.\deploy.ps1 -Action uninstall -Only redis       # 只卸 Redis（并移除它自己的卸载项）
.\deploy.ps1 -Action uninstall -PurgeData        # 两个都卸 + 删数据目录
```

## 组件

| 组件 | 内容 | 卸载入口 |
| --- | --- | --- |
| MongoDB | 6.0.3（服务，默认 127.0.0.1:9998）| 官方 MSI 条目：`MongoDB 6.0.3 …` |
| Redis | 7.4.8（服务，默认 127.0.0.1:6379）| 我们注册的 `Redis 7.4.8 (DH)` |
| .NET 运行时 | 6 / 8 / 10（x64）：Runtime 6/8、Windows Desktop Runtime 6/8/10、ASP.NET Core Runtime 8 | 各自的官方条目（`.NET Runtime 6.0.x (x64)` 等）|

所有组件安装前先校验物料 SHA-256；已安装的运行时/服务会自动跳过（幂等）。

## 默认值

| 项 | 值 |
| --- | --- |
| MongoDB 服务 / 端口 / 绑定 | `MongoDB` / `9998` / `127.0.0.1` |
| Redis 服务 / 端口 / 绑定 | `Redis` / `6379` / `127.0.0.1` |
| Redis 认证 | 无 |
| Compass | 不安装 |
| 数据目录 | `%ProgramData%\dh-env\data\{mongo,redis}` |
| 日志 | `%ProgramData%\dh-env\logs\...`、`deploy.log` |

## 检测与冲突处理

工具**只报告，不替用户动环境**（不会 `docker stop`、不会 `wsl --shutdown`、不会终止任何进程）：

| 检测结果 | 行为 |
| --- | --- |
| 端口被占用（常见：WSL 转发 `wslrelay`、Docker、其它数据库）| 列出占用者（地址/端口/PID/进程/路径）并询问是否继续；**需用户自行决定怎么处理** |
| 已安装（服务/目录已存在）| 弹窗询问：覆盖安装（保留数据）或仅校正配置 |
| 安装后端口不由本机实例服务 | 自检失败：打印占用者与应答方指纹（如 `maxWireVersion=9` = MongoDB 4.4、`redis_version=7.4.9`），退出码 **31** |
| 物料 SHA-256 不匹配 | 中止（退出码 20）|

> 若 MongoDB / Redis 跑在 WSL 或 Docker 里：安装 Windows 原生版本前请自行处理端口（例如 `docker stop mongodb redis`），卸载后可用 `docker start mongodb redis` 恢复。

## 构建（本地，无 CI）

```powershell
.\build-bundle.ps1 [-Force]     # 从官方链接下载物料到 payload/（已存在且校验通过则跳过）
.\build-installer.ps1           # 编译 installer.iss → dist\dh-env-<日期>.exe
```

物料**全部从官方链接下载**（URL 与 SHA-256 内置于 `config/defaults.json`，不需要本地文件）：

| 物料 | 大小 | 来源 |
| --- | --- | --- |
| `mongodb-windows-x86_64-6.0.3-signed.msi` | 482.0 MB | `fastdl.mongodb.org`（官方签名 MSI）|
| `Redis-7.4.8-Windows-x64-msys2-with-Service.zip` | 16.6 MB | `github.com/redis-windows/redis-windows` releases |
| .NET Runtime 6.0.36 / 8.0.31（x64）| 26.8 / 27.3 MB | `builds.dotnet.microsoft.com`、`download.microsoft.com` |
| Windows Desktop Runtime 6.0.36 / 8.0.31 / 10.0.12（x64）| 54.7 / 56.0 / 57.3 MB | 同上 |
| ASP.NET Core Runtime 8.0.31（x64）| 10.0 MB | 同上 |

所有物料的 SHA-256 内置于 `config/defaults.json`，构建与部署前都会校验。

## 参考

### 退出码

| 码 | 含义 |
| --- | --- |
| 0 | 成功 / 无需处理 |
| 10 | 需要管理员权限 |
| 12 | 端口被占用且用户选择中止 |
| 13 | 检测到他人安装且用户选择不覆盖 |
| 20 | 物料缺失或哈希不匹配 |
| 30 | 校验未通过（端口/协议/配置）|
| 31 | 安装完成但端口未由本机实例服务（被 WSL 转发 / Docker / 其它程序占用，或服务未起来）|

### 配置文件校验（可选，默认关闭）

若本机需要顺带校验/写入某个配置文件，把相关信息写在 **未追踪的** `config\defaults.local.json`（示例：`config\defaults.local.example.json`）：

```json
{
  "project": {
    "root": "D:\\path\\to\\your\\project",
    "configFiles": ["relative\\path\\to\\config.json"],
    "generatedConfigFiles": [],
    "mongoField": "your_mongo_field",
    "redisField": "your_redis_field"
  }
}
```

- 不配置时，`check`/`verify` 会跳过这一节，`-Action config` 提示未配置
- 配置后：`check`/`verify` 报告这些文件里的地址是否等于当前端口；`-Action config -Apply` 才会写入（写入前备份，其余内容原样保留）
- 本机覆盖文件在 `.gitignore` 里，不会进版本库
