import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Page scaffold used by every feature page inside the shell.
class PageFrame extends StatelessWidget {
  const PageFrame({super.key, required this.title, required this.child, this.actions = const []});
  final String title;
  final Widget child;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 0),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Expanded(child: Text(title, style: Theme.of(context).textTheme.headlineSmall)),
          ...actions.expand((a) => [const SizedBox(width: 8), a]),
        ]),
        const SizedBox(height: 12),
        Expanded(child: child),
      ]),
    );
  }
}

/// FutureBuilder with loading/error states and pull-to-refresh.
class AsyncView<T> extends StatelessWidget {
  const AsyncView({super.key, required this.future, required this.builder, this.onRefresh});
  final Future<T> future;
  final Widget Function(BuildContext, T) builder;
  final Future<void> Function()? onRefresh;

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<T>(
      future: future,
      builder: (context, snap) {
        if (snap.hasError) {
          return Center(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.error_outline, color: Theme.of(context).colorScheme.error),
              const SizedBox(height: 8),
              SelectableText('${snap.error}', textAlign: TextAlign.center),
              if (onRefresh != null) TextButton(onPressed: onRefresh, child: const Text('Retry')),
            ]),
          );
        }
        if (!snap.hasData) return const Center(child: CircularProgressIndicator());
        final child = builder(context, snap.data as T);
        return onRefresh == null ? child : RefreshIndicator(onRefresh: onRefresh!, child: child);
      },
    );
  }
}

class EmptyState extends StatelessWidget {
  const EmptyState(this.message, {super.key, this.icon = Icons.inbox_outlined});
  final String message;
  final IconData icon;

  @override
  Widget build(BuildContext context) => ListView(children: [
        const SizedBox(height: 80),
        Icon(icon, size: 48, color: Theme.of(context).colorScheme.outline),
        const SizedBox(height: 8),
        Text(message, textAlign: TextAlign.center),
      ]);
}

void toast(BuildContext context, String msg, {bool error = false}) {
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(
    content: Text(msg),
    backgroundColor: error ? Theme.of(context).colorScheme.error : null,
  ));
}

/// Runs an async action, showing errors as a snackbar. Returns true on success.
Future<bool> guard(BuildContext context, Future<void> Function() action, {String? success}) async {
  try {
    await action();
    if (success != null && context.mounted) toast(context, success);
    return true;
  } catch (e) {
    if (context.mounted) toast(context, _clean(e), error: true);
    return false;
  }
}

String _clean(Object e) {
  final s = e.toString();
  final m = RegExp(r'message: ([^,}]+)').firstMatch(s);
  return m?.group(1) ?? s;
}

/// Simple form dialog: fields map key -> label. Returns entered values or null if cancelled.
Future<Map<String, String>?> formDialog(
  BuildContext context, {
  required String title,
  required Map<String, String> fields,
  Map<String, String> initial = const {},
  Set<String> numeric = const {},
  Set<String> optional = const {},
  Set<String> obscure = const {},
  String submit = 'Save',
}) {
  final ctrls = {for (final k in fields.keys) k: TextEditingController(text: initial[k] ?? '')};
  final key = GlobalKey<FormState>();
  return showDialog<Map<String, String>>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: SizedBox(
        width: 420,
        child: Form(
          key: key,
          child: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              for (final e in fields.entries)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: TextFormField(
                    controller: ctrls[e.key],
                    obscureText: obscure.contains(e.key),
                    decoration: InputDecoration(labelText: e.value, border: const OutlineInputBorder()),
                    keyboardType: numeric.contains(e.key) ? TextInputType.number : null,
                    inputFormatters: numeric.contains(e.key)
                        ? [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))]
                        : null,
                    validator: (v) =>
                        optional.contains(e.key) || (v != null && v.trim().isNotEmpty) ? null : 'Required',
                  ),
                ),
            ]),
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
        FilledButton(
          onPressed: () {
            if (key.currentState!.validate()) {
              Navigator.pop(ctx, {for (final e in ctrls.entries) e.key: e.value.text.trim()});
            }
          },
          child: Text(submit),
        ),
      ],
    ),
  );
}

Future<bool> confirm(BuildContext context, String message, {String action = 'Confirm'}) async {
  final r = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      content: Text(message),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(action)),
      ],
    ),
  );
  return r == true;
}
