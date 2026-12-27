import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:share_plus/share_plus.dart';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/constants.dart';
import '../../core/guardrail.dart';
import '../../core/utils/logger.dart';
import '../../data/backup/backup_service.dart';
import '../../data/models/models.dart';
import '../../data/repositories/analysis_repository.dart';
import '../../data/repositories/contact_repository.dart';
import '../../data/repositories/message_repository.dart';
import '../../services/analysis/analysis_service.dart';
import '../theme.dart';
import '../widgets/confidence_bar.dart';
import '../widgets/message_bubble.dart';
import '../widgets/suggestion_card.dart';
import 'advisor_chat_page.dart';
import 'import_page.dart';
import 'monitor_page.dart';

/// 会话详情：消息流 + 每条消息的分析入口 + 拟回复评估。
class ContactDetailPage extends StatefulWidget {
  const ContactDetailPage({
    super.key,
    required this.contactId,
    required this.contactName,
  });

  final String contactId;
  final String contactName;

  @override
  State<ContactDetailPage> createState() => _ContactDetailPageState();
}

class _ContactDetailPageState extends State<ContactDetailPage> {
  final _messages = MessageRepository();
  final _analysisRepo = AnalysisRepository();
  final _contacts = ContactRepository();
  final _analysisSvc = AnalysisService();
  final _backup = BackupService();

  List<ChatMessage> _list = const [];
  Map<String, AnalysisRecord> _analyses = const {};
  Contact? _contact;
  List<ContactTrait> _traits = const [];
  List<double> _valences = const [];
  double? _temperature;
  HistoryDigest? _digest;
  bool _loading = true;

