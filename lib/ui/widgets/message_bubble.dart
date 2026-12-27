import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../core/constants.dart';
import '../../data/models/models.dart';
import '../theme.dart';

/// 会话里的单条消息气泡。左=对方，右=我。
class MessageBubble extends StatelessWidget {
  const MessageBubble({
    super.key,
    required this.message,
    this.onTap,
    this.onLongPress,
    this.hasAnalysis = false,
  });

  final ChatMessage message;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  /// 已经有分析结果时，在气泡下方给个小标记，避免用户重复点分析
  final bool hasAnalysis;

  @override
  Widget build(BuildContext context) {
    final isMe = message.role == MessageRole.me;
    final scheme = Theme.of(context).colorScheme;
    final time = DateFormat('MM-dd HH:mm')
        .format(DateTime.fromMillisecondsSinceEpoch(message.ts));

    return Align(
      alignment: isMe ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints: BoxConstraints(
          maxWidth: MediaQuery.of(context).size.width * 0.78,
        ),
        margin: const EdgeInsets.symmetric(vertical: 4, horizontal: 12),
        child: Column(
          crossAxisAlignment:
              isMe ? CrossAxisAlignment.end : CrossAxisAlignment.start,
          children: [
            InkWell(
              onTap: onTap,
              onLongPress: onLongPress,
              borderRadius: BorderRadius.circular(12),
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                decoration: BoxDecoration(
                  color: bubbleColor(context, isMe),
                  borderRadius: BorderRadius.only(
                    topLeft: const Radius.circular(12),
                    topRight: const Radius.circular(12),
                    bottomLeft: Radius.circular(isMe ? 12 : 3),
                    bottomRight: Radius.circular(isMe ? 3 : 12),
                  ),
                  border: Border.all(
                    color: scheme.outlineVariant.withOpacity(0.5),
                    width: 0.6,
                  ),
                ),
                child: Text(
                  message.content,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        height: 1.45,
                      ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(top: 3, left: 2, right: 2),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '${message.role.label} · $time',
                    style: TextStyle(fontSize: 10, color: scheme.outline),
                  ),
                  if (message.needsReview) ...[
                    const SizedBox(width: 6),
                    Tooltip(
                      message: 'OCR 置信度较低，建议校对文字',
                      child: Icon(Icons.error_outline,
                          size: 12, color: scheme.error),
                    ),
                  ],
                  if (hasAnalysis) ...[
                    const SizedBox(width: 6),
                    Icon(Icons.insights_outlined,
                        size: 12, color: scheme.primary),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
