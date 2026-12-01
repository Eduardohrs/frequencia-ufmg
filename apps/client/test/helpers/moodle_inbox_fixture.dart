import 'dart:async';
import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:frequencia_ufmg/data/moodle_inbox_snapshot.dart';

final inboxCapturedAt = DateTime.utc(2026, 9, 21, 14, 13);

Map<String, Object?> inboxConversation({
  int id = 1,
  String type = 'individual',
  String? name = 'Professora Ana',
  int unread = 0,
  bool favourite = false,
  bool muted = false,
  bool fromMe = false,
  String text = 'Olá, tudo bem?',
  bool withMessage = true,
}) => {
  'conversation_id': id,
  'type': type,
  'name': name,
  'unread_count': unread,
  'favourite': favourite,
  'muted': muted,
  'last_message': withMessage
      ? {
          'message_id': id + 1000,
          'text': text,
          'time': 1789000000 + id,
          'from_me': fromMe,
        }
      : null,
  'url': 'https://virtual.ufmg.br/20262/message/index.php?convid=$id',
};

Map<String, Object?> inboxDocument({
  List<Map<String, Object?>>? conversations,
  Object? count,
  Object? unread,
}) {
  final values =
      conversations ??
      [
        inboxConversation(id: 3, unread: 2, favourite: true),
        inboxConversation(
          id: 2,
          type: 'group',
          name: 'Grupo de estudos',
          fromMe: true,
          unread: 1,
        ),
      ];
  return {
    'schemaVersion': 1,
    'term': '2026-2',
    'conversationsJson': jsonEncode({'conversations': values}),
    'conversationsHash': 'a' * 64,
    'conversationCount': count ?? values.length,
    'unreadCount':
        unread ??
        values.fold<int>(
          0,
          (total, item) => total + (item['unread_count']! as int),
        ),
    'capturedAt': Timestamp.fromDate(inboxCapturedAt),
  };
}

/// In-memory inbox: a snapshot, `null`, or an error per read.
final class FakeMoodleInboxRepository implements MoodleInboxRepository {
  FakeMoodleInboxRepository(this.results);

  final List<Object?> results;
  int reads = 0;

  @override
  Future<MoodleInboxSnapshot?> readInbox() async {
    final result = results[reads < results.length ? reads : results.length - 1];
    reads++;
    if (result is Completer<MoodleInboxSnapshot?>) return result.future;
    if (result is Exception || result is Error) throw result!;
    return result as MoodleInboxSnapshot?;
  }
}
