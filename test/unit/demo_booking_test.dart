import 'package:clinicflow/data/repositories/clinic_repository.dart';
import 'package:clinicflow/data/repositories/demo_data.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late DemoClinicRepository repository;
  final date = DateTime(2030, 1, 10);

  Future<void> book(String requestId, {String time = '10:00'}) async {
    await repository.createAppointment(
      doctor: DemoData.doctors.first,
      service: DemoData.services.first,
      date: date,
      startTime: time,
      requestId: requestId,
    );
  }

  setUp(() async {
    repository = DemoClinicRepository();
    await repository.signInAsDemoGuest();
  });

  test('retrying a request does not create a second appointment', () async {
    final before = (await repository.getAppointments()).length;
    await book('a');
    await book('a');
    expect((await repository.getAppointments()).length, before + 1);
  });

  test('an overlapping time raises a slot conflict', () async {
    await book('a');
    await expectLater(
      book('b', time: '10:15'),
      throwsA(isA<SlotConflictException>()),
    );
  });
}
