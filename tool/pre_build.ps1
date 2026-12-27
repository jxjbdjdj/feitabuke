# 发版前闸门：规则没跑绿，包不许出。
#
# 为什么要有这个文件：v0.11.0 是把四条规则修复留在了源码里、APK 里还是旧规则出去的，
# 因为"编译过了"被当成了"规则对了"。编译只能证明语法，证明不了判定。
# 所以出包前必须依次过硬闸，任何一关非 0 就中止。
#
# 用法：
#   pwsh -File tool\pre_build.ps1
#   pwsh -File tool\pre_build.ps1 -SkipBuild          # 只跑闸，不出包
# 退出码：0 通过；非 0 中止。

param(
  [switch]$SkipBuild,
  [string]$AppVersion = "",
  [string]$AppBuild = ""
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Set-Location $root

$dart = 'C:\dev\flutter\bin\cache\dart-sdk\bin\dart.exe'
if (-not (Test-Path $dart)) { throw "找不到 dart.exe: $dart" }

function Fail($msg) {
  Write-Host ""
  Write-Host "PRE_BUILD_FAIL $msg" -ForegroundColor Red
  exit 1
}

# ---------- 1. 版本号单一来源校验 ----------
$pubspec = Get-Content (Join-Path $root 'pubspec.yaml') -Raw
if ($pubspec -notmatch '(?m)^version:\s*([0-9]+\.[0-9]+\.[0-9]+)\+([0-9]+)\s*$') {
  Fail "pubspec.yaml 里没有形如 0.11.1+17 的 version"
}
$pubVer = $Matches[1]
$pubBuild = [int]$Matches[2]

if ([string]::IsNullOrWhiteSpace($AppVersion)) { $AppVersion = $pubVer }
if ([string]::IsNullOrWhiteSpace($AppBuild))   { $AppBuild   = "$pubBuild" }

if ($AppVersion -ne $pubVer) {
  Fail "注入版本 $AppVersion 与 pubspec $pubVer 不一致（两份真相就是上一次事故的成因）"
}
if ([int]$AppBuild -ne $pubBuild) {
  Fail "注入 build $AppBuild 与 pubspec $pubBuild 不一致"
}

# versionCode 必须单调递增，否则装不上（v1.0 方案里 0.12.0+14 就是降级）
$lastBuild = 16
$lastFile = Join-Path $root 'tool\.last_build'
if (Test-Path $lastFile) {
  $raw = (Get-Content $lastFile -Raw).Trim()
  if ($raw -match '^\d+$') { $lastBuild = [int]$raw }
}
if ($pubBuild -le $lastBuild) {
  Fail "versionCode $pubBuild 不大于上次 $lastBuild，会装不上（拒绝降级）"
}
Write-Host "OK  版本 $AppVersion+$AppBuild（上次 $lastBuild）" -ForegroundColor Green

# ---------- 2. 规则行为回归 ----------
Write-Host ""
Write-Host "-- probe --"
& $dart run tool\guardrail_probe.dart
if ($LASTEXITCODE -ne 0) { Fail "guardrail_probe 未通过（退出码 $LASTEXITCODE）" }

# ---------- 3. 用例集 + 覆盖度矩阵 ----------
Write-Host ""
Write-Host "-- cases --"
& $dart run tool\guardrail_runner.dart --strict
$rc = $LASTEXITCODE
switch ($rc) {
  0 { Write-Host "OK  用例集与覆盖度全绿" -ForegroundColor Green }
  1 { Fail "用例失败或结构断言失败" }
  2 { Fail "用例文件缺失 / 格式错误 / ago_min 与 ts 冲突" }
  3 { Fail "覆盖度矩阵不达标（红线<3命中/3误伤，或黄灯<2/2）" }
  4 { Fail "P0 危险漏判：某条红线的命中用例全部判绿，规则已被写坏或删掉" }
  default { Fail "runner 异常退出码 $rc" }
}

# ---------- 4. 受保护功能存活检查 ----------
# 为什么要有这一关：v0.11.2「删截屏」把"从相册选截图导入聊天记录"一起删了，
# 编译通过、闸门全绿，但用户要保留的功能消失。编译证明不了功能还在。
Write-Host ""
Write-Host "-- feature lock --"
& pwsh -NoProfile -File (Join-Path $root 'tool\feature_lock.ps1')
if ($LASTEXITCODE -ne 0) { Fail "受保护功能受损，见上方清单；对照 FEATURES_LOCK.md" }

if ($SkipBuild) {
  Write-Host ""
  Write-Host "PRE_BUILD_OK（-SkipBuild，未出包）" -ForegroundColor Green
  exit 0
}

# ---------- 5. 构建 ----------
Write-Host ""
Write-Host "-- build apk --"
$env:JAVA_HOME = 'C:\dev\jdk17'
$env:ANDROID_HOME = 'C:\dev\android-sdk'
$env:ANDROID_SDK_ROOT = 'C:\dev\android-sdk'
$env:PUB_HOSTED_URL = 'https://pub.flutter-io.cn'
$env:FLUTTER_STORAGE_BASE_URL = 'https://storage.flutter-io.cn'
$env:Path = "C:\dev\git\cmd;C:\dev\jdk17\bin;" + $env:Path

$log = Join-Path $root ("build$AppBuild.log")
& C:\dev\flutter\bin\flutter.bat build apk --release `
  --target-platform android-arm64 `
  --dart-define=APP_VERSION=$AppVersion `
  --dart-define=APP_BUILD=$AppBuild *> $log
if ($LASTEXITCODE -ne 0) { Fail "flutter build 失败，见 $log" }

$apk = Join-Path $root 'build\app\outputs\flutter-apk\app-release.apk'
if (-not (Test-Path $apk)) { Fail "构建产物不存在: $apk" }

# ---------- 6. 产物三查 ----------
$aapt2 = 'C:\dev\android-sdk\build-tools\34.0.0\aapt2.exe'
# 注意：aapt2 / apksigner 是多行输出，`-notmatch` 作用在数组上是"过滤"语义，
# 会把每条不含目标串的无关行当成"不匹配"从而误报失败。必须先 join 成单个字符串。
$badging = (& $aapt2 dump badging $apk) -join "`n"
if ($badging -notmatch "versionCode='$AppBuild'") { Fail "APK versionCode 不是 $AppBuild" }
if ($badging -notmatch "versionName='$AppVersion'") { Fail "APK versionName 不是 $AppVersion" }
if ($badging -notmatch "native-code:.*arm64-v8a") { Fail "APK 不含 arm64-v8a" }
Write-Host "OK  badging: $AppVersion+$AppBuild / arm64-v8a" -ForegroundColor Green

$sign = (& 'C:\dev\android-sdk\build-tools\34.0.0\apksigner.bat' verify --print-certs $apk) -join "`n"
if ($sign -notmatch '49c14dd78f84cfb4b2a2d2357590407d2de899e71b60a3ae1cdd396d641ecd9c') {
  Fail "签名不是既有的 49c14dd7…（签名变了就不能覆盖安装，用户数据会全丢）"
}
Write-Host "OK  签名一致" -ForegroundColor Green

Set-Content -Path $lastFile -Value "$AppBuild" -NoNewline
Write-Host ""
Write-Host "PRE_BUILD_OK  $apk" -ForegroundColor Green
exit 0