  /// v0.12.0 信息分层：画像条、摘要卡默认折叠，把屏高让给消息流
  bool _profileOpen = false;
  bool _digestOpen = false;
  bool _goalHintDismissed = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final list = await _messages.listByContact(widget.contactId, limit: 800);
    final map = await _analysisRepo.analysisMapForContact(widget.contactId);
    final contact = await _contacts.findById(widget.contactId);
    final traits = await _analysisRepo.traitsFor(widget.contactId);
    final valences = await _analysisRepo.recentValences(widget.contactId);
    final digest = await _analysisRepo.latestDigest(widget.contactId);
    if (!mounted) return;
    setState(() {
      _list = list;
      _analyses = map;
      _contact = contact;
      _traits = traits;
      _valences = valences;
      _digest = digest;
      _temperature =
          valences.isEmpty ? null : valences.reduce((a, b) => a + b) / valences.length;
      _loading = false;
    });
  }

  // ---------------------------------------------------------------- 画像

  /// 设置"我对这个人的目标"：目标 + 关系阶段 + 对方性别 + 我的说话风格。
  /// 这四项直接决定建议往哪个方向走，是 v0.4.0 的核心配置。
  Future<void> _editProfile() async {
    final c = _contact;
    if (c == null) return;
    var goal = c.goal;
    var stage = c.relationStage;
    var gender = c.gender;
    final styleCtrl = TextEditingController(text: c.stylePref);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: const Text('聊天倾向 / 画像'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('我的目标（决定建议方向）',
                    style: TextStyle(fontSize: 12)),
                const SizedBox(height: 6),
                DropdownButtonFormField<String>(
                  value: goal,
                  isExpanded: true,
                  items: Goal.all
                      .map((g) => DropdownMenuItem(
                          value: g, child: Text(Goal.label(g))))
                      .toList(),
                  onChanged: (v) => setLocal(() => goal = v ?? goal),
                ),
                const SizedBox(height: 12),
                const Text('关系阶段', style: TextStyle(fontSize: 12)),
                const SizedBox(height: 6),
                DropdownButtonFormField<String>(
                  value: stage,
                  isExpanded: true,
                  items: Stage.all
                      .map((g) => DropdownMenuItem(
                          value: g, child: Text(Stage.label(g))))
                      .toList(),
                  onChanged: (v) => setLocal(() => stage = v ?? stage),
                ),
                const SizedBox(height: 12),
                const Text('对方性别（由我确认，不自动猜）',
                    style: TextStyle(fontSize: 12)),
                const SizedBox(height: 6),
                SegmentedButton<String>(
                  segments: GenderKnown.all
                      .map((g) => ButtonSegment(
                          value: g, label: Text(GenderKnown.label(g))))
                      .toList(),
                  selected: {gender},
                  onSelectionChanged: (s) =>
                      setLocal(() => gender = s.first),
                ),
                const SizedBox(height: 12),
                const Text('我的说话风格（越具体越像你自己）',
                    style: TextStyle(fontSize: 12)),
                const SizedBox(height: 6),
                TextField(
                  controller: styleCtrl,
                  maxLines: 2,
                  decoration: const InputDecoration(
                    hintText: '如：短句、口语、少用感叹号',
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('保存')),
          ],
        ),
      ),
    );
    if (ok == true) {
      await _contacts.updateProfile(
        widget.contactId,
        goal: goal,
        relationStage: stage,
        gender: gender,
        stylePref: styleCtrl.text.trim(),
      );
      await _load();
      _toast('画像已保存，之后的建议会按这个方向给');
    }
    styleCtrl.dispose();
  }

  /// 手动更新会话摘要：把还没压缩过的消息压成 digest（长会话才需要）
  Future<void> _refreshDigest() async {
    _toast('正在压缩历史…');
    try {
      final d = await _analysisSvc.compressHistory(
        contactId: widget.contactId,
        contactName: widget.contactName,
        force: true,
      );
      if (!mounted) return;
      if (d == null) {
        _toast('消息还太少（至少 3 条），先攒一点再压');
      } else {
        await _load();
        _toast('会话摘要已更新');
      }
    } catch (e) {
      _toast('压缩失败：$e');
    }
  }

  /// 会话摘要（compress 产物）：长会话时它是分析的主要背景。
  /// v0.12.0 起默认折叠成一行「已压缩 N 条 · 摘要首句…」，点开看全文。
  Widget _buildDigestCard(ColorScheme scheme) {
    final d = _digest;
    if (d == null) return const SizedBox.shrink();
    final firstLine = d.summary.replaceAll('\n', ' ').trim();
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(12, 6, 12, 4),
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
      decoration: BoxDecoration(
        color: scheme.primaryContainer.withOpacity(0.22),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.primary.withOpacity(0.2)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.summarize_outlined, size: 15, color: scheme.primary),
              const SizedBox(width: 6),
              Text('已压缩 ${d.coveredCount} 条',
                  style: const TextStyle(
                      fontSize: 12.5, fontWeight: FontWeight.w600)),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  firstLine,
                  maxLines: _digestOpen ? 100 : 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: 12, color: scheme.onSurfaceVariant),
                ),
              ),
              InkWell(
                onTap: () => setState(() => _digestOpen = !_digestOpen),
                borderRadius: BorderRadius.circular(6),
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Icon(
                      _digestOpen
                          ? Icons.expand_less
                          : Icons.expand_more,
                      size: 20,
                      color: scheme.primary),
                ),
              ),
            ],
          ),
          if (_digestOpen) ...[
            const SizedBox(height: 6),
            Text(d.summary,
                style: const TextStyle(fontSize: 12.5, height: 1.55)),
            if (d.openTopics.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text('未决话题：${d.openTopics.join('、')}',
                  style: TextStyle(fontSize: 11.5, color: scheme.outline)),
            ],
            if (d.valenceTrend.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text('走势：${d.valenceTrend}',
                  style: TextStyle(fontSize: 11.5, color: scheme.outline)),
            ],
            const SizedBox(height: 4),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: _refreshDigest,
                style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact),
                child: const Text('重新压缩', style: TextStyle(fontSize: 12)),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 顶部画像条（v0.12.0 起默认折叠成一行：`温度 0.3 ↗ · 想推进 · 暧昧`），
  /// 点开才显示性别 / 风格 / 对方四维 / 温度折线 / 设置入口。
  Widget _buildProfileStrip(ColorScheme scheme) {
    final c = _contact;
    final temp = _temperature;
    final goal = c?.goal ?? Goal.watch;
    final stage = c?.relationStage ?? Stage.stranger;
    final tempColor = AppSemantics.temp(temp);
    String trend = '';
    if (_valences.length >= 2) {
      trend = _valences.last > _valences[_valences.length - 2]
          ? ' ↗'
          : (_valences.last < _valences[_valences.length - 2] ? ' ↘' : ' →');
    }
    final tempLabel =
        temp == null ? '温度 暂无' : '温度 ${AppSemantics.tempText(temp)}$trend';

    return Container(
      width: double.infinity,
      color: scheme.surfaceVariant.withOpacity(0.28),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            onTap: () => setState(() => _profileOpen = !_profileOpen),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 7, 8, 7),
              child: Row(
                children: [
                  Icon(Icons.tune, size: 15, color: scheme.primary),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text.rich(
                      TextSpan(children: [
                        TextSpan(
                          text: tempLabel,
                          style: TextStyle(
                              color: tempColor, fontWeight: FontWeight.w700),
                        ),
                        TextSpan(
                            text: ' · ${Goal.label(goal)} · ${Stage.label(stage)}'),
                      ]),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12.5),
                    ),
                  ),
                  Icon(_profileOpen ? Icons.expand_less : Icons.expand_more,
                      size: 20, color: scheme.outline),
                ],
              ),
            ),
          ),
          if (_profileOpen)
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 0, 10, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '对方性别：${GenderKnown.label(c?.gender ?? GenderKnown.unknown)}'
                    '${c?.stylePref.isNotEmpty == true ? ' · 我的风格：${c!.stylePref}' : ''}',
                    style: TextStyle(fontSize: 11.5, color: scheme.outline),
                  ),
                  if (_traits.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        '对方风格：'
                        '${_traits.map((t) => '${TraitDim.label(t.key)}=${t.value}').join('、')}',
                        style:
                            TextStyle(fontSize: 11.5, color: scheme.outline),
                      ),
                    ),
                  if (_valences.length >= 2)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: SizedBox(
                        height: 28,
                        child: CustomPaint(
                          painter: _SparkPainter(_valences, tempColor),
                          size: const Size(double.infinity, 28),
                        ),
                      ),
                    ),
                  if (_valences.length >= 2)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text('最近 ${_valences.length} 次分析的情绪温度走势（-1 ~ +1）',
                          style: TextStyle(
                              fontSize: 10.5, color: scheme.outline)),
                    ),
                  const SizedBox(height: 6),
                  Align(
                    alignment: Alignment.centerRight,
                    child: FilledButton.tonalIcon(
                      onPressed: _editProfile,
                      icon: const Icon(Icons.edit_outlined, size: 15),
                      label: const Text('设置倾向'),
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        textStyle: const TextStyle(fontSize: 12.5),
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  /// 画像未设目标时的黄底提示条：不设目标，建议就会偏
  Widget _buildGoalHint(ColorScheme scheme) {
    if (_contact == null || _goalHintDismissed) return const SizedBox.shrink();
    if (_contact!.goal != Goal.watch) return const SizedBox.shrink();
    return Material(
      color: AppSemantics.yellowBg(context),
      child: InkWell(
        onTap: _editProfile,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 8, 10, 8),
          child: Row(
            children: [
              Icon(Icons.flag_outlined, size: 15, color: AppSemantics.yellowFg(context)),
              const SizedBox(width: 6),
              const Expanded(
                child: Text(
                  '先设目标（想推进 / 维持 / 工作 / 收尾），建议才准',
                  style: TextStyle(fontSize: 12, height: 1.4),
                ),
              ),
              Text('去设置',
                  style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: scheme.primary)),
              IconButton(
                tooltip: '关掉提示',
                visualDensity: VisualDensity.compact,
                icon: Icon(Icons.close, size: 15, color: scheme.outline),
                onPressed: () => setState(() => _goalHintDismissed = true),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------- 实时监测

  Future<void> _openMonitor() async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => MonitorPage(
          contactId: widget.contactId,
          contactName: widget.contactName,
        ),
      ),
    );
    // 监测里识别出的消息已经直接入库，回来刷一次即可看到
    await _load();
  }

  // ---------------------------------------------------------------- 截图导入
  //
  // 与「实时监测」是两条独立链路，故意留了三个入口（AppBar 图标 / 菜单 / 空状态卡片）：
  // v0.11.2 删悬浮窗截屏时把这条链路连页面带入口一起删了，用户找不到功能。
  // 三个入口里任意一个还在，功能就还能被找到。

  /// 返回新增条数；null 表示用户没导入
  Future<int?> _openImport() async {
    final added = await Navigator.of(context).push<int>(
      MaterialPageRoute(
        builder: (_) => ImportPage(
          contactId: widget.contactId,
          contactName: widget.contactName,
        ),
      ),
    );
    if (added != null && added > 0) {
      await _load();
      _toast('已从截图导入 $added 条');
    }
    return added;
  }

  // ---------------------------------------------------------------- 列表操作

  Future<void> _exportContact() async {
    try {
      final json = await _backup.exportContact(widget.contactId);
      final dir = await getApplicationDocumentsDirectory();
      final name =
          '${widget.contactName}_${DateFormat('yyyyMMdd_HHmmss').format(DateTime.now())}.json';
      final f = File(p.join(dir.path, name));
      await f.writeAsString(json, flush: true);
      await Share.shareXFiles([XFile(f.path)], subject: '会话备份');
    } catch (e) {
      _toast('导出失败：$e');
    }
  }

  Future<void> _buildIndex() async {
    final progress = ValueNotifier<(int, int)>((0, 0));
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => AlertDialog(
        title: const Text('正在建立语义索引'),
        content: ValueListenableBuilder<(int, int)>(
          valueListenable: progress,
          builder: (_, v, __) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('已处理 ${v.$1} / ${v.$2}'),
              const SizedBox(height: 12),
              LinearProgressIndicator(
                value: v.$2 == 0 ? null : v.$1 / v.$2,
              ),
              const SizedBox(height: 12),
              const Text('每条消息会调用一次 Embedding 接口，会消耗额度。',
                  style: TextStyle(fontSize: 12)),
            ],
          ),
        ),
      ),
    );
    try {
      final added = await _analysisSvc.buildVectorIndex(
        widget.contactId,
        onProgress: (done, total) => progress.value = (done, total),
      );
      if (!mounted) return;
      Navigator.of(context, rootNavigator: true).pop();
      _toast('索引完成，新增 $added 条');
    } catch (e) {
      if (!mounted) return;
      Navigator.of(context, rootNavigator: true).pop();
      _toast('$e');
    }
  }

  Future<void> _manualAdd() async {
    final ctrl = TextEditingController();
    var role = MessageRole.other;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: const Text('手动添加一条消息'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SegmentedButton<MessageRole>(
                segments: const [
                  ButtonSegment(
                      value: MessageRole.other, label: Text('对方')),
                  ButtonSegment(value: MessageRole.me, label: Text('我')),
                ],
                selected: {role},
                onSelectionChanged: (s) => setLocal(() => role = s.first),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: ctrl,
                maxLines: 4,
                decoration: const InputDecoration(hintText: '粘贴或输入消息内容'),
              ),
            ],
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('添加')),
          ],
        ),
      ),
    );
    if (ok == true && ctrl.text.trim().isNotEmpty) {
      await _messages.insertOne(MessageRepository.build(
        contactId: widget.contactId,
        role: role,
        content: ctrl.text.trim(),
        source: MessageSource.manual,
      ));
      await _load();
    }
    ctrl.dispose();
  }

  Future<void> _messageActions(ChatMessage m) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (_) => _MessageActionSheet(
        contactId: widget.contactId,
        contactName: widget.contactName,
        message: m,
        existing: _analyses[m.id],
        service: _analysisSvc,
        onChanged: _load,
      ),
    );
    await _load();
  }

  Future<void> _toggleRole(ChatMessage m) async {
    await _messages.updateRole(
      m.id,
      m.role == MessageRole.me ? MessageRole.other : MessageRole.me,
    );
    await _load();
  }

  Future<void> _editContent(ChatMessage m) async {
    final ctrl = TextEditingController(text: m.content);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('修正识别文字'),
        content: TextField(controller: ctrl, maxLines: 5),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true), child: const Text('保存')),
        ],
      ),
    );
    if (ok == true) {
      await _messages.updateContent(m.id, ctrl.text.trim());
      await _load();
    }
    ctrl.dispose();
  }

  Future<void> _deleteMessage(ChatMessage m) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除这条消息？'),
        content: Text(m.content, maxLines: 4, overflow: TextOverflow.ellipsis),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(
                backgroundColor: Theme.of(ctx).colorScheme.error),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await _messages.deleteById(m.id);
      await _load();
    }
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(msg)));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.contactName),
        actions: [
          IconButton(
            tooltip: '聊天倾向 / 画像',
            icon: const Icon(Icons.tune),
            onPressed: _editProfile,
          ),
          IconButton(
            tooltip: '从截图导入聊天记录',
            icon: const Icon(Icons.photo_library_outlined),
            onPressed: _openImport,
          ),
          IconButton(
            tooltip: '实时监测', // 保留原文案：feature_lock 检查这一条，改了要同步改闸门
            icon: const Icon(Icons.sensors),
            onPressed: _openMonitor,
          ),          PopupMenuButton<String>(
            onSelected: (v) {
              switch (v) {
                case 'import':
                  _openImport();
                case 'manual':
                  _manualAdd();
                case 'export':
                  _exportContact();
                case 'index':
                  _buildIndex();
                case 'digest':
                  _refreshDigest();
              }
            },
            itemBuilder: (_) => const [
              PopupMenuItem(
                  value: 'import', child: Text('从截图导入聊天记录（含长截屏）')),
              PopupMenuItem(value: 'manual', child: Text('手动添加消息')),
              PopupMenuItem(value: 'export', child: Text('导出该联系人 JSON')),
              PopupMenuItem(value: 'index', child: Text('建立语义索引')),
              PopupMenuItem(value: 'digest', child: Text('更新会话摘要（压缩历史）')),
            ],
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : Column(
              children: [
                _buildProfileStrip(scheme),
                _buildGoalHint(scheme),
                _buildDigestCard(scheme),
                const Divider(height: 1),
                Expanded(
                  child: _list.isEmpty
                      ? _EmptyChat(
                          onMonitor: _openMonitor,
                          onManual: _manualAdd,
                          onImport: _openImport,
                        )
                      : ListView.builder(
                          padding: const EdgeInsets.only(top: 10, bottom: 24),
                          itemCount: _list.length,
                          itemBuilder: (ctx, i) {
                            final m = _list[i];
                            return MessageBubble(
                              message: m,
                              hasAnalysis: _analyses.containsKey(m.id),
                              onTap: () => _messageActions(m),
                              onLongPress: () => _longPressMenu(m),
                            );
                          },
                        ),
                ),
              ],
            ),
      bottomNavigationBar: Container(
        color: scheme.surface,
        padding: EdgeInsets.only(
          left: 12,
          right: 12,
          top: 8,
          bottom: MediaQuery.of(context).padding.bottom + 8,
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                '点「对方」消息 → 看这一句什么意思；长按可改角色或改字',
                style: TextStyle(fontSize: 11, color: scheme.outline),
              ),
            ),
            const SizedBox(width: 8),
            FilledButton.tonalIcon(
              onPressed: _openAdvisor,
              icon: const Icon(Icons.forum_outlined, size: 16),
              label: const Text('问顾问 · 下一步怎么走'),
              style: FilledButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                textStyle: const TextStyle(fontSize: 12.5),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 打开顾问对话窗口：多轮自由问答（是否继续推进 / 下一步 / 这句话该不该发）
  void _openAdvisor() {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => AdvisorChatPage(
        contactId: widget.contactId,
        contactName: widget.contactName,
      ),
    ));
  }

  Future<void> _longPressMenu(ChatMessage m) async {
    await showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.swap_horiz),
              title: Text(m.role == MessageRole.me ? '标记为「对方」' : '标记为「我」'),
              onTap: () {
                Navigator.pop(ctx);
                _toggleRole(m);
              },
            ),
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: const Text('修正识别文字'),
              onTap: () {
                Navigator.pop(ctx);
                _editContent(m);
              },
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: const Text('删除这条'),
              onTap: () {
                Navigator.pop(ctx);
                _deleteMessage(m);
              },
            ),
          ],
        ),
      ),
    );
  }
}

