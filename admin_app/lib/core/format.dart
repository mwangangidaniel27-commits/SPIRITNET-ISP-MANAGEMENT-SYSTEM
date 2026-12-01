import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

final _kes = NumberFormat.currency(locale: 'en_KE', symbol: 'KES ', decimalDigits: 0);
final _dt = DateFormat('d MMM yyyy, HH:mm');

String kes(dynamic v) => _kes.format(num.tryParse('$v') ?? 0);

String dateTime(dynamic iso) {
  if (iso == null) return '—';
  return _dt.format(DateTime.parse('$iso').toLocal());
}

String duration(int minutes) {
  if (minutes % 43200 == 0) return '${minutes ~/ 43200} month${minutes == 43200 ? '' : 's'}';
  if (minutes % 1440 == 0) return '${minutes ~/ 1440} day${minutes == 1440 ? '' : 's'}';
  if (minutes % 60 == 0) return '${minutes ~/ 60} hour${minutes == 60 ? '' : 's'}';
  return '$minutes min';
}

String speed(int kbps) => kbps >= 1024 ? '${(kbps / 1024).toStringAsFixed(kbps % 1024 == 0 ? 0 : 1)} Mbps' : '$kbps kbps';

String bytes(dynamic v) {
  var b = (num.tryParse('$v') ?? 0).toDouble();
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var i = 0;
  while (b >= 1024 && i < units.length - 1) {
    b /= 1024;
    i++;
  }
  return '${b.toStringAsFixed(i == 0 ? 0 : 1)} ${units[i]}';
}

Color statusColor(BuildContext context, String? status) {
  switch (status) {
    case 'active':
    case 'completed':
    case 'resolved':
    case 'done':
      return Colors.green.shade700;
    case 'pending':
    case 'open':
      return Colors.orange.shade800;
    case 'unmatched':
    case 'urgent':
      return Colors.deepPurple;
    case 'failed':
    case 'expired':
    case 'suspended':
      return Theme.of(context).colorScheme.error;
    default:
      return Theme.of(context).colorScheme.outline;
  }
}

class StatusChip extends StatelessWidget {
  const StatusChip(this.status, {super.key});
  final String? status;

  @override
  Widget build(BuildContext context) {
    final c = statusColor(context, status);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(color: c.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(20)),
      child: Text(status ?? '—', style: TextStyle(color: c, fontSize: 12, fontWeight: FontWeight.w600)),
    );
  }
}
