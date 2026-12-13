param(
  [string]$BindHost = "",
  [int]$Port = 0,
  [string]$PublicUrl = "",
  [string]$TrustedHosts = "",
  [string]$Profile = "workfollow-web",
  [string]$LogFile = "",
  [int]$LogMaxMB = 20,
  [int]$LogKeep = 5
)

$ErrorActionPreference = "Stop"
$Dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$logMaxBytes = [long]([Math]::Max(1, $LogMaxMB)) * 1MB
$logKeepCount = [Math]::Max(1, $LogKeep)
$logEncoding = New-Object System.Text.UTF8Encoding($false)

function Rotate-LogFile([string]$Path, [long]$MaxBytes, [int]$Keep) {
  if ([string]::IsNullOrWhiteSpace($Path) -or $MaxBytes -le 0) { return }
  if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return }
  try {
    $len = (Get-Item -LiteralPath $Path).Length
    if ($len -lt $MaxBytes) { return }
    if ($Keep -lt 1) {
      Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
      return
    }
    $oldest = "$Path.$Keep"
    if (Test-Path -LiteralPath $oldest -PathType Leaf) {
      Remove-Item -LiteralPath $oldest -Force -ErrorAction SilentlyContinue
    }
    for ($i = $Keep - 1; $i -ge 1; $i--) {
      $src = "$Path.$i"
      $dst = "$Path." + ($i + 1)
      if (Test-Path -LiteralPath $src -PathType Leaf) {
        Move-Item -LiteralPath $src -Destination $dst -Force -ErrorAction SilentlyContinue
      }
    }
    Move-Item -LiteralPath $Path -Destination "$Path.1" -Force -ErrorAction SilentlyContinue
  } catch {
    # Ignore transient lock errors; next line or restart will retry rotation.
  }
}

function Append-StartupLog([string]$Line) {
  if ([string]::IsNullOrWhiteSpace($LogFile)) { return }
  try {
    $parent = Split-Path -Parent $LogFile
    if ($parent) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    Rotate-LogFile $LogFile $logMaxBytes $logKeepCount
    [System.IO.File]::AppendAllText($LogFile, "$Line`r`n", $logEncoding)
  } catch {}
}

function Write-BridgeInfo([string]$Line) {
  if ([string]::IsNullOrWhiteSpace($LogFile)) {
    Write-Host $Line
  } else {
    Append-StartupLog $Line
  }
}

trap {
  if (-not [string]::IsNullOrWhiteSpace($LogFile)) {
    $stamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    Append-StartupLog "[$stamp] [ERROR] $($_.Exception.Message)"
  }
  break
}
if (-not $env:WF_DSH_BRIDGE_CONFIG) { $env:WF_DSH_BRIDGE_CONFIG = Join-Path $Dir "bridge.json" }
$env:WF_DSH_BRIDGE_PLUGIN = Join-Path $Dir "workfollow-bridge.mjs"
# Always isolate DSH_HOME from desktop DSH (~/.dsh or global env DSH_HOME) to prevent workspace mixing & file locks.
$env:DSH_HOME = if ($env:WF_DSH_HOME) { $env:WF_DSH_HOME } else { Join-Path $Dir ".dsh-home" }
$env:DSH_PERMISSION_MODE = "read-only"

if (-not (Test-Path $env:WF_DSH_BRIDGE_CONFIG)) {
  Write-Error "未找到配置文件：$($env:WF_DSH_BRIDGE_CONFIG)。请先复制 bridge.example.json 为 bridge.json 并修改内网 IP、令牌与实际工作区的目录路径。"
}

$cfg = Get-Content -Raw -Encoding UTF8 $env:WF_DSH_BRIDGE_CONFIG | ConvertFrom-Json

function Resolve-NpmPackageEntry([string]$pkgDir) {
  if ([string]::IsNullOrWhiteSpace($pkgDir)) { return $null }
  $pkgJsonPath = Join-Path $pkgDir "package.json"
  if (-not (Test-Path -LiteralPath $pkgJsonPath -PathType Leaf)) { return $null }
  try {
    $pkg = Get-Content -Raw -Encoding UTF8 $pkgJsonPath | ConvertFrom-Json
    $binRel = $null
    if ($pkg.bin -is [string]) {
      $binRel = $pkg.bin
    } elseif ($pkg.bin -and $pkg.bin.dsh) {
      $binRel = [string]$pkg.bin.dsh
    }
    if (-not [string]::IsNullOrWhiteSpace($binRel)) {
      $entry = Join-Path $pkgDir $binRel
      if (Test-Path -LiteralPath $entry -PathType Leaf) {
        return (Resolve-Path -LiteralPath $entry).Path
      }
    }
  } catch {
    return $null
  }
  return $null
}