// ============================================================ 消息操作面板

class _MessageActionSheet extends StatefulWidget {
  const _MessageActionSheet({
    required this.contactId,
    required this.contactName,
    required this.message,
    required this.service,
    required this.onChanged,
    this.existing,
  });

  final String contactId;
  final String contactName;
  final ChatMessage message;
  final AnalysisService service;
  final Future<void> Function() onChanged;
  final AnalysisRecord? existing;

  @override
  State<_MessageActionSheet> createState() => _MessageActionSheetState();
}

class _MessageActionSheetState extends State<_MessageActionSheet> {
  AnalysisRecord? _analysis;
  List<ReplySuggestion>? _suggestions;
  EvaluationRecord? _evaluation;

  bool _busy = false;
  bool _fallback = false;
  String? _error;

  final _draftCtrl = TextEditingController();

  // v0.11.0 风险闸
  final _msgRepo = MessageRepository();
  List<ChatMessage> _history = const [];
  GuardResult? _guard;
  String _goal = 'want_push';
  String _stage = 'know';

  /// 显式放行：用户看清楚红线后坚持要发，这是他的自主权。
  /// 但必须"点一下才算"，不能默认开——默认开闸就等于没有闸。
  bool _forceSend = false;

  @override
  void initState() {
    super.initState();
    _analysis = widget.existing;
    _loadHistory();
    _draftCtrl.addListener(_refreshGuard);
  }

