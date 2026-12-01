import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

SupabaseClient get db => Supabase.instance.client;

class Tenant {
  Tenant(this.id, this.name, this.slug, this.role);
  final String id;
  final String name;
  final String slug;
  final String role; // owner | admin | finance | support

  bool get isAdmin => role == 'owner' || role == 'admin';
  bool get canFinance => isAdmin || role == 'finance';
}

/// Signed-in user's ISP memberships and the currently selected ISP.
class AppSession extends ChangeNotifier {
  AppSession._();
  static final instance = AppSession._();

  bool loading = true;
  bool _started = false;
  List<Tenant> tenants = [];
  Tenant? tenant;
  String? _userId;

  String get tenantId => tenant!.id;

  void ensureLoaded() {
    final uid = db.auth.currentUser?.id;
    if (_started && uid == _userId) return;
    _started = true;
    _userId = uid;
    loading = true;
    Future.microtask(reload); // not during build
  }

  Future<void> reload({String? selectId}) async {
    loading = true;
    notifyListeners();
    try {
      final rows = await db
          .from('tenant_members')
          .select('role, tenants(id,name,slug)')
          .eq('user_id', db.auth.currentUser!.id);
      tenants = [
        for (final r in rows)
          Tenant(r['tenants']['id'], r['tenants']['name'], r['tenants']['slug'], r['role'])
      ];
      final keep = selectId ?? tenant?.id;
      tenant = tenants.where((t) => t.id == keep).firstOrNull ?? tenants.firstOrNull;
    } finally {
      loading = false;
      notifyListeners();
    }
  }

  void select(Tenant t) {
    tenant = t;
    notifyListeners();
  }

  Future<void> signOut() async {
    tenants = [];
    tenant = null;
    _started = false;
    await db.auth.signOut();
  }
}
