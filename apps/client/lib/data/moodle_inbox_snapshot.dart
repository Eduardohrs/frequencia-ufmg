import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../observability/app_logger.dart';
import '../observability/audited_operation.dart';
import '../observability/operation_diagnostics.dart';
import 'document_store.dart';
import 'firestore_schema.dart';

/// Latest message of a Moodle conversation, as bounded plain text.
final class MoodleInboxMessage {
  const MoodleInboxMessage({
    required this.messageId,
    required this.text,
    required this.time,
    required this.fromMe,
  });

  factory MoodleInboxMessage.fromJson(Map<String, Object?> value) {
    final id = value['message_id'];
    final text = value['text'];
    final time = value['time'];
    final fromMe = value['from_me'];
    if (id is! int ||
        id < 1 ||
        text is! String ||
        time is! int ||
        time < 0 ||
        fromMe is! bool) {
      throw const FormatException('Invalid Moodle inbox message');
    }
    return MoodleInboxMessage(
      messageId: id,
      text: text,
      time: DateTime.fromMillisecondsSinceEpoch(time * 1000, isUtc: true),
      fromMe: fromMe,
    );
  }

  final int messageId;
  final String text;
  final DateTime time;
  final bool fromMe;

  Map<String, Object?> toJson() => {
    'message_id': messageId,
    'text': text,
    'time': time.millisecondsSinceEpoch ~/ 1000,
    'from_me': fromMe,
  };
}

/// One Moodle direct-message conversation (individual or group). Profile
/// images, member ids and contact state are never stored.
final class MoodleConversation {
  const MoodleConversation({
    required this.conversationId,
    required this.isGroup,
    required this.unreadCount,
    required this.url,
    this.name,
    this.favourite = false,
    this.muted = false,
    this.lastMessage,
  });

  factory MoodleConversation.fromJson(Map<String, Object?> value) {
    final id = value['conversation_id'];
    final type = value['type'];
    final name = value['name'];
    final unread = value['unread_count'];
    final favourite = value['favourite'];
    final muted = value['muted'];
    final last = value['last_message'];
    final url = value['url'];
    final uri = url is String ? Uri.tryParse(url) : null;
    if (id is! int ||
        id < 1 ||
        !const {'individual', 'group'}.contains(type) ||
        (name != null && (name is! String || name.isEmpty)) ||
        unread is! int ||
        unread < 0 ||
        favourite is! bool ||
        muted is! bool ||
        (last != null && last is! Map) ||
        uri == null ||
        !_isMoodleConversation(uri, id)) {
      throw const FormatException('Invalid Moodle conversation');
    }
    return MoodleConversation(
      conversationId: id,
      isGroup: type == 'group',
      name: name as String?,
      unreadCount: unread,
      favourite: favourite,
      muted: muted,
      lastMessage: last == null
          ? null
          : MoodleInboxMessage.fromJson(Map<String, Object?>.from(last as Map)),
      url: uri,
    );
  }

  final int conversationId;
  final bool isGroup;
  final String? name;
  final int unreadCount;
  final bool favourite;
  final bool muted;
  final MoodleInboxMessage? lastMessage;
  final Uri url;

  Map<String, Object?> toJson() => {
    'conversation_id': conversationId,
    'type': isGroup ? 'group' : 'individual',
    'name': name,
    'unread_count': unreadCount,
    'favourite': favourite,
    'muted': muted,
    'last_message': lastMessage?.toJson(),
    'url': url.toString(),
  };
}

/// Only Moodle UFMG conversation pages of this conversation are opened.
bool _isMoodleConversation(Uri uri, int id) =>
    uri.scheme == 'https' &&
    uri.host == 'virtual.ufmg.br' &&
    RegExp(r'^/20[2-9][0-9][12]/message/index\.php$').hasMatch(uri.path) &&
    uri.query == 'convid=$id';

/// Last saved Moodle inbox (`users/{uid}/moodleInbox/current`), newest
/// conversation first, as the backend stored it.
final class MoodleInboxSnapshot {
  const MoodleInboxSnapshot({
    required this.term,
    required this.capturedAt,
    required this.conversations,
  });

  factory MoodleInboxSnapshot.fromFirestore(Map<String, Object?> data) {
    if (data['schemaVersion'] != 1) {
      throw const FormatException('Invalid inbox snapshot schema version');
    }
    final encoded = data['conversationsJson'];
    final capturedAt = data['capturedAt'];
    if (encoded is! String || capturedAt is! Timestamp) {
      throw const FormatException('Invalid inbox snapshot');
    }
    final snapshot = MoodleInboxSnapshot._decode(
      term: data['term'],
      capturedAt: capturedAt.toDate().toUtc(),
      conversations: (jsonDecode(encoded) as Map)['conversations'],
    );
    if (data['conversationCount'] != snapshot.conversations.length ||
        data['unreadCount'] != snapshot.unreadCount) {
      throw const FormatException('Invalid inbox snapshot counts');
    }
    return snapshot;
  }

