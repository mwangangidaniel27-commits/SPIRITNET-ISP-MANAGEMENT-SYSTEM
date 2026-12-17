import 'package:flutter/material.dart';

import '../../core/format.dart';
import '../../core/session.dart';
import '../../ui/widgets.dart';
import 'customer_detail_page.dart';

class CustomersPage extends StatefulWidget {
  const CustomersPage({super.key});

  @override
  State<CustomersPage> createState() => _CustomersPageState();
}

class _CustomersPageState extends State<CustomersPage> {
  String query = '';
  late Future<List<Map<String, dynamic>>> data = load();

  Future<List<Map<String, dynamic>>> load() {
    var q = db
        .from('customers')
        .select('id,account_no,full_name,phone,location,balance,created_at,service_accounts!sa_customer_tenant_fk(status,service,expires_at)')
        .eq('tenant_id', AppSession.instance.tenantId);
    if (query.isNotEmpty) {
      final s = query.replaceAll(RegExp(r'[,()%]'), '');
      q = q.or('full_name.ilike.%$s%,phone.ilike.%$s%,account_no.ilike.%$s%');
    }
    return q.order('created_at', ascending: false).limit(200);
  }

  Future<void> refresh() async => setState(() => data = load());

  Future<void> add() async {
    final v = await formDialog(context,
        title: 'New customer',
        fields: {
          'full_name': 'Full name',
          'phone': 'Phone (07XX…)',
          'account_no': 'Account number (Paybill ref) — blank = auto',
          'location': 'Location / estate',
        },
        optional: {'account_no', 'location'});
    if (v == null || !mounted) return;
    final phone = _normalize(v['phone']!);
    if (phone == null) {
      toast(context, 'Enter a valid Kenyan mobile number (07XX / 01XX)', error: true);
      return;
    }
    await guard(context, () async {
      final count = await db.from('customers').count().eq('tenant_id', AppSession.instance.tenantId);
      final prefix = AppSession.instance.tenant!.slug.replaceAll('-', '').toUpperCase();
      final acc = v['account_no']!.isNotEmpty
          ? v['account_no']!.toUpperCase()
          : '${prefix.substring(0, prefix.length.clamp(0, 3))}${(count + 1).toString().padLeft(4, '0')}';
      await db.from('customers').insert({
        'tenant_id': AppSession.instance.tenantId,
        'full_name': v['full_name'],
        'phone': phone,
        'account_no': acc,
        'location': v['location'],
      });
    }, success: 'Customer added');
    refresh();
  }

  @override
  Widget build(BuildContext context) {
    return PageFrame(
      title: 'Customers',
      actions: [FilledButton.icon(onPressed: add, icon: const Icon(Icons.person_add_alt), label: const Text('Add'))],
      child: Column(children: [
        TextField(
          decoration: const InputDecoration(
              prefixIcon: Icon(Icons.search), hintText: 'Search name, phone or account no.', border: OutlineInputBorder()),
          onSubmitted: (v) {
            query = v.trim();
            refresh();
          },
        ),
        const SizedBox(height: 8),
        Expanded(
          child: AsyncView(
            future: data,
            onRefresh: refresh,
            builder: (context, rows) => rows.isEmpty
                ? const EmptyState('No customers yet. PPPoE subscribers live here; hotspot buyers appear under Payments.')
                : ListView.separated(
                    itemCount: rows.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (context, i) {
                      final c = rows[i];
                      final accs = (c['service_accounts'] as List).cast<Map>();
                      final status = accs.any((a) => a['status'] == 'active')
                          ? 'active'
                          : accs.isEmpty
                              ? 'no service'
                              : 'expired';
                      return ListTile(
                        leading: CircleAvatar(child: Text('${c['full_name']}'.characters.first.toUpperCase())),
                        title: Text('${c['full_name']}'),
                        subtitle: Text('${c['account_no']} · ${c['phone'] ?? '—'} · ${c['location'] ?? ''}'),
                        trailing: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.end, children: [
                          StatusChip(status),
                          if ((num.tryParse('${c['balance']}') ?? 0) > 0)
                            Text('Bal ${kes(c['balance'])}', style: Theme.of(context).textTheme.bodySmall),
                        ]),
                        onTap: () async {
                          await Navigator.push(context, MaterialPageRoute(builder: (_) => CustomerDetailPage(c['id'])));
                          refresh();
                        },
                      );
                    },
                  ),
          ),
        ),
      ]),
    );
  }
}

String? _normalize(String p) {
  final d = p.replaceAll(RegExp(r'\D'), '');
  if (RegExp(r'^254[17]\d{8}$').hasMatch(d)) return d;
  if (RegExp(r'^0[17]\d{8}$').hasMatch(d)) return '254${d.substring(1)}';
  if (RegExp(r'^[17]\d{8}$').hasMatch(d)) return '254$d';
  return null;
}
