import 'package:flutter/material.dart';

import '../../core/format.dart';
import '../../core/session.dart';
import '../../ui/widgets.dart';

class PaymentsPage extends StatefulWidget {
  const PaymentsPage({super.key});

  @override
  State<PaymentsPage> createState() => _PaymentsPageState();
}

class _PaymentsPageState extends State<PaymentsPage> {
  String filter = 'all';
  late Future<List<Map<String, dynamic>>> data = load();

  Future<List<Map<String, dynamic>>> load() {
    var q = db
        .from('payments')
        .select('id,provider,status,amount,phone,reference,account_ref,payer_name,intent,failure_reason,created_at,'
            'customers(full_name,account_no),service_accounts(username)')
        .eq('tenant_id', AppSession.instance.tenantId);
    if (filter != 'all') q = q.eq('status', filter);
    return q.order('created_at', ascending: false).limit(300);
  }

  Future<void> refresh() async => setState(() => data = load());

  Future<void> allocate(Map p) async {
    final ctrl = TextEditingController();
    List<Map<String, dynamic>> results = [];
    final customerId = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) => AlertDialog(
          title: Text('Allocate ${kes(p['amount'])} from ${p['phone'] ?? p['payer_name'] ?? 'unknown'}'),
          content: SizedBox(
            width: 420,
            height: 360,
            child: Column(children: [
              Text('Ref ${p['reference']} · account entered: "${p['account_ref'] ?? ''}"'),
              const SizedBox(height: 8),
              TextField(
                controller: ctrl,
                decoration: const InputDecoration(prefixIcon: Icon(Icons.search), hintText: 'Find customer', border: OutlineInputBorder()),
                onSubmitted: (v) async {
                  final s = v.replaceAll(RegExp(r'[,()%]'), '');
                  results = await db
                      .from('customers')
                      .select('id,full_name,account_no,phone')
                      .eq('tenant_id', AppSession.instance.tenantId)
                      .or('full_name.ilike.%$s%,phone.ilike.%$s%,account_no.ilike.%$s%')
                      .limit(20);
                  setD(() {});
                },
              ),
              Expanded(
                child: ListView(children: [
                  for (final c in results)
                    ListTile(
                      title: Text('${c['full_name']}'),
                      subtitle: Text('${c['account_no']} · ${c['phone'] ?? ''}'),
                      onTap: () => Navigator.pop(ctx, c['id'] as String),
                    ),
                ]),
              ),
            ]),
          ),
        ),
      ),
    );
    if (customerId == null || !mounted) return;
    await guard(context, () => db.rpc('allocate_payment', params: {'p_payment': p['id'], 'p_customer': customerId}),
        success: 'Allocated — account renewed if balance covers the package');
    refresh();
  }

  @override
  Widget build(BuildContext context) {
    return PageFrame(
      title: 'Payments',
      actions: [
        DropdownButton<String>(
          value: filter,
          items: const [
            DropdownMenuItem(value: 'all', child: Text('All')),
            DropdownMenuItem(value: 'completed', child: Text('Paid')),
            DropdownMenuItem(value: 'pending', child: Text('Pending')),
            DropdownMenuItem(value: 'unmatched', child: Text('Unmatched')),
            DropdownMenuItem(value: 'failed', child: Text('Failed')),
          ],
          onChanged: (v) {
            filter = v!;
            refresh();
          },
        ),
      ],
      child: AsyncView(
        future: data,
        onRefresh: refresh,
        builder: (context, rows) => rows.isEmpty
            ? const EmptyState('No payments here.')
            : ListView.separated(
                itemCount: rows.length,
                separatorBuilder: (_, __) => const Divider(height: 1),
                itemBuilder: (context, i) {
                  final p = rows[i];
                  final who = p['customers']?['full_name'] ??
                      (p['service_accounts'] != null ? 'Hotspot ${p['service_accounts']['username']}' : null) ??
                      p['payer_name'] ??
                      p['phone'] ??
                      '—';
                  final kind = p['intent']?['kind'] == 'hotspot' ? 'Hotspot' : 'Account';
                  return ListTile(
                    leading: Icon(p['provider'] == 'intasend'
                        ? Icons.credit_card
                        : p['provider'] == 'cash'
                            ? Icons.money
                            : Icons.phone_android),
                    title: Text('${kes(p['amount'])}  ·  $who'),
                    subtitle: Text('$kind · ${p['provider']} · ${p['reference'] ?? 'no ref'} · ${dateTime(p['created_at'])}'
                        '${p['failure_reason'] != null ? '\n${p['failure_reason']}' : ''}'),
                    trailing: p['status'] == 'unmatched' && AppSession.instance.tenant!.canFinance
                        ? FilledButton.tonal(onPressed: () => allocate(p), child: const Text('Allocate'))
                        : StatusChip(p['status']),
                  );
                },
              ),
      ),
    );
  }
}
