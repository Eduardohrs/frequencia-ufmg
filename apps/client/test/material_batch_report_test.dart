import 'package:flutter_test/flutter_test.dart';
import 'package:frequencia_ufmg/data/failure_reason.dart';
import 'package:frequencia_ufmg/data/material_batch_report.dart';

void main() {
  test('the material namespace is stable, short and not the user id', () {
    final namespace = materialNamespace('user-1');
    expect(namespace, hasLength(24));
    expect(namespace, matches(RegExp(r'^[0-9a-f]{24}$')));
    expect(materialNamespace('user-1'), namespace);
    expect(materialNamespace('user-2'), isNot(namespace));
  });

  test('a batch names what to do first, like the Avisos card', () {
    expect(dominantFailureReason(const []), isNull);
    expect(
      dominantFailureReason(const [
        FailureReason.network,
        FailureReason.authentication,
      ]),
      FailureReason.authentication,
    );
    expect(
      dominantFailureReason(const [FailureReason.other, FailureReason.network]),
      FailureReason.network,
    );
    expect(
      dominantFailureReason(const [FailureReason.absent, FailureReason.absent]),
      FailureReason.absent,
    );
    expect(
      dominantFailureReason(const [FailureReason.absent, FailureReason.other]),
      FailureReason.other,
    );
  });
}
