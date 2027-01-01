import 'package:clinicflow/core/providers.dart';
import 'package:clinicflow/data/models/models.dart';
import 'package:clinicflow/data/repositories/clinic_repository.dart';
import 'package:clinicflow/features/appointments/appointments_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('a patient can cancel an upcoming visit', (tester) async {
    final repository = DemoClinicRepository();
    await repository.signInAsDemoGuest();

    await tester.pumpWidget(ProviderScope(
      overrides: [clinicRepositoryProvider.overrideWithValue(repository)],
      child: const MaterialApp(home: AppointmentsPage()),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Cancel').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel appointment'));
    await tester.pumpAndSettle();

    expect(find.text('Appointment cancelled.'), findsOneWidget);
    final visits = await repository.getAppointments();
    expect(visits.any((a) => a.status == AppointmentStatus.cancelled), isTrue);
  });
}
