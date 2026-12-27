import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../core/constants.dart';
import '../../core/utils/logger.dart';
import '../../data/repositories/message_repository.dart';
import '../../services/ocr/ocr_service.dart';
import '../../services/ocr/screenshot_pipeline.dart';
import '../theme.dart';

/// 从相册选截图（含长截屏）→ 离线 OCR → 逐条核对 → 批量入库。
///
/// **这个页面和「看屏幕」是两件不同的事，别再一起删**：
/// - 本页：事后补录。用户手上已经有截图，倒进库里，不需要任何屏幕权限。
/// - 看屏幕：聊天时在悬浮窗点一次刷新，抓当前整屏（需要 MediaProjection 授权）。
/// 两者共用同一套 `ScreenshotPipeline` 与 `MessageSource.ocr`，删一边不影响另一边。
class ImportPage extends StatefulWidget {
  const ImportPage({
    super.key,
    required this.contactId,
    required this.contactName,
  });

  final String contactId;
  final String contactName;

  @override
  State<ImportPage> createState() => _ImportPageState();
}

/// 一条待核对的消息。文本用 controller 存，用户改完直接读 controller。
class _ImportItem {
  _ImportItem({
    required String text,
    required this.role,
    required this.confidence,
    required this.timeLabel,
    required this.imagePath,
  })  : ctrl = TextEditingController(text: text),
        original = text;

  final TextEditingController ctrl;
  final String original;
  MessageRole role;
  final double confidence;
  final String? timeLabel;
  final String imagePath;
  bool selected = true;

  bool get edited => ctrl.text.trim() != original.trim();
  double get conf => confidence < 0 ? -1 : confidence;

  void dispose() => ctrl.dispose();
}

class _ImportPageState extends State<ImportPage> {
  final _repo = MessageRepository();

  List<_ImportItem> _items = const [];
  bool _busy = false;
  bool _ocrReady = true;
  bool _mockMode = false;
  double _progress = 0;
  String _phase = '';
  String? _error;
  final List<String> _warnings = [];

  @override
  void initState() {
    super.initState();
    _checkOcr();
  }

  @override
  void dispose() {
    for (final e in _items) {
      e.dispose();
    }
    super.dispose();
  }

  Future<void> _checkOcr() async {
    final ready = await OcrService().isReady();
    if (!mounted) return;
    setState(() => _ocrReady = ready);
  }

  int get _selectedCount =>
      _items.where((e) => e.selected && e.ctrl.text.trim().isNotEmpty).length;

  int get _lowConfCount =>
      _items.where((e) => e.selected && e.conf >= 0 && e.conf < 0.8).length;

