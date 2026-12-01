import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/format.dart';
import '../../core/session.dart';
import '../../main.dart' show supabaseUrl;
import '../../ui/widgets.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late Future<Map<String, dynamic>> data = load();

  String get tid => AppSession.instance.tenantId;

  Future<Map<String, dynamic>> load() async {
    final t = await db.from('tenants').select().eq('id', tid).single();
    final cfg = await db.rpc('payment_config_status', params: {'p_tenant': tid});
    final bill = await db.rpc('platform_invoice', params: {'p_tenant': tid});
    return {'t': t, 'cfg': cfg ?? {}, 'bill': bill};
  }

  Future<void> refresh() async => setState(() => data = load());

  Future<void> editProfile(Map t) async {
    final v = await formDialog(context,
        title: 'ISP profile',
        fields: {'name': 'Brand name', 'support_phone': 'Support phone (shown on portal)', 'brand_color': 'Brand colour (#RRGGBB)', 'email': 'Email'},
        initial: {for (final k in ['name', 'support_phone', 'brand_color', 'email']) k: '${t[k] ?? ''}'},
        optional: {'support_phone', 'email'});
    if (v == null || !mounted) return;
    await guard(context, () => db.from('tenants').update(v).eq('id', tid), success: 'Saved');
    refresh();
  }

  Future<void> editDaraja(Map cfg) async {
    final v = await formDialog(context,
        title: 'M-Pesa (Safaricom Daraja)',
        fields: {
          'daraja_env': 'Environment: sandbox or production',
          'shortcode_type': 'Shortcode type: paybill or till',
          'shortcode': 'Paybill no. (or Store/Head-office no. for tills)',
          'till_number': 'Till number (Buy Goods only)',
          'consumer_key': 'Consumer key (blank = keep)',
          'consumer_secret': 'Consumer secret (blank = keep)',
          'passkey': 'Lipa na M-Pesa passkey (blank = keep)',
        },
        initial: {
          'daraja_env': '${cfg['daraja_env'] ?? 'sandbox'}',
          'shortcode_type': '${cfg['shortcode_type'] ?? 'paybill'}',
          'shortcode': '${cfg['shortcode'] ?? ''}',
          'till_number': '${cfg['till_number'] ?? ''}',
        },
        optional: {'till_number', 'consumer_key', 'consumer_secret', 'passkey'},
        obscure: {'consumer_secret', 'passkey'});
    if (v == null || !mounted) return;
    await guard(context, () => db.rpc('set_payment_config', params: {'p_tenant': tid, 'cfg': {...v, 'stk_provider': 'daraja'}}),
        success: 'M-Pesa settings saved');
    refresh();
  }

  Future<void> editIntasend(Map cfg) async {
    final v = await formDialog(context,
        title: 'IntaSend (cards, bank/PesaLink, M-Pesa fallback)',
        fields: {
          'intasend_env': 'Environment: sandbox or live',
          'intasend_publishable_key': 'Publishable key',
          'intasend_secret_key': 'Secret key (blank = keep)',
          'intasend_webhook_challenge': 'Webhook challenge (blank = keep)',
        },
        initial: {'intasend_env': '${cfg['intasend_env'] ?? 'sandbox'}'},
        optional: {'intasend_publishable_key', 'intasend_secret_key', 'intasend_webhook_challenge'},
        obscure: {'intasend_secret_key'});
    if (v == null || !mounted) return;
    await guard(context, () => db.rpc('set_payment_config', params: {'p_tenant': tid, 'cfg': v}), success: 'IntaSend settings saved');
    refresh();
  }

  Future<void> editSms() async {
    final v = await formDialog(context,
        title: "SMS (Africa's Talking)",
        fields: {'at_username': 'Username ("sandbox" for testing)', 'at_api_key': 'API key', 'at_sender_id': 'Sender ID (optional)'},
        optional: {'at_sender_id'},
        obscure: {'at_api_key'});
    if (v == null || !mounted) return;
    await guard(context, () => db.rpc('set_payment_config', params: {'p_tenant': tid, 'cfg': v}), success: 'SMS settings saved');
    refresh();
  }

  Future<void> registerC2B() async {
    await guard(context, () async {
      final r = await db.functions.invoke('admin-api', body: {'action': 'register_c2b', 'tenant_id': tid});
      if (r.data is Map && r.data['ok'] != true) throw '${r.data['body'] ?? r.data}';
    }, success: 'C2B URLs registered with Safaricom. Direct Paybill/Till payments will now be captured.');
  }

  Future<void> useProvider(String p) async {
    await guard(context, () => db.rpc('set_payment_config', params: {'p_tenant': tid, 'cfg': {'stk_provider': p}}));
    refresh();
  }

  Widget _ready(bool ok) => Icon(ok ? Icons.check_circle : Icons.radio_button_unchecked, color: ok ? Colors.green : null);

  @override
  Widget build(BuildContext context) {
    return PageFrame(
      title: 'Settings',
      child: AsyncView(
        future: data,
        onRefresh: refresh,
        builder: (context, d) {
          final t = d['t'] as Map;
          final cfg = Map<String, dynamic>.from(d['cfg'] as Map);
          final bill = Map<String, dynamic>.from(d['bill'] as Map);
          final portalTest = '$supabaseUrl/functions/v1/portal-api?action=plans&tenant=${t['slug']}';
          final intasendHook = '$supabaseUrl/functions/v1/intasend-webhook?t=$tid';
          final txt = Theme.of(context).textTheme;
          return ListView(children: [
            Card(
              child: ListTile(
                leading: const Icon(Icons.business),
                title: Text('${t['name']}  (${t['slug']})'),
                subtitle: Text('Support: ${t['support_phone'] ?? '—'} · Colour ${t['brand_color']}'),
                trailing: const Icon(Icons.edit),
                onTap: () => editProfile(t),
              ),
            ),
            const SizedBox(height: 8),
            Text('Payments', style: txt.titleMedium),
            Card(
              child: Column(children: [
                ListTile(
                  leading: _ready(cfg['daraja_ready'] == true),
                  title: const Text('M-Pesa via Safaricom Daraja'),
                  subtitle: Text('${cfg['shortcode_type']} ${cfg['shortcode'] ?? '—'}'
                      '${cfg['till_number'] != null ? ' / till ${cfg['till_number']}' : ''} · ${cfg['daraja_env']}'),
                  trailing: const Icon(Icons.edit),
                  onTap: () => editDaraja(cfg),
                ),
                ListTile(
                  leading: _ready(cfg['intasend_ready'] == true),
                  title: const Text('IntaSend: cards & bank (PesaLink)'),
                  subtitle: Text('${cfg['intasend_env']} · webhook: $intasendHook'),
                  trailing: const Icon(Icons.edit),
                  onTap: () => editIntasend(cfg),
                ),
                ListTile(
                  leading: const Icon(Icons.swap_horiz),
                  title: const Text('Send M-Pesa prompts (STK) through'),
                  trailing: SegmentedButton<String>(
                    segments: const [ButtonSegment(value: 'daraja', label: Text('Daraja')), ButtonSegment(value: 'intasend', label: Text('IntaSend'))],
                    selected: {cfg['stk_provider'] ?? 'daraja'},
                    onSelectionChanged: (s) => useProvider(s.first),
                  ),
                ),
                OverflowBar(alignment: MainAxisAlignment.start, children: [
                  TextButton.icon(onPressed: registerC2B, icon: const Icon(Icons.link), label: const Text('Register Paybill/Till C2B URLs')),
                  TextButton.icon(
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: intasendHook));
                      toast(context, 'IntaSend webhook URL copied');
                    },
                    icon: const Icon(Icons.copy),
                    label: const Text('Copy IntaSend webhook'),
                  ),
                ]),
                const Padding(
                  padding: EdgeInsets.fromLTRB(16, 0, 16, 12),
                  child: Text('Bank customers pay from their banking app using "Pay to M-Pesa Paybill" with their account number — '
                      'those arrive through the C2B URLs above. Cards/PesaLink go through IntaSend.',
                      style: TextStyle(fontSize: 12)),
                ),
              ]),
            ),
            Card(
              child: ListTile(
                leading: _ready(cfg['sms_ready'] == true),
                title: const Text("SMS notifications (Africa's Talking)"),
                subtitle: Text('Receipts, hotspot logins, expiry reminders · sender ${cfg['at_sender_id'] ?? 'default'}'),
                trailing: const Icon(Icons.edit),
                onTap: editSms,
              ),
            ),
            Card(
              child: ListTile(
                leading: const Icon(Icons.public),
                title: const Text('Captive portal API test link'),
                subtitle: SelectableText(portalTest),
              ),
            ),
            const SizedBox(height: 8),
            Text('Your SpiritNet subscription (this month)', style: txt.titleMedium),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('Hotspot revenue ${kes(bill['hotspot_revenue'])} × 2.5% = ${kes(bill['hotspot_fee'])}'),
                  Text('Active PPPoE users ${bill['pppoe_active_users']} × KES ${bill['pppoe_rate']} = ${kes(bill['pppoe_fee'])}'),
                  const Divider(),
                  Text('Estimated bill: ${kes(bill['total_kes'])}', style: txt.titleMedium),
                  Text('Minimum KES 1,000 · capped at KES 25,000', style: txt.bodySmall),
                ]),
              ),
            ),
            const SizedBox(height: 24),
          ]);
        },
      ),
    );
  }
}
