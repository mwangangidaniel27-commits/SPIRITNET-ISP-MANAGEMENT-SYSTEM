import 'package:flutter/material.dart';

import '../core/session.dart';
import '../features/customers/customers_page.dart';
import '../features/dashboard/dashboard_page.dart';
import '../features/logs/logs_page.dart';
import '../features/payments/payments_page.dart';
import '../features/plans/plans_page.dart';
import '../features/routers/routers_page.dart';
import '../features/settings/settings_page.dart';
import '../features/tickets/tickets_page.dart';
import '../features/vouchers/vouchers_page.dart';

class _Dest {
  const _Dest(this.label, this.icon, this.builder, {this.adminOnly = false});
  final String label;
  final IconData icon;
  final Widget Function() builder;
  final bool adminOnly;
}

final _destinations = <_Dest>[
  _Dest('Dashboard', Icons.dashboard_outlined, () => const DashboardPage()),
  _Dest('Customers', Icons.people_outline, () => const CustomersPage()),
  _Dest('Payments', Icons.payments_outlined, () => const PaymentsPage()),
  _Dest('Packages', Icons.sell_outlined, () => const PlansPage()),
  _Dest('Vouchers', Icons.confirmation_number_outlined, () => const VouchersPage()),
  _Dest('Routers', Icons.router_outlined, () => const RoutersPage()),
  _Dest('Support', Icons.support_agent_outlined, () => const TicketsPage()),
  _Dest('Logs', Icons.receipt_long_outlined, () => const LogsPage(), adminOnly: true),
  _Dest('Settings', Icons.settings_outlined, () => const SettingsPage(), adminOnly: true),
];

class AppShell extends StatefulWidget {
  const AppShell({super.key});

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  int index = 0;

  @override
  Widget build(BuildContext context) {
    final s = AppSession.instance;
    final dests = _destinations.where((d) => !d.adminOnly || s.tenant!.isAdmin).toList();
    if (index >= dests.length) index = 0;
    final wide = MediaQuery.sizeOf(context).width >= 900;
    // Key on tenant id so switching ISP rebuilds every page with fresh data
    final page = KeyedSubtree(key: ValueKey('${s.tenantId}-$index'), child: dests[index].builder());

    final extended = MediaQuery.sizeOf(context).width >= 1200;
    PopupMenuButton<Object> switcher({required bool compact}) => PopupMenuButton<Object>(
      tooltip: 'Switch ISP / account',
      onSelected: (v) => v is Tenant ? s.select(v) : s.signOut(),
      itemBuilder: (_) => [
        for (final t in s.tenants) PopupMenuItem(value: t, child: Text('${t.name}  ·  ${t.role}')),
        const PopupMenuDivider(),
        const PopupMenuItem(value: 'logout', child: Text('Sign out')),
      ],
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: compact
            ? Tooltip(message: s.tenant!.name, child: const Icon(Icons.wifi_tethering))
            : Row(mainAxisSize: MainAxisSize.min, children: [
                const Icon(Icons.wifi_tethering),
                const SizedBox(width: 8),
                Flexible(child: Text(s.tenant!.name, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600))),
                const Icon(Icons.arrow_drop_down),
              ]),
      ),
    );

    if (wide) {
      return Scaffold(
        body: Row(children: [
          NavigationRail(
            extended: extended,
            leading: extended ? SizedBox(width: 220, child: switcher(compact: false)) : switcher(compact: true),
            selectedIndex: index,
            onDestinationSelected: (i) => setState(() => index = i),
            destinations: [
              for (final d in dests) NavigationRailDestination(icon: Icon(d.icon), label: Text(d.label)),
            ],
          ),
          const VerticalDivider(width: 1),
          Expanded(child: page),
        ]),
      );
    }
    return Scaffold(
      appBar: AppBar(title: Text(dests[index].label), actions: [switcher(compact: true)]),
      drawer: NavigationDrawer(
        selectedIndex: index,
        onDestinationSelected: (i) {
          setState(() => index = i);
          Navigator.pop(context);
        },
        children: [
          const Padding(padding: EdgeInsets.all(16), child: Text('SpiritNet', style: TextStyle(fontSize: 20))),
          for (final d in dests) NavigationDrawerDestination(icon: Icon(d.icon), label: Text(d.label)),
        ],
      ),
      body: page,
    );
  }
}
