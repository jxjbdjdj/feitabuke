import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/utils/logger.dart';
import '../../data/backup/backup_service.dart';
import '../../data/models/models.dart';
import '../../data/repositories/analysis_repository.dart';
import '../../data/repositories/contact_repository.dart';
import '../theme.dart';
import 'contact_detail_page.dart';
import 'diagnostics_page.dart';
import 'settings_page.dart';

/// 首页：联系人（每个联系人 = 一个独立的对话分析库）
class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _repo = ContactRepository();
  final _analysisRepo = AnalysisRepository();
  final _backup = BackupService();

  List<Contact> _items = const [];
  Map<String, double?> _temps = const {};
  bool _loading = true;

  /// 首页筛选：全部 / 降温中（温度 < 0）
  String _filter = 'all';

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final list = await _repo.listAll();
    // 每个联系人的关系温度：最近若干次分析的 valence 均值（本地算，不调模型）
    final temps = <String, double?>{};
    for (final c in list) {
      try {
        final v = await _analysisRepo.recentValences(c.id);
        temps[c.id] = v.isEmpty ? null : v.reduce((a, b) => a + b) / v.length;
      } catch (_) {
        temps[c.id] = null;
      }
    }
    if (!mounted) return;
    setState(() {
      _items = list;
      _temps = temps;
      _loading = false;
    });
  }

  Future<void> _openDetail(Contact c) async {
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => ContactDetailPage(
        contactId: c.id,
        contactName: c.name,
      ),
    ));
    _load();
  }

  Future<void> _addContact() async {
    final nameCtrl = TextEditingController();
    final remarkCtrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('新建联系人'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: nameCtrl,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: '称呼 / 昵称',
                hintText: '例如：王工、张经理',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: remarkCtrl,
              decoration: const InputDecoration(
                labelText: '备注（可选）',
                hintText: '关系、渠道、认识场景',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true), child: const Text('创建')),
        ],
      ),
    );
    if (ok == true && nameCtrl.text.trim().isNotEmpty) {
      final name = nameCtrl.text.trim();
      final remark = remarkCtrl.text.trim();
      nameCtrl.dispose();
      remarkCtrl.dispose();
      final id = await _repo.create(name: name, remark: remark);
      await _load();
      if (!mounted) return;
      // 建完直接进详情页：下一步就是设目标（不设目标，建议会偏）
      await Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => ContactDetailPage(
          contactId: id,
          contactName: name,
        ),
      ));
      if (mounted) _load();
      return;
    }
    nameCtrl.dispose();
    remarkCtrl.dispose();
  }

  Future<void> _delete(Contact c) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('删除「${c.name}」？'),
        content: const Text('该联系人的全部消息、分析记录、回复建议都会一并删除，且无法恢复。'
            '建议先导出备份。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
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
      await _repo.delete(c.id);
      await _load();
    }
  }

  // ---------------- 备份 / 恢复 ----------------

  Future<void> _exportBackup() async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final stamp = DateFormat('yyyyMMdd_HHmmss').format(DateTime.now());
      final target = p.join(dir.path, 'chat_insight_backup_$stamp.json');
      final path = await _backup.exportToFile(target);
      if (!mounted) return;
      await Share.shareXFiles([XFile(path)],
          subject: '非谈不可备份');
    } catch (e) {
      _toast('导出失败：$e');
    }
  }

  Future<void> _importBackup() async {
    final picked = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['json'],
    );
    final path = picked?.files.single.path;
    if (path == null) return;
    if (!mounted) return;

    final wipe = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('导入备份'),
        content: const Text('导入会按 id 合并数据：同 id 记录被覆盖，不同 id 记录保留。\n\n'
            '是否先清空本机现有数据？（选择"清空后导入"会删除当前全部聊天记录）'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, null), child: const Text('取消')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, false), child: const Text('合并导入')),
          FilledButton(
            style: FilledButton.styleFrom(
                backgroundColor: Theme.of(ctx).colorScheme.error),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('清空后导入'),
          ),
        ],
      ),
    );
    if (wipe == null) return;

    try {
      final json = await File(path).readAsString();
      final result = await _backup.importJson(json, wipeFirst: wipe);
      await _load();
      _toast(result.toString());
    } catch (e) {
      _toast('导入失败：$e');
    }
  }

  Future<void> _wipeAll() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('抹除本机全部数据'),
        content: const Text('将删除所有联系人、消息、分析记录与设置。此操作不可恢复，'
            '建议先导出备份。确定继续？'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(
                backgroundColor: Theme.of(ctx).colorScheme.error),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('全部删除'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await _backup.wipeAll();
      await _load();
      _toast('已清空');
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
        title: const Text('非谈不可'),
        actions: [
          // 日志入口必须一级可见：上一版把它藏在"备份与数据"菜单第 5 项里，
          // 结果用户根本不知道有这个东西。功能写了但找不到，等于没写。
          IconButton(
            tooltip: '运行日志与反馈',
            icon: Badge(
              isLabelVisible: AppLog.lastError != null,
              smallSize: 8,
              child: const Icon(Icons.bug_report_outlined),
            ),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const DiagnosticsPage()),
            ),
          ),
          PopupMenuButton<String>(
            icon: const Icon(Icons.inventory_2_outlined),
            tooltip: '备份与数据',
            onSelected: (v) {
              switch (v) {
                case 'export':
                  _exportBackup();
                case 'import':
                  _importBackup();
                case 'wipe':
                  _wipeAll();
                case 'diag':
                  Navigator.of(context).push(MaterialPageRoute(
                    builder: (_) => const DiagnosticsPage(),
                  ));
              }
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'export', child: Text('导出全量备份')),
              PopupMenuItem(value: 'import', child: Text('导入备份')),
              PopupMenuDivider(),
              PopupMenuItem(value: 'diag', child: Text('诊断与反馈（导出日志）')),
              PopupMenuDivider(),
              PopupMenuItem(value: 'wipe', child: Text('抹除本机数据')),
            ],
          ),
          IconButton(
            icon: const Icon(Icons.settings_outlined),
            tooltip: '设置',
            onPressed: () async {
              await Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => const SettingsPage(),
              ));
              _load();
            },
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _addContact,
        icon: const Icon(Icons.person_add_alt_1),
        label: const Text('新建联系人'),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _items.isEmpty
              ? _EmptyState(onCreate: _addContact)
              : Column(
                  children: [
                    // 筛选：一眼看出哪个联系人现在最该管
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                      child: Row(
                        children: [
                          ChoiceChip(
                            label: const Text('全部', style: TextStyle(fontSize: 12)),
                            selected: _filter == 'all',
                            visualDensity: VisualDensity.compact,
                            onSelected: (_) => setState(() => _filter = 'all'),
                          ),
                          const SizedBox(width: 8),
                          ChoiceChip(
                            label: const Text('降温中', style: TextStyle(fontSize: 12)),
                            selected: _filter == 'cooling',
                            visualDensity: VisualDensity.compact,
                            onSelected: (_) => setState(() => _filter = 'cooling'),
                          ),
                          const Spacer(),
                          if (_items.isNotEmpty)
                            Text('${_items.length} 个联系人',
                                style: TextStyle(
                                    fontSize: 11.5,
                                    color: scheme.outline)),
                        ],
                      ),
                    ),
                    Expanded(
                      child: Builder(builder: (ctx) {
                        final visible = _filter == 'cooling'
                            ? _items
                                .where((c) => (_temps[c.id] ?? 0) < 0)
                                .toList()
                            : _items;
                        if (visible.isEmpty) {
                          return Center(
                            child: Text('没有降温中的联系人',
                                style: TextStyle(
                                    fontSize: 13, color: scheme.outline)),
                          );
                        }
                        return ListView.separated(
                          padding: const EdgeInsets.fromLTRB(12, 8, 12, 96),
                          itemCount: visible.length,
                          separatorBuilder: (_, __) => const SizedBox(height: 8),
                          itemBuilder: (ctx, i) {
                            final c = visible[i];
                            return _ContactTile(
                              contact: c,
                              temp: _temps[c.id],
                              onTap: () => _openDetail(c),
                              onLongPress: () => _delete(c),
                            );
                          },
                        );
                      }),
                    ),
                  ],
                ),
      // 底部一句常驻提示，提醒用户数据边界
      bottomNavigationBar: Container(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 10),
        color: scheme.surfaceVariant.withOpacity(0.35),
        child: Row(
          children: [
            Icon(Icons.lock_outline, size: 13, color: scheme.outline),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                '数据仅存本机；仅在点击分析时发送文本到你配置的模型接口',
                style: TextStyle(fontSize: 11, color: scheme.outline),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ContactTile extends StatelessWidget {
  const _ContactTile({
    required this.contact,
    required this.onTap,
    required this.onLongPress,
    this.temp,
  });

  final Contact contact;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  /// 关系温度（最近 valence 均值）；null = 还没分析过
  final double? temp;

  static String _relTime(int? ts) {
    if (ts == null) return '暂无对话';
    final d = DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(ts));
    if (d.inMinutes < 1) return '刚刚';
    if (d.inMinutes < 60) return '${d.inMinutes} 分钟前';
    if (d.inHours < 24) return '${d.inHours} 小时前';
    if (d.inDays < 30) return '${d.inDays} 天前';
    return DateFormat('MM-dd').format(DateTime.fromMillisecondsSinceEpoch(ts));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final tColor = AppSemantics.temp(temp);
    return Material(
      color: scheme.surface,
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        onLongPress: onLongPress,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
          child: Row(
            children: [
              CircleAvatar(
                radius: 21,
                backgroundColor: scheme.primaryContainer.withOpacity(0.7),
                child: Text(
                  contact.name.isEmpty ? '?' : contact.name.substring(0, 1),
                  style: TextStyle(
                    color: scheme.onPrimaryContainer,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(contact.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  fontSize: 15, fontWeight: FontWeight.w600)),
                        ),
                        if (contact.remark?.isNotEmpty == true) ...[
                          const SizedBox(width: 6),
                          Flexible(
                            child: Text(contact.remark!,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                    fontSize: 11.5, color: scheme.outline)),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        // 温度：色点 + 数字（同一语义全 App 一个色）
                        Container(
                          width: 7,
                          height: 7,
                          decoration: BoxDecoration(
                            color: tColor,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Text(
                          temp == null ? '未测' : AppSemantics.tempText(temp),
                          style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: tColor),
                        ),
                        const SizedBox(width: 8),
                        Text(_relTime(contact.lastMessageTs),
                            style:
                                TextStyle(fontSize: 11.5, color: scheme.outline)),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text('${contact.messageCount} 条',
                      style: TextStyle(fontSize: 12, color: scheme.outline)),
                  const SizedBox(height: 4),
                  Icon(Icons.chevron_right, size: 18, color: scheme.outline),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({required this.onCreate});
  final VoidCallback onCreate;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final steps = <(String, String)>[
      ('新建一个联系人', '每个联系人一个独立分析库，互不串数据'),
      ('告诉他你想怎么推进', '想推进 / 维持朋友 / 工作客户 / 想收尾——不设目标，建议会偏'),
      ('看一屏屏幕，或手动录入几条', '停在聊天窗口点一次刷新，只读当前这一屏，不连续抓屏'),
    ];
    return ListView(
      padding: const EdgeInsets.fromLTRB(24, 36, 24, 40),
      children: [
       Icon(Icons.chat_bubble_outline, size: 42, color: scheme.primary),
        const SizedBox(height: 12),
        const Center(
          child: Text('三步上手',
              style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
        ),
        const SizedBox(height: 18),
        Container(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 6),
          decoration: BoxDecoration(
            color: scheme.primaryContainer.withOpacity(0.25),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: scheme.primary.withOpacity(0.2)),
          ),
          child: Column(
            children: [
              for (var i = 0; i < steps.length; i++)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Container(
                        width: 22,
                        height: 22,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: scheme.primary,
                          shape: BoxShape.circle,
                        ),
                        child: Text('${i + 1}',
                            style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color: scheme.onPrimary)),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(steps[i].$1,
                                style: const TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w600)),
                            const SizedBox(height: 2),
                            Text(steps[i].$2,
                                style: TextStyle(
                                    fontSize: 11.5,
                                    height: 1.5,
                                    color: scheme.outline)),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 18),
        Center(
          child: FilledButton.icon(
            onPressed: onCreate,
            icon: const Icon(Icons.add),
            label: const Text('新建第一个联系人'),
          ),
        ),
      ],
    );
  }
}