  Future<void> _loadHistory() async {
    try {
      final list = await _msgRepo.recentContext(widget.contactId, limit: 40);
      final contact = await ContactRepository().findById(widget.contactId);
      if (!mounted) return;
      setState(() {
        _history = list;
        if (contact != null) {
          _goal = contact.goal;
          _stage = contact.relationStage;
        }
      });
      // 注意：不能把 _refreshGuard 放进上面那个 setState 里——
      // 里面还有一层 setState，嵌套调是隐患。分开写。
      _refreshGuard();
    } catch (e) {
      AppLog.e('Guard', 'load history failed', e);
    }
  }

  void _refreshGuard() {
    _forceSend = false; // 改了字就重新过闸，放行只管当前这一条
    final draft = _draftCtrl.text.trim();
    if (draft.isEmpty) {
      if (_guard != null) setState(() => _guard = null);
      return;
    }
    final r = Guardrail.check(
      draft: draft,
      history: _history,
      goal: _goal,
      stage: _stage,
    );
    setState(() => _guard = r);
    if (r.level == RiskLevel.red) {
      // 只记代码，不记内容——日志要能随便发出去
      AppLog.i('Guard', 'red ${r.hits.map((h) => h.code).join(",")}');
    }
  }

  void _useText(String t) {
    _draftCtrl.text = t;
    _draftCtrl.selection = TextSelection.collapsed(offset: t.length);
    _refreshGuard();
  }

