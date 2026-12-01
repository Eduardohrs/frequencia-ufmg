import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frequencia_ufmg/backend/python_backend_transport.dart';
import 'package:frequencia_ufmg/data/failure_reason.dart';

void main() {
  test('backend errors map to network, authentication and absence', () {
    expect(
      failureReasonOf(
        const PythonBackendException(PythonBackendError.unavailable),
      ),
      FailureReason.network,
    );
    expect(
      failureReasonOf(
        const PythonBackendException(
          PythonBackendError.moodleAuthorizationRequired,
        ),
      ),
      FailureReason.authentication,
    );
    expect(
      failureReasonOf(
        const PythonBackendException(PythonBackendError.notSynced),
      ),
      FailureReason.absent,
    );
    expect(
      failureReasonOf(
        const PythonBackendException(PythonBackendError.invalidResponse),
      ),
      FailureReason.other,
    );
  });

  test('persisted codes never keep free-form messages', () {
    expect(materialFailureCode(StateError(materialHasNoFiles)), 'no_files');
    expect(
      failureReasonOf(StateError(materialHasNoFiles)),
      FailureReason.absent,
    );
    expect(
      materialFailureCode(StateError('https://secret.example/?token=x')),
      'StateError',
    );
    expect(
      materialFailureCode(PlatformException(code: 'enqueue_failed')),
      'enqueue_failed',
    );
  });

  test('native download codes share the same classification', () {
    for (final code in [
      'timeout',
      'ufmgUnavailable',
      'credentialsUnavailable',
      'SocketException',
      'ClientException',
      'TimeoutException',
      'network-request-failed',
      'io_failure',
      'incomplete_body',
    ]) {
      expect(failureReasonForCode(code), FailureReason.network, reason: code);
    }
    for (final code in [
      'ufmgReauthenticationRequired',
      'ufmgCredentialsInvalid',
      'upstream_401',
      'upstream_403',
    ]) {
      expect(
        failureReasonForCode(code),
        FailureReason.authentication,
        reason: code,
      );
    }
    for (final code in ['upstream_404', 'upstream_410']) {
      expect(failureReasonForCode(code), FailureReason.absent, reason: code);
    }
    for (final code in ['upstream_500', 'body_too_large', '']) {
      expect(failureReasonForCode(code), FailureReason.other, reason: code);
    }
  });
}
