[CmdletBinding()]
param(
  [ValidatePattern('^[A-Za-z0-9._-]+$')]
  [string]$Profile = 'desktop',
  [string]$DshCommand = '',
  [string]$DshHome = '',
  # Used by the double-click launcher; never prompts during a dry run.
  [switch]$PromptForDshPath,
  # Only print the plan; change nothing.
  [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$bundleRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$sourcePlugin = Join-Path $bundleRoot 'plugin'
$sourcePrompt = Join-Path $bundleRoot 'prompt-custom.json'
$logPath = Join-Path $bundleRoot 'install.log'

function Write-Step([string]$message) {
  Write-Host ('[dsh-prompt-custom] ' + $message)
}

function Get-HarnessProcesses {
  return @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
    $_.ProcessName -like '*DeepSeek*Harness*' -or
    $_.ProcessName -like '*deepseek-harness*' -or
    $_.ProcessName -like '*DSH NEXT*' -or
    ($_.Path -and ($_.Path -like '*DeepSeek Harness*' -or $_.Path -like '*DSH NEXT*'))
  })
}

# Detect Electron desktop builds that ship lib/desktop-cli.js instead of a runtime\cli\bin\dsh.cmd shim.
function Get-ElectronDshLaunchInfo {
  param([string]$Root, [string]$AppExecutable = '')
  $exe = $null
  if (-not [string]::IsNullOrWhiteSpace($AppExecutable) -and (Test-Path -LiteralPath $AppExecutable -PathType Leaf)) {
    $exe = (Get-Item -LiteralPath $AppExecutable).FullName
  } else {
    $preferred = Join-Path $Root 'DeepSeek Harness.exe'
    if (Test-Path -LiteralPath $preferred -PathType Leaf) {
      $exe = (Get-Item -LiteralPath $preferred).FullName
    } else {
      foreach ($file in @(Get-ChildItem -LiteralPath $Root -Filter '*.exe' -File -ErrorAction SilentlyContinue)) {
        if ($file.Name -match '(?i)^uninstall') { continue }
        if ($file.Name -match '(?i)harness|dsh') { $exe = $file.FullName; break }
      }
    }
  }
  if (-not $exe) { return $null }
  $unpacked = Join-Path $Root 'resources\app\lib\desktop-cli.js'
  $archive = Join-Path $Root 'resources\app.asar'
  if (Test-Path -LiteralPath $unpacked -PathType Leaf) {
    $bootstrap = $unpacked
  } elseif (Test-Path -LiteralPath $archive -PathType Leaf) {
    $bootstrap = Join-Path $archive 'lib\desktop-cli.js'
  } else {
    return $null
  }
  return [pscustomobject]@{ Executable = $exe; Bootstrap = $bootstrap }
}

function Get-DshBootstrapWrapperPath {
  param([string]$Executable, [string]$Bootstrap)
  $key = ($Executable + '|' + $Bootstrap).ToLowerInvariant()
  $sha = [Security.Cryptography.SHA256]::Create()
  try {
    $bytes = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($key))
  } finally {
    $sha.Dispose()
  }
  $hash = -join ($bytes[0..5] | ForEach-Object { $_.ToString('x2') })
  $dir = Join-Path ([IO.Path]::GetTempPath()) 'dsh-prompt-custom'
  return (Join-Path $dir ('dsh-' + $hash + '.cmd'))
}

function Register-DshBootstrapWrapper {
  param([string]$Executable, [string]$Bootstrap)
  if ($null -eq $script:DshBootstrapWrappers) { $script:DshBootstrapWrappers = @{} }
  $wrapper = Get-DshBootstrapWrapperPath -Executable $Executable -Bootstrap $Bootstrap
  $script:DshBootstrapWrappers[$wrapper] = [pscustomobject]@{ Executable = $Executable; Bootstrap = $Bootstrap }
  return $wrapper
}

