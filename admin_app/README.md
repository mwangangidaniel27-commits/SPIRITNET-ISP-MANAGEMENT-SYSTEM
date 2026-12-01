# SpiritNet Admin (Flutter)

```bash
flutter create . --platforms=web,android,windows,linux,macos   # first time only: generates platform folders
flutter pub get
flutter run -d chrome --dart-define=SUPABASE_URL=https://<ref>.supabase.co --dart-define=SUPABASE_ANON_KEY=<anon>
```

Pages: Dashboard (KPIs, 14-day revenue, online sessions) · Customers (PPPoE accounts, M-Pesa prompt, cash, suspend/kick) · Payments (filters, allocate unmatched) · Packages · Vouchers (generate/print) · Routers (one-line installer) · Support tickets · Logs (audit/SMS/disconnects) · Settings (M-Pesa, IntaSend, SMS, platform bill).

All data access goes through Supabase with Row Level Security. Secrets never reach the app.
