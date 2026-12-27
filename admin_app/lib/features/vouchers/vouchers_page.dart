import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/format.dart';
import '../../core/session.dart';
import '../../ui/widgets.dart';

class VouchersPage extends StatefulWidget {
  const VouchersPage({super.key});

  @override
  State<VouchersPage> createState() => _VouchersPageState();
}

class _VouchersPageState extends State<VouchersPage> {
  late Future<List<Map<String, dynamic>>> data = load();

  Future<List<Map<String, dynamic>>> load() => db
      .from('vouchers')
      .select('id,code,batch,status,used_at,created_at,plans!vouchers_plan_tenant_service_fk(name,price)')
      .eq('tenant_id', AppSession.instance.tenantId)
      .order('created_at', ascending: false)
      .limit(1000);

  Future<void> refresh() async => setState(() => data = load());

  Future<void> generate() async {
    final plans = await db
        .from('plans')
        .select('id,name,price')
        .eq('tenant_id', AppSession.instance.tenantId)
        .eq('service', 'hotspot')
        .eq('is_active', true)
        .isFilter('archived_at', null)
        .order('sort_order');
    if (!mounted || plans.isEmpty) return;
    String planId = plans.first['id'];
    final qty = TextEditingController(text: '20');
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) => AlertDialog(
          title: const Text('Generate vouchers'),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            DropdownButtonFormField<String>(
              initialValue: planId,
              decoration: const InputDecoration(labelText: 'Package', border: OutlineInputBorder()),
              items: [for (final p in plans) DropdownMenuItem(value: p['id'] as String, child: Text('${p['name']} — ${kes(p['price'])}'))],
              onChanged: (v) => setD(() => planId = v!),
            ),
            const SizedBox(height: 10),
            TextField(controller: qty, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'How many (1–1000)', border: OutlineInputBorder())),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Generate')),
          ],
        ),
      ),
    );
    if (ok != true || !mounted) return;
    await guard(context, () async {
      final rows = await db.rpc('generate_vouchers', params: {'p_plan': planId, 'p_qty': int.parse(qty.text)}) as List;
      final text = rows.map((r) => r['code']).join('\n');
      await Clipboard.setData(ClipboardData(text: text));
    }, success: 'Vouchers generated and copied to clipboard for printing');
    refresh();
  }

  @override
  Widget build(BuildContext context) {
    final admin = AppSession.instance.tenant!.isAdmin;
    return PageFrame(
      title: 'Vouchers',
      actions: [if (admin) FilledButton.icon(onPressed: generate, icon: const Icon(Icons.add), label: const Text('Generate'))],
      child: AsyncView(
        future: data,
        onRefresh: refresh,
        builder: (context, rows) {
          if (rows.isEmpty) return const EmptyState('Print vouchers to sell hotspot time for cash through agents/shops.');
          final batches = <String, List<Map>>{};
          for (final v in rows) {
            batches.putIfAbsent('${v['batch']}', () => []).add(v);
          }
          return ListView(children: [
            for (final b in batches.entries)
              Card(
                child: ExpansionTile(
                  title: Text('Batch ${b.key} · ${b.value.first['plans']?['name']}'),
                  subtitle: Text('${b.value.where((v) => v['status'] == 'unused').length} unused of ${b.value.length}'),
                  trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                    IconButton(
                      tooltip: 'Copy unused codes',
                      icon: const Icon(Icons.copy),
                      onPressed: () {
                        Clipboard.setData(ClipboardData(
                            text: b.value.where((v) => v['status'] == 'unused').map((v) => v['code']).join('\n')));
                        toast(context, 'Copied');
                      },
                    ),
                    if (AppSession.instance.tenant!.isAdmin)
                      IconButton(
                        tooltip: 'Void unused codes (lost/stolen batch)',
                        icon: const Icon(Icons.block),
                        onPressed: () async {
                          if (!await confirm(context, 'Void all unused vouchers in batch ${b.key}?', action: 'Void')) return;
                          if (!context.mounted) return;
                          await guard(context, () => db.rpc('void_vouchers', params: {'p_tenant': AppSession.instance.tenantId, 'p_batch': b.key}),
                              success: 'Batch voided');
                          refresh();
                        },
                      ),
                  ]),
                  children: [
                    Wrap(spacing: 6, runSpacing: 6, children: [
                      for (final v in b.value)
                        Chip(
                          label: Text('${v['code']}', style: const TextStyle(fontFamily: 'monospace')),
                          backgroundColor: v['status'] == 'unused' ? null : Theme.of(context).disabledColor.withValues(alpha: 0.1),
                        ),
                    ]),
                    const SizedBox(height: 12),
                  ],
                ),
              ),
          ]);
        },
      ),
    );
  }
}