# Materialize only right before installing, so DryRun never writes files.
function Initialize-DshBootstrapWrappers {
  if ($null -eq $script:DshBootstrapWrappers) { return }
  $encoding = [Text.Encoding]::GetEncoding([Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage)
  foreach ($wrapper in @($script:DshBootstrapWrappers.Keys)) {
    $entry = $script:DshBootstrapWrappers[$wrapper]
    $dir = Split-Path -Parent $wrapper
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $exe = $entry.Executable.Replace('%', '%%')
    $bootstrap = $entry.Bootstrap.Replace('%', '%%')
    $lines = @(
      '@echo off',
      'setlocal',
      'set "ELECTRON_RUN_AS_NODE=1"',
      ('"' + $exe + '" "' + $bootstrap + '" %*'),
      'exit /b %ERRORLEVEL%'
    )
    [IO.File]::WriteAllText($wrapper, ($lines -join "`r`n") + "`r`n", $encoding)
  }
}

# Resolve a literal CLI path or a Desktop install directory without executing it.
function Resolve-DshCandidate {
  param([string]$Path, [switch]$AllowCommandFile)
  if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
  $candidate = [Environment]::ExpandEnvironmentVariables($Path.Trim().Trim('"'))
  $explicitExe = ''
  if (Test-Path -LiteralPath $candidate -PathType Container) {
    $root = $candidate
  } elseif (Test-Path -LiteralPath $candidate -PathType Leaf) {
    $root = Split-Path -Parent $candidate
    $extension = [IO.Path]::GetExtension($candidate)
    $name = [IO.Path]::GetFileNameWithoutExtension($candidate)
    if ($AllowCommandFile -and ($extension -in @('.cmd', '.bat', '.ps1') -or ($extension -eq '.exe' -and $name -eq 'dsh'))) {
      return (Get-Item -LiteralPath $candidate).FullName
    }
    if ($extension -eq '.exe' -and $name -notmatch '(?i)^uninstall') {
      $explicitExe = (Get-Item -LiteralPath $candidate).FullName
    }
  } else {
    return $null
  }
  $cli = Join-Path $root 'resources\runtime\cli\bin\dsh.cmd'
  if (Test-Path -LiteralPath $cli -PathType Leaf) {
    return (Get-Item -LiteralPath $cli).FullName
  }
  $launch = Get-ElectronDshLaunchInfo -Root $root -AppExecutable $explicitExe
  if ($launch) {
    return (Register-DshBootstrapWrapper -Executable $launch.Executable -Bootstrap $launch.Bootstrap)
  }
  return $null
}

function Get-HarnessInstallLocations {
  # Processes and registered locations work with custom drives and folder names.
  foreach ($process in @(Get-HarnessProcesses)) {
    if ($process.Path) { $process.Path }
  }
  foreach ($registryRoot in @(
    'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*',
    'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*',
    'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
  )) {
    foreach ($entry in @(Get-ItemProperty -Path $registryRoot -ErrorAction SilentlyContinue)) {
      if ($entry.DisplayName -notmatch '(?i)deepseek[\s-]*harness|dsh[\s-]*next') { continue }
      if ($entry.InstallLocation) { $entry.InstallLocation }
      if ($entry.DisplayIcon) {
        # DisplayIcon may be quoted and end in an icon index, e.g. "D:\Apps\Harness.exe",0.
        ([string]$entry.DisplayIcon -replace ',\s*-?\d+\s*$', '').Trim().Trim('"')
      }
    }
  }
  foreach ($registryRoot in @(
    'HKCU:\Software\Microsoft\Windows\CurrentVersion\App Paths\*',
    'HKLM:\Software\Microsoft\Windows\CurrentVersion\App Paths\*',
    'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\App Paths\*'
  )) {
    foreach ($entry in @(Get-ItemProperty -Path $registryRoot -ErrorAction SilentlyContinue)) {
      $appPath = [string]$entry.'(default)'
      if ($entry.PSChildName -match '(?i)deepseek[\s-]*harness' -or $appPath -match '(?i)deepseek[\s-]*harness') {
        if ($appPath) { $appPath }
      }
    }
  }
  # Read known shortcut locations only; do not recursively search users' drives.
  $shell = $null
  try {
    $shell = New-Object -ComObject WScript.Shell -ErrorAction Stop
    foreach ($folderName in @('Programs', 'CommonPrograms', 'DesktopDirectory', 'CommonDesktopDirectory')) {
      $shortcutRoot = [Environment]::GetFolderPath($folderName)
      if (-not $shortcutRoot -or -not (Test-Path -LiteralPath $shortcutRoot -PathType Container)) { continue }
      foreach ($shortcutFile in @(Get-ChildItem -LiteralPath $shortcutRoot -Filter '*.lnk' -File -Recurse -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '(?i)harness|dsh' })) {
        $shortcut = $null
        try {
          $shortcut = $shell.CreateShortcut($shortcutFile.FullName)
          if ($shortcut.TargetPath) { $shortcut.TargetPath }
        } catch { } finally {
          if ($shortcut -and [Runtime.InteropServices.Marshal]::IsComObject($shortcut)) {
            [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($shortcut)
          }
        }
      }
    }
  } catch { } finally {
    if ($shell -and [Runtime.InteropServices.Marshal]::IsComObject($shell)) {
      [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($shell)
    }
  }
  # Registered/shortcut locations take precedence over leftover default installs.
  foreach ($base in @($env:LOCALAPPDATA, $env:ProgramFiles, ${env:ProgramFiles(x86)})) {
    if (-not [string]::IsNullOrWhiteSpace($base)) {
      if ($base -eq $env:LOCALAPPDATA) { Join-Path $base 'Programs\DeepSeek Harness' }
      else { Join-Path $base 'DeepSeek Harness' }
    }
  }
}

function Find-DshExecutable {
  param([string]$Command = '')
  if (-not [string]::IsNullOrWhiteSpace($Command)) {
    $resolved = Resolve-DshCandidate -Path $Command -AllowCommandFile
    if ($resolved) { return $resolved }
    # An explicit path must not silently fall back to a different installation.
    if ($Command -match '[/\\:]') { return $null }
    $commandInfo = Get-Command -Name $Command -CommandType Application,ExternalScript -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($commandInfo) { return $commandInfo.Source }
    return $null
  }
  $seen = @{}
  foreach ($location in @(Get-HarnessInstallLocations)) {
    if ([string]::IsNullOrWhiteSpace($location) -or $seen.ContainsKey($location)) { continue }
    $seen[$location] = $true
    $resolved = Resolve-DshCandidate -Path $location
    if ($resolved) { return $resolved }
  }
  $commandInfo = Get-Command -Name 'dsh' -CommandType Application,ExternalScript -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($commandInfo) { return $commandInfo.Source }
  return $null
}

if (-not (Test-Path -LiteralPath $sourcePlugin -PathType Container)) {
  throw 'The bundled plugin directory is missing.'
}

if ([string]::IsNullOrWhiteSpace($DshHome)) {
  if ([string]::IsNullOrWhiteSpace($env:DSH_HOME)) {
    $targetHome = Join-Path $env:USERPROFILE '.dsh'
  } else {
    $targetHome = $env:DSH_HOME.Trim()
  }
} else {
  $targetHome = $DshHome.Trim()
}
$targetHome = [System.IO.Path]::GetFullPath($targetHome)
$env:DSH_HOME = $targetHome

$dshExecutable = Find-DshExecutable -Command $DshCommand
if (-not $dshExecutable -and $PromptForDshPath -and -not $DryRun -and [string]::IsNullOrWhiteSpace($DshCommand)) {
  Write-Step '未自动找到 DeepSeek Harness。请右键其快捷方式 → 打开文件所在的位置，复制安装文件夹路径。'
  Write-Step '可输入安装文件夹、DeepSeek Harness.exe 或 dsh.cmd 的完整路径；直接回车取消。'
  $enteredPath = Read-Host 'DeepSeek Harness 路径'
  if (-not [string]::IsNullOrWhiteSpace($enteredPath)) {
    $dshExecutable = Find-DshExecutable -Command $enteredPath
  }
}
if (-not $dshExecutable) {
  throw '未找到 DSH 命令行工具。可运行 .\install.ps1 -DshCommand "D:\应用\DeepSeek Harness"（替换为实际安装目录或 dsh.cmd 路径）。若数据目录也已移动，另传 -DshHome "D:\数据\.dsh"；请勿将程序安装目录当作数据目录。'
}

if ($Profile -eq 'desktop') {
  $desktopProfile = Join-Path $targetHome 'profiles\desktop'
  if (-not (Test-Path -LiteralPath (Join-Path $desktopProfile 'package.json') -PathType Leaf)) {
    throw ('未找到 Desktop 配置：' + $desktopProfile + '。请先启动一次 DeepSeek Harness Desktop；若数据目录已移动，请使用 -DshHome 指定 .dsh 数据目录（不是程序安装目录）。')
  }
}

$pluginTarget = Join-Path $targetHome 'local-plugins\dsh-prompt-custom'
$promptTarget = Join-Path $targetHome 'prompt-custom.json'
$harnessProcesses = Get-HarnessProcesses

if ($DryRun) {
  Write-Step 'Dry run; nothing will change.'
  Write-Step ('bundle    : ' + $bundleRoot)
  Write-Step ('plugin to : ' + $pluginTarget)
  Write-Step ('prompt to : ' + $promptTarget)
  Write-Step ('dsh cli   : ' + $dshExecutable)
  Write-Step ('harness   : ' + $(if ($harnessProcesses.Count) { 'running (' + $harnessProcesses.Count + ' processes)' } else { 'not running' }))
  return
}

# 进程还在：只提醒，不做任何动作。
if ($harnessProcesses.Count -gt 0) {
  Write-Host ''
  Write-Step ('检测到 DeepSeek Harness 正在运行（' + $harnessProcesses.Count + ' 个进程）。')
  Write-Step '请先完全退出 DeepSeek Harness（包括右下角托盘图标 → 退出），然后重新双击 点我执行脚本.cmd。'
  Write-Step '这次没有改动任何文件。'
  Write-Host ''
  exit 1
}

$promptBackup = $null
$hadPrompt = Test-Path -LiteralPath $promptTarget -PathType Leaf
$sourceHash = if (Test-Path -LiteralPath $sourcePrompt -PathType Leaf) { (Get-FileHash -LiteralPath $sourcePrompt -Algorithm SHA256).Hash } else { '' }
$targetMatches = $false

if ($hadPrompt -and $sourceHash) {
  $targetHash = (Get-FileHash -LiteralPath $promptTarget -Algorithm SHA256).Hash
  $targetMatches = $sourceHash -eq $targetHash
  if (-not $targetMatches) {
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
    $promptBackup = $promptTarget + '.backup-' + $stamp
    [System.IO.File]::Copy($promptTarget, $promptBackup, $false)
    Write-Step ('原有提示词配置已备份: ' + $promptBackup)
  }
}

New-Item -ItemType Directory -Force -Path $pluginTarget | Out-Null
Get-ChildItem -LiteralPath $sourcePlugin -Force | ForEach-Object {
  Copy-Item -LiteralPath $_.FullName -Destination $pluginTarget -Recurse -Force
}
if ($sourceHash -and -not $targetMatches) {
  [System.IO.File]::Copy($sourcePrompt, $promptTarget, $true)
}
Write-Step ('文件已复制到 ' + $pluginTarget)

try {
  Initialize-DshBootstrapWrappers
  & $dshExecutable plugin --profile $Profile add $pluginTarget
  $installExitCode = $LASTEXITCODE
  if ($installExitCode -ne 0) {
    throw "DSH plugin installation failed with exit code $installExitCode."
  }
} catch {
  if ($hadPrompt -and $promptBackup -and (Test-Path -LiteralPath $promptBackup -PathType Leaf)) {
    [System.IO.File]::Copy($promptBackup, $promptTarget, $true)
    Write-Step '安装失败，已还原原提示词配置'
  }
  throw
}

$version = ''
try { $version = (Get-Content -LiteralPath (Join-Path $sourcePlugin 'package.json') -Raw | ConvertFrom-Json).version } catch { }
Write-Step ('安装完成：@deepseek-ai/dsh-prompt-custom ' + $version + '（profile: ' + $Profile + '）')
try {
  Add-Content -LiteralPath $logPath -Value ((Get-Date -Format o) + ' installed version ' + $version) -Encoding UTF8
} catch { }

Write-Step '现在打开 DeepSeek Harness 即可加载新版本。'