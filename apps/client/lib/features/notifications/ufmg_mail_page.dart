import 'package:flutter/material.dart';

import '../../data/ufmg_mail.dart';
import 'pending_center_page.dart';

/// Read-only UFMG inbox. Opening a message never marks it as read on the
/// server, and nothing is moved, deleted or forwarded.
class UfmgMailPage extends StatefulWidget {
  const UfmgMailPage({required this.reader, super.key});

  final UfmgMailReader reader;

  @override
  State<UfmgMailPage> createState() => _UfmgMailPageState();
}

class _UfmgMailPageState extends State<UfmgMailPage> {
  late Future<UfmgMailResult> _load = widget.reader.readInbox();

  void _retry() => setState(() {
    _load = widget.reader.readInbox();
  });

  Future<void> _open(UfmgMailMessage message) => Navigator.of(context).push(
    MaterialPageRoute<void>(
      settings: const RouteSettings(name: 'ufmg_mail_message'),
      builder: (_) => _MessagePage(reader: widget.reader, message: message),
    ),
  );

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('E-mail UFMG')),
    body: FutureBuilder<UfmgMailResult>(
      future: _load,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator());
        }
        return switch (snapshot.data) {
          UfmgMailLoaded(:final mailbox) => _list(context, mailbox),
          UfmgMailFailed(:final problem) => _Notice(
            key: Key('ufmg-mail-${problem.name}'),
            text: ufmgMailProblemText(problem),
            action: problem == UfmgMailProblem.unavailable
                ? TextButton(
                    onPressed: _retry,
                    child: const Text('Tentar novamente'),
                  )
                : null,
          ),
          null => _Notice(
            key: const Key('ufmg-mail-unavailable'),
            text: ufmgMailProblemText(UfmgMailProblem.unavailable),
            action: TextButton(
              onPressed: _retry,
              child: const Text('Tentar novamente'),
            ),
          ),
        };
      },
    ),
  );

  Widget _list(BuildContext context, UfmgMailbox mailbox) => RefreshIndicator(
    onRefresh: () async {
      _retry();
      await _load;
    },
    child: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 820),
        child: ListView(
          key: const Key('ufmg-mail-list'),
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
          children: [
            if (mailbox.messages.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 24),
                child: Text(
                  'Nenhum e-mail na caixa de entrada',
                  key: const Key('ufmg-mail-empty'),
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodyLarge,
                ),
              ),
            for (final message in mailbox.messages)
              Card(
                key: Key('ufmg-mail-${message.id}'),
                child: ListTile(
                  leading: Icon(
                    message.unread
                        ? Icons.mark_email_unread_outlined
                        : Icons.drafts_outlined,
                  ),
                  title: Text(
                    message.subject.isEmpty ? '(sem assunto)' : message.subject,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: message.unread
                        ? const TextStyle(fontWeight: FontWeight.w700)
                        : null,
                  ),
                  subtitle: Text(
                    [
                      if (message.sender.isNotEmpty) message.sender,
                      if (message.receivedAt case final date?)
                        saoPauloDateTime(date),
                    ].join(' · '),
                  ),
                  onTap: () => _open(message),
                ),
              ),
            const SizedBox(height: 12),
            Text(
              'Somente leitura: abrir aqui não marca o e-mail como lido.',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

String ufmgMailProblemText(UfmgMailProblem problem) => switch (problem) {
  UfmgMailProblem.notConnected =>
    'Conecte a conta UFMG para ver o e-mail da UFMG aqui.',
  UfmgMailProblem.unavailable =>
    'Não foi possível acessar o e-mail da UFMG agora.',
};

class _MessagePage extends StatefulWidget {
  const _MessagePage({required this.reader, required this.message});

  final UfmgMailReader reader;
  final UfmgMailMessage message;

  @override
  State<_MessagePage> createState() => _MessagePageState();
}

class _MessagePageState extends State<_MessagePage> {
  late Future<String?> _body = widget.reader.readBody(widget.message.id);

  @override
  Widget build(BuildContext context) {
    final message = widget.message;
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('E-mail UFMG')),
      body: FutureBuilder<String?>(
        future: _body,
        builder: (context, snapshot) => ListView(
          key: const Key('ufmg-mail-message'),
          padding: const EdgeInsets.fromLTRB(20, 20, 20, 32),
          children: [
            SelectableText(
              message.subject.isEmpty ? '(sem assunto)' : message.subject,
              style: theme.textTheme.titleLarge,
            ),
            const SizedBox(height: 8),
            Text(
              [
                if (message.sender.isNotEmpty) message.sender,
                if (message.receivedAt case final date?) saoPauloDateTime(date),
              ].join(' · '),
              style: theme.textTheme.bodySmall,
            ),
            const Divider(height: 32),
            if (snapshot.connectionState != ConnectionState.done)
              const Center(child: CircularProgressIndicator())
            else if (snapshot.data case final body?)
              SelectableText(body, key: const Key('ufmg-mail-body'))
            else ...[
              const Text(
                'Não foi possível abrir este e-mail agora.',
                key: Key('ufmg-mail-body-failed'),
              ),
              TextButton(
                onPressed: () => setState(() {
                  _body = widget.reader.readBody(message.id);
                }),
                child: const Text('Tentar novamente'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _Notice extends StatelessWidget {
  const _Notice({required this.text, this.action, super.key});

  final String text;
  final Widget? action;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(text, textAlign: TextAlign.center),
          ?action,
        ],
      ),
    ),
  );
}