  void _toastGuard(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
  }

  @override
  void dispose() {
    _draftCtrl.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } catch (e) {
      setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
      await widget.onChanged();
    }
  }

  /// v0.4.0：一次调用同时拿意图 / 情绪 / 三条目标驱动建议
  Future<void> _analyze() => _run(() async {
        final r = await widget.service.analyzeAndSuggest(
          contactId: widget.contactId,
          contactName: widget.contactName,
          target: widget.message,
        );
        setState(() {
          _analysis = r.analysis;
          _suggestions = r.suggestions;
          _fallback = r.fallback;
        });
      });

  Future<void> _evaluate() => _run(() async {
        final r = await widget.service.evaluateDraft(
          contactId: widget.contactId,
          contactName: widget.contactName,
          target: widget.message,
          draft: _draftCtrl.text,
        );
        setState(() => _evaluation = r);
      });

  /// 放行前要用户确认一次：放行只对当前这句有效，改一个字会重新拦。
  Future<void> _askForceSend() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('放行这条？'),
        content: const Text('这条会放行，改一个字会重新拦。\n'
            '放行只对当前这句有效——发不发仍然由你决定，闸只是不再拦你。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('再改改')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('我就是要发')),
        ],
      ),
    );
    if (ok == true) {
      setState(() => _forceSend = true);
      _toastGuard('已放行。这条我只评估，不再拦你。');
    }
  }

  Future<void> _showEvaluation() async {
    final r = _evaluation;
    if (r == null) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('评估结果'),
        content: SizedBox(
          width: double.maxFinite,
          child: SingleChildScrollView(child: _EvaluationCard(record: r)),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('知道了')),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    return Padding(
      padding: EdgeInsets.only(bottom: bottomInset),
      child: DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.8,
        minChildSize: 0.45,
        maxChildSize: 0.96,
        builder: (ctx, controller) => Column(
          children: [
            Expanded(
              child: ListView(
                controller: controller,
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                children: [
            Center(
              child: Container(
                width: 38,
                height: 4,
                decoration: BoxDecoration(
                  color: scheme.outlineVariant,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 14),
            Text('对方消息', style: TextStyle(fontSize: 11, color: scheme.outline)),
            const SizedBox(height: 4),
            SelectableText(
              widget.message.content,
              style: const TextStyle(fontSize: 15, height: 1.5),
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.tonalIcon(
                  onPressed: _busy ? null : _analyze,
                  icon: const Icon(Icons.psychology_alt_outlined, size: 18),
                  label: Text(_analysis == null ? '看这一句什么意思 + 给建议' : '重新分析'),
                ),
                if (_fallback)
                  Chip(
                    label: const Text('离线兜底'),
                    visualDensity: VisualDensity.compact,
                    labelStyle: const TextStyle(fontSize: 11),
                  ),
              ],
            ),
            if (_busy) ...[
              const SizedBox(height: 16),
              const LinearProgressIndicator(),
              const SizedBox(height: 6),
              Text('正在请求模型…', style: TextStyle(fontSize: 12, color: scheme.outline)),
            ],
            if (_error != null) ...[
              const SizedBox(height: 14),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: scheme.errorContainer.withOpacity(0.4),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(_error!,
                    style: TextStyle(fontSize: 12.5, color: scheme.onSurface)),
              ),
            ],
            if (_analysis != null) ...[
              const SizedBox(height: 20),
              _AnalysisCard(record: _analysis!),
            ],
            if (_suggestions != null) ...[
              const SizedBox(height: 20),
              const Text('回复建议',
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
              const SizedBox(height: 10),
              ..._suggestions!.map((s) => SuggestionCard(
                    suggestion: s,
                    onUse: (t) {
                      _draftCtrl.text = t;
                      setState(() {});
                    },
                  )),
            ],
            ],
              ),
            ),
            _buildDraftDock(scheme),
          ],
        ),
      ),
    );
  }

  /// 固定底栏：草稿 + 风险闸 + 评估。
  /// v0.12.0 起不再跟着 ListView 滚：键盘弹出时它就在键盘上方，边打边能看到闸。
  Widget _buildDraftDock(ColorScheme scheme) {
    final blocked = _guard?.blocked == true && !_forceSend;
    final maxCardH = MediaQuery.of(context).size.height * 0.30;
    return Container(
      decoration: BoxDecoration(
        color: scheme.surface,
        border: Border(
          top: BorderSide(color: scheme.outlineVariant.withOpacity(0.6)),
        ),
      ),
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 10),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Text('评估我想发的话',
                  style:
                      TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: scheme.primaryContainer.withOpacity(0.5),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: const Text('先过风险闸',
                    style:
                        TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600)),
              ),
              const Spacer(),
              Text('红线直接拦 · 本地规则',
                  style: TextStyle(fontSize: 10.5, color: scheme.outline)),
            ],
          ),
          const SizedBox(height: 6),
          TextField(
            controller: _draftCtrl,
            minLines: 1,
            maxLines: 3,
            style: const TextStyle(fontSize: 14),
            decoration: const InputDecoration(
              hintText: '写下你准备发出去的话…边写边过闸',
              isDense: true,
              contentPadding:
                  EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            ),
          ),
          if (_guard != null) ...[
            const SizedBox(height: 8),
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxCardH),
              child: SingleChildScrollView(
                child: _GuardrailCard(
                  result: _guard!,
                  bypassed: _forceSend && _guard!.blocked,
                  onUseFallback: _useText,
                  onUseSlim: _useText,
                  onForceSend: _askForceSend,
                ),
              ),
            ),
          ],
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _busy || blocked ? null : _evaluate,
                  icon: const Icon(Icons.fact_check_outlined, size: 18),
                  label: Text(blocked ? '先别发，评估也救不回来' : '评估这条回复'),
                ),
              ),
              if (_evaluation != null) ...[
                const SizedBox(width: 8),
                FilledButton.tonal(
                  onPressed: _showEvaluation,
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                        horizontal: 10, vertical: 8),
                  ),
                  child: Text('${_evaluation!.score} 分 · 看结果',
                      style: const TextStyle(fontSize: 12)),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }
}

