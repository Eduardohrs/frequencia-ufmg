import 'package:flutter/material.dart';

import '../../auth/auth_gateway.dart';
import '../../backend/python_backend_transport.dart';

/// "Excluir conta e dados": irreversible, so it asks the person to type a
/// word before anything is erased.
class AccountDeletionTile extends StatelessWidget {
  const AccountDeletionTile({required this.onDelete, super.key});

  static const confirmationWord = 'EXCLUIR';

  final Future<void> Function() onDelete;

  Future<void> _start(BuildContext context) async {
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (_) => const _ConfirmDeletionDialog(),
    );
    if (confirmed != true || !context.mounted) return;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const PopScope(
        canPop: false,
        child: AlertDialog(
          content: Row(
            children: [
              SizedBox.square(
                dimension: 24,
                child: CircularProgressIndicator(strokeWidth: 3),
              ),
              SizedBox(width: 16),
              Expanded(
                child: Text('Confirmando sua conta e excluindo seus dados…'),
              ),
            ],
          ),
        ),
      ),
    );
    try {
      await onDelete();
    } catch (error) {
      if (navigator.mounted) navigator.pop();
      final syncRunning =
          error is PythonBackendException &&
          error.code == PythonBackendError.syncRunning;
      messenger.showSnackBar(
        SnackBar(
          content: Text(switch (error) {
            IdentityNotConfirmed() =>
              'Confirme sua conta Google para excluir. Nada foi apagado.',
            _ when syncRunning =>
              'Uma sincronização com a UFMG ainda está em andamento. '
                  'Espere alguns minutos e tente de novo; nada foi apagado.',
            _ =>
              'Não foi possível concluir a exclusão. Tente de novo: o '
                  'que já foi apagado não volta, e o restante será apagado.',
          }),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final error = Theme.of(context).colorScheme.error;
    return ListTile(
      key: const Key('settings-delete-account'),
      leading: Icon(Icons.delete_forever_outlined, color: error),
      title: Text('Excluir conta e dados', style: TextStyle(color: error)),
      subtitle: const Text(
        'Apaga disciplinas, frequências e a conexão UFMG. Não pode ser desfeito.',
      ),
      onTap: () => _start(context),
    );
  }
}

class _ConfirmDeletionDialog extends StatefulWidget {
  const _ConfirmDeletionDialog();

  @override
  State<_ConfirmDeletionDialog> createState() => _ConfirmDeletionDialogState();
}

class _ConfirmDeletionDialogState extends State<_ConfirmDeletionDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Excluir conta e dados?'),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Isto apaga para sempre suas disciplinas, horários, frequências, '
            'prazos sincronizados, a conexão com a UFMG e o Moodle guardada no '
            'servidor e os dados salvos neste aparelho. Sua conta UFMG e seus '
            'dados no SIGA e no Moodle não são afetados.',
          ),
          const SizedBox(height: 12),
          const Text(
            'Se quiser guardar uma cópia, use "Exportar meus dados" antes.',
          ),
          const SizedBox(height: 16),
          Text(
            'Digite ${AccountDeletionTile.confirmationWord} para confirmar.',
          ),
          const SizedBox(height: 8),
          TextField(
            key: const Key('delete-account-confirmation'),
            controller: _controller,
            autocorrect: false,
            textCapitalization: TextCapitalization.characters,
            onChanged: (_) => setState(() {}),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(false),
        child: const Text('Cancelar'),
      ),
      FilledButton(
        key: const Key('delete-account-confirm'),
        style: FilledButton.styleFrom(
          backgroundColor: Theme.of(context).colorScheme.error,
          foregroundColor: Theme.of(context).colorScheme.onError,
        ),
        onPressed:
            _controller.text.trim().toUpperCase() ==
                AccountDeletionTile.confirmationWord
            ? () => Navigator.of(context).pop(true)
            : null,
        child: const Text('Excluir tudo'),
      ),
    ],
  );
}
