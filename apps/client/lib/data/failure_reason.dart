import '../backend/python_backend_transport.dart';
import '../observability/error_log_details.dart';

/// What the user can do about a failed read, preparation or transfer.
enum FailureReason {
  /// Device offline, UFMG/Moodle unreachable or slow: retry later.
  network,

  /// Moodle token rejected or UFMG session required: reconnect the account.
  authentication,

  /// Nothing to fetch (not synced yet, file removed): not a failure to retry.
  absent,

  /// Anything else: retry, and the logs keep the exact code.
  other,
}

/// Raised when a Moodle module no longer lists any file.
const materialHasNoFiles = 'moodle_material_has_no_files';

/// Stable code persisted for a failed material preparation. Only enum names
/// and fixed identifiers are kept — never messages, URLs or tokens.
String materialFailureCode(Object error) {
  if (error is PythonBackendException) return error.code.name;
  if (error is StateError && error.message == materialHasNoFiles) {
    return 'no_files';
  }
  final details = ErrorLogDetails.from(error);
  return details.code ?? details.type;
}

FailureReason failureReasonOf(Object error) =>
    failureReasonForCode(materialFailureCode(error));

/// Classifies backend error names and native download codes alike.
FailureReason failureReasonForCode(String code) => switch (code) {
  'unavailable' ||
  'timeout' ||
  'ufmgUnavailable' ||
  'io_failure' ||
  'incomplete_body' => FailureReason.network,
  'moodleAuthorizationRequired' ||
  'ufmgReauthenticationRequired' ||
  'ufmgCredentialsInvalid' ||
  'upstream_401' ||
  'upstream_403' => FailureReason.authentication,
  'notSynced' ||
  'no_files' ||
  'upstream_404' ||
  'upstream_410' => FailureReason.absent,
  _ => FailureReason.other,
};