class _AnalysisCard extends StatelessWidget {
  const _AnalysisCard({required this.record});
  final AnalysisRecord record;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    Widget row(String label, String value) => Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label,
                  style: TextStyle(fontSize: 11.5, color: scheme.outline)),
              const SizedBox(height: 3),
              Text(value, style: const TextStyle(fontSize: 14, height: 1.5)),
            ],
          ),
        );

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: scheme.outlineVariant.withOpacity(0.6)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.insights, size: 16, color: scheme.primary),
              const SizedBox(width: 6),
              const Text('这一句什么意思',
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
              const Spacer(),
              Text(
                record.createdAt == 0
                    ? ''
                    : DateFormat('MM-dd HH:mm').format(
                        DateTime.fromMillisecondsSinceEpoch(record.createdAt)),
                style: TextStyle(fontSize: 11, color: scheme.outline),
              ),
            ],
          ),
          const SizedBox(height: 12),
          row('字面含义', record.literal),
          row('意图类型', record.intent),
          if (record.expects.isNotEmpty) row('TA 在等我', record.expects),
          row(
            '情绪',
            '${record.emotion}'
            '（倾向 ${record.valence.toStringAsFixed(2)} / 激动 ${record.arousal.toStringAsFixed(2)}）',
          ),
          if (record.concerns.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('原文依据',
                      style:
                          TextStyle(fontSize: 11.5, color: scheme.outline)),
                  const SizedBox(height: 4),
                  ...record.concerns.map((c) => Padding(
                        padding: const EdgeInsets.only(bottom: 3),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text('· ', style: TextStyle(fontSize: 14)),
                            Expanded(
                                child: Text(c,
                                    style: const TextStyle(
                                        fontSize: 13.5, height: 1.45))),
                          ],
                        ),
                      )),
                ],
              ),
            ),
          ConfidenceBar(value: record.confidence),
          if (record.model != null && record.model!.isNotEmpty) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(4),
                    color: record.model == 'local-rules'
                        ? scheme.primary.withOpacity(0.10)
                        : scheme.surfaceVariant.withOpacity(0.6),
                  ),
                  child: Text(
                    record.model == 'local-rules' ? '本地规则' : '模型',
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w600,
                      color: record.model == 'local-rules'
                          ? scheme.primary
                          : scheme.outline,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    record.model == 'local-rules'
                        ? '离线判断 · 只看字面，置信度偏低'
                        : record.model!,
                    style: TextStyle(fontSize: 10.5, color: scheme.outline),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _EvaluationCard extends StatelessWidget {
  const _EvaluationCard({required this.record});
  final EvaluationRecord record;

  Color _scoreColor(ColorScheme s) {
    if (record.score >= 80) return const Color(0xFF2E7D52);
    if (record.score >= 60) return const Color(0xFFB0821E);
    return const Color(0xFFB3261E);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: scheme.outlineVariant.withOpacity(0.6)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text('${record.score}',
                  style: TextStyle(
                      fontSize: 30,
                      fontWeight: FontWeight.w700,
                      color: _scoreColor(scheme))),
              Padding(
                padding: const EdgeInsets.only(bottom: 6, left: 2),
                child: Text('/100',
                    style: TextStyle(fontSize: 12, color: scheme.outline)),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 5),
                  child: Text(record.summary,
                      style: TextStyle(fontSize: 12.5, color: scheme.outline)),
                ),
              ),
            ],
          ),
          if (record.risks.isNotEmpty) ...[
            const SizedBox(height: 10),
            const Text('风险点',
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
            const SizedBox(height: 4),
            ...record.risks.map((r) => Text('· $r',
                style: const TextStyle(fontSize: 13, height: 1.45))),
          ],
          if (record.improvements.isNotEmpty) ...[
            const SizedBox(height: 10),
            const Text('优化方向',
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
            const SizedBox(height: 4),
            ...record.improvements.map((r) => Text('· $r',
                style: const TextStyle(fontSize: 13, height: 1.45))),
          ],
          if (record.rewritten?.isNotEmpty == true) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: scheme.primaryContainer.withOpacity(0.4),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('可以这样说',
                      style:
                          TextStyle(fontSize: 11.5, color: scheme.outline)),
                  const SizedBox(height: 4),
                  SelectableText(record.rewritten!,
                      style: const TextStyle(fontSize: 14, height: 1.5)),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _EmptyChat extends StatelessWidget {
  const _EmptyChat({
    required this.onMonitor,
    required this.onManual,
    required this.onImport,
  });
  final VoidCallback onMonitor;
  final VoidCallback onManual;
  final VoidCallback onImport;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.sensors, size: 44, color: scheme.outline),
            const SizedBox(height: 14),
            const Text('还没有聊天记录',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
            const SizedBox(height: 8),
            Text(
              '现在还在聊 → 看屏幕，点一次刷新看一屏。\n'
              '手上已有截图 → 从截图导入（长截屏也行）。',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12.5, color: scheme.outline, height: 1.6),
            ),
            const SizedBox(height: 18),
            FilledButton.icon(
              onPressed: onMonitor,
              icon: const Icon(Icons.sensors),
              label: const Text('看屏幕'),
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: onImport,
              icon: const Icon(Icons.photo_library_outlined, size: 18),
              label: const Text('从截图导入'),
            ),
            TextButton(onPressed: onManual, child: const Text('手动录入')),
          ],
        ),
      ),
    );
  }
}

