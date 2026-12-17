import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'core/session.dart';
import 'features/auth/login_page.dart';
import 'features/onboarding/create_isp_page.dart';
import 'ui/shell.dart';

// Build/run with:
// flutter run -d chrome --dart-define=SUPABASE_URL=https://xxx.supabase.co --dart-define=SUPABASE_ANON_KEY=...
const supabaseUrl = String.fromEnvironment('SUPABASE_URL');
const supabaseAnonKey = String.fromEnvironment('SUPABASE_ANON_KEY');

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Supabase.initialize(url: supabaseUrl, publishableKey: supabaseAnonKey);
  runApp(const SpiritNetApp());
}

class SpiritNetApp extends StatelessWidget {
  const SpiritNetApp({super.key});

  @override
  Widget build(BuildContext context) {
    const seed = Color(0xFF0E7C66);
    return MaterialApp(
      title: 'SpiritNet ISP Billing',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(colorSchemeSeed: seed, useMaterial3: true),
      darkTheme: ThemeData(colorSchemeSeed: seed, brightness: Brightness.dark, useMaterial3: true),
      home: const AuthGate(),
    );
  }
}

/// Routes between login, ISP onboarding and the main shell.
class AuthGate extends StatelessWidget {
  const AuthGate({super.key});

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<AuthState>(
      stream: db.auth.onAuthStateChange,
      builder: (context, _) {
        if (db.auth.currentSession == null) return const LoginPage();
        return ListenableBuilder(
          listenable: AppSession.instance..ensureLoaded(),
          builder: (context, _) {
            final s = AppSession.instance;
            if (s.loading) return const Scaffold(body: Center(child: CircularProgressIndicator()));
            if (s.tenant == null) return const CreateIspPage();
            return const AppShell();
          },
        );
      },
    );
  }
}