  factory MoodleInboxSnapshot.fromJson(Map<String, Object?> value) =>
      MoodleInboxSnapshot._decode(
        term: value['term'],
        capturedAt: DateTime.parse(value['capturedAt'] as String).toUtc(),
        conversations: value['conversations'],
      );

  factory MoodleInboxSnapshot._decode({
    required Object? term,
    required DateTime capturedAt,
    required Object? conversations,
  }) {
    if (term is! String ||
        !RegExp(r'^20[2-9][0-9]-[12]$').hasMatch(term) ||
        conversations is! List) {
      throw const FormatException('Invalid inbox snapshot');
    }
    return MoodleInboxSnapshot(
      term: term,
      capturedAt: capturedAt,
      conversations: [
        for (final conversation in conversations)
          MoodleConversation.fromJson(
            Map<String, Object?>.from(conversation as Map),
          ),
      ],
    );
  }

  final String term;
  final DateTime capturedAt;
  final List<MoodleConversation> conversations;

  int get unreadCount => conversations.fold(
    0,
    (total, conversation) => total + conversation.unreadCount,
  );

  Map<String, Object?> toJson() => {
    'term': term,
    'capturedAt': capturedAt.toUtc().toIso8601String(),
    'conversations': [
      for (final conversation in conversations) conversation.toJson(),
    ],
  };
}

abstract interface class MoodleInboxRepository {
  /// Returns the saved Moodle inbox, or `null` when none was saved yet.
  Future<MoodleInboxSnapshot?> readInbox();
}

/// Account-scoped copy for offline reading. It stays on this device only.
final class MoodleInboxSnapshotCache {
  MoodleInboxSnapshotCache({SharedPreferencesAsync? preferences})
    : _preferences = preferences ?? SharedPreferencesAsync();

  final SharedPreferencesAsync _preferences;

  String _key(String user) =>
      'moodle_inbox_snapshot.v1.${Uri.encodeComponent(user)}';

  Future<MoodleInboxSnapshot?> read(String user) async {
    final value = await _preferences.getString(_key(user));
    if (value == null) return null;
    return MoodleInboxSnapshot.fromJson(
      Map<String, Object?>.from(jsonDecode(value) as Map),
    );
  }

  Future<void> write(String user, MoodleInboxSnapshot? snapshot) =>
      snapshot == null
      ? _preferences.remove(_key(user))
      : _preferences.setString(_key(user), jsonEncode(snapshot));
}

final class FirestoreMoodleInboxRepository implements MoodleInboxRepository {
  FirestoreMoodleInboxRepository({
    required this.userId,
    required this.store,
    required this.logger,
    MoodleInboxSnapshotCache? cache,
  }) : _cache = cache ?? MoodleInboxSnapshotCache();

  final String userId;
  final DocumentStore store;
  final AppLogger logger;
  final MoodleInboxSnapshotCache _cache;

  /// Telemetry carries counts only: never names or message text.
  @override
  Future<MoodleInboxSnapshot?> readInbox() async {
    final watch = Stopwatch()..start();
    final fields = <String, Object>{
      'operation_id': newCorrelationId('moodle_inbox'),
      'source': 'moodle',
      'stage': 'store_read',
    };
    try {
      final documents = await store.list(
        '${FirestoreSchema.userDocument(userId)}/moodleInbox',
      );
      fields['stage'] = 'inbox_snapshot_decode';
      final document = documents.where((item) => item.id == 'current');
      final snapshot = document.isEmpty
          ? null
          : MoodleInboxSnapshot.fromFirestore(document.first.data);
      fields['stage'] = 'cache_write';
      try {
        await _cache.write(userId, snapshot);
      } catch (error, stack) {
        recordOperationalFailure(
          logger,
          error,
          stack,
          'moodle_inbox_cache_write',
          fields,
          failureCode: 'moodle_inbox_cache_write_failed',
        );
      }
      emitOperationalEvent(logger, 'moodle_inbox_read_succeeded', {
        ...fields,
        'stage': 'inbox_snapshot_read',
        'duration_ms': watch.elapsedMilliseconds,
        'conversation_count': snapshot?.conversations.length ?? 0,
        'unread_count': snapshot?.unreadCount ?? 0,
      });
      return snapshot;
    } catch (error, stack) {
      final cached = await _cache.read(userId).catchError((Object _) => null);
      recordOperationalFailure(logger, error, stack, 'moodle_inbox_read', {
        ...fields,
        'duration_ms': watch.elapsedMilliseconds,
        'retained_previous': cached != null,
      }, failureCode: 'moodle_inbox_read_failed');
      if (cached == null) rethrow;
      return cached;
    }
  }
}
