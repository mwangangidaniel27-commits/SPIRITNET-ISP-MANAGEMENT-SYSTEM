import 'package:flutter/material.dart';

import '../../core/format.dart';
import '../../core/session.dart';
import '../../ui/widgets.dart';

class TicketsPage extends StatefulWidget {
  const TicketsPage({super.key});

  @override
  State<TicketsPage> createState() => _TicketsPageState();
}

class _TicketsPageState extends State<TicketsPage> {
  bool openOnly = true;
  late Future<List<Map<String, dynamic>>> data = load();

  Future<List<Map<String, dynamic>>> load() {
    var q = db
        .from('tickets')
        .select('id,subject,status,priority,channel,contact_phone,created_at,updated_at,customers(full_name,account_no)')
        .eq('tenant_id', AppSession.instance.tenantId);
    if (openOnly) q = q.inFilter('status', ['open', 'pending']);
    return q.order('updated_at', ascending: false).limit(200);
  }

  Future<void> refresh() async => setState(() => data = load());

  Future<void> create() async {
    final v = await formDialog(context,
        title: 'New ticket',
        fields: {'subject': 'Subject', 'contact_phone': 'Customer phone', 'account_no': 'Customer account no.', 'body': 'Details'},
        optional: {'contact_phone', 'account_no'});
    if (v == null || !mounted) return;
    await guard(context, () async {
      String? customerId;
      if (v['account_no']!.isNotEmpty) {
        final c = await db
            .from('customers')
            .select('id')
            .eq('tenant_id', AppSession.instance.tenantId)
            .ilike('account_no', v['account_no']!)
            .maybeSingle();
        customerId = c?['id'];
      }
      final t = await db
          .from('tickets')
          .insert({
            'tenant_id': AppSession.instance.tenantId,
            'subject': v['subject'],
            'contact_phone': v['contact_phone'],
            'customer_id': customerId,
            'channel': 'phone',
          })
          .select('id')
          .single();
      await db.from('ticket_messages').insert({
        'ticket_id': t['id'],
        'tenant_id': AppSession.instance.tenantId,
        'author_id': db.auth.currentUser!.id,
        'body': v['body'],
      });
    }, success: 'Ticket created');
    refresh();
  }

  @override
  Widget build(BuildContext context) {
    return PageFrame(
      title: 'Support tickets',
      actions: [
        FilterChip(label: const Text('Open only'), selected: openOnly, onSelected: (v) {
          openOnly = v;
          refresh();
        }),
        FilledButton.icon(onPressed: create, icon: const Icon(Icons.add), label: const Text('New')),
      ],
      child: AsyncView(
        future: data,
        onRefresh: refresh,
        builder: (context, rows) => rows.isEmpty
            ? const EmptyState('No tickets. Nice!', icon: Icons.support_agent)
            : ListView(children: [
                for (final t in rows)
                  Card(
                    child: ListTile(
                      title: Text('${t['subject']}'),
                      subtitle: Text('${t['customers']?['full_name'] ?? t['contact_phone'] ?? 'Unknown'} · ${t['priority']} · '
                          'updated ${dateTime(t['updated_at'])}'),
                      trailing: StatusChip(t['status']),
                      onTap: () async {
                        await Navigator.push(context, MaterialPageRoute(builder: (_) => TicketDetailPage(t)));
                        refresh();
                      },
                    ),
                  ),
              ]),
      ),
    );
  }
}

class TicketDetailPage extends StatefulWidget {
  const TicketDetailPage(this.ticket, {super.key});
  final Map<String, dynamic> ticket;

  @override
  State<TicketDetailPage> createState() => _TicketDetailPageState();
}

class _TicketDetailPageState extends State<TicketDetailPage> {
  final reply = TextEditingController();
  bool internal = false;
  late String status = widget.ticket['status'];
  late Future<List<Map<String, dynamic>>> msgs = load();

  Future<List<Map<String, dynamic>>> load() =>
      db.from('ticket_messages').select().eq('ticket_id', widget.ticket['id']).order('created_at');

  Future<void> send() async {
    if (reply.text.trim().isEmpty) return;
    await guard(context, () async {
      await db.from('ticket_messages').insert({
        'ticket_id': widget.ticket['id'],
        'tenant_id': AppSession.instance.tenantId,
        'author_id': db.auth.currentUser!.id,
        'body': reply.text.trim(),
        'is_internal': internal,
      });
      await db.from('tickets').update({'updated_at': DateTime.now().toUtc().toIso8601String()}).eq('id', widget.ticket['id']);
      // public replies are also texted to the customer
      final phone = widget.ticket['contact_phone'];
      if (!internal && phone != null && '$phone'.isNotEmpty) {
        await db.from('sms_outbox').insert({
          'tenant_id': AppSession.instance.tenantId,
          'phone': '$phone',
          'message': 'Support: ${reply.text.trim()}',
        });
      }
    });
    reply.clear();
    setState(() => msgs = load());
  }

  Future<void> setStatus(String s) async {
    await guard(context, () => db.from('tickets').update({'status': s}).eq('id', widget.ticket['id']));
    setState(() => status = s);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text('${widget.ticket['subject']}'), actions: [
        DropdownButton<String>(
          value: status,
          underline: const SizedBox(),
          items: [for (final s in ['open', 'pending', 'resolved', 'closed']) DropdownMenuItem(value: s, child: Text(s))],
          onChanged: (v) => setStatus(v!),
        ),
        const SizedBox(width: 12),
      ]),
      body: Column(children: [
        Expanded(
          child: AsyncView(
            future: msgs,
            builder: (context, rows) => ListView(padding: const EdgeInsets.all(16), children: [
              for (final m in rows)
                Card(
                  color: m['is_internal'] == true ? Colors.amber.withValues(alpha: 0.15) : null,
                  child: ListTile(
                    title: Text('${m['body']}'),
                    subtitle: Text('${m['is_internal'] == true ? 'Internal note · ' : ''}${dateTime(m['created_at'])}'),
                  ),
                ),
            ]),
          ),
        ),
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Row(children: [
              Expanded(
                child: TextField(
                  controller: reply,
                  minLines: 1,
                  maxLines: 4,
                  decoration: const InputDecoration(hintText: 'Reply…', border: OutlineInputBorder()),
                ),
              ),
              const SizedBox(width: 8),
              Column(children: [
                Row(children: [
                  Checkbox(value: internal, onChanged: (v) => setState(() => internal = v!)),
                  const Text('Internal'),
                ]),
                FilledButton(onPressed: send, child: const Text('Send')),
              ]),
            ]),
          ),
        ),
      ]),
    );
  }
}
