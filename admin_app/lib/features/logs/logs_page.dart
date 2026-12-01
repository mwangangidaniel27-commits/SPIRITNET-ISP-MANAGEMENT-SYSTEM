import 'dart:convert';

import 'package:flutter/material.dart';

import '../../core/format.dart';
import '../../core/session.dart';
import '../../ui/widgets.dart';

/// Audit trail (every change to customers, accounts, packages, routers, payments, tickets)
/// plus the SMS and router-disconnect queues, for troubleshooting.
class LogsPage extends StatefulWidget {
  const LogsPage({super.key});

  @override
  State<LogsPage> createState() => _LogsPageState();
}

class _LogsPageState extends State<LogsPage> {
  @override
  Widget build(BuildContext context) {
    final tid = AppSession.instance.tenantId;
    return DefaultTabController(
      length: 3,
      child: PageFrame(
        title: 'Logs',
        child: Column(children: [
          const TabBar(tabs: [Tab(text: 'Audit trail'), Tab(text: 'SMS'), Tab(text: 'Disconnects')]),
          Expanded(
            child: TabBarView(children: [
              _LogList(
                future: db.from('audit_logs').select().eq('tenant_id', tid).order('created_at', ascending: false).limit(300),
                title: (r) => '${r['action']} ${r['entity']}',
                subtitle: (r) => '${dateTime(r['created_at'])}\n${_short(r['data'])}',
              ),
              _LogList(
                future: db.from('sms_outbox').select().eq('tenant_id', tid).order('created_at', ascending: false).limit(300),
                title: (r) => '${r['phone']}: ${r['message']}',
                subtitle: (r) => '${dateTime(r['created_at'])}${r['last_error'] != null ? ' · ${r['last_error']}' : ''}',
                status: (r) => r['status'],
              ),
              _LogList(
                future: db.from('coa_queue').select().eq('tenant_id', tid).order('created_at', ascending: false).limit(300),
                title: (r) => '${r['action']} ${r['username']}',
                subtitle: (r) => '${dateTime(r['created_at'])} · attempts ${r['attempts']}${r['last_error'] != null ? ' · ${r['last_error']}' : ''}',
                status: (r) => r['status'],
              ),
            ]),
          ),
        ]),
      ),
    );
  }
}

String _short(dynamic data) {
  final s = jsonEncode(data ?? {});
  return s.length > 240 ? '${s.substring(0, 240)}…' : s;
}

class _LogList extends StatelessWidget {
  const _LogList({required this.future, required this.title, required this.subtitle, this.status});
  final Future<List<Map<String, dynamic>>> future;
  final String Function(Map) title;
  final String Function(Map) subtitle;
  final String? Function(Map)? status;

  @override
  Widget build(BuildContext context) {
    return AsyncView(
      future: future,
      builder: (context, rows) => rows.isEmpty
          ? const EmptyState('Nothing logged yet.')
          : ListView.separated(
              itemCount: rows.length,
              separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (_, i) => ListTile(
                dense: true,
                title: Text(title(rows[i])),
                subtitle: Text(subtitle(rows[i])),
                trailing: status == null ? null : StatusChip(status!(rows[i])),
              ),
            ),
    );
  }
}
