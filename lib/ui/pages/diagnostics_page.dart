
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/diagnostics.dart';
import '../../core/utils/logger.dart';
import '../theme.dart';

/// 诊断与反馈：把「问卷 + 日志」打成一个包，用户自己发出去。
///
/// 为什么做成问卷而不是一个"反馈输入框"：
/// 用户描述问题时几乎总会漏掉关键前提（是必现还是偶发？悬浮窗开着吗？刚更新过吗？），
/// 而这些恰恰是定位问题的分水岭。用固定选项把这些前提收齐，比让他写 200 字有效得多。
class DiagnosticsPage extends StatefulWidget {
  const DiagnosticsPage({super.key});

  @override
  State<DiagnosticsPage> createState() => _DiagnosticsPageState();
}

class _DiagnosticsPageState extends State<DiagnosticsPage> {
  final _svc = DiagnosticsService();
  final _desc = TextEditingController();
  final _steps = TextEditingController();
  final _expect = TextEditingController();

  // 日志状态（进页面就查一次，让人一眼看到"它确实在记"）
  bool _logReady = false;
  int _logFiles = 0;
  int _logBytes = 0;
  String _logDir = '';
  String _lastLine = '';

  // 问卷答案
  String _area = '实时监测与悬浮窗';
  String _freq = '每次都出现';
  String _impact = '影响体验但能用';
  final Set<String> _context = <String>{};
  bool _withLogs = true;
  bool _withStats = true;

  bool _busy = false;
  String? _lastPath;
  bool _moreOpen = false;

  static const _areas = [
    '安装与启动',
    '实时监测与悬浮窗',
    '粘贴导入聊天记录',
    '消息分析（意图/情绪）',
    '回复建议',
    '草稿评估',
    '问顾问',
    '会话摘要',
    '备份与恢复',
    '其他',
  ];
  static const _freqs = ['每次都出现', '经常（过半次数）', '偶尔', '只出现过一次'];
  static const _impacts = ['完全用不了', '影响体验但能用', '小问题，能忍'];
  static const _contexts = [
    '悬浮窗/小窗开着',
    '切到别的 App 再回来',
    '锁屏后解锁',
    '刚更新完版本',
    '第一次使用',
    '一边充电一边用',
  ];

  @override
  void dispose() {
    _desc.dispose();
    _steps.dispose();
    _expect.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _loadLogStatus();
  }

  Future<void> _loadLogStatus() async {
    final files = AppLog.existingFiles();
    var bytes = 0;
    for (final f in files) {
      try {
        bytes += await f.length();
      } catch (_) {}
    }
    final tail = await AppLog.tail(maxLines: 1);
    if (!mounted) return;
    setState(() {
      _logReady = AppLog.isReady;
      _logFiles = files.length;
      _logBytes = bytes;
      _logDir = AppLog.logDirPath;
      _lastLine = tail.trim();
    });
  }

