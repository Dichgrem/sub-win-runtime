#requires -Version 5.1
<#
.SYNOPSIS
    dh-env - local development environment deployer (MongoDB + Redis, Windows native).

.DESCRIPTION
    Safety rules (hard-coded):
      * no arguments           -> -Action check (read-only, changes nothing)
      * -WhatIf                -> prints the exact commands, executes nothing
      * every modified file is backed up first as *.<timestamp>.bak
      * data directories are never deleted unless -PurgeData is given
      * unknown port owners are reported, never killed
      * installations not created by dh-env are never removed (needs -Adopt)
      * a service is stopped only when its ImagePath belongs to our install path
      * without administrator rights only check/status/verify are allowed

.EXAMPLE
    .\deploy.ps1                                   # inspect only
    .\deploy.ps1 -Action install -WhatIf           # show the plan
    .\deploy.ps1 -Action install                   # prompt + install
    .\deploy.ps1 -Action verify
    .\deploy.ps1 -Action uninstall -KeepData
#>
[CmdletBinding()]
param(
    [ValidateSet('check', 'install', 'uninstall', 'verify', 'status', 'start', 'stop', 'restart', 'config')]
    [string]$Action = 'check',

    [string[]]$Only = @('mongo', 'redis', 'dotnet'),

    [int]$MongoPort = 0,
    [int]$RedisPort = 0,
    [string]$DataRoot = '',
    [string]$RedisInstallRoot = '',
    [string]$ProjectRoot = '',

    [ValidateSet('auto', 'console', 'dialog')]
    [string]$UiMode = 'auto',

    [switch]$Yes,
    [switch]$NonInteractive,
    [switch]$Repair,
    [switch]$Reuse,
    [switch]$Clean,
    [switch]$Adopt,
    [switch]$PurgeData,
    [switch]$KeepData,
    [switch]$Apply,
    [switch]$Json,
    [string]$ProgressFile = '',
    [string]$LogFile = '',

    [switch]$WhatIf
)

$ErrorActionPreference = 'Continue'
$script:Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:RollbackFile = ''
$script:Steps = @()
# 注意：脚本作用域下 $script:LogFile 与参数 $LogFile 是同一个变量，
# 因此这里不能再给 $script:LogFile 赋初值（会把 -LogFile 传入的值抹掉）

# -Only 容错：兼容 "mongo,redis" 这种被引号包成单个字符串的写法
$Only = @($Only | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim().ToLower() } | Where-Object { $_ })
if (-not $Only) { $Only = @('mongo', 'redis', 'dotnet') }

# 日志文件：-LogFile > 脚本目录 > TEMP，任一可写即可（绝不静默失败）
function Resolve-LogPath {
    param([string[]]$Candidate)
    foreach ($c in $Candidate) {
        if (-not $c) { continue }
        try {
            $dir = Split-Path -Parent $c
            if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir -ErrorAction Stop | Out-Null }
            Add-Content -LiteralPath $c -Value '' -Encoding UTF8 -ErrorAction Stop
            return $c
        }
        catch { }
    }
    return ''
}

if (-not $WhatIf) {
    $script:LogFile = Resolve-LogPath @($LogFile, (Join-Path $script:Root 'deploy.log'), (Join-Path $env:TEMP 'dh-env-deploy.log'))
    if ($script:LogFile) {
        "=== dh-env {0}  Action={1}  Only={2} ===" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Action, ($Only -join ',') |
            Add-Content -LiteralPath $script:LogFile -Encoding UTF8 -ErrorAction SilentlyContinue
        Write-Host ("日志: " + $script:LogFile) -ForegroundColor DarkGray
    }
    # 让 GUI 立刻看到活动（此时的函数还没定义，直接写文件）
    if ($ProgressFile) { Add-Content -LiteralPath $ProgressFile -Value 'BEGIN|初始化' -Encoding UTF8 -ErrorAction SilentlyContinue }
}

# 任何未捕获的错误都要写日志并告知 GUI（否则安装向导会一直等待）
trap {
    Write-Log ("致命错误: " + $_.Exception.Message) 'Red'
    if ($_.InvocationInfo) { Write-Log ("  位置: " + $_.InvocationInfo.PositionMessage) 'DarkGray' }
    Write-Step 'FINISH|1'
    exit 99
}

# --------------------------------------------------------------------------- logging
function Write-Log {
    param([string]$Message, [string]$Color = 'Gray')
    if ($script:LogFile) {
        $line = "[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $Message
        Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
    }
    Write-Host $Message -ForegroundColor $Color
}

function Write-Step {
    param([string]$Line)
    if ($ProgressFile) {
        Add-Content -LiteralPath $ProgressFile -Value $Line -Encoding UTF8 -ErrorAction SilentlyContinue
    }
}

# --------------------------------------------------------------------------- prompts
function Confirm-Action {
    param(
        [string]$Message,
        [string]$Title = 'dh-env',
        [switch]$DefaultYes
    )
    if ($Yes) { Write-Log ("[自动应答 是] " + $Message) 'Yellow'; return $true }
    if ($NonInteractive) { Write-Log ("[非交互 → 中止] " + $Message) 'Yellow'; return $false }

    $mode = $UiMode
    if ($mode -eq 'auto') { $mode = if ([Console]::IsOutputRedirected) { 'dialog' } else { 'console' } }

    if ($mode -eq 'dialog') {
        Add-Type -AssemblyName System.Windows.Forms
        $buttons = [System.Windows.Forms.MessageBoxButtons]::YesNo
        $icon = [System.Windows.Forms.MessageBoxIcon]::Warning
        $default = if ($DefaultYes) { [System.Windows.Forms.MessageBoxDefaultButton]::Button1 } else { [System.Windows.Forms.MessageBoxDefaultButton]::Button2 }
        $r = [System.Windows.Forms.MessageBox]::Show($Message, $Title, $buttons, $icon, $default)
        $ok = ($r -eq [System.Windows.Forms.DialogResult]::Yes)
        Write-Log ("[询问] {0} -> {1}" -f ($Message -replace "`r?`n", ' / '), $(if ($ok) { '是' } else { '否' })) 'Yellow'
        return $ok
    }

    Write-Host ''
    Write-Host $Message -ForegroundColor Yellow
    $ans = Read-Host '继续？(y/N)'
    $ok = ($ans -match '^(y|yes|是)$')
    Write-Log ("[询问] {0} -> {1}" -f ($Message -replace "`r?`n", ' / '), $(if ($ok) { '是' } else { '否' })) 'Yellow'
    return $ok
}

# --------------------------------------------------------------------------- helpers
function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Invoke-External {
    param(
        [string]$FilePath,
        $Arguments = @(),
        [switch]$IgnoreExitCode
    )
    # 注意：Start-Process 不会自动为含空格的参数加引号，必须自己拼（否则参数会被拆开）
    $argLine = ($Arguments | ForEach-Object { if ("$_" -match '\s') { '"' + $_ + '"' } else { "$_" } }) -join ' '
    $pretty = "$FilePath $argLine"
    if ($WhatIf) { Write-Log ("[WhatIf] " + $pretty) 'Cyan'; return 0 }
    Write-Log ("执行: " + $pretty)
    $p = Start-Process -FilePath $FilePath -ArgumentList $argLine -Wait -PassThru -NoNewWindow
    if (-not $IgnoreExitCode -and $p.ExitCode -ne 0) {
        Write-Log ("  退出码 {0}" -f $p.ExitCode) 'Yellow'
    }
    return $p.ExitCode
}

function Backup-File {
    param([string]$Path)
    if (-not (Test-Path $Path)) { return $null }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    # 备份放到我们自己的数据目录，不要丢在组件安装目录里：
    # 否则用户用官方卸载入口（如 MSI）卸组件时，这些 .bak 会变成残留
    $dir = Join-Path $script:Defaults.dataRoot 'backup'
    $bak = Join-Path $dir ((Split-Path $Path -Leaf) + '.' + $stamp + '.bak')
    if ($WhatIf) { Write-Log ("[WhatIf] 备份 " + $Path + " -> " + $bak) 'Cyan'; return $bak }
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Copy-Item -LiteralPath $Path -Destination $bak -Force
    Write-Log ("已备份: " + (Split-Path $bak -Leaf))
    return $bak
}

function Merge-JsonObject {
    param($Base, $Override)
    foreach ($p in $Override.PSObject.Properties) {
        $existing = $Base.PSObject.Properties[$p.Name]
        if ($existing -and $existing.Value -is [pscustomobject] -and $p.Value -is [pscustomobject]) {
            Merge-JsonObject -Base $existing.Value -Override $p.Value
        }
        elseif ($existing) { $existing.Value = $p.Value }
        else { $Base | Add-Member -NotePropertyName $p.Name -NotePropertyValue $p.Value }
    }
    return $Base
}

function Get-Defaults {
    $cfg = Join-Path $script:Root 'config\defaults.json'
    if (-not (Test-Path $cfg)) { throw "缺少配置文件: $cfg" }
    $defaults = Get-Content -LiteralPath $cfg -Raw -Encoding UTF8 | ConvertFrom-Json
    # 本机覆盖（不进版本库）：config\defaults.local.json，可放本机路径/端口等
    $local = Join-Path $script:Root 'config\defaults.local.json'
    if (Test-Path -LiteralPath $local) {
        $over = Get-Content -LiteralPath $local -Raw -Encoding UTF8 | ConvertFrom-Json
        $defaults = Merge-JsonObject -Base $defaults -Override $over
    }
    return $defaults
}

