import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'widgets.dart';

/// A voucher code that copies itself when clicked. Used and void codes are greyed.
class CodeChip extends StatelessWidget {
  const CodeChip({super.key, required this.code, required this.unused});
  final String code;
  final bool unused;

  @override
  Widget build(BuildContext context) => ActionChip(
        tooltip: 'Copy code',
        label: Text(code, style: const TextStyle(fontFamily: 'monospace')),
        backgroundColor: unused ? null : Theme.of(context).disabledColor.withValues(alpha: 0.1),
        onPressed: () {
          Clipboard.setData(ClipboardData(text: code));
          toast(context, 'Copied $code');
        },
      );
}