  Future<void> _export({bool skipSurvey = false}) async {
    if (!skipSurvey && _desc.text.trim().isEmpty) {
      _toast('先写一句"具体哪不对"；不想填就点「跳过问卷，只导出日志」');
      return;
    }
    setState(() => _busy = true);
    try {
      final file = await _svc.exportBundle(
        includeLogs: _withLogs,
        includeDataStats: _withStats,
        feedback: skipSurvey
            ? {
                'skipped_survey': true,
                'include_logs': _withLogs,
                'include_data_stats': _withStats,
              }
            : {
                'area': _area,
                'frequency': _freq,
                'impact': _impact,
                'context': _context.toList(),
                'description': _desc.text.trim(),
                'steps': _steps.text.trim(),
                'expectation': _expect.text.trim(),
                'include_logs': _withLogs,
                'include_data_stats': _withStats,
              },
      );
      if (!mounted) return;
      setState(() => _lastPath = file.path);
      // 不再自动弹分享：先在页面上给出"存哪了"，分享/复制路径由用户自己点
      _toast('已保存到本机，点「分享」发出去');
    } catch (e) {
      AppLog.e('Diag', 'export failed', e);
      _toast('导出失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _shareBundle() async {
    final path = _lastPath;
    if (path == null) return;
    try {
      await Share.shareXFiles(
        [XFile(path)],
        subject: '非谈不可-诊断包',
        text: '诊断包（日志 + 问卷）',
      );
    } catch (e) {
      _toast('分享失败：$e');
    }
  }

  void _copyPath() {
    final path = _lastPath;
    if (path == null) return;
    Clipboard.setData(ClipboardData(text: path));
    _toast('路径已复制');
  }

  Future<void> _showLog() async {
    final text = await _svc.recentLog(lines: 150);
    if (!mounted) return;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('最近 150 行日志'),
        content: SizedBox(
          width: double.maxFinite,
          height: 420,
          child: SingleChildScrollView(
            child: SelectableText(
              text.isEmpty ? '还没有日志（刚装或刚清空）' : text,
              style: const TextStyle(fontSize: 10.5, height: 1.5, fontFamily: 'monospace'),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: text));
              Navigator.pop(ctx);
              _toast('已复制到剪贴板');
            },
            child: const Text('复制'),
          ),
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('关闭')),
        ],
      ),
    );
  }

  void _toast(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('诊断与反馈'),
        actions: [
          IconButton(
            tooltip: '查看最近日志',
            icon: const Icon(Icons.article_outlined),
            onPressed: _showLog,
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 40),
        children: [
          // 状态卡：先证明"日志在工作"，再谈填表。
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: (_logReady ? scheme.primary : scheme.error)
                  .withOpacity(0.07),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                  color: (_logReady ? scheme.primary : scheme.error)
                      .withOpacity(0.25)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(_logReady ? Icons.check_circle_outline : Icons.error_outline,
                        size: 16,
                        color: _logReady ? scheme.primary : scheme.error),
                    const SizedBox(width: 6),
                    Text(
                      _logReady
                          ? '日志运行中 · $_logFiles 个文件 · ${(_logBytes / 1024).toStringAsFixed(1)} KB'
                          : '日志未初始化（本次运行不会留记录）',
                      style: const TextStyle(
                          fontSize: 12.5, fontWeight: FontWeight.w600),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  _lastLine.isEmpty
                      ? '还没有写入内容。去用一下，回来这里会多出记录。'
                      : '最后一条：$_lastLine',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: 11,
                      height: 1.5,
                      fontFamily: 'monospace',
                      color: scheme.outline),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    TextButton.icon(
                      onPressed: () async {
                        await AppLog.flush();
                        await _loadLogStatus();
                        if (mounted) _toast('已刷新（缓冲已落盘）');
                      },
                      icon: const Icon(Icons.refresh, size: 15),
                      label: const Text('刷新状态'),
                    ),
                    TextButton.icon(
                      onPressed: _showLog,
                      icon: const Icon(Icons.article_outlined, size: 15),
                      label: const Text('看最近日志'),
                    ),
                  ],
                ),
                SelectableText(
                  _logDir,
                  style: TextStyle(fontSize: 10, color: scheme.outline),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          Text(
            '只留一题必填：说清「哪里不对」。其余都是可选，填了定位更快。'
            '点「导出诊断包」生成 zip，再点「分享」发给我。',
            style: TextStyle(fontSize: 12, height: 1.65, color: scheme.outline),
          ),
          const SizedBox(height: 14),

          // v0.12.0：7 题问卷太重，用户会直接关掉 → 只留第 5 题必填，其余默认折叠
          _q('哪里不对？（必填，一句话说清）',
              _tf(_desc, '例：点「开始」后小窗显示监测中，但抓不到任何一条', maxLines: 3)),

          Theme(
            data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
            child: ExpansionTile(
              tilePadding: EdgeInsets.zero,
              childrenPadding: EdgeInsets.zero,
              initiallyExpanded: _moreOpen,
              onExpansionChanged: (v) => setState(() => _moreOpen = v),
              title: const Text('补充信息（可选）· 位置 / 频率 / 影响 / 场景',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
              subtitle: Text('展开填了定位更快；不填也能导出',
                  style: TextStyle(fontSize: 11, color: scheme.outline)),
              children: [
                const SizedBox(height: 6),
                _q('问题出在哪一块？（单选）',
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: _areas
                          .map((a) => ChoiceChip(
                                label: Text(a, style: const TextStyle(fontSize: 12)),
                                selected: _area == a,
                                onSelected: (_) => setState(() => _area = a),
                              ))
                          .toList(),
                    )),
                _q('多久出现一次？（单选）',
                    _radios(_freqs, _freq, (v) => setState(() => _freq = v))),
                _q('影响多大？（单选）',
                    _radios(_impacts, _impact, (v) => setState(() => _impact = v))),
                _q('出问题时你在做什么？（可多选）',
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: _contexts
                          .map((c) => FilterChip(
                                label: Text(c, style: const TextStyle(fontSize: 12)),
                                selected: _context.contains(c),
                                onSelected: (on) => setState(() {
                                  if (on) {
                                    _context.add(c);
                                  } else {
                                    _context.remove(c);
                                  }
                                }),
                              ))
                          .toList(),
                    )),
                _q('复现步骤（可选，越具体越快定位）',
                    _tf(_steps, '例：1 打开微信 2 复制一条消息 3 按 Ctrl…（手机上是点抓取）4 没反应',
                        maxLines: 4)),
                _q('你希望它变成什么样？（可选）',
                    _tf(_expect, '例：抓不到时告诉我为什么失败，别只显示"监测中"', maxLines: 3)),
              ],
            ),
          ),

          const SizedBox(height: 4),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            value: _withLogs,
            onChanged: (v) => setState(() => _withLogs = v),
            title: const Text('附带运行日志', style: TextStyle(fontSize: 13.5)),
            subtitle: const Text('只有运行记录（错误码、条数、状态切换），不含聊天正文',
                style: TextStyle(fontSize: 11.5)),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            value: _withStats,
            onChanged: (v) => setState(() => _withStats = v),
            title: const Text('附带数据规模统计', style: TextStyle(fontSize: 13.5)),
            subtitle: const Text('各表条数、数据库版本，用来判断是不是数据量导致的问题',
                style: TextStyle(fontSize: 11.5)),
          ),

          const SizedBox(height: 10),
          FilledButton.icon(
            onPressed: _busy ? null : () => _export(),
            icon: _busy
                ? const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.archive_outlined, size: 18),
            label: Text(_busy ? '正在打包…' : '导出诊断包'),
          ),
          const SizedBox(height: 4),
          Center(
            child: TextButton(
              onPressed: _busy ? null : () => _export(skipSurvey: true),
              child: const Text('跳过问卷，只导出日志'),
            ),
          ),
          if (_lastPath != null) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: scheme.surfaceVariant.withOpacity(0.4),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.check_circle_outline,
                          size: 15, color: AppSemantics.greenFg(context)),
                      const SizedBox(width: 5),
                      const Text('已生成，保存在本机：',
                          style: TextStyle(
                              fontSize: 11.5, fontWeight: FontWeight.w600)),
                    ],
                  ),
                  const SizedBox(height: 4),
                  SelectableText(_lastPath!, style: const TextStyle(fontSize: 11, height: 1.5)),
                  const SizedBox(height: 2),
                  Text('（微信发送时若名字被改成 .zip.1，删掉 .1 即可）',
                      style: TextStyle(fontSize: 10.5, color: scheme.outline)),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      FilledButton.tonalIcon(
                        onPressed: _shareBundle,
                        style: FilledButton.styleFrom(
                            visualDensity: VisualDensity.compact),
                        icon: const Icon(Icons.ios_share, size: 16),
                        label: const Text('分享', style: TextStyle(fontSize: 12.5)),
                      ),
                      const SizedBox(width: 8),
                      OutlinedButton.icon(
                        onPressed: _copyPath,
                        style: OutlinedButton.styleFrom(
                            visualDensity: VisualDensity.compact),
                        icon: const Icon(Icons.copy, size: 15),
                        label: const Text('复制路径', style: TextStyle(fontSize: 12.5)),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 18),
          Text(
            '包里有什么：info.txt（环境与配置）、feedback.json（你刚填的这份）、'
            'logs/（最近 5 个日志文件）。App 没有任何服务器，这个包只存在你手机里，'
            '发不发、发给谁由你决定。',
            style: TextStyle(fontSize: 11, height: 1.7, color: scheme.outline),
          ),
        ],
      ),
    );
  }

  Widget _q(String title, Widget child) => Padding(
        padding: const EdgeInsets.only(bottom: 18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title,
                style: const TextStyle(
                    fontSize: 13, fontWeight: FontWeight.w600, height: 1.5)),
            const SizedBox(height: 8),
            child,
          ],
        ),
      );

  Widget _radios(List<String> items, String value, ValueChanged<String> onPick) {
    return Column(
      children: items
          .map((t) => RadioListTile<String>(
                value: t,
                groupValue: value,
                onChanged: (v) => onPick(v!),
                dense: true,
                contentPadding: EdgeInsets.zero,
                visualDensity: VisualDensity.compact,
                title: Text(t, style: const TextStyle(fontSize: 12.5)),
              ))
          .toList(),
    );
  }

  Widget _tf(TextEditingController c, String hint, {int maxLines = 2}) => TextField(
        controller: c,
        maxLines: maxLines,
        style: const TextStyle(fontSize: 12.5, height: 1.6),
        decoration: InputDecoration(hintText: hint, hintMaxLines: 2),
      );
}