function Resolve-DshLaunch([string]$configuredBin) {
  $nodeCmd = Get-Command node.exe -CommandType Application -ErrorAction SilentlyContinue
  $nodeExe = if ($nodeCmd) { $nodeCmd.Source } else { $null }

  # 1. Explicit override via env var or bridge.json dsh_bin
  $explicit = if (-not [string]::IsNullOrWhiteSpace($env:DSH_BIN)) { $env:DSH_BIN.Trim() } elseif (-not [string]::IsNullOrWhiteSpace($configuredBin)) { $configuredBin.Trim() } else { "" }
  if ($explicit) {
    if (-not (Test-Path -LiteralPath $explicit -PathType Leaf)) {
      Write-Error "指定的 DSH 可执行文件不存在：$explicit"
    }
    $resolved = (Resolve-Path -LiteralPath $explicit).Path
    if ($resolved -match '\.(m?c?js)$') {
      if (-not $nodeExe) { Write-Error "运行 $resolved 需要本机安装 node.exe。" }
      return @{ Executable = $nodeExe; PrefixArgs = @($resolved); Display = "$nodeExe $resolved"; IsStandaloneExe = $false }
    }
    return @{ Executable = $resolved; PrefixArgs = @(); Display = $resolved; IsStandaloneExe = $false }
  }

  # 2. Local npm runtime next to bridge or sibling workfollow-dsh-runtime
  $localCandidates = @(
    (Join-Path $Dir "node_modules\.bin\dsh.cmd"),
    (Join-Path $Dir "runtime\node_modules\.bin\dsh.cmd"),
    (Join-Path (Split-Path -Parent $Dir) "workfollow-dsh-runtime\node_modules\.bin\dsh.cmd")
  )
  foreach ($cand in $localCandidates) {
    if (Test-Path -LiteralPath $cand -PathType Leaf) {
      $resolved = (Resolve-Path -LiteralPath $cand).Path
      return @{ Executable = $resolved; PrefixArgs = @(); Display = $resolved; IsStandaloneExe = $false }
    }
  }

  # 3. System npm global install (@deepseek-ai/dsh) - preferred over standalone pkg dsh.exe
  $npmCmd = Get-Command npm.cmd -CommandType Application -ErrorAction SilentlyContinue
  if (-not $npmCmd) { $npmCmd = Get-Command npm -ErrorAction SilentlyContinue }

  $prefixDirs = New-Object System.Collections.Generic.List[string]
  if ($npmCmd) {
    try {
      $prefix = (& $npmCmd.Source prefix -g 2>$null | Select-Object -First 1)
      if (-not [string]::IsNullOrWhiteSpace($prefix)) { $prefixDirs.Add($prefix.Trim()) }
    } catch {}
  }
  foreach ($fallbackDir in @(
    $(if ($env:APPDATA) { Join-Path $env:APPDATA "npm" }),
    $(if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA "npm" }),
    $(if ($env:ProgramFiles) { Join-Path $env:ProgramFiles "nodejs" }),
    $(if ($env:USERPROFILE) { Join-Path $env:USERPROFILE "AppData\Roaming\npm" })
  )) {
    if (-not [string]::IsNullOrWhiteSpace($fallbackDir) -and -not $prefixDirs.Contains($fallbackDir)) {
      $prefixDirs.Add($fallbackDir)
    }
  }

  foreach ($pdir in $prefixDirs) {
    $cmdPath = Join-Path $pdir "dsh.cmd"
    if (Test-Path -LiteralPath $cmdPath -PathType Leaf) {
      $resolved = (Resolve-Path -LiteralPath $cmdPath).Path
      return @{ Executable = $resolved; PrefixArgs = @(); Display = $resolved; IsStandaloneExe = $false }
    }
    $pkgEntry = Resolve-NpmPackageEntry (Join-Path $pdir "node_modules\@deepseek-ai\dsh")
    if ($pkgEntry -and $nodeExe) {
      return @{ Executable = $nodeExe; PrefixArgs = @($pkgEntry); Display = "$nodeExe $pkgEntry"; IsStandaloneExe = $false }
    }
  }

  if ($npmCmd -and $nodeExe) {
    try {
      $npmRoot = (& $npmCmd.Source root -g 2>$null | Select-Object -First 1)
      if (-not [string]::IsNullOrWhiteSpace($npmRoot)) {
        $pkgEntry = Resolve-NpmPackageEntry (Join-Path $npmRoot.Trim() "@deepseek-ai\dsh")
        if ($pkgEntry) {
          return @{ Executable = $nodeExe; PrefixArgs = @($pkgEntry); Display = "$nodeExe $pkgEntry"; IsStandaloneExe = $false }
        }
      }
    } catch {}
  }

  # 4. PATH candidates: prefer npm .cmd/.ps1 shims over standalone dsh.exe (which can hit D:\snapshot koffi.node bug)
  $allCmds = @(Get-Command dsh -All -ErrorAction SilentlyContinue | Where-Object { $_.Source })
  foreach ($c in $allCmds) {
    if ($c.Source -match '\.(cmd|bat|ps1)$') {
      return @{ Executable = $c.Source; PrefixArgs = @(); Display = $c.Source; IsStandaloneExe = $false }
    }
  }
  foreach ($c in $allCmds) {
    $parent = Split-Path -Parent $c.Source
    if ((Test-Path (Join-Path $parent "node_modules\@deepseek-ai\dsh")) -or (Test-Path (Join-Path (Split-Path -Parent $parent) "node_modules\@deepseek-ai\dsh"))) {
      return @{ Executable = $c.Source; PrefixArgs = @(); Display = $c.Source; IsStandaloneExe = $false }
    }
  }
  if ($allCmds.Count -gt 0) {
    return @{ Executable = $allCmds[0].Source; PrefixArgs = @(); Display = $allCmds[0].Source; IsStandaloneExe = $true }
  }

  Write-Error "未找到 dsh 命令，请先使用 npm 安装 DeepSeek Harness CLI（推荐：npm i -g @deepseek-ai/dsh@0.2.3-alpha.3），或在 bridge.json 中配置 dsh_bin。"
}

