import 'package:flutter/material.dart';

import '../../core/constants.dart';
import '../../data/models/models.dart';
import '../../data/repositories/message_repository.dart';
import '../../services/floating/floating_capture.dart';
import '../../services/snap/snap_service.dart';

/// 看屏幕（v0.13.0）。
///
/// 这一页和 v0.12 的「实时监测」是两种东西，别再混：
/// * 旧版：框一块区域 → 开始 → 连续抓帧 → 暂停/取消/结束，是一台状态机；
/// * 现在：用户点「刷新」抓一帧整屏，识别完给一次建议，结束。没有"在不在监测"这种状态。
///
/// 为什么去掉框选：用户的原话是「框选区域这个功能比较鸡肋，应该是整个页面」。
/// 为什么去掉连续抓：连续抓需要用户一直盯着、还得记得停，实际用起来反而更累；
/// 而聊天是低频动作，对方一晚上也就发几条，点一下刷新的成本很低。
class MonitorPage extends StatefulWidget {
  const MonitorPage({
    super.key,
    required this.contactId,
    required this.contactName,
  });

  final String contactId;
  final String contactName;

  @override
  State<MonitorPage> createState() => _MonitorPageState();
}

class _MonitorPageState extends State<MonitorPage> {
  final _floating = FloatingCapture();
  final _messageRepo = MessageRepository();
  final _shown = <ChatMessage>[];

  SnapResult? _result;
  bool _starting = false;

  @override
  void initState() {
    super.initState();
    // 这一页打开就代表"要分析这个人"，绑定后刷新出来的消息才记得住归属
    SnapService.instance.bindContact(
      contactId: widget.contactId,
      contactName: widget.contactName,
    );
    SnapService.instance.lastResult.addListener(_onResult);
    _result = SnapService.instance.lastResult.value;
    _load();
  }

  @override
  void dispose() {
    SnapService.instance.lastResult.removeListener(_onResult);
    super.dispose();
  }

  void _onResult() {
    if (!mounted) return;
    final r = SnapService.instance.lastResult.value;
    setState(() => _result = r);
    if (r != null && r.ok && r.newCount > 0) _load();
  }

