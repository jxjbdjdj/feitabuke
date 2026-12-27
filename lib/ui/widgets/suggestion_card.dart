import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/constants.dart';
import '../../data/models/models.dart';

/// 一条回复建议卡片：风格标签 + 话术 + 一句话理由 + 复制。
class SuggestionCard extends StatelessWidget {
  const SuggestionCard({super.key, required this.suggestion, this.onUse});

  final ReplySuggestion suggestion;

  /// 用户点"用这条"时把话术回填到输入框
  final void Function(String text)? onUse;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    // 模型判定"信息不足"时会给空内容，这里如实显示成不可用，而不是留一片空白
    final usable = suggestion.content.trim().isNotEmpty && suggestion.rationale != '信息不足，这条先不给建议';
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.outlineVariant.withOpacity(0.6)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: scheme.primaryContainer.withOpacity(0.6),
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Text(
                  ReplyStyle.label(suggestion.style),
                  style: TextStyle(
                    fontSize: 11,
                    color: scheme.onPrimaryContainer,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const Spacer(),
              if (usable)
                IconButton(
                visualDensity: VisualDensity.compact,
                tooltip: '复制',
                icon: const Icon(Icons.copy_rounded, size: 18),
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: suggestion.content));
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('已复制'),
                      duration: Duration(milliseconds: 900),
                    ),
                  );
                },
              ),
              if (usable && onUse != null)
                TextButton(
                  onPressed: () => onUse!(suggestion.content),
                  child: const Text('用这条'),
                ),
            ],
          ),
          const SizedBox(height: 6),
          if (usable)
            SelectableText(
              suggestion.content,
              style:
                  Theme.of(context).textTheme.bodyMedium?.copyWith(height: 1.5),
            )
          else
            Text(
              '信息不足，这一条先不给建议',
              style: TextStyle(
                fontSize: 12.5,
                color: scheme.outline,
                fontStyle: FontStyle.italic,
              ),
            ),
          if (suggestion.rationale.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              '为什么：${suggestion.rationale}',
              style: TextStyle(fontSize: 12, color: scheme.outline),
            ),
          ],
        ],
      ),
    );
  }
}
