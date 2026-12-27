import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../data/models/models.dart';
import '../../data/repositories/advice_repository.dart';
import '../../data/repositories/settings_repository.dart';
import '../../services/analysis/analysis_service.dart';
import '../../services/llm/llm_config.dart';
import '../theme.dart';

/// 顾问对话窗口：把「画像 + 会话摘要 + 最近聊天」交给模型，
/// 让用户直接问"我还要不要继续推进""下一步怎么走""这句话该不该发"。
///
/// v0.8.0 起走提示词的 mode=advise：模型回结构化 JSON（verdict / conclusion /
/// evidence / next_steps / gaps），这里渲染成四段式正文，再存库、展示。
class AdvisorChatPage extends StatefulWidget {
  const AdvisorChatPage({
    super.key,
    required this.contactId,
    required this.contactName,
  });

  final String contactId;
  final String contactName;

  @override
  State<AdvisorChatPage> createState() => _AdvisorChatPageState();
}

class _AdvisorChatPageState extends State<AdvisorChatPage> {
  final _repo = AdviceRepository();
  final _svc = AnalysisService();

  final _input = TextEditingController();
  final _scroll = ScrollController();

  List<AdviceMessage> _list = const [];
  bool _loading = true;
  bool _busy = false;
  String? _error;
  int _contextCount = 0;

  /// 当前引擎标签：本地规则 / API · 模型名（用户有权知道回答是谁给的）
  String _engineLabel = '本地规则 · 离线';

