import 'package:flutter/material.dart';

import '../../core/format.dart';
import '../../core/session.dart';
import '../../ui/widgets.dart';

class PlansPage extends StatefulWidget {
  const PlansPage({super.key});

  @override
  State<PlansPage> createState() => _PlansPageState();
}

class _PlansPageState extends State<PlansPage> {
  late Future<List<Map<String, dynamic>>> data = load();

  Future<List<Map<String, dynamic>>> load() => db
      .from('plans')
      .select()
      .eq('tenant_id', AppSession.instance.tenantId)
      .isFilter('archived_at', null)
      .order('service')
      .order('sort_order');

  Future<void> remove(Map<String, dynamic> p) async {
    if (!await confirm(context, 'Delete package "${p['name']}"?\n\n'
        'If customers, vouchers or payments already use it, it is archived instead: removed from the app '
        'and the portal, never sold again, and kept for history.', action: 'Delete')) {
      return;
    }
    if (!mounted) return;
    Map? r;
    final ok = await guard(context, () async {
      r = await db.rpc('delete_plan', params: {'p_plan': p['id']}) as Map;
    });
    if (!ok || !mounted) return;
    final subs = (r?['subscribers'] as num?) ?? 0;
    toast(context, r?['result'] == 'deleted'
        ? 'Package deleted'
        : subs > 0 && p['service'] == 'pppoe'
            ? 'Archived. ${subs.toInt()} subscriber(s) stay on it and keep renewing until you move them.'
            : 'Archived (it has history, so it was hidden instead of erased)');
    refresh();
  }

  Future<void> refresh() async => setState(() => data = load());

  Future<void> edit([Map<String, dynamic>? p]) async {
    String service = p?['service'] ?? 'hotspot';
    final v = await formDialog(context,
        title: p == null ? 'New package' : 'Edit package',
        fields: {
          'name': 'Name (e.g. 24 Hours)',
          'price': 'Price (KES)',
          'duration_minutes': 'Duration in minutes (60=1h, 1440=1 day, 43200=30 days)',
          'download_mbps': 'Download speed (Mbps)',
          'upload_mbps': 'Upload speed (Mbps)',
          'devices': 'Devices per account',
          'data_cap_mb': 'Data cap in MB (blank = unlimited)',
          'sort_order': 'Display order',
        },
        initial: {
          'name': '${p?['name'] ?? ''}',
          'price': '${p?['price'] ?? ''}',
          'duration_minutes': '${p?['duration_minutes'] ?? '1440'}',
          'download_mbps': p == null ? '5' : '${(p['download_kbps'] as int) / 1024}',
          'upload_mbps': p == null ? '2' : '${(p['upload_kbps'] as int) / 1024}',
          'devices': '${p?['devices'] ?? 1}',
          'data_cap_mb': '${p?['data_cap_mb'] ?? ''}',
          'sort_order': '${p?['sort_order'] ?? 0}',
        },
        numeric: {'price', 'duration_minutes', 'download_mbps', 'upload_mbps', 'devices', 'data_cap_mb', 'sort_order'},
        optional: {'data_cap_mb'});
    if (v == null || !mounted) return;
    if (p == null) {
      final s = await showDialog<String>(
        context: context,
        builder: (ctx) => SimpleDialog(title: const Text('Service type'), children: [
          SimpleDialogOption(onPressed: () => Navigator.pop(ctx, 'hotspot'), child: const Text('Hotspot (captive portal, prepaid)')),
          SimpleDialogOption(onPressed: () => Navigator.pop(ctx, 'pppoe'), child: const Text('PPPoE (home / business, monthly)')),
        ]),
      );
      if (s == null) return;
      service = s;
    }
    final row = {
      'tenant_id': AppSession.instance.tenantId,
      'name': v['name'],
      'service': service,
      'price': num.parse(v['price']!),
      'duration_minutes': int.parse(v['duration_minutes']!),
      'download_kbps': (double.parse(v['download_mbps']!) * 1024).round(),
      'upload_kbps': (double.parse(v['upload_mbps']!) * 1024).round(),
      'devices': int.parse(v['devices']!),
      'data_cap_mb': v['data_cap_mb']!.isEmpty ? null : int.parse(v['data_cap_mb']!),
      'sort_order': int.parse(v['sort_order']!),
    };
    if (!mounted) return;
    await guard(context, () async {
      if (p == null) {
        await db.from('plans').insert(row);
      } else {
        await db.from('plans').update(row).eq('id', p['id']);
      }
    }, success: 'Saved');
    refresh();
  }

  @override
  Widget build(BuildContext context) {
    final admin = AppSession.instance.tenant!.isAdmin;
    return PageFrame(
      title: 'Packages',
      actions: [if (admin) FilledButton.icon(onPressed: edit, icon: const Icon(Icons.add), label: const Text('New'))],
      child: AsyncView(
        future: data,
        onRefresh: refresh,
        builder: (context, rows) => ListView(children: [
          for (final service in ['hotspot', 'pppoe']) ...[
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(service == 'hotspot' ? 'Hotspot packages (sold on the captive portal)' : 'PPPoE packages (listed on the portal\'s Home WiFi tab)',
                  style: Theme.of(context).textTheme.titleMedium),
            ),
            for (final p in rows.where((r) => r['service'] == service))
              Card(
                child: ListTile(
                  title: Text('${p['name']}  ·  ${kes(p['price'])}'),
                  subtitle: Text('${duration(p['duration_minutes'])} · ${speed(p['download_kbps'])} down / '
                      '${speed(p['upload_kbps'])} up · ${p['devices']} device(s)'
                      '${p['data_cap_mb'] != null ? ' · ${p['data_cap_mb']} MB cap' : ''}'),
                  trailing: admin
                      ? Row(mainAxisSize: MainAxisSize.min, children: [
                          Switch(
                            value: p['is_active'] == true,
                            onChanged: (on) async {
                              await guard(context, () => db.from('plans').update({'is_active': on}).eq('id', p['id']));
                              refresh();
                            },
                          ),
                          IconButton(
                            tooltip: 'Delete package',
                            icon: const Icon(Icons.delete_outline),
                            onPressed: () => remove(p),
                          ),
                        ])
                      : StatusChip(p['is_active'] == true ? 'active' : 'off'),
                  onTap: admin ? () => edit(p) : null,
                ),
              ),
          ],
        ]),
      ),
    );
  }
}
