import 'package:flutter/material.dart';

import '../../core/session.dart';
import '../../ui/widgets.dart';

class LoginPage extends StatefulWidget {
  const LoginPage({super.key});

  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  final email = TextEditingController();
  final password = TextEditingController();
  bool busy = false;
  bool signUp = false;

  Future<void> submit() async {
    setState(() => busy = true);
    await guard(context, () async {
      if (signUp) {
        final r = await db.auth.signUp(email: email.text.trim(), password: password.text);
        if (r.session == null && mounted) toast(context, 'Check your email to confirm your account, then sign in.');
      } else {
        await db.auth.signInWithPassword(email: email.text.trim(), password: password.text);
      }
    });
    if (mounted) setState(() => busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return Scaffold(
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 380),
          child: Card(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: AutofillGroup(
                child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Icon(Icons.wifi_tethering, size: 48, color: t.colorScheme.primary),
                  const SizedBox(height: 8),
                  Text('SpiritNet ISP Billing', textAlign: TextAlign.center, style: t.textTheme.titleLarge),
                  Text('Hotspot · PPPoE · M-Pesa', textAlign: TextAlign.center, style: t.textTheme.bodySmall),
                  const SizedBox(height: 24),
                  TextField(
                    controller: email,
                    autofillHints: const [AutofillHints.email],
                    keyboardType: TextInputType.emailAddress,
                    decoration: const InputDecoration(labelText: 'Email', border: OutlineInputBorder()),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: password,
                    obscureText: true,
                    autofillHints: const [AutofillHints.password],
                    onSubmitted: (_) => submit(),
                    decoration: const InputDecoration(labelText: 'Password', border: OutlineInputBorder()),
                  ),
                  const SizedBox(height: 16),
                  FilledButton(
                    onPressed: busy ? null : submit,
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Text(busy ? 'Please wait…' : (signUp ? 'Create account' : 'Sign in')),
                    ),
                  ),
                  TextButton(
                    onPressed: () => setState(() => signUp = !signUp),
                    child: Text(signUp ? 'Have an account? Sign in' : 'New ISP? Create an account'),
                  ),
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
