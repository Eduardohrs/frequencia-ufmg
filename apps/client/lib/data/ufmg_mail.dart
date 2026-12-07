import 'package:flutter/foundation.dart';

import '../backend/python_backend_transport.dart';

/// One message of the UFMG inbox, as headers only.
@immutable
final class UfmgMailMessage {
  const UfmgMailMessage({
    required this.id,
    required this.sender,
    required this.subject,
    required this.receivedAt,
    required this.unread,
  });

  /// The message's id in the UFMG mail server (a Domino UNID).
  final String id;
  final String sender;
  final String subject;
  final DateTime? receivedAt;
  final bool unread;
}

@immutable
final class UfmgMailbox {
  const UfmgMailbox({required this.messages, required this.unreadCount});

  /// Newest first.
  final List<UfmgMailMessage> messages;

  /// Unread messages in the whole inbox, not only the listed ones.
  final int unreadCount;
}

enum UfmgMailProblem {
  /// No UFMG session: the account must be connected (again).
  notConnected,

  /// The UFMG mail could not be read now.
  unavailable,
}

sealed class UfmgMailResult {
  const UfmgMailResult();
}

final class UfmgMailLoaded extends UfmgMailResult {
  const UfmgMailLoaded(this.mailbox);

  final UfmgMailbox mailbox;
}

final class UfmgMailFailed extends UfmgMailResult {
  const UfmgMailFailed(this.problem);

  final UfmgMailProblem problem;
}

/// Reads the UFMG inbox. It never changes the mailbox: no message is marked
/// as read, moved or deleted, and nothing is forwarded.
abstract interface class UfmgMailReader {
  Future<UfmgMailResult> readInbox();

  /// The message text, or null when it can't be read now.
  Future<String?> readBody(String id);
}

/// Reads the UFMG inbox through the backend, which opens the webmail with the
/// MinhaUFMG session it already keeps (the same sign-in as the E-mail button
/// of MinhaUFMG). Nothing is stored on the server.
final class BackendUfmgMailReader implements UfmgMailReader {
  const BackendUfmgMailReader(this.gateway, {this.reconnect});

  final BackendUfmgMailGateway gateway;

  /// Signs in again with the password saved on this device; true when a new
  /// UFMG session was created.
  final Future<bool> Function()? reconnect;

  @override
  Future<UfmgMailResult> readInbox() async {
    try {
      final inbox = await _renewingOnce(gateway.readUfmgMailInbox);
      return UfmgMailLoaded(
        UfmgMailbox(
          messages: [
            for (final message in inbox.messages)
              UfmgMailMessage(
                id: message.id,
                sender: message.sender,
                subject: message.subject,
                receivedAt: message.receivedAt,
                unread: message.unread,
              ),
          ],
          unreadCount: inbox.unreadCount,
        ),
      );
    } on PythonBackendException catch (failure) {
      return UfmgMailFailed(
        failure.code == PythonBackendError.ufmgReauthenticationRequired
            ? UfmgMailProblem.notConnected
            : UfmgMailProblem.unavailable,
      );
    } catch (_) {
      return const UfmgMailFailed(UfmgMailProblem.unavailable);
    }
  }

  @override
  Future<String?> readBody(String id) async {
    try {
      return await _renewingOnce(() => gateway.readUfmgMailMessage(id));
    } catch (_) {
      return null;
    }
  }

  /// Runs [read]; when UFMG expired the session, renews it once with the
  /// saved password and reads again.
  Future<T> _renewingOnce<T>(Future<T> Function() read) async {
    try {
      return await read();
    } on PythonBackendException catch (failure) {
      final retry = reconnect;
      if (failure.code != PythonBackendError.ufmgReauthenticationRequired ||
          retry == null ||
          !await retry()) {
        rethrow;
      }
      return read();
    }
  }
}
