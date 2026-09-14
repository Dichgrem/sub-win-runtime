DH Env

本目录只包含部署脚本与配置，不注册卸载项。

移除方式：
  MongoDB       控制面板卸载 "MongoDB 6.0.3 ..."
  Redis         控制面板卸载 "Redis 7.4.8 (DH)"
  .NET 运行时   控制面板卸载各自的条目
  本目录        直接删除本目录
  数据          删除 C:\ProgramData\dh-env

命令行（管理员）：deploy.ps1 -Action uninstall -Only mongo|redis -PurgeData