  static const _quickAsks = <String>[
    '我还要不要继续推进？',
    '下一步该怎么做？',
    '要不要先冷几天？',
    '她这话到底什么意思？',
  ];

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final history = await _repo.list(widget.contactId);
    // 顶部那句"N 条聊天"要和主窗口给模型的数量一致（24 条）
    const contextCount = 24;
    // 当前引擎：本地规则还是 API，显示在标题下面
    var engine = '本地规则 · 离线';
    try {
      final mode = await _svc.engineMode();
      if (mode == 'api') {
        final cfg = await LlmConfig.load(SettingsRepository());
        engine = 'API · ${cfg.chatModel.isEmpty ? '未填模型名' : cfg.chatModel}';
      }
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _list = history;
      _contextCount = contextCount;
      _engineLabel = engine;
      _loading = false;
    });
    _jumpToBottom();
  }

  void _jumpToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scroll.hasClients) return;
      _scroll.animateTo(
        _scroll.position.maxScrollExtent,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
      );
    });
  }

  Future<void> _send([String? preset]) async {
    if (_busy) return;
    final text = (preset ?? _input.text).trim();
    if (text.isEmpty) return;
    _input.clear();

    // 先把用户这句落库，界面立刻显示
    final mine = await _repo.append(
      contactId: widget.contactId,
      role: 'me',
      content: text,
    );
    if (!mounted) return;
    setState(() {
      _list = [..._list, mine];
      _busy = true;
      _error = null;
    });
    _jumpToBottom();

    // 前若干轮（不含刚发出去的这句）作为 advise_history
    final prior = _list.length > 25
        ? _list.sublist(_list.length - 25, _list.length - 1)
        : _list.sublist(0, _list.length - 1);
    final turns = [
      for (final m in prior)
        m.isMe ? AdviseTurn.user(m.content) : AdviseTurn.assistant(m.content),
    ];

    try {
      final outcome = await _svc.advise(
        contactId: widget.contactId,
        contactName: widget.contactName,
        question: text,
        turns: turns,
      );
      if (!mounted) return;
      if (outcome.fallback) {
        // 兜底文案不入库：这是"没问出来"，不是顾问的回答
        setState(() {
          _busy = false;
          _error = outcome.conclusion;
        });
        _jumpToBottom();
        return;
      }
      final saved = await _repo.append(
        contactId: widget.contactId,
        role: 'advisor',
        content: outcome.text,
      );
      if (!mounted) return;
      setState(() {
        _list = [..._list, saved];
        _busy = false;
      });
      _jumpToBottom();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '这次没问出来：$e';
      });
      _jumpToBottom();
    }
  }

  Future<void> _clear() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清空这个联系人的顾问对话？'),
        content: const Text('只清空聊天记录，联系人、消息、画像都不动。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('清空')),
        ],
      ),
    );
    if (ok != true) return;
    await _repo.clear(widget.contactId);
    if (!mounted) return;
    setState(() {
      _list = const [];
      _error = null;
    });
  }

  void _copyLast() {
    final last = _list.where((m) => !m.isMe).toList();
    if (last.isEmpty) return;
    Clipboard.setData(ClipboardData(text: last.last.content));
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('已复制最后一条回答')));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('下一步怎么走 · ${widget.contactName}',
                style: const TextStyle(fontSize: 16)),
            Text(
              '当前引擎：$_engineLabel · 最近 $_contextCount 条 + 画像 + 摘要',
              style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: '复制最后一条回答',
            onPressed: _list.isEmpty ? null : _copyLast,
            icon: const Icon(Icons.copy_all_outlined),
          ),
          IconButton(
            tooltip: '清空对话',
            onPressed: _list.isEmpty ? null : _clear,
            icon: const Icon(Icons.delete_outline),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : Column(
              children: [
                Expanded(
                  child: _list.isEmpty && !_busy
                      ? _buildIntro(scheme)
                      : ListView(
                          controller: _scroll,
                          padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
                          children: [
                            for (final m in _list)
                              m.isMe ? _bubble(m, scheme) : _AdviceBubble(message: m),
                            if (_busy)
                              Padding(
                                padding: const EdgeInsets.symmetric(vertical: 8),
                                child: Row(
                                  children: [
                                    const SizedBox(
                                        width: 14,
                                        height: 14,
                                        child: CircularProgressIndicator(
                                            strokeWidth: 2)),
                                    const SizedBox(width: 8),
                                    Text('顾问在想…',
                                        style: TextStyle(
                                            fontSize: 12,
                                            color: scheme.onSurfaceVariant)),
                                  ],
                                ),
                              ),
                            if (_error != null) _errorBubble(_error!, scheme),
                          ],
                        ),
                ),
                _buildInputBar(scheme),
              ],
            ),
    );
  }

  Widget _buildIntro(ColorScheme scheme) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: scheme.surfaceVariant.withOpacity(0.2),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('这里只做一件事：帮你判断这段关系怎么走',
                    style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: scheme.onSurface)),
                const SizedBox(height: 6),
                Text(
                  '想问具体某一句什么意思 → 关掉这里，去点那条消息；\n'
                  '想问整体方向（要不要继续推进、下一步）→ 留在这里。',
                  style: TextStyle(
                      fontSize: 12,
                      height: 1.55,
                      fontWeight: FontWeight.w600,
                      color: scheme.primary),
                ),
                const SizedBox(height: 8),
                Text(
                  '顾问会读到你给 ${widget.contactName} 设的目标、关系阶段、'
                  '对方的沟通风格、会话摘要，以及最近 $_contextCount 条聊天，'
                  '然后直接站队：继续 / 放缓 / 收手 / 等对方先动，并给下一步。',
                  style: TextStyle(
                      fontSize: 12.5, height: 1.6, color: scheme.onSurfaceVariant),
                ),
                const SizedBox(height: 6),
                Text(
                  '它不说教，也不教 PUA；材料不够时会直接告诉你缺什么。',
                  style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          Text('可以直接问',
              style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final q in _quickAsks)
                ActionChip(
                  label: Text(q, style: const TextStyle(fontSize: 12)),
                  onPressed: () => _send(q),
                ),
            ],
          ),
          const SizedBox(height: 18),
          Text(
            '回答固定四段：结论 → 依据 → 下一步（带可复制话术）→ 还缺什么。',
            style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  Widget _bubble(AdviceMessage m, ColorScheme scheme) {
    final mine = m.isMe;
    return Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: GestureDetector(
        onLongPress: () {
          Clipboard.setData(ClipboardData(text: m.content));
          ScaffoldMessenger.of(context)
              .showSnackBar(const SnackBar(content: Text('已复制')));
        },
        child: Container(
          margin: const EdgeInsets.symmetric(vertical: 5),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          constraints: BoxConstraints(
              maxWidth: MediaQuery.of(context).size.width * 0.86),
          decoration: BoxDecoration(
            color: mine ? scheme.primary : scheme.surfaceVariant,
            borderRadius: BorderRadius.only(
              topLeft: const Radius.circular(14),
              topRight: const Radius.circular(14),
              bottomLeft: Radius.circular(mine ? 14 : 4),
              bottomRight: Radius.circular(mine ? 4 : 14),
            ),
          ),
          child: Text(
            m.content,
            style: TextStyle(
              fontSize: 13.5,
              height: 1.6,
              color: mine ? scheme.onPrimary : scheme.onSurface,
            ),
          ),
        ),
      ),
    );
  }

  Widget _errorBubble(String err, ColorScheme scheme) {
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 6),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.errorContainer.withOpacity(0.45),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(err,
              style: TextStyle(fontSize: 12.5, color: scheme.onErrorContainer)),
          const SizedBox(height: 4),
          Row(
            children: [
              TextButton(
                onPressed: () => setState(() => _error = null),
                child: const Text('知道了'),
              ),
              TextButton(
                onPressed: () {
                  final lastMine = _list.where((m) => m.isMe).toList();
                  if (lastMine.isEmpty) return;
                  setState(() => _error = null);
                  _send(lastMine.last.content);
                },
                child: const Text('再问一次'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildInputBar(ColorScheme scheme) {
    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
        decoration: BoxDecoration(
          color: scheme.surface,
          border: Border(
              top: BorderSide(
                  color: scheme.outlineVariant.withOpacity(0.5))),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Expanded(
              child: TextField(
                controller: _input,
                minLines: 1,
                maxLines: 4,
                textInputAction: TextInputAction.newline,
                style: const TextStyle(fontSize: 13.5),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: '问它：我还要不要继续推进？',
                  hintStyle: TextStyle(
                      fontSize: 13, color: scheme.onSurfaceVariant),
                  filled: true,
                  fillColor: scheme.surfaceVariant.withOpacity(0.35),
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(20),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            IconButton.filled(
              onPressed: _busy ? null : () => _send(),
              icon: _busy
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.send_rounded, size: 18),
            ),
          ],
        ),
      ),
    );
  }
}

// ============================================================ 顾问回答：四段式折叠渲染

/// 把 `AdviceOutcome.text` 的「【结论】/【依据】/【下一步】/【还缺】」解析回结构，
/// 方便按 UI/UX v1.0 §5.1 折叠：结论大字带颜色、依据默认 2 条、下一步引用样式、还缺浅色。
class _ParsedAdvice {
  final String verdict;
  final String conclusion;
  final List<String> evidence;
  final List<String> steps;
  final List<String> gaps;

  const _ParsedAdvice({
    required this.verdict,
    required this.conclusion,
    required this.evidence,
    required this.steps,
    required this.gaps,
  });

  static _ParsedAdvice? parse(String text) {
    if (!text.contains('【结论】')) return null;
    String? verdict;
    final conclusion = <String>[];
    final evidence = <String>[];
    final steps = <String>[];
    final gaps = <String>[];
    var section = 'conclusion';
    for (final raw in text.split('\n')) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('【结论】')) {
        verdict = line.substring(4).trim();
        section = 'conclusion';
        continue;
      }
      if (line.startsWith('【依据】')) {
        section = 'evidence';
        continue;
      }
      if (line.startsWith('【下一步】')) {
        section = 'steps';
        continue;
      }
      if (line.startsWith('【还缺】')) {
        section = 'gaps';
        continue;
      }
      final t = line.startsWith('- ') ? line.substring(2).trim() : line;
      if (t.isEmpty) continue;
      switch (section) {
        case 'evidence':
          evidence.add(t);
          break;
        case 'steps':
          steps.add(t);
          break;
        case 'gaps':
          gaps.add(t);
          break;
        default:
          conclusion.add(t);
      }
    }
    if (verdict == null || verdict.isEmpty) return null;
    return _ParsedAdvice(
      verdict: verdict,
      conclusion: conclusion.join('\n'),
      evidence: evidence,
      steps: steps,
      gaps: gaps,
    );
  }
}