$dshLaunch = Resolve-DshLaunch ([string]$cfg.dsh_bin)
if ($dshLaunch.IsStandaloneExe) {
  Write-Warning "当前回退使用了独立可执行文件 $($dshLaunch.Display)。若发消息时出现 koffi.node / snapshot 错误，请运行 npm i -g @deepseek-ai/dsh@0.2.3-alpha.3 后直接重启，脚本会自动优先选用 npm 版本。"
}
if ([string]::IsNullOrWhiteSpace($cfg.internal_token) -or $cfg.internal_token.Length -lt 16 -or $cfg.internal_token.StartsWith("REPLACE_")) {
  Write-Error "bridge.json 中的 internal_token 尚未替换，请配置至少 16 位随机密钥（并与 WorkFollow .env 中的 WORKFOLLOW_DSH_INTERNAL_TOKEN 一致）。"
}

if (-not $BindHost) {
  $BindHost = if ($cfg.bind_host) { [string]$cfg.bind_host } else { "127.0.0.1" }
}
if ($BindHost -eq "0.0.0.0" -or $BindHost -eq "::" -or $BindHost -eq "[::]") {
  Write-Error "DSH 禁止绑定通配地址 ($BindHost)。同机部署请将 bridge.json 的 bind_host 改为 127.0.0.1；跨机部署请改为本机具体局域网 IP（如 192.168.x.x）。"
}
if ($Port -le 0) {
  $Port = if ($cfg.port) { [int]$cfg.port } else { 3089 }
}
if (-not $PublicUrl) {
  $PublicUrl = if ($cfg.public_url) { [string]$cfg.public_url } else { "http://127.0.0.1:8123/dsh/" }
}
if (-not $TrustedHosts) {
  if ($cfg.trusted_hosts -and $cfg.trusted_hosts.Count -gt 0) {
    $TrustedHosts = ($cfg.trusted_hosts | ForEach-Object { [string]$_ }) -join ","
  } else {
    $TrustedHosts = "127.0.0.1:8123"
  }
}

New-Item -ItemType Directory -Force -Path $env:DSH_HOME | Out-Null

$resolvedPatch = Join-Path $env:DSH_HOME "workfollow-dsh.resolved.patch.yml"
$pluginPathPosix = ($env:WF_DSH_BRIDGE_PLUGIN -replace '\\', '/')