function Resolve-Material {
    param($Defaults, [string]$Id)
    $entry = $Defaults.materials.files | Where-Object { $_.id -eq $Id }
    if (-not $entry) { throw "defaults.json 中未定义物料: $Id" }

    # 物料只从 payload\ 取（由 build-bundle.ps1 从官方链接下载并校验）
    $path = Join-Path $script:Root ('payload\' + $entry.file)
    if (Test-Path -LiteralPath $path) { return [pscustomobject]@{ Path = $path; Sha256 = $entry.sha256; File = $entry.file } }
    return [pscustomobject]@{ Path = $null; Sha256 = $entry.sha256; File = $entry.file }
}

function Assert-MaterialHash {
    param($Material)
    if (-not $Material.Path) {
        Write-Log ("  物料缺失: {0}（先运行 build-bundle.ps1 下载到 payload\）" -f $Material.File) 'Red'
        return $false
    }
    $actual = Get-Sha256 -Path $Material.Path
    if ($actual -ne $Material.Sha256.ToUpper()) {
        Write-Log ("  物料哈希不匹配: {0}" -f $Material.File) 'Red'
        Write-Log ("    期望 {0}" -f $Material.Sha256) 'DarkGray'
        Write-Log ("    实际 {0}" -f $actual) 'DarkGray'
        return $false
    }
    Write-Log ("  物料校验通过: {0}" -f $Material.File) 'Green'
    return $true
}

# --------------------------------------------------------------------------- detection
function Get-ServiceIdentity {
    param([string]$Name)
    $svc = Get-CimInstance Win32_Service -Filter "Name='$Name'" -ErrorAction SilentlyContinue
    if (-not $svc) { return $null }
    $exe = ($svc.PathName -replace '^"', '' -split '"')[0].Trim()
    [pscustomobject]@{
        Name      = $svc.Name
        State     = $svc.State
        StartMode = $svc.StartMode
        StartName = $svc.StartName
        PathName  = $svc.PathName
        Exe       = $exe
    }
}

function Get-PortOwner {
    param([int]$Port)
    $owners = @()
    foreach ($c in (Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue)) {
        $proc = Get-Process -Id $c.OwningProcess -ErrorAction SilentlyContinue
        $owners += [pscustomobject]@{
            Port      = $Port
            Address   = $c.LocalAddress
            PID       = $c.OwningProcess
            Process   = if ($proc) { $proc.ProcessName } else { '?' }
            Path      = if ($proc) { $proc.Path } else { '' }
            IsWsl     = ($proc -and $proc.ProcessName -eq 'wslrelay')
        }
    }
    $owners
}

function Test-MongoHandshake {
    param([string]$HostName = '127.0.0.1', [int]$Port, [int]$TimeoutMs = 4000)
    # 手工发 OP_QUERY isMaster 握手（不需要 mongosh，也不需要账号）
    $client = $null
    try {
        $body = New-Object System.Collections.Generic.List[byte]
        $body.Add(0x10)                                                   # int32 元素
        $body.AddRange([Text.Encoding]::ASCII.GetBytes('isMaster'))
        $body.Add(0x00)
        $body.AddRange([BitConverter]::GetBytes([int]1))
        $doc = New-Object System.Collections.Generic.List[byte]
        $doc.AddRange([BitConverter]::GetBytes([int]($body.Count + 5)))
        $doc.AddRange($body)
        $doc.Add(0x00)

        $payload = New-Object System.Collections.Generic.List[byte]
        $payload.AddRange([BitConverter]::GetBytes([int]0))                # flags
        $payload.AddRange([Text.Encoding]::ASCII.GetBytes('admin.$cmd'))
        $payload.Add(0x00)
        $payload.AddRange([BitConverter]::GetBytes([int]0))                # numberToSkip
        $payload.AddRange([BitConverter]::GetBytes([int]-1))               # numberToReturn
        $payload.AddRange($doc)

        $msg = New-Object System.Collections.Generic.List[byte]
        $msg.AddRange([BitConverter]::GetBytes([int](16 + $payload.Count)))
        $msg.AddRange([BitConverter]::GetBytes([int]1))
        $msg.AddRange([BitConverter]::GetBytes([int]0))
        $msg.AddRange([BitConverter]::GetBytes([int]2004))                 # OP_QUERY
        $msg.AddRange($payload)

        $client = New-Object System.Net.Sockets.TcpClient
        $connect = $client.BeginConnect($HostName, $Port, $null, $null)
        if (-not ($connect.AsyncWaitHandle.WaitOne($TimeoutMs, $false) -and $client.Connected)) {
            return [pscustomobject]@{ Ok = $false; WireVersion = 0; Error = '连接超时' }
        }
        $stream = $client.GetStream()
        $stream.ReadTimeout = $TimeoutMs; $stream.WriteTimeout = $TimeoutMs
        $bytes = $msg.ToArray()
        $stream.Write($bytes, 0, $bytes.Length)

        $head = New-Object byte[] 16
        $read = 0
        while ($read -lt 16) { $n = $stream.Read($head, $read, 16 - $read); if ($n -le 0) { break }; $read += $n }
        if ($read -lt 16) { return [pscustomobject]@{ Ok = $false; WireVersion = 0; Error = '未收到响应头' } }
        $len = [BitConverter]::ToInt32($head, 0)
        $opcode = [BitConverter]::ToInt32($head, 12)
        $buf = New-Object byte[] ([Math]::Max(0, $len - 16))
        $got = 0
        while ($got -lt $buf.Length) { $n = $stream.Read($buf, $got, $buf.Length - $got); if ($n -le 0) { break }; $got += $n }
        $text = [Text.Encoding]::ASCII.GetString($buf, 0, $got)

        if ($opcode -ne 1) { return [pscustomobject]@{ Ok = $false; WireVersion = 0; Error = "响应操作码异常: $opcode" } }
        if ($text -notmatch 'ismaster|isWritablePrimary|maxWireVersion') {
            return [pscustomobject]@{ Ok = $false; WireVersion = 0; Error = '响应不含握手字段' }
        }
        $wv = 0
        if ($text -match 'maxWireVersion.(.)') { $wv = [int][char]$Matches[1] }   # BSON: 字段名\0 + int32(LE)
        return [pscustomobject]@{ Ok = $true; WireVersion = $wv; Error = '' }
    }
    catch { return [pscustomobject]@{ Ok = $false; WireVersion = 0; Error = $_.Exception.Message } }
    finally { if ($client) { $client.Close() } }
}

# --------------------------------------------------------------------------- .NET 运行时
function Get-DotNetPackagePath {
    param($Package)
    # 物料只从 payload\dotnet\ 取（build-bundle.ps1 从官方链接下载）
    $p = Join-Path (Join-Path $script:Root 'payload\dotnet') $Package.file
    if (Test-Path -LiteralPath $p) { return $p }
    return $null
}

function Get-DotNetInstalledVersion {
    # 已安装的 shared runtime 版本（取该 kind 下同主版本的最高版）
    param([string]$Kind, [int]$Major)
    $dir = Join-Path ${env:ProgramFiles} ("dotnet\shared\{0}" -f $Kind)
    if (-not (Test-Path -LiteralPath $dir)) { return '' }
    $vers = @(Get-ChildItem -LiteralPath $dir -Directory -ErrorAction SilentlyContinue |
              ForEach-Object { $_.Name } | Where-Object { $_ -match "^$Major\." })
    if (-not $vers) { return '' }
    return ($vers | Sort-Object { [version]$_ } -Descending | Select-Object -First 1)
}

function Install-DotNetRuntimes {
    foreach ($p in $script:Defaults.dotnet.packages) {
        $cur = Get-DotNetInstalledVersion -Kind $p.kind -Major $p.major
        if ($cur) { Write-Log ("  已安装，跳过: {0}" -f $p.label) 'DarkGray'; continue }
        $path = Get-DotNetPackagePath $p
        if (-not $path) { Write-Log ("  物料缺失: {0}" -f $p.file) 'Red'; continue }
        $actual = Get-Sha256 -Path $path
        if ($actual -ne $p.sha256.ToUpper()) {
            Write-Log ("  物料哈希不匹配: {0}" -f $p.label) 'Red'
            Write-Log ("    期望 {0}`n    实际 {1}" -f $p.sha256, $actual) 'DarkGray'
            continue
        }
        Invoke-External $path @('/install', '/quiet', '/norestart') | Out-Null
        if (-not $WhatIf) { Start-Sleep -Seconds 2 }
        $after = Get-DotNetInstalledVersion -Kind $p.kind -Major $p.major
        if ($after) { Write-Log ("  已安装 {0}" -f $p.label) 'Green' }
        else { Write-Log ("  安装后仍未检测到 {0}（{1} {2}）" -f $p.label, $p.kind, $p.major) 'Red' }
    }
}

function Get-ComponentBinary {
    param([ValidateSet('mongo', 'redis')][string]$Component)
    if ($Component -eq 'mongo') {
        return (Get-ChildItem 'C:\Program Files\MongoDB\Server\*\bin\mongod.exe' -ErrorAction SilentlyContinue | Select-Object -First 1)
    }
    $p = Join-Path $script:Defaults.redis.installRoot 'redis-server.exe'
    if (Test-Path -LiteralPath $p) { return (Get-Item -LiteralPath $p) }
    return $null
}

function Get-InstalledVersion {
    param([ValidateSet('mongo', 'redis')][string]$Component)
    $bin = Get-ComponentBinary -Component $Component
    if (-not $bin) { return '' }
    try {
        $out = (& $bin.FullName --version 2>&1 | Out-String)
        if ($Component -eq 'mongo' -and $out -match 'db version v?([\d.]+)') { return $Matches[1] }
        if ($Component -eq 'redis' -and $out -match 'v=([\d.]+)') { return $Matches[1] }
    }
    catch { }
    return ''
}

function Get-AnsweredVersion {
    # 探测「实际应答方」的版本指纹（用于识别“端口上其实是别的实例”）
    param([ValidateSet('mongo', 'redis')][string]$Component, [int]$Port)
    if ($Component -eq 'mongo') {
        $hs = Test-MongoHandshake -Port $Port
        return [pscustomobject]@{ Ok = $hs.Ok; Kind = 'maxWireVersion'; Raw = $hs.WireVersion; Error = $hs.Error }
    }
    $cli = Join-Path $script:Defaults.redis.installRoot 'redis-cli.exe'
    if (-not (Test-Path -LiteralPath $cli)) { return [pscustomobject]@{ Ok = $false; Kind = 'redis_version'; Raw = ''; Error = '未找到 redis-cli' } }
    try {
        $out = (& $cli -h 127.0.0.1 -p $Port INFO server 2>&1 | Out-String)
        if ($out -match 'redis_version:([\d.]+)') { return [pscustomobject]@{ Ok = $true; Kind = 'redis_version'; Raw = $Matches[1]; Error = '' } }
        return [pscustomobject]@{ Ok = $false; Kind = 'redis_version'; Raw = ''; Error = '未取得 redis_version' }
    }
    catch { return [pscustomobject]@{ Ok = $false; Kind = 'redis_version'; Raw = ''; Error = $_.Exception.Message } }
}

function Test-OurInstance {
    # 端口由谁在服务？必须是我们安装的那份程序。
    # 只测“TCP 能连”是假阳性：WSL 端口转发（wslrelay）也会把连接转给容器里的实例。
    param([ValidateSet('mongo', 'redis')][string]$Component, [int]$Port)

    $name = if ($Component -eq 'mongo') { 'mongod' } else { 'redis-server' }
    $prefix = if ($Component -eq 'mongo') { 'C:\Program Files\MongoDB\' } else { $script:Defaults.redis.installRoot + '\' }
    $installed = Get-InstalledVersion -Component $Component

    if (-not (Test-PortOpen -Port $Port)) {
        return [pscustomobject]@{ Ok = $false; Owner = '无'; Message = '端口无监听（服务未启动或启动后退出）' }
    }
    $answer = Get-AnsweredVersion -Component $Component -Port $Port
    $owners = @(Get-PortOwner -Port $Port)
    $ours = @($owners | Where-Object { $_.Process -eq $name -and $_.Path -and $_.Path -like "$prefix*" })

    if ($ours.Count -gt 0) {
        $fp = if ($answer.Ok) { "，应答 {0}={1}" -f $answer.Kind, $answer.Raw } else { '' }
        $mismatch = ($Component -eq 'redis' -and $answer.Ok -and $installed -and "$($answer.Raw)" -ne "$installed")
        if ($mismatch) {
            return [pscustomobject]@{ Ok = $false; Owner = '本机'; Message = ("应答方为 Redis {0}，与本机安装的 {1} 不符（端口可能被转发/抢占）" -f $answer.Raw, $installed) }
        }
        $verText = if ($installed) { $installed } else { '版本未识别' }
        return [pscustomobject]@{ Ok = $true; Owner = '本机'; Message = ("本机实例 {0}{1}" -f $verText, $fp) }
    }

    $who = (($owners | ForEach-Object { if ($_.Path) { "{0} ({1})" -f $_.Process, $_.Path } else { $_.Process } }) | Sort-Object -Unique) -join ', '
    $fp2 = if ($answer.Ok) { "，应答方 {0}={1}" -f $answer.Kind, $answer.Raw } elseif ($answer.Error) { "（未能取得应答版本：{0}）" -f $answer.Error } else { '' }
    return [pscustomobject]@{ Ok = $false; Owner = $who; Message = ("端口被 {0} 占用{1} —— 不是本机安装的实例" -f $who, $fp2) }
}

function Test-PortOpen {
    param([string]$HostName = '127.0.0.1', [int]$Port, [int]$TimeoutMs = 800)
    $client = $null
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $iar = $client.BeginConnect($HostName, $Port, $null, $null)
        if ($iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false) -and $client.Connected) { return $true }
        return $false
    }
    catch { return $false }
    finally { if ($client) { $client.Close() } }
}

