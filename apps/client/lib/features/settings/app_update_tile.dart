import 'package:flutter/material.dart';

import '../../data/app_update.dart';

/// Shows a newer Android release, if any. Tapping opens the signed APK in the
/// browser; Android then asks the person to confirm the install.
class AppUpdateTile extends StatefulWidget {
  const AppUpdateTile({
    required this.checker,
    required this.openUri,
    super.key,
  });

  final AppUpdateChecker checker;
  final Future<bool> Function(Uri uri) openUri;

  @override
  State<AppUpdateTile> createState() => _AppUpdateTileState();
}

class _AppUpdateTileState extends State<AppUpdateTile> {
  late final Future<AppUpdate?> _update = widget.checker.check();

  Future<void> _open(AppUpdate update) async {
    final messenger = ScaffoldMessenger.of(context);
    var opened = false;
    try {
      opened = await widget.openUri(update.apkUri);
    } catch (_) {
      opened = false;
    }
    if (!opened) {
      messenger.showSnackBar(
        const SnackBar(content: Text('Não foi possível abrir o download.')),
      );
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<AppUpdate?>(
    future: _update,
    builder: (context, snapshot) {
      final update = snapshot.data;
      if (update == null) return const SizedBox.shrink();
      return Card(
        key: const Key('settings-app-update'),
        child: ListTile(
          leading: const Icon(Icons.system_update_outlined),
          title: Text('Nova versão ${update.version} disponível'),
          subtitle: Text(
            'Toque para baixar. O Android pede confirmação para instalar e '
            'seus dados continuam no app. SHA-256: '
            '${update.sha256.substring(0, 12)}…',
          ),
          trailing: const Icon(Icons.open_in_new),
          onTap: () => _open(update),
        ),
      );
    },
  );
}
