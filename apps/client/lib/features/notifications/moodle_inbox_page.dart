import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../data/moodle_inbox_snapshot.dart';
import 'pending_center_page.dart';

/// Read-only list of the student's Moodle direct-message conversations, as
/// saved by the last Moodle sync. Opening a conversation leaves the app;
/// nothing is marked as read here.
class MoodleInboxPage extends StatefulWidget {
  const MoodleInboxPage({
    required this.repository,
    this.openExternalUri,
    super.key,
  });

  final MoodleInboxRepository repository;

  /// Opens a Moodle page outside the app (defaults to the system browser).
  final Future<bool> Function(Uri uri)? openExternalUri;

  @override
  State<MoodleInboxPage> createState() => _MoodleInboxPageState();
}

class _MoodleInboxPageState extends State<MoodleInboxPage> {
  late Future<MoodleInboxSnapshot?> _load = widget.repository.readInbox();

  void _retry() => setState(() {
    _load = widget.repository.readInbox();
  });

  Future<void> _open(MoodleConversation conversation) async {
    final launcher = widget.openExternalUri ?? _openExternalUri;
    var opened = false;
    try {
      opened = await launcher(conversation.url);
    } catch (_) {
      opened = false;
    }
    if (opened || !mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Não foi possível abrir a conversa no Moodle.'),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Mensagens do Moodle')),
    body: FutureBuilder<MoodleInboxSnapshot?>(
      future: _load,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          return _Message(
            key: const Key('moodle-inbox-error'),
            text: 'Não foi possível abrir as mensagens do Moodle.',
            action: TextButton(
              onPressed: _retry,
              child: const Text('Tentar novamente'),
            ),
          );
        }
        final inbox = snapshot.data;
        if (inbox == null) {
          return const _Message(
            key: Key('moodle-inbox-missing'),
            text:
                'As mensagens do Moodle aparecem aqui depois da próxima '
                'sincronização com o Moodle.',
          );
        }
        final muted = Theme.of(context).textTheme.bodySmall?.copyWith(
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        );
        return Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 820),
            child: ListView(
              key: const Key('moodle-inbox-list'),
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
              children: [
                if (inbox.conversations.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 24),
                    child: Text(
                      'Nenhuma conversa no Moodle',
                      key: const Key('moodle-inbox-empty'),
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.bodyLarge,
                    ),
                  ),
                for (final conversation in inbox.conversations)
                  _ConversationTile(
                    key: Key('moodle-inbox-${conversation.conversationId}'),
                    conversation: conversation,
                    onOpen: () => _open(conversation),
                  ),
                const SizedBox(height: 12),
                Text(
                  'Moodle · atualizado em ${saoPauloDateTime(inbox.capturedAt)}',
                  key: const Key('moodle-inbox-captured'),
                  style: muted,
                ),
              ],
            ),
          ),
        );
      },
    ),
  );
}

class _ConversationTile extends StatelessWidget {
  const _ConversationTile({
    required this.conversation,
    required this.onOpen,
    super.key,
  });

  final MoodleConversation conversation;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final last = conversation.lastMessage;
    final unread = conversation.unreadCount;
    final name =
        conversation.name ??
        (conversation.isGroup ? 'Grupo sem nome' : 'Usuário do Moodle');
    final preview = switch (last) {
      null => 'Sem mensagens',
      final message when message.fromMe => 'Você: ${message.text}',
      final message => message.text,
    };
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                if (conversation.favourite)
                  Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: Icon(
                      Icons.star,
                      key: const Key('moodle-inbox-favourite'),
                      size: 18,
                      semanticLabel: 'Favorita',
                      color: theme.colorScheme.primary,
                    ),
                  ),
                if (conversation.isGroup)
                  Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: Icon(
                      Icons.group_outlined,
                      size: 18,
                      semanticLabel: 'Grupo',
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                Expanded(
                  child: Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: unread > 0 ? FontWeight.w700 : null,
                    ),
                  ),
                ),
                if (unread > 0)
                  Semantics(
                    label: unread == 1
                        ? '1 mensagem não lida'
                        : '$unread mensagens não lidas',
                    child: ExcludeSemantics(
                      child: Badge(
                        key: const Key('moodle-inbox-unread'),
                        label: Text('$unread'),
                      ),
                    ),
                  ),
                const SizedBox(width: 8),
              ],
            ),
            if (last != null)
              Text(
                saoPauloDateTime(last.time),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            const SizedBox(height: 4),
            Text(
              preview,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodyMedium,
            ),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                key: Key('moodle-inbox-open-${conversation.conversationId}'),
                onPressed: onOpen,
                icon: const Icon(Icons.open_in_new, size: 18),
                label: const Text('Abrir no Moodle'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Message extends StatelessWidget {
  const _Message({required this.text, this.action, super.key});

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

// coverage:ignore-start
Future<bool> _openExternalUri(Uri uri) =>
    launchUrl(uri, mode: LaunchMode.externalApplication);
// coverage:ignore-end
