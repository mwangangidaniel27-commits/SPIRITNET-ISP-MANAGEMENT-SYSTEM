import 'dart:math';

import 'package:flutter/material.dart';

import '../../core/format.dart';
import '../../core/session.dart';
import '../../ui/widgets.dart';

class CustomerDetailPage extends StatefulWidget {
  const CustomerDetailPage(this.customerId, {super.key});
  final String customerId;

  @override
  State<CustomerDetailPage> createState() => _CustomerDetailPageState();
}

class _CustomerDetailPageState extends State<CustomerDetailPage> {
  late Future<Map<String, dynamic>> data = load();

  Future<Map<String, dynamic>> load() async {
    final c = await db.from('customers').select().eq('id', widget.customerId).single();
    final accs = await db
        .from('service_accounts')
        .select('id,service,username,status,expires_at,auto_renew,static_ip,plans!sa_plan_tenant_service_fk(id,name,price)')
        .eq('customer_id', widget.customerId)
        .order('created_at');
    final pays = await db
        .from('payments')
        .select('id,provider,status,amount,reference,created_at')
        .eq('customer_id', widget.customerId)
        .order('created_at', ascending: false)
        .limit(50);
    final ledger = await db
        .from('wallet_transactions')
        .select('amount,balance_after,kind,note,created_at')
        .eq('customer_id', widget.customerId)
        .order('created_at', ascending: false)
        .limit(50);
    return {'c': c, 'accs': accs, 'pays': pays, 'ledger': ledger};
  }

  Future<void> refresh() async => setState(() => data = load());

