import 'package:flutter/material.dart';

/// 置信度条：0~1 映射为颜色 + 百分比。
/// 低于 0.6 用橙色并标注"依据不足"，避免用户把猜测当结论。
class ConfidenceBar extends StatelessWidget {
  const ConfidenceBar({super.key, required this.value, this.label = '置信度'});

  final double value;
  final String label;

  @override
  Widget build(BuildContext context) {
    final v = value.clamp(0.0, 1.0);
    final scheme = Theme.of(context).colorScheme;
    final color = v >= 0.75
        ? const Color(0xFF2E7D52)
        : (v >= 0.6 ? const Color(0xFFB0821E) : const Color(0xFFB3261E));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(label,
                style: TextStyle(fontSize: 12, color: scheme.outline)),
            const Spacer(),
            Text(
              '${(v * 100).round()}%${v < 0.6 ? ' · 依据不足' : ''}',
              style: TextStyle(
                fontSize: 12,
                color: color,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: LinearProgressIndicator(
            value: v,
            minHeight: 6,
            backgroundColor: scheme.surfaceVariant.withOpacity(0.6),
            valueColor: AlwaysStoppedAnimation<Color>(color),
          ),
        ),
      ],
    );
  }
}