/// 情绪温度折线：把最近 N 条 valence 画成一条小曲线（-1 ~ +1）
class _SparkPainter extends CustomPainter {
  _SparkPainter(this.values, this.color);

  final List<double> values;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (values.length < 2) return;
    final zeroY = size.height / 2;
    final paintLine = Paint()
      ..color = color
      ..strokeWidth = 1.6
      ..style = PaintingStyle.stroke
      ..strokeJoin = StrokeJoin.round;
    final paintZero = Paint()
      ..color = color.withOpacity(0.25)
      ..strokeWidth = 0.8;

    canvas.drawLine(Offset(0, zeroY), Offset(size.width, zeroY), paintZero);

    final path = Path();
    for (var i = 0; i < values.length; i++) {
      final x = size.width * (i / (values.length - 1));
      final v = values[i].clamp(-1.0, 1.0);
      final y = zeroY - v * (size.height / 2 - 2);
      if (i == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }
    canvas.drawPath(path, paintLine);

    // 末点标记，方便一眼看出当前温度
    final lastX = size.width;
    final lastV = values.last.clamp(-1.0, 1.0);
    final lastY = zeroY - lastV * (size.height / 2 - 2);
    canvas.drawCircle(
      Offset(lastX, lastY),
      2.6,
      Paint()..color = color,
    );
  }

  @override
  bool shouldRepaint(covariant _SparkPainter old) =>
      old.values != values || old.color != color;
}
// ============================================================ 风险闸卡片

/// 风险闸的展示。设计上有三条克制：
/// 1. 红线**不出现"改写建议"**，只出现"别发 + 保底收尾"，否则用户会以为改改就能发；
/// 2. 每条命中都说清"为什么"，让用户能反驳规则。能被反驳的规则才值得信任；
/// 3. 三指标先给一句人话（留白够 · 接住了「那家」· 你最近说得有点多），数字和解释点开才看。
class _GuardrailCard extends StatefulWidget {
  const _GuardrailCard({
    required this.result,
    required this.onUseFallback,
    required this.onUseSlim,
    required this.onForceSend,
    this.bypassed = false,
  });

  final GuardResult result;
  final ValueChanged<String> onUseFallback;
  final ValueChanged<String> onUseSlim;
  final VoidCallback onForceSend;

  /// true = 用户已确认「我就是要发」：红线卡变灰，不再拦，但也不消失
  final bool bypassed;

  @override
  State<_GuardrailCard> createState() => _GuardrailCardState();
}

class _GuardrailCardState extends State<_GuardrailCard> {
  bool _openMetrics = false;

