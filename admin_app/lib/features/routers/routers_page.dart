import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/format.dart';
import '../../core/session.dart';
import '../../ui/widgets.dart';

// wg_private_key is intentionally not selectable by app users (column privilege)
const _cols = 'id,name,identity,site,tunnel_ip,wg_public_key,hotspot_interface,pppoe_interface,'
    'hotspot_network,pppoe_network,enable_hotspot,enable_pppoe,last_seen_at,created_at';

class RoutersPage extends StatefulWidget {
  const RoutersPage({super.key});

  @override
  State<RoutersPage> createState() => _RoutersPageState();
}

class _RoutersPageState extends State<RoutersPage> {
  late Future<List<Map<String, dynamic>>> data = load();

  Future<List<Map<String, dynamic>>> load() =>
      db.from('routers').select(_cols).eq('tenant_id', AppSession.instance.tenantId).order('created_at');

  Future<void> refresh() async => setState(() => data = load());

  Future<void> add() async {
    final v = await formDialog(context,
        title: 'Add MikroTik router',
        fields: {
          'name': 'Name (e.g. Kasarani POP)',
          'site': 'Site / location',
          'hotspot_interface': 'Hotspot bridge/interface',
          'pppoe_interface': 'PPPoE bridge/interface',
        },
        initial: {'hotspot_interface': 'bridge-hotspot', 'pppoe_interface': 'bridge-pppoe'},
        optional: {'site'});
    if (v == null || !mounted) return;
    final slug = AppSession.instance.tenant!.slug;
    final suffix = DateTime.now().millisecondsSinceEpoch.toRadixString(36).substring(4);
    await guard(context, () async {
      await db.from('routers').insert({
        'tenant_id': AppSession.instance.tenantId,
        'name': v['name'],
        'site': v['site'],
        'identity': 'snr-$slug-$suffix',
        'hotspot_interface': v['hotspot_interface'],
        'pppoe_interface': v['pppoe_interface'],
      });
    }, success: 'Router added — open it to get the install command');
    refresh();
  }

  Future<void> showInstall(Map r, {bool regenerate = false}) async {
    String? cmd;
    String? expires;
    await guard(context, () async {
      final res = await db.functions.invoke('admin-api', body: {'action': 'install_command', 'router_id': r['id'], 'regenerate': regenerate});
      cmd = (res.data as Map)['command'] as String?;
      expires = (res.data as Map)['expires_at'] as String?;
    });
    if (cmd == null || !mounted) return;
    await showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Install on ${r['name']}'),
        content: SizedBox(
          width: 560,
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('1. Make sure the router runs RouterOS v7 and has internet.\n'
                '2. Create/attach your hotspot and PPPoE ports to the bridges named below (or edit them first).\n'
                '3. Open Winbox → New Terminal and paste:'),
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.all(10),
              color: Theme.of(ctx).colorScheme.surfaceContainerHighest,
              child: SelectableText(cmd!, style: const TextStyle(fontFamily: 'monospace', fontSize: 12)),
            ),
            const SizedBox(height: 10),
            Text('Hotspot: ${r['hotspot_interface']} (${r['hotspot_network']})   PPPoE: ${r['pppoe_interface']} (${r['pppoe_network']})',
                style: const TextStyle(fontSize: 12)),
            const SizedBox(height: 6),
            Text('The install link contains secrets, so do not share it. It works until ${dateTime(expires)}. '
                'If it has leaked, generate a new link to cancel this one.',
                style: const TextStyle(fontSize: 12, color: Colors.red)),
          ]),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              if (!await confirm(ctx, 'Generate a new link? The command shown now will stop working.', action: 'Generate')) return;
              if (!ctx.mounted) return;
              Navigator.pop(ctx);
              if (mounted) await showInstall(r, regenerate: true);
            },
            child: const Text('Generate new link'),
          ),
          TextButton(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: cmd!));
              Navigator.pop(ctx);
              toast(context, 'Copied');
            },
            child: const Text('Copy'),
          ),
          FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('Done')),
        ],
      ),
    );
    refresh();
  }

  @override
  Widget build(BuildContext context) {
    final admin = AppSession.instance.tenant!.isAdmin;
    return PageFrame(
      title: 'Routers',
      actions: [if (admin) FilledButton.icon(onPressed: add, icon: const Icon(Icons.add), label: const Text('Add router'))],
      child: AsyncView(
        future: data,
        onRefresh: refresh,
        builder: (context, rows) => rows.isEmpty
            ? const EmptyState('No routers yet. Add your MikroTik to get a one-line install command.', icon: Icons.router_outlined)
            : ListView(children: [
                for (final r in rows)
                  Card(
                    child: ListTile(
                      leading: Icon(Icons.router,
                          color: _online(r) ? Colors.green : Theme.of(context).colorScheme.outline),
                      title: Text('${r['name']}  ·  ${r['identity']}'),
                      subtitle: Text('${r['site'] ?? ''}\nTunnel ${r['tunnel_ip'] ?? 'not installed yet'} · '
                          'last seen ${dateTime(r['last_seen_at'])}'),
                      isThreeLine: true,
                      trailing: StatusChip(_online(r) ? 'active' : (r['tunnel_ip'] == null ? 'pending' : 'offline')),
                      onTap: admin ? () => showInstall(r) : null,
                    ),
                  ),
              ]),
      ),
    );
  }

  // last_seen_at is the router's latest WireGuard handshake (every ~2 min while the tunnel is up)
  // or its latest login, whichever is newer. Silent for 5 minutes = offline.
  bool _online(Map r) =>
      r['last_seen_at'] != null &&
      DateTime.now().difference(DateTime.parse('${r['last_seen_at']}')).inMinutes < 5;
}
