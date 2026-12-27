# 功能存活检查（第 4 关）
#
# 为什么要有这个文件：
# v0.11.2 用户说「截屏功能可以不要」，指的是**悬浮窗实时抓屏**（需要投影授权那条）。
# 我当时把「从相册选截图做 OCR 导入」也一起删了——页面 import_page.dart 删掉、
# 详情页两个入口删掉。结果用户下次打开发现"没有了截图上传聊天记录功能"。
#
# 根因不是手滑，是三个结构性缺陷：
#   1. 一个词指两个功能（"截屏/截图"），我按字面全删；
#   2. 删除粒度粗（删入口 + 删页面 + 删孤儿文件三步一起做），只验证"还能编译"，
#      没验证"用户要保留的功能还在"；
#   3. 没有受保护清单，删除类改动没有对照物。
#
# 这个脚本解决第 2、3 条：每次出包前，先证明这些功能还是活的。
# 谁删了入口，包就出不去。
#
# 用法（由 pre_build.ps1 自动调用）：
#   pwsh -File tool\feature_lock.ps1

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Set-Location $root

$failures = @()

function NeedFile($rel, $why) {
  if (-not (Test-Path (Join-Path $root $rel))) {
    $script:failures += "缺文件 $rel —— $why"
  }
}

function NeedText($rel, $pattern, $why) {
  $p = Join-Path $root $rel
  if (-not (Test-Path $p)) {
    $script:failures += "缺文件 $rel（连带检查 $pattern 失败）—— $why"
    return
  }
  $content = Get-Content $p -Raw -Encoding UTF8
  if ($content -notmatch $pattern) {
    $script:failures += "$rel 里找不到 /$pattern/ —— $why"
  }
}

# ---------------------------------------------------------------- A. 截图导入链路
# 这条是用户明确要求保留的（"从相册选历史截图做 OCR 导入聊天记录"），不许再删。
NeedFile 'lib/services/ocr/screenshot_pipeline.dart' '长截屏切块/去重/角色判定，删了导入就只剩单屏'
NeedFile 'lib/services/ocr/ocr_service.dart' 'OCR 通道 Dart 封装'
NeedFile 'lib/ui/pages/import_page.dart' '截图导入页本体（v0.11.2 被误删过一次）'
NeedFile 'android/app/src/main/kotlin/com/example/chat_insight/MLKitOcrEngine.kt' '离线 OCR 引擎'
NeedFile 'android/app/src/main/kotlin/com/example/chat_insight/OcrPlugin.kt' 'OCR 原生通道注册'
NeedText 'android/app/src/main/kotlin/com/example/chat_insight/MainActivity.kt' 'chat_insight/ocr' '原生通道必须被注册，否则 Dart 侧 MissingPlugin'
NeedText 'lib/core/constants.dart' "ocr\('ocr'" 'MessageSource.ocr 是导入落库的来源标记'
NeedText 'lib/ui/pages/import_page.dart' 'ScreenshotPipeline' '导入页必须真的调用管线，不能是空壳'
NeedText 'lib/ui/pages/import_page.dart' 'MessageSource\.ocr' '导入必须标记来源为截图识别'
NeedText 'lib/ui/pages/import_page.dart' 'filterDuplicated' '重复截图不能把同一条聊天翻倍落库'

# 入口可达性：三个入口（AppBar 图标 / ⋮ 菜单 / 空状态按钮）里至少要有一个
$detail = Get-Content (Join-Path $root 'lib\ui\pages\contact_detail_page.dart') -Raw -Encoding UTF8
$entryCount = 0
if ($detail -match 'tooltip:\s*''从截图导入聊天记录''') { $entryCount++ }
if ($detail -match 'value:\s*''import''') { $entryCount++ }
if ($detail -match 'onImport:\s*_openImport') { $entryCount++ }
if ($entryCount -lt 1) {
  $failures += "详情页没有任何「截图导入」入口 —— 功能存在但用户找不到，等价于被删"
}
if ($detail -notmatch '_openImport\s*\(') {
  $failures += "contact_detail_page.dart 里没有 _openImport 方法"
}
if ($detail -notmatch 'ImportPage\(') {
  $failures += "详情页没有跳转到 ImportPage"
}

