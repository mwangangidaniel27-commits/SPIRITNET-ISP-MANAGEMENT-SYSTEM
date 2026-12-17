
import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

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
  final otp = TextEditingController();

  bool busy = false;
  bool signUp = false;
  bool awaitingOtp = false;

  Future<void> submit() async {
    setState(() => busy = true);

    await guard(context, () async {
      if (awaitingOtp) {
        await db.auth.verifyOTP(
          type: OtpType.signup,
          email: email.text.trim(),
          token: otp.text.trim(),
        );
      } else if (signUp) {
        final r = await db.auth.signUp(
          email: email.text.trim(),
          password: password.text,
        );

        if (r.session == null && mounted) {
          setState(() => awaitingOtp = true);
          toast(context, 'Enter the verification code sent to your email.');
        }
      } else {
        await db.auth.signInWithPassword(
          email: email.text.trim(),
          password: password.text,
        );
      }
    });

    if (mounted) setState(() => busy = false);
  }

  Future<void> resendCode() async {
    setState(() => busy = true);

    await guard(context, () async {
      await db.auth.resend(
        type: OtpType.signup,
        email: email.text.trim(),
      );

      if (mounted) {
        toast(context, 'A new verification code has been sent.');
      }
    });

    if (mounted) setState(() => busy = false);
  }

  @override
  void dispose() {
    email.dispose();
    password.dispose();
    otp.dispose();
    super.dispose();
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
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Icon(
                      Icons.wifi_tethering,
                      size: 48,
                      color: t.colorScheme.primary,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'SpiritNet ISP Billing',
                      textAlign: TextAlign.center,
                      style: t.textTheme.titleLarge,
                    ),
                    Text(
                      'Hotspot · PPPoE · M-Pesa',
                      textAlign: TextAlign.center,
                      style: t.textTheme.bodySmall,
                    ),
                    const SizedBox(height: 24),

                    TextField(
                      controller: email,
                      enabled: !awaitingOtp,
                      autofillHints: const [AutofillHints.email],
                      keyboardType: TextInputType.emailAddress,
                      decoration: const InputDecoration(
                        labelText: 'Email',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 12),

                    if (awaitingOtp) ...[
                      TextField(
                        controller: otp,
                        keyboardType: TextInputType.number,
                        maxLength: 6,
                        decoration: const InputDecoration(
                          labelText: '6-digit verification code',
                          border: OutlineInputBorder(),
                          counterText: '',
                        ),
                      ),
                      const SizedBox(height: 8),
                    ] else ...[
                      TextField(
                        controller: password,
                        obscureText: true,
                        autofillHints: const [AutofillHints.password],
                        onSubmitted: (_) => submit(),
                        decoration: const InputDecoration(
                          labelText: 'Password',
                          border: OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 16),
                    ],

                    FilledButton(
                      onPressed: busy ? null : submit,
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Text(
                          busy
                              ? 'Please wait...'
                              : awaitingOtp
                                  ? 'Verify email'
                                  : signUp
                                      ? 'Create account'
                                      : 'Sign in',
                        ),
                      ),
                    ),

                    if (awaitingOtp) ...[
                      TextButton(
                        onPressed: busy ? null : resendCode,
                        child: const Text('Resend verification code'),
                      ),
                    ] else ...[
                      TextButton(
                        onPressed: () => setState(() => signUp = !signUp),
                        child: Text(
                          signUp
                              ? 'Have an account? Sign in'
                              : 'New ISP? Create an account',
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