  /// 三指标 → 一句人话（数字留到点开再看）
  String _humanLine(GuardMetrics m) {
    final parts = <String>[];
    parts.add(m.blank >= 70 ? '留白够' : (m.blank >= 40 ? '留白一般' : '留白太少'));
    parts.add(m.echo == null ? '没接住她的细节' : '接住了「${m.echo}」');
    if (m.myRatio > 0.65) {
      parts.add('你最近说得有点多');
    } else if (m.myRatio < 0.35) {
      parts.add('你回得有点少');
    } else {
      parts.add('你俩节奏差不多');
    }
    return parts.join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final r = widget.result;
    final red = r.level == RiskLevel.red;
    final yellow = r.level == RiskLevel.yellow;
    final bypassed = widget.bypassed && red;

    final fg = bypassed
        ? scheme.outline
        : red
            ? AppSemantics.redFg(context)
            : yellow
                ? AppSemantics.yellowFg(context)
                : AppSemantics.greenFg(context);
    final bg = bypassed
        ? scheme.surfaceVariant.withOpacity(0.35)
        : red
            ? AppSemantics.redBg(context)
            : yellow
                ? AppSemantics.yellowBg(context)
                : AppSemantics.greenBg(context);
    final icon = bypassed
        ? Icons.lock_open
        : red
            ? Icons.front_hand
            : yellow
                ? Icons.warning_amber_rounded
                : Icons.check_circle_outline;
    final label =
        bypassed ? '已放行' : (red ? '停一下' : (yellow ? '能发，但先改' : '可以发'));
    final m = r.metrics;

    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(12),
        border: Border(
          left: BorderSide(
              color: bypassed ? scheme.outlineVariant : fg, width: 4),
          top: BorderSide(color: fg.withOpacity(0.16)),
          right: BorderSide(color: fg.withOpacity(0.16)),
          bottom: BorderSide(color: fg.withOpacity(0.16)),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: red && !bypassed ? 20 : 17, color: fg),
              const SizedBox(width: 6),
              Text(label,
                  style: TextStyle(
                      fontSize: red && !bypassed ? 18 : 14,
                      fontWeight: FontWeight.w800,
                      color: fg)),
              const Spacer(),
              Text('本地规则 · 不联网',
                  style: TextStyle(fontSize: 10, color: scheme.outline)),
            ],
          ),
          if (red && !bypassed) ...[
            const SizedBox(height: 3),
            Text(
                '红线是时机问题，不是措辞问题——这句话现在不该发。改字不会让它变安全，停一停再说。',
                style: TextStyle(fontSize: 11.5, height: 1.5, color: fg)),
          ],
          if (bypassed) ...[
            const SizedBox(height: 4),
            Text('已放行 · 改一个字会重新拦（只评估，不再拦你）',
                style: TextStyle(fontSize: 11.5, color: scheme.outline)),
          ],
          const SizedBox(height: 7),
          Text(r.verdict, style: const TextStyle(fontSize: 12.5, height: 1.6)),
          for (final h in r.hits) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(9),
              decoration: BoxDecoration(
                color: AppSemantics.innerCard(context),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(h.title,
                      style: TextStyle(
                          fontSize: 12, fontWeight: FontWeight.w700, color: fg)),
                  const SizedBox(height: 3),
                  Text('为什么：${h.why}',
                      style: const TextStyle(fontSize: 11.5, height: 1.55)),
                  const SizedBox(height: 2),
                  Text('怎么办：${h.action}',
                      style: const TextStyle(fontSize: 11.5, height: 1.55)),
                ],
              ),
            ),
          ],
          if (r.fallback != null) ...[
            const SizedBox(height: 9),
            Text('保底收尾（把关系停在还有余地的位置）',
                style: TextStyle(fontSize: 11, color: fg)),
            const SizedBox(height: 4),
            _quote(context, r.fallback!, fg,
                onUse: () => widget.onUseFallback(r.fallback!)),
          ],
          if (r.slim != null) ...[
            const SizedBox(height: 9),
            Text('减配版（去自证 + 砍长度 + 留接口）',
                style: TextStyle(fontSize: 11, color: fg)),
            const SizedBox(height: 4),
            _quote(context, r.slim!, fg, onUse: () => widget.onUseSlim(r.slim!)),
          ],
          // 三指标：一句人话 + 点开看数字
          const SizedBox(height: 8),
          InkWell(
            onTap: () => setState(() => _openMetrics = !_openMetrics),
            borderRadius: BorderRadius.circular(6),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: Row(
                children: [
                  Icon(Icons.speed, size: 14, color: fg),
                  const SizedBox(width: 5),
                  Expanded(
                    child: Text(_humanLine(m),
                        style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            height: 1.4,
                            color: fg)),
                  ),
                  Icon(_openMetrics ? Icons.expand_less : Icons.expand_more,
                      size: 17, color: fg),
                ],
              ),
            ),
          ),
          if (_openMetrics) ...[
            const SizedBox(height: 2),
            Container(
              padding: const EdgeInsets.all(9),
              decoration: BoxDecoration(
                color: AppSemantics.innerCard(context),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _metricLine('留白度 ${m.blank} / 100',
                      '这句话给对方留了多少能接的口子：问句、语气词、不把话说死。分越高越有余地。'),
                  _metricLine(
                      m.echo == null ? '接住细节：没有' : '接住细节：「${m.echo}」',
                      '草稿里有没有出现她最近说过的具体词（≥2 字）。接住细节比十句夸赞管用。'),
                  _metricLine('我方占比 ${(m.myRatio * 100).round()}%',
                      '最近 12 条里你说了多少。超过 65% 就是你在追着说。'),
                  if (m.consecMine > 0)
                    _metricLine(
                        '连发 ${m.consecMine} 条', '最近连着几条都是你发的、她没回。'),
                ],
              ),
            ),
          ],
          if (m.needScene) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: AppSemantics.innerCard(context),
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Text(
                '提示：你们纯文字已经聊了好几天，从来没出现过电话或见面。'
                '文字是低张力媒介——现在最该做的不是想下一句，是换个场景。',
                style: TextStyle(fontSize: 11.5, height: 1.6),
              ),
            ),
          ],
          // 「我就是要发」：红线卡底部的一行小字链接——不抢眼，但必须在，没出口的闸用户会卸载
          if (red && !bypassed) ...[
            const SizedBox(height: 6),
            Align(
              alignment: Alignment.centerRight,
              child: InkWell(
                onTap: widget.onForceSend,
                borderRadius: BorderRadius.circular(6),
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                  child: Text('我知道，我就是要发 →',
                      style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: scheme.outline,
                          decoration: TextDecoration.underline)),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _metricLine(String head, String explain) => Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(head,
                style:
                    const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700)),
            const SizedBox(height: 1),
            Text(explain, style: const TextStyle(fontSize: 11, height: 1.5)),
          ],
        ),
      );

  Widget _quote(BuildContext context, String text, Color fg,
      {required VoidCallback onUse}) {
    return Container(
      padding: const EdgeInsets.fromLTRB(9, 7, 8, 6),
      decoration: BoxDecoration(
        color: AppSemantics.innerCard(context),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(text, style: const TextStyle(fontSize: 12, height: 1.55)),
          const SizedBox(height: 2),
          Row(
            children: [
              TextButton.icon(
                onPressed: onUse,
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  minimumSize: const Size(0, 28),
                ),
                icon: Icon(Icons.input, size: 14, color: fg),
                label: Text('填入草稿',
                    style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: fg)),
              ),
              const Spacer(),
              TextButton.icon(
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: text));
                  ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                      content: Text('已复制'),
                      duration: Duration(milliseconds: 1500)));
                },
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  minimumSize: const Size(0, 28),
                ),
                icon: Icon(Icons.copy, size: 14, color: fg),
                label: Text('复制', style: TextStyle(fontSize: 11.5, color: fg)),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