  Future<void> _load() async {
    try {
      final list = await _messageRepo.listByContact(widget.contactId, limit: 40);
      if (!mounted) return;
      setState(() {
        _shown
          ..clear()
          ..addAll(list.reversed);
      });
    } catch (_) {}
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _askOverlay() async {
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('需要「显示在其他应用上层」权限'),
        content: const Text('悬浮窗要浮在聊天界面上，才能让你在那儿点刷新。\n\n'
            '系统设置 → 应用 → 非谈不可 → 显示在其他应用上层 → 允许，然后回来重试。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('稍后')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('去设置')),
        ],
      ),
    );
    if (go == true) await _floating.requestOverlayPermission();
  }

  /// 把悬浮窗叫出来。叫出来之后用户就切到微信，在那边点刷新。
  Future<void> _openPanel() async {
    setState(() => _starting = true);
    try {
      if (!await _floating.hasOverlayPermission()) {
        await _askOverlay();
        return;
      }
      if (!await _floating.isRunning()) {
        final st = await _floating.start();
        if (st == 'awaiting_permission') {
          _toast('在系统弹窗底部点「立即开始」或「允许」，然后再点一次「看屏幕」');
          return;
        }
        // 服务刚起来，等悬浮球挂上窗口
        await Future<void>.delayed(const Duration(milliseconds: 700));
      }
      await _floating.showPanel();
      _toast('已就绪。切到微信，停在和 TA 的聊天窗口，点悬浮窗上的「刷新」');
    } catch (e) {
      _toast('没起来：$e');
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  /// 彻底关掉悬浮窗（连同悬浮球一起消失）。
  ///
  /// 用户的反馈是"这个截屏按钮…应用在运行时是没办法关闭的"：
  /// v0.13.0 里点面板上的 ✕ 只是移除面板，但只要 App 还在跑，下一次出结果
  /// 面板就又自己冒出来。这里给一个明确的关停入口——停服务，比"隐藏"更符合
  /// 用户对"关闭"的理解。
  Future<void> _closePanel() async {
    setState(() => _starting = true);
    try {
      await _floating.stop();
      _toast('悬浮窗已关闭。要再用，点上面「看屏幕」');
    } catch (e) {
      _toast('关不掉：$e');
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text('看屏幕 · ${widget.contactName}')),
      body: Column(
        children: [
          _buildGuide(scheme),
          if (_result != null) _buildResultCard(scheme, _result!),
          const Divider(height: 1),
          Expanded(child: _buildList(scheme)),
        ],
      ),
    );
  }

  Widget _buildGuide(ColorScheme scheme) {
    return Container(
      width: double.infinity,
      color: scheme.surfaceVariant.withOpacity(0.32),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '停到和 TA 的聊天窗口，点悬浮窗上的「刷新」，抓当前这一屏。'
            '一次能看到的几条都会被认出来；想看更早的，往上滑一屏再刷一次。',
            style: TextStyle(fontSize: 12.5, color: scheme.outline, height: 1.5),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            children: [
              FilledButton.icon(
                onPressed: _starting ? null : _openPanel,
                icon: _starting
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.screen_search_desktop_outlined, size: 18),
                label: const Text('看屏幕（叫出悬浮窗）'),
              ),
              OutlinedButton.icon(
                onPressed: _starting ? null : _closePanel,
                icon: const Icon(Icons.close, size: 18),
                label: const Text('关闭悬浮窗'),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '不连续抓屏、不后台采集：只有你点一次刷新，才抓一帧。'
            '不想用了点「关闭悬浮窗」，悬浮球和面板都会消失。',
            style: TextStyle(fontSize: 11, color: scheme.outline),
          ),
        ],
      ),
    );
  }

  Widget _buildResultCard(ColorScheme scheme, SnapResult r) {
    final ok = r.ok;
    final fg = ok ? scheme.primary : scheme.error;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(14, 12, 14, 6),
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: fg.withOpacity(0.07),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: fg.withOpacity(0.30)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(ok ? Icons.visibility_outlined : Icons.report_outlined,
                  size: 15, color: fg),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  r.statusLine,
                  style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: fg),
                ),
              ),
              Text(
                '${r.at.hour.toString().padLeft(2, '0')}:'
                '${r.at.minute.toString().padLeft(2, '0')}',
                style: TextStyle(fontSize: 11, color: scheme.outline),
              ),
            ],
          ),
          const SizedBox(height: 8),
          SelectableText(
            r.detail,
            style: const TextStyle(fontSize: 13, height: 1.5),
          ),
        ],
      ),
    );
  }

  Widget _buildList(ColorScheme scheme) {
    if (_shown.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Text(
            '这个人名下还没有消息。\n\n'
            '1. 点上面「看屏幕」，把悬浮窗叫出来\n'
            '2. 切到微信，停在和 TA 的聊天窗口\n'
            '3. 点悬浮窗上的「刷新」\n'
            '4. 回到这里，就能看到识别结果和建议',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13, height: 1.6, color: scheme.outline),
          ),
        ),
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      itemCount: _shown.length,
      itemBuilder: (_, i) {
        final m = _shown[i];
        final mine = m.role == MessageRole.me;
        return Align(
          alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
          child: Container(
            margin: const EdgeInsets.symmetric(vertical: 4),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            constraints: BoxConstraints(
                maxWidth: MediaQuery.of(context).size.width * 0.78),
            decoration: BoxDecoration(
              color: mine
                  ? scheme.primary.withOpacity(0.14)
                  : scheme.surfaceVariant,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(m.content, style: const TextStyle(height: 1.35)),
                const SizedBox(height: 2),
                Text(
                  '${m.role.label} · ${m.source.label}',
                  style: TextStyle(fontSize: 10, color: scheme.outline),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