$skillDirs = @()
if ($cfg.custom_skill_dirs) {
  foreach ($d in $cfg.custom_skill_dirs) {
    $s = [string]$d
    if (-not [string]::IsNullOrWhiteSpace($s)) {
      $s = $s.Trim()
      if (-not [System.IO.Path]::IsPathRooted($s)) {
        $configDirectory = Split-Path -Parent ([System.IO.Path]::GetFullPath($env:WF_DSH_BRIDGE_CONFIG))
        $s = Join-Path $configDirectory $s
      }
      $skillDirs += ([System.IO.Path]::GetFullPath($s) -replace '\\', '/')
    }
  }
}
$pluginPathYaml = ConvertTo-Json -InputObject $pluginPathPosix -Compress
$patrolPluginPath = (Join-Path $Dir 'workfollow-patrol-tools.mjs') -replace '\\', '/'
$patrolPluginPathYaml = ConvertTo-Json -InputObject $patrolPluginPath -Compress
if ($skillDirs.Count -eq 0) {
  $skillDirsYaml = "[]"
} elseif ($skillDirs.Count -eq 1) {
  $skillDirsYaml = "[" + (ConvertTo-Json -InputObject $skillDirs[0] -Compress) + "]"
} else {
  $skillDirsYaml = ConvertTo-Json -InputObject $skillDirs -Compress
}
$patchText = (Get-Content -Raw -Encoding UTF8 (Join-Path $Dir "workfollow-dsh.patch.yml"))
$patchText = $patchText.Replace("__BRIDGE_PLUGIN_PATH__", $pluginPathYaml)
$patchText = $patchText.Replace("__PATROL_TOOLS_PLUGIN_PATH__", $patrolPluginPathYaml)
$patchText = $patchText.Replace("customSkillDirs: [] # substituted by the bridge launchers", "customSkillDirs: $skillDirsYaml")
$dshVersionArgs = @($dshLaunch.PrefixArgs) + '--version'
$dshVersion = ((& $dshLaunch.Executable @dshVersionArgs) -join "`n").Trim()
if ($dshVersion -match '^0\.2\.[0-2]([.+-]|$)') {
  Write-Error "DSH $dshVersion 不支持会话隔离，请安装 @deepseek-ai/dsh@0.2.3-alpha.3。"
  exit 1
}

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($resolvedPatch, $patchText, $utf8NoBom)

$argsList = @($dshLaunch.PrefixArgs) + @($Profile)
$profileDir = Join-Path $env:DSH_HOME "profiles\$Profile"
if (-not (Test-Path $profileDir)) {
  $argsList += @("--from-default-profile", "web")
}
$argsList += @(
  "--patch", $resolvedPatch,
  "--no-open",
  "--host", $BindHost,
  "--port", "$Port",
  "--public-url", $PublicUrl
)
foreach ($h in ($TrustedHosts -split ",")) {
  $trimmed = $h.Trim()
  if ($trimmed) {
    $argsList += @("--trusted-host", $trimmed)
  }
}

Write-BridgeInfo "[$((Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))] [workfollow-dsh-bridge] DSH_BIN=$($dshLaunch.Display)"
Write-BridgeInfo "[$((Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))] [workfollow-dsh-bridge] DSH_HOME=$($env:DSH_HOME)"
Write-BridgeInfo "[$((Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))] [workfollow-dsh-bridge] 启动 DSH Web -> http://${BindHost}:${Port} (publicUrl=$PublicUrl)"

if ([string]::IsNullOrWhiteSpace($LogFile)) {
  & $dshLaunch.Executable @argsList
  exit $LASTEXITCODE
}

$logParent = Split-Path -Parent $LogFile
if ($logParent) { New-Item -ItemType Directory -Force -Path $logParent | Out-Null }
Rotate-LogFile $LogFile $logMaxBytes $logKeepCount
$writer = New-Object System.IO.StreamWriter($LogFile, $true, $logEncoding)
$writer.AutoFlush = $true
$prevErrorPref = $ErrorActionPreference
$ErrorActionPreference = "Continue"
$exitCode = 0
try {
  & $dshLaunch.Executable @argsList 2>&1 | ForEach-Object {
    $text = if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.ToString() } else { [string]$_ }
    $writer.WriteLine($text)
    if ($writer.BaseStream.Length -ge $logMaxBytes) {
      $writer.Dispose()
      Rotate-LogFile $LogFile $logMaxBytes $logKeepCount
      $writer = New-Object System.IO.StreamWriter($LogFile, $true, $logEncoding)
      $writer.AutoFlush = $true
    }
  }
  if ($null -ne $LASTEXITCODE) { $exitCode = [int]$LASTEXITCODE }
} finally {
  $ErrorActionPreference = $prevErrorPref
  if ($writer) { $writer.Dispose() }
}
exit $exitCode