  Future<void> addAccount(Map c) async {
    final plans = await db
        .from('plans')
        .select('id,name,price')
        .eq('tenant_id', AppSession.instance.tenantId)
        .eq('service', 'pppoe')
        .eq('is_active', true)
        .isFilter('archived_at', null)
        .order('sort_order');
    if (!mounted) return;
    String? planId = plans.isNotEmpty ? plans.first['id'] : null;
    final user = TextEditingController(text: '${c['account_no']}'.toLowerCase());
    final pass = TextEditingController(text: _randomPassword());
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) => AlertDialog(
          title: const Text('New PPPoE account'),
          content: SizedBox(
            width: 400,
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              DropdownButtonFormField<String>(
                initialValue: planId,
                decoration: const InputDecoration(labelText: 'Package', border: OutlineInputBorder()),
                items: [for (final p in plans) DropdownMenuItem(value: p['id'] as String, child: Text('${p['name']} — ${kes(p['price'])}'))],
                onChanged: (v) => setD(() => planId = v),
              ),
              const SizedBox(height: 10),
              TextField(controller: user, decoration: const InputDecoration(labelText: 'PPPoE username', border: OutlineInputBorder())),
              const SizedBox(height: 10),
              TextField(controller: pass, decoration: const InputDecoration(labelText: 'PPPoE password', border: OutlineInputBorder())),
              const SizedBox(height: 8),
              const Text('The account starts expired. It activates when the customer pays (or you record a cash payment).',
                  style: TextStyle(fontSize: 12)),
            ]),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Create')),
          ],
        ),
      ),
    );
    if (ok != true || planId == null || !mounted) return;
    await guard(context, () async {
      await db.from('service_accounts').insert({
        'tenant_id': AppSession.instance.tenantId,
        'customer_id': widget.customerId,
        'service': 'pppoe',
        'username': user.text.trim(),
        'password': pass.text.trim(),
        'plan_id': planId,
        'phone': c['phone'],
      });
    }, success: 'Account created');
    refresh();
  }

  Future<void> requestStk(Map c) async {
    final v = await formDialog(context,
        title: 'Send M-Pesa prompt',
        fields: {'phone': 'Phone', 'amount': 'Amount (KES)'},
        initial: {'phone': '${c['phone'] ?? ''}'},
        numeric: {'amount'},
        submit: 'Send');
    if (v == null || !mounted) return;
    await guard(context, () async {
      final r = await db.functions.invoke('admin-api', body: {
        'action': 'request_payment',
        'customer_id': widget.customerId,
        'phone': v['phone'],
        'amount': num.parse(v['amount']!),
      });
      if (r.data is Map && r.data['error'] != null) throw r.data['error'];
    }, success: 'Prompt sent. The account renews automatically once paid.');
  }

  Future<void> recordCash() async {
    final v = await formDialog(context,
        title: 'Record cash / bank deposit',
        fields: {'amount': 'Amount (KES)', 'reference': 'Receipt / reference'},
        numeric: {'amount'},
        optional: {'reference'});
    if (v == null || !mounted) return;
    await guard(context, () async {
      await db.rpc('record_manual_payment', params: {
        'p_customer': widget.customerId,
        'p_amount': num.parse(v['amount']!),
        'p_provider': 'cash',
        'p_reference': v['reference']!.isEmpty ? null : v['reference'],
      });
    }, success: 'Payment recorded');
    refresh();
  }

  Future<void> setStatus(Map a, String action) async {
    await guard(context, () async {
      await db.rpc('set_account_status', params: {'p_account': a['id'], 'p_action': action});
    }, success: action == 'suspend' ? 'Suspended and disconnected' : 'Account resumed');
    refresh();
  }

  Future<void> showPassword(Map a, {required bool reset}) async {
    String? pw;
    final ok = await guard(context, () async {
      pw = await db.rpc(reset ? 'reset_account_password' : 'reveal_account_password', params: {'p_account': a['id']}) as String;
    });
    if (!ok || !mounted) return;
    await showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(reset ? 'New password for ${a['username']}' : 'Password for ${a['username']}'),
        content: SelectableText(pw ?? '', style: const TextStyle(fontFamily: 'monospace', fontSize: 20)),
        actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('Done'))],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Customer')),
      body: AsyncView(
        future: data,
        onRefresh: refresh,
        builder: (context, d) {
          final c = d['c'] as Map<String, dynamic>;
          final accs = (d['accs'] as List).cast<Map>();
          final pays = (d['pays'] as List).cast<Map>();
          final ledger = (d['ledger'] as List).cast<Map>();
          final t = Theme.of(context).textTheme;
          return ListView(padding: const EdgeInsets.all(16), children: [
            Card(
              child: ListTile(
                title: Text('${c['full_name']}', style: t.titleLarge),
                subtitle: Text('Account ${c['account_no']} · ${c['phone'] ?? '—'}\n${c['location'] ?? ''}'),
                isThreeLine: true,
                trailing: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.end, children: [
                  Text('Wallet', style: t.bodySmall),
                  Text(kes(c['balance']), style: t.titleMedium),
                ]),
              ),
            ),
            Wrap(spacing: 8, runSpacing: 8, children: [
              FilledButton.icon(onPressed: () => requestStk(c), icon: const Icon(Icons.phone_android), label: const Text('M-Pesa prompt')),
              if (AppSession.instance.tenant!.canFinance)
                OutlinedButton.icon(onPressed: recordCash, icon: const Icon(Icons.payments_outlined), label: const Text('Record cash')),
              OutlinedButton.icon(onPressed: () => addAccount(c), icon: const Icon(Icons.add), label: const Text('PPPoE account')),
            ]),
            const SizedBox(height: 16),
            Text('Service accounts', style: t.titleMedium),
            if (accs.isEmpty) const Padding(padding: EdgeInsets.all(12), child: Text('No accounts yet.')),
            for (final a in accs)
              Card(
                child: ListTile(
                  leading: Icon(a['service'] == 'pppoe' ? Icons.home_work_outlined : Icons.wifi),
                  title: Text('${a['username']}  ·  ${a['plans']?['name'] ?? '—'}'),
                  subtitle: SelectableText('Expires: ${dateTime(a['expires_at'])}'
                      '${a['static_ip'] != null ? '\nStatic IP: ${a['static_ip']}' : ''}'),
                  isThreeLine: true,
                  trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                    StatusChip(a['status']),
                    PopupMenuButton<String>(
                      onSelected: (v) async {
                        switch (v) {
                          case 'kick':
                            await guard(context, () => db.rpc('kick_account', params: {'p_account': a['id']}), success: 'Disconnect sent');
                          case 'reveal':
                            await showPassword(a, reset: false);
                          case 'reset':
                            await showPassword(a, reset: true);
                          default:
                            await setStatus(a, v);
                        }
                      },
                      itemBuilder: (_) => [
                        const PopupMenuItem(value: 'kick', child: Text('Disconnect session')),
                        if (AppSession.instance.tenant!.isAdmin) const PopupMenuItem(value: 'reveal', child: Text('Show password')),
                        const PopupMenuItem(value: 'reset', child: Text('Reset password')),
                        if (a['status'] != 'suspended') const PopupMenuItem(value: 'suspend', child: Text('Suspend')),
                        if (a['status'] == 'suspended') const PopupMenuItem(value: 'resume', child: Text('Unsuspend')),
                      ],
                    ),
                  ]),
                ),
              ),
            const SizedBox(height: 16),
            Text('Payments', style: t.titleMedium),
            if (pays.isEmpty) const Padding(padding: EdgeInsets.all(12), child: Text('No payments yet.')),
            for (final p in pays)
              ListTile(
                dense: true,
                title: Text('${kes(p['amount'])}  ·  ${p['provider']}'),
                subtitle: Text('${p['reference'] ?? ''}  ${dateTime(p['created_at'])}'),
                trailing: StatusChip(p['status']),
              ),
            const SizedBox(height: 16),
            Text('Wallet history', style: t.titleMedium),
            if (ledger.isEmpty) const Padding(padding: EdgeInsets.all(12), child: Text('No wallet movements yet.')),
            for (final w in ledger)
              ListTile(
                dense: true,
                leading: Icon((num.tryParse('${w['amount']}') ?? 0) >= 0 ? Icons.add_circle_outline : Icons.remove_circle_outline),
                title: Text('${kes(w['amount'])}  ·  ${w['kind']}${w['note'] != null ? '  ·  ${w['note']}' : ''}'),
                subtitle: Text(dateTime(w['created_at'])),
                trailing: Text('Bal ${kes(w['balance_after'])}'),
              ),
          ]);
        },
      ),
    );
  }
}

String _randomPassword() {
  const chars = 'abcdefghjkmnpqrstuvwxyz23456789';
  final r = Random.secure();
  return List.generate(8, (_) => chars[r.nextInt(chars.length)]).join();
}