function Get-ProjectConfigState {
    param($Defaults, [int]$MPort, [int]$RPort)
    # 可选功能：默认不配置。若需要，在 config\defaults.local.json 里给出 project.root / configFiles / 字段名
    if (-not $Defaults.project -or -not $Defaults.project.configFiles) { return @() }
    $root = if ($ProjectRoot) { $ProjectRoot } else { $Defaults.project.root }
    $mongoField = if ($Defaults.project.mongoField) { $Defaults.project.mongoField } else { 'global_db_address' }
    $redisField = if ($Defaults.project.redisField) { $Defaults.project.redisField } else { 'redis_endpoints' }
    $result = @()
    foreach ($rel in $Defaults.project.configFiles) {
        $full = Join-Path $root $rel
        if (-not (Test-Path -LiteralPath $full)) {
            $result += [pscustomobject]@{ File = $rel; Exists = $false; Mongo = ''; Redis = ''; Ok = $false; Generated = $false }
            continue
        }
        $raw = Get-Content -LiteralPath $full -Raw -Encoding UTF8
        $mongo = ([regex]::Match($raw, '"' + $mongoField + '"\s*:\s*"([^"]*)"')).Groups[1].Value
        $redis = ([regex]::Match($raw, '"' + $redisField + '"\s*:\s*\[([^\]]*)\]')).Groups[1].Value
        $expectedMongo = "127.0.0.1:$MPort"
        $expectedRedis = "`"127.0.0.1:$RPort`""
        $ok = ($mongo -eq $expectedMongo) -and (($redis -replace '\s', '') -match [regex]::Escape("127.0.0.1:$RPort"))
        $result += [pscustomobject]@{
            File      = $rel
            Exists    = $true
            Mongo     = $mongo
            Redis     = ($redis -replace '\s', '')
            Ok        = $ok
            Generated = ($Defaults.project.generatedConfigFiles -contains $rel)
        }
    }
    $result
}

function Show-EnvironmentReport {
    param($Defaults, [int]$MPort, [int]$RPort)

    Write-Log ''
    Write-Log '=== 服务 ===' 'White'
    foreach ($svcName in @($Defaults.mongo.serviceName, $Defaults.redis.serviceName, 'Memurai')) {
        $s = Get-ServiceIdentity $svcName
        if ($s) { Write-Log ("  {0}: {1} ({2})  {3}" -f $s.Name, $s.State, $s.StartMode, $s.Exe) }
        else { Write-Log ("  {0}: 未安装" -f $svcName) 'DarkGray' }
    }

    Write-Log ''
    Write-Log '=== 端口 ===' 'White'
    foreach ($port in @($MPort, $RPort) + $Defaults.ports.checkAlso) {
        $owners = Get-PortOwner -Port $port
        if (-not $owners) { Write-Log ("  {0}: 空闲" -f $port) 'DarkGray'; continue }
        foreach ($o in $owners) {
            $tag = if ($o.IsWsl) { '  ← WSL 端口转发' } else { '' }
            Write-Log ("  {0}: {1}  PID={2}  {3}{4}" -f $o.Address, $o.Port, $o.PID, $o.Process, $tag) $(if ($o.IsWsl) { 'Yellow' } else { 'Gray' })
        }
    }

    if ($script:Defaults.dotnet) {
        Write-Log ''
        Write-Log '=== .NET 运行时 ===' 'White'
        foreach ($p in $script:Defaults.dotnet.packages) {
            $v = Get-DotNetInstalledVersion -Kind $p.kind -Major $p.major
            Write-Log ("  {0,-34} {1}" -f $p.label, $(if ($v) { "已安装 ({0})" -f $v } else { '未安装' })) $(if ($v) { 'Gray' } else { 'DarkGray' })
        }
    }

    Write-Log ''
    Write-Log '=== 进程 ===' 'White'
    foreach ($n in 'mongod', 'redis-server') {
        $procs = Get-Process -Name $n -ErrorAction SilentlyContinue
        if ($procs) { $procs | ForEach-Object { Write-Log ("  {0}  PID={1}  {2}" -f $_.ProcessName, $_.Id, $_.Path) } }
        else { Write-Log ("  {0}: 未运行" -f $n) 'DarkGray' }
    }

    $cfgState = @(Get-ProjectConfigState $Defaults $MPort $RPort)
    if ($cfgState.Count -gt 0) {
        Write-Log ''
        Write-Log '=== 配置文件 ===' 'White'
        foreach ($c in $cfgState) {
            if (-not $c.Exists) { Write-Log ("  {0}: 文件不存在" -f $c.File) 'DarkGray'; continue }
            $flag = if ($c.Ok) { '✅ 一致' } else { '⚠ 不一致' }
            $gen = if ($c.Generated) { '（构建产物，只提示）' } else { '' }
            Write-Log ("  {0}: mongo={1} redis=[{2}]  {3}{4}" -f $c.File, $c.Mongo, $c.Redis, $flag, $gen) $(if ($c.Ok) { 'Green' } else { 'Yellow' })
        }
    }

    Write-Log ''
    Write-Log '=== 目录 / 磁盘 / 权限 ===' 'White'
    Write-Log ("  MongoDB 安装目录: {0}" -f (Test-Path 'C:\Program Files\MongoDB'))
    Write-Log ("  Redis 安装目录  : {0}" -f (Test-Path $Defaults.redis.installRoot))
    Write-Log ("  数据根目录      : {0} ({1})" -f $Defaults.dataRoot, (Test-Path $Defaults.dataRoot))
    $drive = (Split-Path -Qualifier $Defaults.dataRoot)
    $free = (Get-PSDrive ([char]($drive[0])) -ErrorAction SilentlyContinue).Free
    if ($free) { Write-Log ("  剩余空间        : {0:N1} GB" -f ($free / 1GB)) }
    Write-Log ("  管理员权限      : {0}" -f (Test-Admin))
}

# --------------------------------------------------------------------------- project config
function Set-ProjectConfig {
    param($Defaults, [int]$MPort, [int]$RPort)
    if (-not $Defaults.project -or -not $Defaults.project.configFiles) {
        Write-Log '未配置要写入的配置文件（可在 config\defaults.local.json 里配置 project）' 'Yellow'
        return
    }
    $root = if ($ProjectRoot) { $ProjectRoot } else { $Defaults.project.root }
    $mongoField = if ($Defaults.project.mongoField) { $Defaults.project.mongoField } else { 'global_db_address' }
    $redisField = if ($Defaults.project.redisField) { $Defaults.project.redisField } else { 'redis_endpoints' }
    foreach ($rel in $Defaults.project.configFiles) {
        if ($Defaults.project.generatedConfigFiles -and ($Defaults.project.generatedConfigFiles -contains $rel)) {
            Write-Log ("  跳过（构建产物，仅提示）: {0}" -f $rel) 'DarkGray'
            continue
        }
        $full = Join-Path $root $rel
        if (-not (Test-Path -LiteralPath $full)) { Write-Log ("  不存在，跳过: {0}" -f $rel) 'DarkGray'; continue }
        $raw = Get-Content -LiteralPath $full -Raw -Encoding UTF8
        $new = $raw
        $new = [regex]::Replace($new, '("' + $mongoField + '"\s*:\s*")[^"]*(")', ('${1}127.0.0.1:' + $MPort + '${2}'))
        $new = [regex]::Replace($new, '("' + $redisField + '"\s*:\s*\[)[^\]]*(\])', ('${1}"127.0.0.1:' + $RPort + '"${2}'))
        if ($new -eq $raw) { Write-Log ("  已是目标值: {0}" -f $rel) 'DarkGray'; continue }
        if ($WhatIf) { Write-Log ("[WhatIf] 更新 {0} -> mongo=127.0.0.1:{1}, redis=127.0.0.1:{2}" -f $rel, $MPort, $RPort) 'Cyan'; continue }
        Backup-File $full | Out-Null
        [IO.File]::WriteAllText($full, $new, (New-Object Text.UTF8Encoding($false)))
        Write-Log ("  已更新: {0}" -f $rel) 'Green'
    }
}

# --------------------------------------------------------------------------- install helpers
function Get-InstallState {
    $mongoDir = Get-ChildItem 'C:\Program Files\MongoDB\Server' -Directory -ErrorAction SilentlyContinue |
                Sort-Object Name -Descending | Select-Object -First 1
    $rsvc = Get-ServiceIdentity $script:Defaults.redis.serviceName
    [pscustomobject]@{
        Mongo = [pscustomobject]@{
            Service    = Get-ServiceIdentity $script:Defaults.mongo.serviceName
            InstallDir = $(if ($mongoDir) { $mongoDir.FullName } else { $null })
            CfgPath    = $(if ($mongoDir) { Join-Path $mongoDir.FullName 'bin\mongod.cfg' } else { $null })
        }
        Redis = [pscustomobject]@{
            Service    = $rsvc
            InstallDir = $(if (Test-Path -LiteralPath $script:Defaults.redis.installRoot) { $script:Defaults.redis.installRoot } else { $null })
            ConfPath   = Join-Path $script:Defaults.redis.installRoot $script:Defaults.redis.configFile
        }
    }
}

function Get-DataPath {
    param([string]$Kind)
    Join-Path (Join-Path $script:Defaults.dataRoot 'data') $Kind
}

function Get-LogPath {
    param([string]$Kind)
    Join-Path (Join-Path $script:Defaults.dataRoot 'logs') $Kind
}

function Save-Rollback {
    param([string]$Kind, [hashtable]$Info)
    if (-not $script:RollbackFile) { $script:RollbackFile = Join-Path $script:Defaults.dataRoot 'rollback.json' }
    $data = [ordered]@{ updated = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') }
    if (Test-Path -LiteralPath $script:RollbackFile) {
        try { (Get-Content -LiteralPath $script:RollbackFile -Raw -Encoding UTF8 | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $data[$_.Name] = $_.Value } } catch { }
    }
    $data[$Kind] = $Info
    if ($WhatIf) { Write-Log ("[WhatIf] 写入回滚记录 {0}: {1}" -f $script:RollbackFile, $Kind) 'Cyan'; return }
    New-Item -ItemType Directory -Force -Path (Split-Path $script:RollbackFile) | Out-Null
    [IO.File]::WriteAllText($script:RollbackFile, ($data | ConvertTo-Json -Depth 5), (New-Object Text.UTF8Encoding($false)))
}

function Start-OwnService {
    param([string]$Name)
    $info = Get-ServiceIdentity $Name
    if (-not $WhatIf -and -not $info) { Write-Log ("  服务 {0} 不存在，无法启动" -f $Name) 'Red'; return }
    if ($info -and $info.State -eq 'Running') {
        # 配置刚被改写（端口/数据目录），已运行的进程仍在用旧配置 → 必须重启
        Write-Log ("  服务 {0} 已在运行，重启以应用新配置" -f $Name) 'Yellow'
        if ($WhatIf) { Write-Log ("[WhatIf] Restart-Service {0}" -f $Name) 'Cyan'; return }
        try {
            Restart-Service -Name $Name -Force -ErrorAction Stop
            Write-Log ("  已重启服务 {0}" -f $Name) 'Green'
        }
        catch {
            Write-Log ("  重启失败: {0}，改为停止后启动" -f $_.Exception.Message) 'Yellow'
            Stop-Service -Name $Name -Force -ErrorAction SilentlyContinue
            Start-Sleep -Seconds 2
            Start-Service -Name $Name -ErrorAction SilentlyContinue
            Write-Log ("  已重新启动服务 {0}" -f $Name) 'Green'
        }
        return
    }
    if ($WhatIf) { Write-Log ("[WhatIf] Start-Service {0}" -f $Name) 'Cyan'; return }
    try { Start-Service -Name $Name -ErrorAction Stop; Write-Log ("  已启动服务 {0}" -f $Name) 'Green' }
    catch { Write-Log ("  启动 {0} 失败: {1}" -f $Name, $_.Exception.Message) 'Red' }
}

function Install-MongoMsi {
    $msi = $script:MongoMaterial.Path
    $log = Join-Path (Get-LogPath 'mongo') 'msi-install.log'
    if (-not $WhatIf) { New-Item -ItemType Directory -Force -Path (Split-Path $log) | Out-Null }
    Invoke-External 'msiexec.exe' @('/i', $msi, '/qb', '/l*v', $log, 'SHOULD_INSTALL_COMPASS=0', 'ADDLOCAL=ServerService') | Out-Null
    Save-Rollback 'mongo' @{ service = $script:Defaults.mongo.serviceName; msi = $msi; dataPath = (Get-DataPath 'mongo') }
    # MSI 装完会以默认配置（端口 27017）自动启动服务；先停掉，
    # 否则 Start-Service 是空操作，服务会一直用旧配置
    if (-not $WhatIf) {
        $svc = Get-ServiceIdentity $script:Defaults.mongo.serviceName
        if ($svc -and $svc.State -eq 'Running') {
            Stop-Service -Name $script:Defaults.mongo.serviceName -Force -ErrorAction SilentlyContinue
            Write-Log '  已停止 MSI 默认启动的服务（待配置写入后再启动）'
        }
        # 那次默认启动会在 <安装目录>\data、\log 下写数据（可达数百 MB），我们的配置不用它们
        # 仅当目录是刚刚（10 分钟内）创建的才删，避开別人已有的数据
        foreach ($verDir in @(Get-ChildItem 'C:\Program Files\MongoDB\Server' -Directory -ErrorAction SilentlyContinue)) {
            foreach ($sub in @('data', 'log')) {
                $p = Join-Path $verDir.FullName $sub
                if (-not (Test-Path -LiteralPath $p)) { continue }
                $newest = (Get-ChildItem -LiteralPath $p -Recurse -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1)
                if ($newest -and $newest.LastWriteTime -gt (Get-Date).AddMinutes(-10)) {
                    Remove-Item -LiteralPath $p -Recurse -Force -ErrorAction SilentlyContinue
                    Write-Log ("  已清除 MSI 默认目录 {0}" -f $p)
                }
                else { Write-Log ("  保留已存在的 {0}（非本次安装创建）" -f $p) 'Yellow' }
            }
        }
    }
}

function Write-MongoCfg {
    $state = Get-InstallState
    $cfgPath = $state.Mongo.CfgPath
    if (-not $cfgPath -and $WhatIf) { $cfgPath = 'C:\Program Files\MongoDB\Server\<版本>\bin\mongod.cfg' }
    if (-not $cfgPath) { Write-Log '  未找到 MongoDB 安装目录，无法写入配置' 'Red'; return }
    $tpl = Get-Content -LiteralPath (Join-Path $script:Root 'config\mongod.cfg.template') -Raw -Encoding UTF8
    $cfg = $tpl.Replace('{DBPATH}', (Get-DataPath 'mongo')).Replace('{LOGPATH}', (Join-Path (Get-LogPath 'mongo') 'mongod.log')).Replace('{PORT}', "$script:MongoPort").Replace('{BINDIP}', $script:Defaults.mongo.bindIp).Replace('{SERVICE}', $script:Defaults.mongo.serviceName)
    if ($WhatIf) { Write-Log ("[WhatIf] 写入 {0}`n{1}" -f $cfgPath, $cfg) 'Cyan'; return }
    Backup-File $cfgPath | Out-Null
    New-Item -ItemType Directory -Force -Path (Get-DataPath 'mongo'), (Get-LogPath 'mongo') | Out-Null
    [IO.File]::WriteAllText($cfgPath, $cfg, (New-Object Text.UTF8Encoding($false)))
    Write-Log ("  已写入 {0} (port={1}, bindIp={2})" -f $cfgPath, $script:MongoPort, $script:Defaults.mongo.bindIp) 'Green'
    Save-Rollback 'mongo' @{ service = $script:Defaults.mongo.serviceName; cfg = $cfgPath; dataPath = (Get-DataPath 'mongo'); logPath = (Join-Path (Get-LogPath 'mongo') 'mongod.log') }
}

function Grant-MongoDataAcl {
    $account = $script:Defaults.mongo.serviceAccount
    $shortName = ($account -split '\\')[-1]      # NT AUTHORITY\NETWORK SERVICE -> NETWORK SERVICE
    foreach ($dir in @((Get-DataPath 'mongo'), (Get-LogPath 'mongo'))) {
        $rc = Invoke-External 'icacls.exe' @($dir, '/grant', "${account}:(OI)(CI)F", '/T')
        if ($WhatIf) { continue }
        # 账号名带空格，历史上这里因参数被拆开而静默失败，必须回读 ACL 验证
        $aclText = (& icacls.exe $dir 2>&1 | Out-String)
        if ($aclText -match [regex]::Escape($shortName)) {
            Write-Log ("  已授权 {0} → {1}" -f $account, $dir) 'Green'
        }
        else {
            Write-Log ("  授权失败: {0} 无法访问 {1}（icacls 退出码 {2}，服务将无法启动）" -f $account, $dir, $rc) 'Red'
        }
    }
}

function Install-RedisFiles {
    $target = $script:Defaults.redis.installRoot
    $zip = $script:RedisMaterial.Path
    if ($WhatIf) { Write-Log ("[WhatIf] 解压 {0} -> {1}" -f $zip, $target) 'Cyan'; return }
    $tmp = Join-Path $env:TEMP ('dh-env-redis-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    Expand-Archive -LiteralPath $zip -DestinationPath $tmp -Force
    $inner = Get-ChildItem $tmp -Directory | Select-Object -First 1
    New-Item -ItemType Directory -Force -Path $target | Out-Null
    Copy-Item -Path (Join-Path $inner.FullName '*') -Destination $target -Recurse -Force
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
    Write-Log ("  已解压到 {0}" -f $target) 'Green'
}

function Write-RedisConf {
    $conf = Join-Path $script:Defaults.redis.installRoot $script:Defaults.redis.configFile
    if (-not (Test-Path -LiteralPath $conf)) {
        if ($WhatIf) {
            $planned = (Get-DataPath 'redis') -replace '\\', '/'
            $plannedLog = (Get-LogPath 'redis') -replace '\\', '/'
            Write-Log ("[WhatIf] 计划修改 {0} → port {1} / bind {2} / dir {3} / logfile {4}/redis.log" -f $conf, $script:RedisPort, $script:Defaults.redis.bind, $planned, $plannedLog) 'Cyan'
            return
        }
        Write-Log '  未找到 redis.conf' 'Red'; return
    }
    $raw = Get-Content -LiteralPath $conf -Raw -Encoding UTF8
    $dataDir = (Get-DataPath 'redis') -replace '\\', '/'
    $logDir = (Get-LogPath 'redis') -replace '\\', '/'
    $new = $raw
    $new = [regex]::Replace($new, '(?m)^\s*port\s+\d+', "port $script:RedisPort")
    $new = [regex]::Replace($new, '(?m)^\s*bind\s+.*$', "bind $($script:Defaults.redis.bind)")
    $new = [regex]::Replace($new, '(?m)^\s*dir\s+.*$', "dir $dataDir")
    # 不能用 C:/a/b/../c 这种带 .. 的路径：msys2 版 redis-server 会报 Can't open the log file
    $new = [regex]::Replace($new, '(?m)^\s*logfile\s+.*$', "logfile $logDir/redis.log")
    if ($WhatIf) { Write-Log ("[WhatIf] 更新 {0} (port={1}, bind={2}, dir={3})" -f $conf, $script:RedisPort, $script:Defaults.redis.bind, $dataDir) 'Cyan'; return }
    Backup-File $conf | Out-Null
    New-Item -ItemType Directory -Force -Path (Get-DataPath 'redis'), (Get-LogPath 'redis') | Out-Null
    [IO.File]::WriteAllText($conf, $new, (New-Object Text.UTF8Encoding($false)))
    Write-Log ("  已更新 redis.conf (port={0}, bind={1}, dir={2})" -f $script:RedisPort, $script:Defaults.redis.bind, $dataDir) 'Green'
    Save-Rollback 'redis' @{ service = $script:Defaults.redis.serviceName; installRoot = $script:Defaults.redis.installRoot; conf = $conf; dataPath = (Get-DataPath 'redis') }
}

function Register-RedisService {
    $name = $script:Defaults.redis.serviceName
    $exe = Join-Path $script:Defaults.redis.installRoot $script:Defaults.redis.serviceWrapper
    $conf = Join-Path $script:Defaults.redis.installRoot $script:Defaults.redis.configFile
    if (Get-ServiceIdentity $name) {
        Write-Log ("  服务 {0} 已存在，删除后重建" -f $name) 'Yellow'
        Invoke-External 'sc.exe' @('stop', $name) -IgnoreExitCode | Out-Null
        Invoke-External 'sc.exe' @('delete', $name) -IgnoreExitCode | Out-Null
        if (-not $WhatIf) { Start-Sleep -Seconds 2 }
    }
    $bin = "`"$exe`" -c `"$conf`""
    if ($WhatIf) { Write-Log ("[WhatIf] New-Service -Name {0} -BinaryPathName {1} -StartupType Automatic" -f $name, $bin) 'Cyan'; return }
    New-Service -Name $name -BinaryPathName $bin -StartupType Automatic -DisplayName $name | Out-Null
    Write-Log ("  已注册服务 {0}" -f $name) 'Green'
}

# --------------------------------------------------------------------------- 卸载项（控制面板 / Geek）
# 方案 A：dh-env 本体不注册卸载项；MongoDB 用它官方自带的；Redis 由我们注册一个自包含的。
function Get-RedisArpKey { 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\dh-env-redis' }

function Write-RedisUninstallCmd {
    # 自包含：不依赖 dh-env 安装目录（它可能已被删除），卸载时只动 Redis 自己的东西
    $root = $script:Defaults.redis.installRoot
    $svc = $script:Defaults.redis.serviceName
    $file = Join-Path $root 'uninstall-redis.cmd'
    if ($WhatIf) { Write-Log ("[WhatIf] 生成 {0}" -f $file) 'Cyan'; return $file }
    $regPath = (Get-RedisArpKey) -replace '^HKLM:\\', 'HKLM\'
    $lines = @(
        '@echo off',
        'rem dh-env: uninstall Redis (service + program dir + this registry entry)',
        ('sc.exe stop {0}' -f $svc),
        ('sc.exe delete {0}' -f $svc),
        ('reg delete "{0}" /f >nul' -f $regPath),
        'cd /d "%TEMP%"',
        # 用 PowerShell 延迟删目录（等 redis 进程退出）：cmd 的 rd 在嵌套引号下会解析失败
        ('start "" powershell.exe -NoProfile -WindowStyle Hidden -Command "for($i=0;$i -lt 20;$i++){{ if(-not (Get-Process redis-server,RedisService -ErrorAction SilentlyContinue)){{break}}; Start-Sleep -Milliseconds 500 }}; Remove-Item -LiteralPath ''{0}'' -Recurse -Force"' -f $root)
    )
    [IO.File]::WriteAllText($file, ($lines -join "`r`n") + "`r`n", (New-Object Text.ASCIIEncoding))
    return $file
}

function Register-RedisArpEntry {
    $key = Get-RedisArpKey
    $root = $script:Defaults.redis.installRoot
    $cmdFile = Write-RedisUninstallCmd
    if ($WhatIf) { Write-Log ("[WhatIf] 写入卸载项 {0}  DisplayName=Redis 7.4.8 (DH)" -f $key) 'Cyan'; return }
    $sizeKb = 0
    if (Test-Path -LiteralPath $root) {
        $sizeKb = [int]((Get-ChildItem -LiteralPath $root -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum / 1KB)
    }
    New-Item -Path $key -Force | Out-Null
    $uninstall = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process ''{0}'' -Verb RunAs"' -f $cmdFile
    $pairs = [ordered]@{
        DisplayName        = 'Redis 7.4.8 (DH)'
        DisplayVersion     = '7.4.8'
        Publisher          = 'dh-env (redis-windows build)'
        InstallLocation    = $root
        InstallDate        = (Get-Date -Format 'yyyyMMdd')
        DisplayIcon        = (Join-Path $root 'redis-server.exe')
        UninstallString    = $uninstall
        QuietUninstallString = $uninstall
        NoModify           = 1
        NoRepair           = 1
        EstimatedSize      = $sizeKb
    }
    foreach ($k in $pairs.Keys) {
        $type = if ($pairs[$k] -is [int]) { 'DWord' } else { 'String' }
        New-ItemProperty -Path $key -Name $k -Value $pairs[$k] -PropertyType $type -Force | Out-Null
    }
    Write-Log ("  已写入卸载项: Redis 7.4.8 (DH)  ({0} KB)" -f $sizeKb) 'Green'
}

function Unregister-RedisArpEntry {
    $key = Get-RedisArpKey
    if (-not (Test-Path $key)) { return }
    if ($WhatIf) { Write-Log ("[WhatIf] 删除卸载项 {0}" -f $key) 'Cyan'; return }
    Remove-Item -Path $key -Recurse -Force -ErrorAction SilentlyContinue
    if (-not (Test-Path $key)) { Write-Log '  已移除卸载项: Redis 7.4.8 (DH)' 'Green' }
}

function Stop-OwnService {
    param([string]$Name, [string[]]$MustMatchPath)
    $svc = Get-ServiceIdentity $Name
    if (-not $svc) { Write-Log ("  服务 {0} 不存在" -f $Name) 'DarkGray'; return $true }
    $owned = $false
    foreach ($p in $MustMatchPath) { if ($svc.Exe -like "$p*") { $owned = $true } }
    if (-not $owned) {
        Write-Log ("  服务 {0} 不属于 dh-env 安装路径（{1}），跳过不处理" -f $Name, $svc.Exe) 'Yellow'
        return $false
    }
    if ($svc.State -eq 'Running' -and -not $WhatIf) { Stop-Service -Name $Name -Force -ErrorAction SilentlyContinue; Write-Log ("  已停止 {0}" -f $Name) 'Green' }
    elseif ($WhatIf) { Write-Log ("[WhatIf] Stop-Service {0}" -f $Name) 'Cyan' }
    return $true
}
# --------------------------------------------------------------------------- install / uninstall / service control
function Invoke-Install {
    $Defaults = $script:Defaults
    $MongoPort = $script:MongoPort
    $RedisPort = $script:RedisPort

    if (-not (Test-Admin) -and -not $WhatIf) { Write-Log '需要管理员权限：请用 run-deploy.cmd 双击运行，或以管理员身份打开 PowerShell。' 'Red'; exit 10 }
    if ($Only -contains 'mongo' -and -not (Assert-MaterialHash $script:MongoMaterial)) { exit 20 }
    if ($Only -contains 'redis' -and -not (Assert-MaterialHash $script:RedisMaterial)) { exit 20 }
    if ($Only -contains 'dotnet') {
        $missing = @()
        foreach ($p in $script:Defaults.dotnet.packages) { if (-not (Get-DotNetPackagePath $p)) { $missing += $p.label } }
        if ($missing) { Write-Log ('  .NET 物料缺失: ' + ($missing -join ', ')) 'Red'; exit 20 }
    }
    # (1) 端口占用：只报告，绝不替用户停任何进程 ------------------------
    # （仅在需要装 mongo/redis 时检查）
    $busy = @()
    if ($Only -contains 'mongo' -or $Only -contains 'redis') {
        foreach ($port in @($MongoPort, $RedisPort)) { $busy += (Get-PortOwner $port) }
    }
    if ($busy) {
        Write-Log ''
        Write-Log '以下端口已被占用：' 'Yellow'
        foreach ($o in ($busy | Sort-Object Port, Address -Unique)) {
            $who = if ($o.Process -eq 'wslrelay') { 'WSL 端口转发（WSL 内的容器/服务在监听）' }
                   elseif ($o.Path) { "{0}  {1}" -f $o.Process, $o.Path }
                   else { $o.Process }
            Write-Log ("  • {0}:{1}  PID={2}  {3}" -f $o.Address, $o.Port, $o.PID, $who) 'Yellow'
        }
        $msg = "端口被占用时，安装后的服务将无法启动。`n`n若占用者是 WSL / Docker 里的 MongoDB / Redis，请先自行处理（例如 docker stop mongodb redis、wsl --shutdown）—— dh-env 不会替你停止任何进程。`n`n是否仍然继续安装？"
        if (-not (Confirm-Action $msg)) { Write-Log '用户选择中止（端口未释放）。' 'Yellow'; exit 12 }
    }

    # (3) 已安装 ----------------------------------------------------------
    $state = Get-InstallState
    $desc = @()
    if ($state.Mongo.Service -or $state.Mongo.InstallDir) {
        $desc += ("  • MongoDB: 服务 {0} / 目录 {1}" -f $(if ($state.Mongo.Service) { $state.Mongo.Service.State } else { '未注册' }), $state.Mongo.InstallDir)
    }
    if ($state.Redis.Service -or $state.Redis.InstallDir) {
        $desc += ("  • Redis  : 服务 {0} / 目录 {1}" -f $(if ($state.Redis.Service) { $state.Redis.Service.State } else { '未注册' }), $state.Redis.InstallDir)
    }
    $overwrite = $false
    if ($desc.Count -gt 0) {
        $msg = "检测到已安装：`n" + ($desc -join "`n") + "`n`n是否覆盖安装（重新安装并覆盖配置）？`n数据目录保留在: $($Defaults.dataRoot)`n`n选「否」 = 仅校正配置（等价 -Repair）"
        $overwrite = Confirm-Action $msg
    }

    # (4) 步骤 -------------------------------------------------------------
    $steps = @()
    if ($Only -contains 'mongo') {
        if ($overwrite -and $state.Mongo.Service) {
            $steps += @{ Name = '卸载旧 MongoDB'; Run = { Invoke-External 'msiexec.exe' @('/x', $script:MongoMaterial.Path, '/qb') -IgnoreExitCode | Out-Null } }
        }
        if ($overwrite -or -not $state.Mongo.InstallDir) {
            $steps += @{ Name = '安装 MongoDB 6.0.3'; Run = { Install-MongoMsi } }
        }
        $steps += @{ Name = '生成 mongod.cfg'; Run = { Write-MongoCfg } }
        $steps += @{ Name = '授权数据目录'; Run = { Grant-MongoDataAcl } }
        $steps += @{ Name = '启动 MongoDB 服务'; Run = { Start-OwnService $script:Defaults.mongo.serviceName } }    }
    if ($Only -contains 'redis') {
        if ($overwrite -and $state.Redis.Service) {
            $steps += @{ Name = '注销旧 Redis 服务'; Run = {
                    Invoke-External 'sc.exe' @('stop', $script:Defaults.redis.serviceName) -IgnoreExitCode | Out-Null
                    Invoke-External 'sc.exe' @('delete', $script:Defaults.redis.serviceName) -IgnoreExitCode | Out-Null
                } }
        }
        if ($overwrite -or -not $state.Redis.InstallDir) {
            $steps += @{ Name = '解压 Redis 7.4.8'; Run = { Install-RedisFiles } }
        }
        $steps += @{ Name = '写入 redis.conf'; Run = { Write-RedisConf } }
        $steps += @{ Name = '注册 Redis 服务'; Run = { Register-RedisService } }
        $steps += @{ Name = '写入卸载项 (Redis)'; Run = { Register-RedisArpEntry } }
        $steps += @{ Name = '启动 Redis 服务'; Run = { Start-OwnService $script:Defaults.redis.serviceName } }
    }
    if ($Only -contains 'dotnet') {
        $steps += @{ Name = '安装 .NET 运行时 (6/8/10)'; Run = { Install-DotNetRuntimes } }
    }
    if ($steps.Count -eq 0) { Write-Log '没有需要执行的步骤。' 'Yellow'; return }

    Write-Log ''
    Write-Log ("开始执行 {0} 个步骤..." -f $steps.Count) 'White'
    Write-Step ("TOTAL|{0}" -f $steps.Count)
    $i = 0
    foreach ($s in $steps) {
        $i++
        Write-Step ("BEGIN|{0}" -f $s.Name)
        Write-Log ("[{0}/{1}] {2}" -f $i, $steps.Count, $s.Name) 'Cyan'
        & $s.Run
        Write-Step ("DONE|{0}" -f $s.Name)
    }
    Write-Step 'FINISH|0'

    $want = @()
    if ($Only -contains 'mongo') { $want += @{ Component = 'mongo'; Name = 'MongoDB'; Port = $MongoPort } }
    if ($Only -contains 'redis') { $want += @{ Component = 'redis'; Name = 'Redis'; Port = $RedisPort } }
    if ($want.Count -gt 0) {
        Write-Log ''
        Write-Log '实例自检（端口必须由本机安装的实例在服务）:' 'White'
    }
    $dead = @()
    foreach ($w in $want) {
        $chk = $null
        for ($i = 0; $i -lt 15; $i++) {
            $chk = Test-OurInstance -Component $w.Component -Port $w.Port
            if ($chk.Ok -or $WhatIf) { break }
            Start-Sleep -Seconds 1
        }
        Write-Log ("  {0} 127.0.0.1:{1}  {2}" -f $w.Name, $w.Port, $chk.Message) $(if ($chk.Ok) { 'Green' } else { 'Red' })
        if (-not $chk.Ok) {
            # 把组件自己的日志尾部打出来（bind 失败 / 启动错误 就在这里）
            $tailLog = if ($w.Component -eq 'mongo') { Join-Path (Get-LogPath 'mongo') 'mongod.log' } else { Join-Path (Get-LogPath 'redis') 'redis.log' }
            if (Test-Path -LiteralPath $tailLog) {
                Write-Log ("    {0} 末尾:" -f (Split-Path $tailLog -Leaf)) 'Yellow'
                Get-Content -LiteralPath $tailLog -Tail 4 -ErrorAction SilentlyContinue | ForEach-Object { Write-Log ('      ' + $_) 'DarkYellow' }
            }
            $dead += $w.Name
        }
    }
    if ($dead) {
        Write-Log ("  结论：{0} 未由本机实例服务（端口可能被 WSL 转发 / Docker 或其它程序占用）" -f ($dead -join '/')) 'Red'
        if (-not $WhatIf) { exit 31 }
    }

    if ($Only -contains 'dotnet') {
        Write-Log ''
        Write-Log '.NET 运行时自检:' 'White'
        $missingRuntime = @()
        foreach ($p in $script:Defaults.dotnet.packages) {
            $v = Get-DotNetInstalledVersion -Kind $p.kind -Major $p.major
            Write-Log ("  {0,-34} {1}" -f $p.label, $(if ($v) { "已安装 ({0})" -f $v } else { '未安装' })) $(if ($v) { 'Green' } else { 'Red' })
            if (-not $v) { $missingRuntime += $p.label }
        }
        if ($missingRuntime) {
            Write-Log ("  结论：{0} 未安装成功" -f ($missingRuntime -join ', ')) 'Red'
            if (-not $WhatIf) { exit 31 }
        }
    }

    foreach ($c in (Get-ProjectConfigState $Defaults $MongoPort $RedisPort)) {
        if (-not $c.Exists) { continue }
        Write-Log ("  配置 {0}: {1}" -f $c.File, $(if ($c.Ok) { '一致' } else { '不一致（可用 -Action config -Apply 写入）' })) $(if ($c.Ok) { 'Green' } else { 'Yellow' })
    }
    if (-not $WhatIf) { Write-Log '安装完成。建议执行: .\deploy.ps1 -Action verify' 'Green' }
}

function Invoke-Uninstall {
    $Defaults = $script:Defaults
    if (-not (Test-Admin) -and -not $WhatIf) { Write-Log '需要管理员权限。' 'Red'; exit 10 }
    $state = Get-InstallState

    $targets = @()
    if ($Only -contains 'mongo' -and ($state.Mongo.Service -or $state.Mongo.InstallDir)) { $targets += 'mongo' }
    if ($Only -contains 'redis' -and ($state.Redis.Service -or $state.Redis.InstallDir)) { $targets += 'redis' }
    if ($targets.Count -eq 0) { Write-Log '未检测到 dh-env 安装的组件，无需卸载。' 'Yellow'; return }

    $list = ($targets | ForEach-Object { "  • $_" }) -join "`n"
    $msg = "将要卸载：`n$list`n`n数据目录默认保留: $($Defaults.dataRoot)`n（使用 -PurgeData 可一并删除数据）`n`n确认继续？"
    if (-not (Confirm-Action $msg)) { Write-Log '用户取消卸载。' 'Yellow'; return }

    if ($targets -contains 'redis') {
        Write-Log '[1] 停止并注销 Redis 服务' 'Cyan'
        Stop-OwnService -Name $Defaults.redis.serviceName -MustMatchPath @($Defaults.redis.installRoot) | Out-Null
        Invoke-External 'sc.exe' @('delete', $Defaults.redis.serviceName) -IgnoreExitCode | Out-Null
        if ($state.Redis.InstallDir) {
            Write-Log ("[2] 删除程序目录 {0}（数据目录不受影响）" -f $state.Redis.InstallDir) 'Cyan'
            if ($WhatIf) { Write-Log ("[WhatIf] Remove-Item {0} -Recurse" -f $state.Redis.InstallDir) 'Cyan' }
            else { Remove-Item -LiteralPath $state.Redis.InstallDir -Recurse -Force -ErrorAction SilentlyContinue }
        }
        Unregister-RedisArpEntry
    }

    if ($targets -contains 'mongo') {
        Write-Log '[3] 停止 MongoDB 服务并卸载 MSI' 'Cyan'
        Stop-OwnService -Name $Defaults.mongo.serviceName -MustMatchPath @('C:\Program Files\MongoDB') | Out-Null
        $msi = $script:MongoMaterial.Path
        if ($msi) {
            Invoke-External 'msiexec.exe' @('/x', $msi, '/qb') -IgnoreExitCode | Out-Null
        }
        else {
            Write-Log '  物料缺失，改用注册表中的 MongoDB 卸载项' 'Yellow'
            $arp = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue |
                   Where-Object { $_.DisplayName -like 'MongoDB*' } | Select-Object -First 1
            if ($arp -and $arp.UninstallString -match '\{[0-9A-Fa-f-]+\}') {
                Invoke-External 'msiexec.exe' @('/x', $Matches[0], '/qb') -IgnoreExitCode | Out-Null
            }
            else { Write-Log '  未找到 MongoDB 卸载项，跳过 MSI 卸载' 'Yellow' }
        }

        # MSI 卸载是异步收尾的：等几秒再清我们写的 *.bak 与已被卸空的目录
        if (-not $WhatIf) {
            Start-Sleep -Seconds 4
            foreach ($verDir in @(Get-ChildItem 'C:\Program Files\MongoDB\Server' -Directory -ErrorAction SilentlyContinue)) {
                $baks = @(Get-ChildItem -LiteralPath (Join-Path $verDir.FullName 'bin') -Filter '*.bak' -ErrorAction SilentlyContinue)
                foreach ($f in $baks) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue }
                if ($baks.Count -gt 0) { Write-Log ("  已清理 {0} 个配置备份 (*.bak)" -f $baks.Count) }
                $binGone = -not (Test-Path -LiteralPath (Join-Path $verDir.FullName 'bin\mongod.exe'))
                $files = @(Get-ChildItem -LiteralPath $verDir.FullName -Recurse -File -ErrorAction SilentlyContinue)
                if ($binGone -and $files.Count -eq 0) {
                    Remove-Item -LiteralPath $verDir.FullName -Recurse -Force -ErrorAction SilentlyContinue
                    Write-Log ("  已清理空目录 {0}" -f $verDir.FullName)
                }
            }
            $top = 'C:\Program Files\MongoDB'
            if ((Test-Path -LiteralPath $top) -and -not (Get-ChildItem -LiteralPath $top -Recurse -File -ErrorAction SilentlyContinue)) {
                Remove-Item -LiteralPath $top -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    if ($PurgeData) {
        Write-Log ("[4] -PurgeData 指定，删除数据根目录 {0}" -f $Defaults.dataRoot) 'Cyan'
        if ($WhatIf) { Write-Log ("[WhatIf] Remove-Item {0} -Recurse" -f $Defaults.dataRoot) 'Cyan' }
        else { Remove-Item -LiteralPath $Defaults.dataRoot -Recurse -Force -ErrorAction SilentlyContinue }
        # MSI 默认配置可能在安装目录下留了 data/log（卸载 MSI 不会清），
        # 里面是数据库文件，因此只在明确 -PurgeData 时才删
        foreach ($verDir in @(Get-ChildItem 'C:\Program Files\MongoDB\Server' -Directory -ErrorAction SilentlyContinue)) {
            $sizeBytes = 0
            foreach ($sub in @('data', 'log')) {
                $p = Join-Path $verDir.FullName $sub
                if (-not (Test-Path -LiteralPath $p)) { continue }
                $sizeBytes += (Get-ChildItem -LiteralPath $p -Recurse -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum
                if ($WhatIf) { Write-Log ("[WhatIf] Remove-Item {0} -Recurse" -f $p) 'Cyan'; continue }
                Remove-Item -LiteralPath $p -Recurse -Force -ErrorAction SilentlyContinue
            }
            if ($sizeBytes -gt 0) { Write-Log ("    已清理 MSI 残留目录 {0}（{1:N1} MB）" -f $verDir.FullName, ($sizeBytes / 1MB)) 'Green' }
            if (-not $WhatIf) {
                # 程序文件已被 MSI 删除时，剩下只有我们写的 .bak，一并清掉
                if (-not (Test-Path -LiteralPath (Join-Path $verDir.FullName 'bin\mongod.exe'))) {
                    Remove-Item -LiteralPath $verDir.FullName -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }
    else { Write-Log ("[4] 保留数据目录: {0}" -f $Defaults.dataRoot) 'Green' }

    if ($Only -contains 'dotnet') {
        Write-Log ''
        Write-Log '.NET 运行时：由各自的官方卸载条目移除（控制面板 / Geek），本工具不做处理。' 'Gray'
    }

    Write-Log ''
    Write-Log '残留检查:' 'White'
    foreach ($n in @($Defaults.mongo.serviceName, $Defaults.redis.serviceName)) {
        $s = Get-ServiceIdentity $n
        Write-Log ("  服务 {0}: {1}" -f $n, $(if ($s) { '仍存在（请检查）' } else { '已移除' })) $(if ($s) { 'Yellow' } else { 'Green' })
    }
}

function Invoke-ServiceAction {
    param([string]$Op)
    if (-not (Test-Admin) -and -not $WhatIf) { Write-Log '需要管理员权限。' 'Red'; exit 10 }
    $targets = @()
    if ($Only -contains 'mongo') { $targets += @{ Name = $script:Defaults.mongo.serviceName; Paths = @('C:\Program Files\MongoDB') } }
    if ($Only -contains 'redis') { $targets += @{ Name = $script:Defaults.redis.serviceName; Paths = @($script:Defaults.redis.installRoot) } }

    foreach ($t in $targets) {
        $info = Get-ServiceIdentity $t.Name
        if (-not $info) { Write-Log ("  服务 {0} 不存在" -f $t.Name) 'DarkGray'; continue }
        $owned = $false
        foreach ($p in $t.Paths) { if ($info.Exe -like "$p*") { $owned = $true } }
        if (-not $owned) { Write-Log ("  跳过（不属于 dh-env）: {0} -> {1}" -f $t.Name, $info.Exe) 'Yellow'; continue }
        switch ($Op) {
            'start' { Invoke-External 'sc.exe' @('start', $t.Name) -IgnoreExitCode | Out-Null }
            'stop' { Invoke-External 'sc.exe' @('stop', $t.Name) -IgnoreExitCode | Out-Null }
            'restart' {
                Invoke-External 'sc.exe' @('stop', $t.Name) -IgnoreExitCode | Out-Null
                if (-not $WhatIf) { Start-Sleep -Seconds 3 }
                Invoke-External 'sc.exe' @('start', $t.Name) -IgnoreExitCode | Out-Null
            }
        }
    }
}

$defaults = Get-Defaults
if ($MongoPort -eq 0) { $MongoPort = [int]$defaults.mongo.port }
if ($RedisPort -eq 0) { $RedisPort = [int]$defaults.redis.port }
if ($DataRoot) { $defaults.dataRoot = $DataRoot }
if ($RedisInstallRoot) { $defaults.redis.installRoot = $RedisInstallRoot }

# 环境自愈：父进程（pwsh 7 / 某些启动器）会把 PS7 的模块路径传进来，导致 5.1 无法自动加载核心模块
if ($PSVersionTable.PSVersion.Major -le 5) {
    $p7 = @($env:PSModulePath -split ';' | Where-Object { $_ -match 'PowerShell\\7|WindowsApps\\Microsoft\.PowerShell' })
    if ($p7) {
        $env:PSModulePath = @(
            (Join-Path $env:USERPROFILE 'Documents\WindowsPowerShell\Modules'),
            (Join-Path ${env:ProgramFiles} 'WindowsPowerShell\Modules'),
            (Join-Path $env:windir 'system32\WindowsPowerShell\v1.0\Modules')
        ) -join ';'
    }
}

# SHA-256 不依赖模块自动加载（Get-FileHash 在某些环境下不可用）
function Get-Sha256 {
    param([string]$Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $fs = [System.IO.File]::OpenRead($Path)
        try { return ([BitConverter]::ToString($sha.ComputeHash($fs)) -replace '-', '') }
        finally { $fs.Dispose() }
    }
    finally { $sha.Dispose() }
}

# -Only 合法性校验（日志已初始化，失败也有记录）
$badOnly = @($Only | Where-Object { $_ -notin @('mongo', 'redis', 'dotnet') })
if ($badOnly) {
    Write-Log ("参数 -Only 只能是 mongo/redis/dotnet，收到: " + ($badOnly -join ',')) 'Red'
    Write-Step 'FINISH|1'
    exit 2
}

Write-Step 'BEGIN|初始化'

$mongoMaterial = Resolve-Material $defaults 'mongoMsi'
$redisMaterial = Resolve-Material $defaults 'redisZip'

$script:Defaults = $defaults
$script:MongoPort = $MongoPort
$script:RedisPort = $RedisPort
$script:MongoMaterial = $mongoMaterial
$script:RedisMaterial = $redisMaterial

Write-Log ("dh-env  |  Action={0}  Only={1}  mongo={2}:{3}  redis={4}:{5}" -f $Action, ($Only -join ','), '127.0.0.1', $MongoPort, '127.0.0.1', $RedisPort) 'White'
Write-Log ("数据根目录: {0}{1}" -f $defaults.dataRoot, $(if ($WhatIf) { '   [WhatIf 预演模式：不会改动系统]' } else { '' })) 'White'

switch ($Action) {
    'check' {
        Write-Log '--- 物料完整性 ---' 'White'
        $okM = Assert-MaterialHash $mongoMaterial
        $okR = Assert-MaterialHash $redisMaterial
        Show-EnvironmentReport $defaults $MongoPort $RedisPort
        Write-Log ''
        if ($okM -and $okR) { Write-Log '结论: 检测完成，物料完整。' 'Green'; exit 0 }
        Write-Log '结论: 物料不完整（见上）。' 'Red'; exit 20
    }

    'status' {
        Show-EnvironmentReport $defaults $MongoPort $RedisPort
        exit 0
    }

    'verify' {
        Write-Log '--- 连通性验证（校验应答方是否为本机实例）---' 'White'
        $fail = 0
        $items = @(
            @{ Component = 'mongo'; Name = 'MongoDB'; Port = $MongoPort },
            @{ Component = 'redis'; Name = 'Redis'; Port = $RedisPort }
        )
        foreach ($item in $items) {
            $chk = Test-OurInstance -Component $item.Component -Port $item.Port
            Write-Log ("  {0} 127.0.0.1:{1}  {2}" -f $item.Name, $item.Port, $chk.Message) $(if ($chk.Ok) { 'Green' } else { 'Red' })
            if (-not $chk.Ok) { $fail++ }
        }

        if ($Only -contains 'dotnet') {
            Write-Log ''
            Write-Log '--- .NET 运行时 ---' 'White'
            foreach ($p in $defaults.dotnet.packages) {
                $v = Get-DotNetInstalledVersion -Kind $p.kind -Major $p.major
                Write-Log ("  {0,-34} {1}" -f $p.label, $(if ($v) { "已安装 ({0})" -f $v } else { '未安装' })) $(if ($v) { 'Green' } else { 'Red' })
                if (-not $v) { $fail++ }
            }
        }

        Write-Log ''
        foreach ($c in (Get-ProjectConfigState $defaults $MongoPort $RedisPort)) {
            if (-not $c.Exists) { continue }
            Write-Log ("  配置 {0}: {1}" -f $c.File, $(if ($c.Ok) { '一致' } else { '不一致' })) $(if ($c.Ok) { 'Green' } else { 'Yellow' })
        }
        if ($fail -eq 0) { Write-Log '结论: 验证通过。' 'Green'; exit 0 }
        Write-Log ("结论: {0} 项未通过。" -f $fail) 'Red'; exit 30
    }

    'config' {
        if ($Apply) { Set-ProjectConfig $defaults $MongoPort $RedisPort }
        else {
            Write-Log '--- 仅校验（加 -Apply 才会写入）---' 'White'
            foreach ($c in (Get-ProjectConfigState $defaults $MongoPort $RedisPort)) {
                if ($c.Exists) { Write-Log ("  {0}: mongo={1} redis=[{2}] {3}" -f $c.File, $c.Mongo, $c.Redis, $(if ($c.Ok) { '一致' } else { '不一致' })) }
            }
        }
        exit 0
    }

    'install' {
        Invoke-Install
        exit 0
    }

    'uninstall' {
        Invoke-Uninstall
        exit 0
    }

    'start' { Invoke-ServiceAction 'start'; exit 0 }
    'stop' { Invoke-ServiceAction 'stop'; exit 0 }
    'restart' { Invoke-ServiceAction 'restart'; exit 0 }
}
