import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'failure_reason.dart';

/// Device-local namespace of a user's material queue (never the user id).
String materialNamespace(String userId) =>
    sha256.convert(utf8.encode(userId)).toString().substring(0, 24);

/// How a user-started batch ended on the client side. The platform waits for
/// the [fileIds] it queued and then shows at most one notification for the
/// whole batch, adding transfer failures to the [failedCount] preparations.
final class MaterialBatchReport {
  const MaterialBatchReport({
    required this.batchId,
    required this.label,
    required this.failedCount,
    required this.failureReason,
    required this.fileIds,
    this.courseId,
  });

  final String batchId;

  /// Discipline name (or a count of disciplines) shown in the notification.
  final String label;

  /// Local discipline opened when the notification is tapped, if single.
  final String? courseId;
  final int failedCount;

  /// Dominant reason of the [failedCount] failures; null when none failed.
  final FailureReason? failureReason;
  final List<String> fileIds;
}

abstract interface class BackgroundMaterialBatchReporter {
  Future<void> reportBatch(MaterialBatchReport report);
}

/// What the user should do first: reconnect, then wait for a connection.
/// Mirrors the Avisos card and the native notification policy.
FailureReason? dominantFailureReason(Iterable<FailureReason> reasons) {
  final all = reasons.toSet();
  if (all.isEmpty) return null;
  if (all.contains(FailureReason.authentication)) {
    return FailureReason.authentication;
  }
  if (all.contains(FailureReason.network)) return FailureReason.network;
  if (all.length == 1 && all.contains(FailureReason.absent)) {
    return FailureReason.absent;
  }
  return FailureReason.other;
}
