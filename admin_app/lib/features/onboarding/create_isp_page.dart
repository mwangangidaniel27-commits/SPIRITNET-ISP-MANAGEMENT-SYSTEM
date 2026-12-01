import 'package:flutter/material.dart';

import '../../core/session.dart';
import '../../ui/widgets.dart';

/// First-run: create the ISP (tenant). The signed-in user becomes its owner and
/// gets a starter set of hotspot and PPPoE packages.
class CreateIspPage extends StatefulWidget {
  const CreateIspPage({super.key});

  @override
  State<CreateIspPage> createState() => _CreateIspPageState();
}

class _CreateIspPageState extends State<CreateIspPage> {
  final name = TextEditingController();
  final slug = TextEditingController();
  final phone = TextEditingController();
  bool busy = false;

  @override
  void initState() {
    super.initState();
    name.addListener(() {
      slug.text = name.text.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '-').replaceAll(RegExp(r'^-|-$'), '');
    });
  }

  Future<void> create() async {
    setState(() => busy = true);
    await guard(context, () async {
      final id = await db.rpc('create_tenant', params: {'p_name': name.text.trim(), 'p_slug': slug.text.trim(), 'p_phone': phone.text.trim()});
      await AppSession.instance.reload(selectId: id as String);
    });
    if (mounted) setState(() => busy = false);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Set up your ISP'), actions: [
        TextButton(onPressed: AppSession.instance.signOut, child: const Text('Sign out')),
      ]),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: ListView(shrinkWrap: true, padding: const EdgeInsets.all(24), children: [
            const Text('Tell us about your ISP. You can change these later in Settings.'),
            const SizedBox(height: 16),
            TextField(controller: name, decoration: const InputDecoration(labelText: 'ISP / brand name', border: OutlineInputBorder())),
            const SizedBox(height: 12),
            TextField(
              controller: slug,
              decoration: const InputDecoration(
                labelText: 'Short code (used in captive portal URL)',
                helperText: 'lowercase letters, numbers and dashes, 3–32 chars',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(controller: phone, decoration: const InputDecoration(labelText: 'Business phone', border: OutlineInputBorder())),
            const SizedBox(height: 20),
            FilledButton(onPressed: busy ? null : create, child: const Padding(padding: EdgeInsets.all(12), child: Text('Create ISP'))),
          ]),
        ),
      ),
    );
  }
}
