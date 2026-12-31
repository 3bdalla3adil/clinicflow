import 'package:clinicflow/data/models/models.dart';
import 'package:clinicflow/data/repositories/clinic_repository.dart';
import 'package:clinicflow/data/repositories/demo_data.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late DemoClinicRepository repository;

  setUp(() async {
    repository = DemoClinicRepository();
    await repository.signInAsDemoGuest();
  });

  test('visitors start as a patient and see only their own visits', () async {
    expect(repository.currentUser?.role, UserRole.patient);
    final visits = await repository.getAppointments();
    expect(visits, isNotEmpty);
    expect(visits.every((a) => a.patientName == DemoData.user.name), isTrue);
  });

  test('the doctor sees only their visits, including one to start', () async {
    repository.switchRole(UserRole.doctor);
    final visits = await repository.getAppointments();
    expect(visits.every((a) => a.doctor.id == 'DOC-001'), isTrue);
    expect(visits.any((a) => a.status == AppointmentStatus.checkedIn), isTrue);
  });

  test('status changes follow the server transitions', () async {
    repository.switchRole(UserRole.reception);
    await repository.updateAppointmentStatus(
      'DEMO-APT-002',
      AppointmentStatus.checkedIn,
    );
    await expectLater(
      repository.updateAppointmentStatus(
        'DEMO-APT-002',
        AppointmentStatus.completed,
      ),
      throwsA(isA<ClinicActionException>()),
    );
  });
}