# ---------------------------------------------------------------- B. 看屏幕链路（原实时监测）
# 用户保留"看聊天状态和内容"的需求，但 v0.13.0 明确否掉了连续抓屏和框选：
# "框选区域这个功能比较鸡肋，应该是整个页面" + "先启动，回到聊天页面，决定开始"。
# 所以这条链路现在检查的是**单次整屏抓取**，不再是连续监测。
# 注意：monitor_page.dart 仍是入口文件（内容已改成看屏刷新），monitor_service.dart
# 保留但不再被 UI 调用——它是"以后想恢复连续监测"的底层，不是死代码，别删。
NeedFile 'lib/ui/pages/monitor_page.dart' '看屏幕页'
NeedText 'lib/ui/pages/monitor_page.dart' 'SnapService' '看屏页必须走 SnapService'
NeedFile 'lib/services/snap/snap_service.dart' '看屏编排（抓一帧→识别→建议）'
NeedFile 'lib/services/snap/chat_screen_parser.dart' '整屏解析器'
NeedText 'lib/services/snap/chat_screen_parser.dart' 'looksLikeChat' '必须能判"这屏不像聊天页"'
NeedFile 'android/app/src/main/kotlin/com/example/chat_insight/FloatingService.kt' '悬浮窗与整屏抓帧'
NeedFile 'android/app/src/main/kotlin/com/example/chat_insight/FloatingPlugin.kt' '悬浮窗通道'
NeedText 'android/app/src/main/kotlin/com/example/chat_insight/FloatingPlugin.kt' 'captureOnce' '整屏抓一帧的原生入口'
NeedText 'android/app/src/main/kotlin/com/example/chat_insight/FloatingService.kt' 'detachOverlays' '抓屏前必须把悬浮窗自身藏起来'
NeedText 'lib/ui/pages/contact_detail_page.dart' 'tooltip:\s*''实时监测''' '看屏入口必须在详情页 AppBar'
NeedText 'lib/main.dart' 'SnapService.instance.start\(\)' 'shot 监听必须挂在全局，不能挂页面'

# ---- v0.13.1：角色判反与"关不掉的悬浮窗" ----
NeedText 'lib/services/snap/chat_screen_parser.dart' '_anchor\(' '角色判定必须用锚点法，不许退回逐条比边距'
NeedText 'lib/services/snap/chat_screen_parser.dart' '_isOperationHint' '"可按住转文字"这类操作浮层必须被过滤'
NeedText 'lib/services/snap/snap_service.dart' 'roleDebug' '每条气泡的判定依据必须进日志，否则判反了没法归因'
NeedText 'lib/ui/pages/monitor_page.dart' '_closePanel' '必须能主动关掉悬浮窗（连悬浮球一起）'
NeedText 'android/app/src/main/kotlin/com/example/chat_insight/FloatingService.kt' 'if \(panelView == null\)' 'updatePanelFeedback 不许无条件重建面板，否则用户点 ✕ 后它会自己弹回来'

# ---------------------------------------------------------------- C. 风险闸（产品定位所在）
# 定位是"拦你别毁"，闸没了产品就退化成普通聊天分析器。
NeedFile 'lib/core/guardrail.dart' '规则引擎'
NeedText 'lib/core/guardrail.dart' 'R_BOUNDARY' '红线 R_BOUNDARY 是 6 条红线之一'
NeedText 'lib/core/guardrail.dart' 'R_PUSH_AFTER_NO' '红线 R_PUSH_AFTER_NO'
NeedText 'lib/core/guardrail.dart' 'static GuardResult check' '对外唯一判定入口'
NeedText 'lib/ui/pages/contact_detail_page.dart' '_GuardrailCard' '草稿必须真的过闸展示'

# ---------------------------------------------------------------- D. 本地分析与可观测性
# 用户明确要求"本地分析默认、API 可选"和"日志可导出分析"。
NeedFile 'lib/services/analysis/local_engine.dart' '本地规则引擎（无 API 也能用）'
NeedFile 'lib/core/utils/logger.dart' '落盘日志'
NeedFile 'lib/ui/pages/diagnostics_page.dart' '诊断与反馈页'
NeedText 'lib/ui/pages/diagnostics_page.dart' 'exportBundle' '诊断包必须能导出'

# ---------------------------------------------------------------- 结果
if ($failures.Count -gt 0) {
  Write-Host ""
  Write-Host "FEATURE_LOCK_FAIL 受保护功能受损（$($failures.Count) 项）" -ForegroundColor Red
  foreach ($f in $failures) { Write-Host "  - $f" -ForegroundColor Red }
  Write-Host ""
  Write-Host "对照 FEATURES_LOCK.md：如果这次确实要下线某项，先改那份清单并写明替代方案，" -ForegroundColor Yellow
  Write-Host "再改这里的检查项——两步必须同一个提交，不许只删代码不改清单。" -ForegroundColor Yellow
  exit 1
}

Write-Host "OK  受保护功能全部存活（截图导入 / 看屏幕 / 风险闸 / 本地分析与日志）" -ForegroundColor Green
exit 0
