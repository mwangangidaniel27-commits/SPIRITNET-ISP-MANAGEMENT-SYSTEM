import 'package:flutter_test/flutter_test.dart';
import 'package:spiritnet_admin/core/format.dart';

void main() {
  test('duration labels', () {
    expect(duration(60), '1 hour');
    expect(duration(1440), '1 day');
    expect(duration(10080), '7 days');
    expect(duration(43200), '1 month');
    expect(duration(90), '90 min');
  });
  test('speed + bytes', () {
    expect(speed(5120), '5 Mbps');
    expect(speed(512), '512 kbps');
    expect(bytes(1536), '1.5 KB');
  });
}
