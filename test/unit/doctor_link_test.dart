import 'package:clinicflow/data/repositories/clinic_repository.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a doctor record links by its ID or any account field', () {
    expect(isLinkedDoctorRecord('u1', {}, 'u1'), isTrue);
    for (final field in ['userId', 'uid', 'authUid', 'userUid']) {
      expect(isLinkedDoctorRecord('doc', {field: 'u1'}, 'u1'), isTrue);
    }
    expect(isLinkedDoctorRecord('doc', {'userId': 'u2'}, 'u1'), isFalse);
  });
}