  void _toast(String msg) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(msg)));
  }

  // -------------------------------------------------------------- 选图 + 识别

  Future<void> _pickImages() async {
    if (_busy) return;
    FilePickerResult? res;
    try {
      res = await FilePicker.platform.pickFiles(
        allowMultiple: true,
        type: FileType.image,
        withData: false,
      );
    } catch (e) {
      AppLog.e('Import', 'pickFiles failed', e);
      if (mounted) _toast('打不开相册选择器：$e');
      return;
    }
    if (res == null) return; // 用户取消
    final paths = res.files
        .map((f) => f.path)
        .whereType<String>()
        .where((e) => e.isNotEmpty)
        .toList();
    if (paths.isEmpty) {
      _toast('这些图片拿不到本地路径，换一张试试');
      return;
    }
    await _parse(paths);
  }

  Future<void> _parse(List<String> paths) async {
    setState(() {
      _busy = true;
      _progress = 0;
      _phase = '准备识别…';
      _error = null;
      _warnings.clear();
      _progress = 0;
    });

    final pipeline = ScreenshotPipeline();
    final added = <_ImportItem>[];

    try {
      for (var i = 0; i < paths.length; i++) {
        final path = paths[i];
        final total = paths.length;
        final tag = total > 1 ? '[${i + 1}/$total] ' : '';
        if (!mounted) return;
        setState(() => _phase = '$tag 解码图片…');

        final report = await pipeline.parseFile(
          path,
          onProgress: (prog, stage) {
            if (!mounted) return;
            setState(() {
              _progress = (i + prog) / total;
              _phase = '$tag$stage';
            });
          },
        );

        for (final w in report.warnings) {
          _warnings.add('${p.basename(path)}：$w');
        }
        if (report.ocrMock) _mockMode = true;

        // 每张识别完就先显示出来，别让用户干等到全部跑完
        final fresh = report.messages
            .map((m) => _ImportItem(
                  text: m.content,
                  role: m.role,
                  confidence: m.confidence,
                  timeLabel: m.timeLabel,
                  imagePath: path,
                ))
            .toList();
        added.addAll(fresh);
        if (mounted) {
          setState(() => _items = [..._items, ...fresh]);
        }
      }
      if (!mounted) return;
      setState(() {
        _phase = added.isEmpty ? '没有识别到消息' : '识别完成，共 ${added.length} 条待核对';
        _progress = 1;
      });
      if (added.isEmpty) {
        _warnings.add('整批都没识别到文字：确认截图里是清晰的聊天内容，'
            '且没有被重度压缩或加了深色遮罩。');
      }
    } on OcrException catch (e) {
      AppLog.e('Import', 'pipeline OcrException', e);
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      AppLog.e('Import', 'pipeline failed', e);
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // -------------------------------------------------------------- 批量操作

  void _setAllSelected(bool v) {
    setState(() {
      for (final e in _items) {
        e.selected = v;
      }
    });
  }

  /// 左右判反了的一键救回：整批角色对调
  void _flipAllRoles() {
    setState(() {
      for (final e in _items) {
        e.role = e.role == MessageRole.me ? MessageRole.other : MessageRole.me;
      }
    });
    _toast('已对调全部角色（左↔右）');
  }

  void _clearAll() {
    setState(() {
      for (final e in _items) {
        e.dispose();
      }
      _items = const [];
      _warnings.clear();
      _error = null;
      _phase = '';
      _progress = 0;
      _mockMode = false;
    });
  }

  void _removeAt(int i) {
    setState(() {
      _items[i].dispose();
      _items = [..._items]..removeAt(i);
    });
  }

  // -------------------------------------------------------------- 入库

  Future<void> _doImport() async {
    final chosen = _items
        .where((e) => e.selected && e.ctrl.text.trim().isNotEmpty)
        .toList();
    if (chosen.isEmpty) {
      _toast('没有选中任何消息');
      return;
    }
    setState(() => _busy = true);
    try {
      final clusterId = const Uuid().v4();
      final batch = chosen
          .map((e) => MessageRepository.build(
                contactId: widget.contactId,
                role: e.role,
                content: e.ctrl.text.trim(),
                source: MessageSource.ocr,
                imagePath: e.imagePath,
                ocrConf: e.conf >= 0 ? e.conf : null,
                clusterId: clusterId,
              ))
          .toList();

      // 与库里最近 200 条比对，重复内容不重复落库（再截一次同一段聊天不会翻倍）
      final deduped = await _repo.filterDuplicated(widget.contactId, batch);
      final skipped = batch.length - deduped.length;
      final n = await _repo.insertMany(deduped);
      if (!mounted) return;
      setState(() => _busy = false);
      _toast(skipped > 0
          ? '已导入 $n 条，跳过 $skipped 条重复'
          : '已导入 $n 条');
      await Future<void>.delayed(const Duration(milliseconds: 600));
      if (!mounted) return;
      Navigator.of(context).pop(n);
    } catch (e) {
      AppLog.e('Import', 'insert failed', e);
      if (!mounted) return;
      setState(() => _busy = false);
      _toast('写入失败：$e');
    }
  }

  // -------------------------------------------------------------- UI

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('从截图导入'),
        actions: [
          if (_items.isNotEmpty)
            IconButton(
              tooltip: '清空重来',
              icon: const Icon(Icons.delete_sweep_outlined),
              onPressed: _busy ? null : _clearAll,
            ),
          IconButton(
            tooltip: '继续选图',
            icon: const Icon(Icons.add_photo_alternate_outlined),
            onPressed: _busy ? null : _pickImages,
          ),
        ],
      ),
      body: Column(
        children: [
          if (!_ocrReady) _banner(
            context,
            icon: Icons.error_outline,
            fg: AppSemantics.redFg(context),
            bg: AppSemantics.redBg(context),
            title: '离线 OCR 未就绪',
            body: '这台机器没有加载识别模型。可以先选图试试；如果全识别不出来，'
                '请把「设置 → 排障 → 诊断与反馈」里的日志发我。',
          ),
          if (_mockMode) _banner(
            context,
            icon: Icons.science_outlined,
            fg: AppSemantics.yellowFg(context),
            bg: AppSemantics.yellowBg(context),
            title: '现在是打桩模式',
            body: '原生 OCR 返回的是假数据，只用来验证链路是否通顺，结果不可用。',
          ),
          if (_error != null) _banner(
            context,
            icon: Icons.error_outline,
            fg: AppSemantics.redFg(context),
            bg: AppSemantics.redBg(context),
            title: '识别失败',
            body: _error!,
          ),
          if (_warnings.isNotEmpty)
            _banner(
              context,
              icon: Icons.info_outline,
              fg: AppSemantics.yellowFg(context),
              bg: AppSemantics.yellowBg(context),
              title: '需要留意（${_warnings.length}）',
              body: _warnings.join('\n'),
            ),
          if (_busy || _phase.isNotEmpty) _progressStrip(scheme),
          Expanded(
            child: _items.isEmpty ? _emptyHint(scheme) : _list(scheme),
          ),
        ],
      ),
      bottomNavigationBar: _items.isEmpty ? null : _bottomBar(scheme),
    );
  }

  Widget _banner(
    BuildContext context, {
    required IconData icon,
    required Color fg,
    required Color bg,
    required String title,
    required String body,
  }) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(10),
        border: Border(
          left: BorderSide(color: fg, width: 3),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 16, color: fg),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title,
                    style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        color: fg)),
                const SizedBox(height: 2),
                Text(body,
                    style: const TextStyle(fontSize: 11.5, height: 1.5)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _progressStrip(ColorScheme scheme) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(_phase,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12)),
              ),
              Text('${(_progress * 100).round()}%',
                  style: TextStyle(fontSize: 11.5, color: scheme.outline)),
            ],
          ),
          const SizedBox(height: 6),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: _busy ? _progress : (_progress >= 1 ? 1 : null),
              minHeight: 4,
            ),
          ),
        ],
      ),
    );
  }

  Widget _emptyHint(ColorScheme scheme) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.photo_library_outlined,
                size: 46, color: scheme.primary.withOpacity(0.7)),
            const SizedBox(height: 14),
            const Text('从相册选截图，倒进这段聊天',
                style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            Text(
              '支持长截屏（会自动切块识别，不会漏掉中间的内容）。\n'
              '识别完先给你核对：每条都能改字、改「谁说的」、单独删。\n'
              '全部在本机离线完成，不联网。',
              textAlign: TextAlign.center,
              style: TextStyle(
                  fontSize: 12.5, height: 1.6, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 20),
            FilledButton.icon(
              onPressed: _busy ? null : _pickImages,
              icon: const Icon(Icons.add_photo_alternate_outlined, size: 18),
              label: const Text('选择截图'),
            ),
            const SizedBox(height: 18),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: scheme.surfaceVariant.withOpacity(0.35),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                '提示：这里补的是历史截图。如果是正在聊的对话，用「看屏幕」'
                '（详情页右上角雷达图标）点一次刷新抓当前这一屏更快。',
                style: TextStyle(
                    fontSize: 11.5, height: 1.55, color: scheme.outline),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _list(ColorScheme scheme) {
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 16),
      itemCount: _items.length + 1,
      separatorBuilder: (_, __) => const SizedBox(height: 8),
      itemBuilder: (ctx, i) {
        if (i == 0) return _listHeader(scheme);
        return _itemCard(scheme, _items[i - 1], i - 1);
      },
    );
  }

  Widget _listHeader(ColorScheme scheme) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Row(
        children: [
          Text('识别到 ${_items.length} 条',
              style:
                  const TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
          const SizedBox(width: 8),
          if (_lowConfCount > 0)
            Text('$_lowConfCount 条置信度偏低',
                style: TextStyle(
                    fontSize: 11.5, color: AppSemantics.yellowFg(context))),
          const Spacer(),
          TextButton(
            onPressed: _busy ? null : _flipAllRoles,
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 6),
            ),
            child: const Text('左右对调', style: TextStyle(fontSize: 12)),
          ),
        ],
      ),
    );
  }

  Widget _itemCard(ColorScheme scheme, _ImportItem it, int index) {
    final lowConf = it.conf >= 0 && it.conf < 0.8;
    return Container(
      padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
      decoration: BoxDecoration(
        color: it.selected
            ? scheme.surface
            : scheme.surfaceVariant.withOpacity(0.30),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: it.selected
              ? (lowConf
                  ? AppSemantics.yellowFg(context).withOpacity(0.5)
                  : scheme.outlineVariant.withOpacity(0.7))
              : scheme.outlineVariant.withOpacity(0.4),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              SizedBox(
                width: 28,
                height: 28,
                child: Checkbox(
                  value: it.selected,
                  visualDensity: VisualDensity.compact,
                  onChanged: (v) =>
                      setState(() => it.selected = v ?? false),
                ),
              ),
              const SizedBox(width: 2),
              Expanded(
                child: SegmentedButton<MessageRole>(
                  segments: const [
                    ButtonSegment(
                        value: MessageRole.other,
                        label: Text('对方', style: TextStyle(fontSize: 11.5))),
                    ButtonSegment(
                        value: MessageRole.me,
                        label: Text('我', style: TextStyle(fontSize: 11.5))),
                  ],
                  selected: {it.role},
                  showSelectedIcon: false,
                  style: ButtonStyle(
                    visualDensity: VisualDensity.compact,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    textStyle: WidgetStateProperty.all(
                        const TextStyle(fontSize: 11.5)),
                  ),
                  onSelectionChanged: (s) =>
                      setState(() => it.role = s.first),
                ),
              ),
              if (it.timeLabel != null)
                Padding(
                  padding: const EdgeInsets.only(left: 6),
                  child: Text(it.timeLabel!,
                      style:
                          TextStyle(fontSize: 10.5, color: scheme.outline)),
                ),
              if (it.conf >= 0)
                Padding(
                  padding: const EdgeInsets.only(left: 6),
                  child: Text('${(it.conf * 100).round()}%',
                      style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w600,
                          color: lowConf
                              ? AppSemantics.yellowFg(context)
                              : AppSemantics.greenFg(context))),
                ),
              IconButton(
                tooltip: '删掉这条',
                visualDensity: VisualDensity.compact,
                icon: Icon(Icons.close, size: 16, color: scheme.outline),
                onPressed: () => _removeAt(index),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(left: 34, right: 4, top: 2),
            child: TextField(
              controller: it.ctrl,
              maxLines: null,
              minLines: 1,
              style: const TextStyle(fontSize: 13, height: 1.45),
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                isDense: true,
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
                filled: true,
                fillColor: it.edited
                    ? scheme.primaryContainer.withOpacity(0.16)
                    : AppSemantics.innerCard(context),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: BorderSide.none,
                ),
                hintText: '（这条识别为空，可以手动补字）',
              ),
            ),
          ),
          if (it.edited)
            Padding(
              padding: const EdgeInsets.only(left: 36, top: 3),
              child: Text('已改字',
                  style:
                      TextStyle(fontSize: 10, color: scheme.primary)),
            ),
        ],
      ),
    );
  }

  Widget _bottomBar(ColorScheme scheme) {
    return Container(
      decoration: BoxDecoration(
        color: scheme.surface,
        border: Border(
          top: BorderSide(color: scheme.outlineVariant.withOpacity(0.6)),
        ),
      ),
      padding: EdgeInsets.only(
        left: 12,
        right: 12,
        top: 8,
        bottom: MediaQuery.of(context).padding.bottom + 8,
      ),
      child: Row(
        children: [
          TextButton(
            onPressed: _busy ? null : () => _setAllSelected(true),
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 6),
            ),
            child: const Text('全选', style: TextStyle(fontSize: 12)),
          ),
          TextButton(
            onPressed: _busy ? null : () => _setAllSelected(false),
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 6),
            ),
            child: const Text('全不选', style: TextStyle(fontSize: 12)),
          ),
          const Spacer(),
          FilledButton.icon(
            onPressed: (_busy || _selectedCount == 0) ? null : _doImport,
            icon: const Icon(Icons.download_done, size: 18),
            label: Text('导入 $_selectedCount 条'),
          ),
        ],
      ),
    );
  }
}
