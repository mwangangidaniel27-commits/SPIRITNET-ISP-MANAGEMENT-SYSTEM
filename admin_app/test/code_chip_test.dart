import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:spiritnet_admin/ui/code_chip.dart';

void main() {
  testWidgets('clicking a voucher code copies only that code', (tester) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
      return null;
    });
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: Wrap(children: [CodeChip(code: 'AAAA1111', unused: true), CodeChip(code: 'BBBB2222', unused: true)])),
    ));
    await tester.tap(find.text('BBBB2222'));
    await tester.pump();
    expect(copied, 'BBBB2222');
  });
}
