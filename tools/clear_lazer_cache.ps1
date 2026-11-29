<#
  clear_lazer_cache.ps1
  清理 Lazer 宿主缓存（歌词 / 全部目录缓存），用于升级插件后移除被旧版本写入的
  错误歌词与歌单快照。请在关闭 Lazer 后运行。

  用法:
    powershell -ExecutionPolicy Bypass -File tools/clear_lazer_cache.ps1              # 仅歌词缓存(默认)
    powershell -ExecutionPolicy Bypass -File tools/clear_lazer_cache.ps1 -LyricsOnly  # 仅歌词缓存
    powershell -ExecutionPolicy Bypass -File tools/clear_lazer_cache.ps1 -All         # 全部目录缓存(歌单/搜索/首页/歌词)
#>

[CmdletBinding()]
param(
  [switch]$LyricsOnly,
  [switch]$All
)

$ErrorActionPreference = 'Stop'

function Get-DataDir([string]$appData, [string]$name) {
  return Join-Path $appData "dev.naominet\$name\lazer_cache_v1\data"
}

function Get-LyricsDir([string]$appData, [string]$name) {
  return Join-Path $appData "dev.naominet\$name\cached_lyrics"
}

$appVariants = @('lazer_nextgen', 'lazer')
$roaming = [Environment]::GetFolderPath('ApplicationData')
$local = [Environment]::GetFolderPath('LocalApplicationData')

$script:deleted = 0
$script:scanned = 0

function Test-IsLyricsJson([string]$path) {
  try {
    $raw = Get-Content -LiteralPath $path -Raw -ErrorAction Stop
    if (-not $raw) { return $false }
    $json = $raw | ConvertFrom-Json -ErrorAction Stop
    $data = $json.data
    if ($null -eq $data) { return $false }
    $props = $data.PSObject.Properties.Name
    foreach ($k in @('lrc', 'yrc', 'ttml', 'pureMusic', 'tlyric', 'rlyric', 'wordByWord')) {
      if ($props -contains $k) { return $true }
    }
    return $false
  } catch {
    return $false
  }
}

Write-Host "== Lazer 缓存清理 ==" -ForegroundColor Cyan

foreach ($name in $appVariants) {
  $dataDir = Get-DataDir $local $name
  if (Test-Path -LiteralPath $dataDir) {
    $files = Get-ChildItem -LiteralPath $dataDir -File -Filter '*.json' -ErrorAction SilentlyContinue
    foreach ($f in $files) {
      $script:scanned++
      $isLyrics = Test-IsLyricsJson $f.FullName
      $shouldDelete = $false
      if ($All) {
        $shouldDelete = $true
      } elseif ($isLyrics) {
        $shouldDelete = $true
      }
      if ($shouldDelete) {
        try {
          Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop
          $script:deleted++
        } catch {
          Write-Warning "删除失败: $($f.FullName) -> $($_.Exception.Message)"
        }
      }
    }
    Write-Host "数据缓存目录: $dataDir (扫描 $($files.Count) 个, 命中歌词=$($isLyrics))"
  }

  $lyricsDir = Get-LyricsDir $roaming $name
  if (Test-Path -LiteralPath $lyricsDir) {
    $lyFiles = Get-ChildItem -LiteralPath $lyricsDir -File -Filter '*.json' -ErrorAction SilentlyContinue
    foreach ($f in $lyFiles) {
      try {
        Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop
        $script:deleted++
      } catch {
        Write-Warning "删除失败: $($f.FullName) -> $($_.Exception.Message)"
      }
    }
    Write-Host "持久歌词目录: $lyricsDir (删除 $($lyFiles.Count) 个)"
  }
}

if ($script:deleted -eq 0) {
  Write-Host "未发现需要清理的缓存（总扫描 $($script:scanned) 个文件）。" -ForegroundColor Yellow
} else {
  Write-Host "清理完成：共删除 $($script:deleted) 个缓存文件（总扫描 $($script:scanned) 个）。" -ForegroundColor Green
}

if ($All) {
  Write-Host "注意：已清理全部目录缓存，歌单/搜索/首页将在下次打开时重新拉取。" -ForegroundColor Yellow
}
Write-Host "请重启 Lazer 后验证。" -ForegroundColor Cyan