class _AdviceBubble extends StatefulWidget {
  const _AdviceBubble({required this.message});
  final AdviceMessage message;

  @override
  State<_AdviceBubble> createState() => _AdviceBubbleState();
}

class _AdviceBubbleState extends State<_AdviceBubble> {
  bool _allEvidence = false;

  void _copy(String text) {
    Clipboard.setData(ClipboardData(text: text));
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('已复制'), duration: Duration(milliseconds: 1500)));
  }

  /// 结论颜色：继续=绿 / 放缓=黄 / 收手=红 / 等对方先动=灰
  Color _verdictColor(BuildContext c, String v) {
    switch (v) {
      case '继续':
        return AppSemantics.greenFg(c);
      case '放缓':
        return AppSemantics.yellowFg(c);
      case '收手':
        return AppSemantics.redFg(c);
      default:
        return Theme.of(c).colorScheme.outline;
    }
  }

  Color _verdictBg(BuildContext c, String v) {
    switch (v) {
      case '继续':
        return AppSemantics.greenBg(c);
      case '放缓':
        return AppSemantics.yellowBg(c);
      case '收手':
        return AppSemantics.redBg(c);
      default:
        return Theme.of(c).colorScheme.surfaceVariant.withOpacity(0.5);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final parsed = _ParsedAdvice.parse(widget.message.content);
    if (parsed == null) {
      // 老格式 / 兜底文案：原样显示
      return Align(
        alignment: Alignment.centerLeft,
        child: GestureDetector(
          onLongPress: () => _copy(widget.message.content),
          child: Container(
            margin: const EdgeInsets.symmetric(vertical: 5),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            constraints: BoxConstraints(
                maxWidth: MediaQuery.of(context).size.width * 0.86),
            decoration: BoxDecoration(
              color: scheme.surfaceVariant,
              borderRadius: BorderRadius.circular(14),
            ),
            child: Text(widget.message.content,
                style: const TextStyle(fontSize: 13.5, height: 1.6)),
          ),
        ),
      );
    }

    final vColor = _verdictColor(context, parsed.verdict);
    final vBg = _verdictBg(context, parsed.verdict);
    final shownEvidence =
        _allEvidence ? parsed.evidence : parsed.evidence.take(2).toList();

    return Align(
      alignment: Alignment.centerLeft,
      child: GestureDetector(
        onLongPress: () => _copy(widget.message.content),
        child: Container(
          margin: const EdgeInsets.symmetric(vertical: 5),
          padding: const EdgeInsets.all(12),
          constraints: BoxConstraints(
              maxWidth: MediaQuery.of(context).size.width * 0.90),
          decoration: BoxDecoration(
            color: scheme.surface,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: scheme.outlineVariant.withOpacity(0.6)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // 结论：大字 + 颜色
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: vBg,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(parsed.verdict,
                        style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w800,
                            color: vColor)),
                  ),
                ],
              ),
              if (parsed.conclusion.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(parsed.conclusion,
                    style: const TextStyle(
                        fontSize: 14.5, height: 1.55)),
              ],
              if (parsed.evidence.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text('依据',
                    style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: scheme.outline)),
                const SizedBox(height: 3),
                for (final e in shownEvidence)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('· ', style: TextStyle(color: scheme.outline)),
                        Expanded(
                            child: Text(e,
                                style: const TextStyle(
                                    fontSize: 12.5, height: 1.5))),
                      ],
                    ),
                  ),
                if (parsed.evidence.length > 2)
                  TextButton(
                    onPressed: () =>
                        setState(() => _allEvidence = !_allEvidence),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      minimumSize: const Size(0, 28),
                    ),
                    child: Text(
                      _allEvidence
                          ? '收起'
                          : '展开其余 ${parsed.evidence.length - 2} 条依据',
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
              ],
              if (parsed.steps.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text('下一步',
                    style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: scheme.outline)),
                const SizedBox(height: 4),
                for (final s in parsed.steps)
                  GestureDetector(
                    onLongPress: () => _copy(s),
                    child: Container(
                      width: double.infinity,
                      margin: const EdgeInsets.only(bottom: 5),
                      padding: const EdgeInsets.fromLTRB(9, 6, 9, 6),
                      decoration: BoxDecoration(
                        color: scheme.surfaceVariant.withOpacity(0.35),
                        borderRadius: BorderRadius.circular(8),
                        border: Border(
                          left: BorderSide(
                              color: scheme.primary, width: 3),
                        ),
                      ),
                      child: Text(s,
                          style: const TextStyle(
                              fontSize: 12.5, height: 1.5)),
                    ),
                  ),
                Text('长按下一步可复制',
                    style: TextStyle(fontSize: 10.5, color: scheme.outline)),
              ],
              if (parsed.gaps.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text('还缺：${parsed.gaps.join('；')}',
                    style: TextStyle(
                        fontSize: 11.5,
                        height: 1.5,
                        color: scheme.outline)),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
