import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';

import '../../core/format.dart';
import '../../core/session.dart';
import '../../ui/widgets.dart';

class DashboardPage extends StatefulWidget {
  const DashboardPage({super.key});

  @override
  State<DashboardPage> createState() => _DashboardPageState();
}

class _DashboardPageState extends State<DashboardPage> {
  late Future<(Map<String, dynamic>, List<dynamic>)> data = load();

  Future<(Map<String, dynamic>, List<dynamic>)> load() async {
    final tid = AppSession.instance.tenantId;
    final stats = await db.rpc('dashboard_stats', params: {'p_tenant': tid});
    final online = await db.rpc('online_sessions', params: {'p_tenant': tid});
    return (Map<String, dynamic>.from(stats as Map), online as List<dynamic>);
  }

  Future<void> refresh() async => setState(() => data = load());

  @override
  Widget build(BuildContext context) {
    return PageFrame(
      title: 'Dashboard',
      actions: [IconButton(onPressed: refresh, icon: const Icon(Icons.refresh), tooltip: 'Refresh')],
      child: AsyncView(
        future: data,
        onRefresh: refresh,
        builder: (context, d) {
          final (s, online) = d;
          final kpis = <(String, String, IconData)>[
            ('Revenue today', kes(s['revenue_today']), Icons.today),
            ('Revenue (30 days)', kes(s['revenue_30d']), Icons.trending_up),
            ('Online now', '${s['online_now']}', Icons.wifi),
            ('Active hotspot', '${s['active_hotspot']}', Icons.wifi_tethering),
            ('Active PPPoE', '${s['active_pppoe']}', Icons.home_work_outlined),
            ('Expired PPPoE', '${s['expired_pppoe']}', Icons.portable_wifi_off),
            ('Routers online', '${s['routers_online']} / ${s['routers_total']}', Icons.router),
            ('Unmatched payments', '${s['unmatched_payments']}', Icons.help_outline),
            ('Open tickets', '${s['open_tickets']}', Icons.support_agent),
          ];
          final days = (s['revenue_by_day'] as List).cast<Map>();
          return ListView(children: [
            Wrap(spacing: 12, runSpacing: 12, children: [
              for (final k in kpis)
                SizedBox(
                  width: 200,
                  child: Card(
                    child: Padding(
                      padding: const EdgeInsets.all(14),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Row(children: [
                          Icon(k.$3, size: 18, color: Theme.of(context).colorScheme.primary),
                          const SizedBox(width: 6),
                          Expanded(child: Text(k.$1, style: Theme.of(context).textTheme.bodySmall)),
                        ]),
                        const SizedBox(height: 6),
                        Text(k.$2, style: Theme.of(context).textTheme.titleLarge),
                      ]),
                    ),
                  ),
                ),
            ]),
            const SizedBox(height: 16),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('Revenue, last 14 days (KES)', style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 16),
                  SizedBox(height: 220, child: _RevenueChart(days)),
                ]),
              ),
            ),
            const SizedBox(height: 16),
            Text('Online sessions (${online.length})', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            Card(
              child: online.isEmpty
                  ? const Padding(padding: EdgeInsets.all(24), child: Text('Nobody online right now.'))
                  : SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: DataTable(columns: const [
                        DataColumn(label: Text('User')),
                        DataColumn(label: Text('IP')),
                        DataColumn(label: Text('MAC')),
                        DataColumn(label: Text('Router')),
                        DataColumn(label: Text('Since')),
                        DataColumn(label: Text('Down / Up')),
                      ], rows: [
                        for (final o in online)
                          DataRow(cells: [
                            DataCell(Text('${o['username']}')),
                            DataCell(Text('${o['ip'] ?? '—'}')),
                            DataCell(Text('${o['mac'] ?? '—'}')),
                            DataCell(Text('${o['router'] ?? '—'}')),
                            DataCell(Text(dateTime(o['started']))),
                            // router perspective: input = client upload
                            DataCell(Text('${bytes(o['bytes_out'])} / ${bytes(o['bytes_in'])}')),
                          ]),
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

class _RevenueChart extends StatelessWidget {
  const _RevenueChart(this.days);
  final List<Map> days;

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.primary;
    return BarChart(BarChartData(
      gridData: const FlGridData(drawVerticalLine: false),
      borderData: FlBorderData(show: false),
      titlesData: FlTitlesData(
        topTitles: const AxisTitles(),
        rightTitles: const AxisTitles(),
        leftTitles: const AxisTitles(sideTitles: SideTitles(showTitles: true, reservedSize: 48)),
        bottomTitles: AxisTitles(
          sideTitles: SideTitles(
            showTitles: true,
            getTitlesWidget: (v, meta) {
              final i = v.toInt();
              if (i < 0 || i >= days.length || i % 2 == 1) return const SizedBox.shrink();
              return Text('${days[i]['day']}'.substring(5), style: const TextStyle(fontSize: 10));
            },
          ),
        ),
      ),
      barGroups: [
        for (var i = 0; i < days.length; i++)
          BarChartGroupData(x: i, barRods: [
            BarChartRodData(
              toY: (num.tryParse('${days[i]['amount']}') ?? 0).toDouble(),
              color: color,
              width: 14,
              borderRadius: const BorderRadius.vertical(top: Radius.circular(4)),
            ),
          ]),
      ],
    ));
  }
}
