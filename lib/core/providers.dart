import 'package:firebase_core/firebase_core.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/models/models.dart';
import '../data/repositories/clinic_repository.dart';

/// Global UI/demo switch. Demo mode never instantiates the Firebase repository.
final demoModeProvider = StateProvider<bool>((ref) => false);

final firebaseAvailableProvider = Provider<bool>((_) => Firebase.apps.isNotEmpty);

final clinicRepositoryProvider = Provider<ClinicRepository>((ref) {
  if (ref.watch(demoModeProvider)) {
    return DemoClinicRepository();
  }
  return FirebaseClinicRepository();
});

final currentUserProvider = StreamProvider<AppUser?>(
  (ref) => ref.watch(clinicRepositoryProvider).watchCurrentUser(),
);

/// Rebuilds the watching provider when the account, role or clinic changes, so
/// one user's data is never shown to the next.
bool _watchSession(Ref ref) =>
    ref.watch(currentUserProvider.select((value) {
      final user = value.valueOrNull;
      return user == null ? null : (user.id, user.role, user.clinicId);
    })) !=
    null;

final doctorsProvider = FutureProvider<List<Doctor>>((ref) async {
  final repository = ref.watch(clinicRepositoryProvider);
  if (!_watchSession(ref)) return const [];
  return repository.getDoctors();
});

final servicesProvider = FutureProvider<List<MedicalService>>((ref) async {
  final repository = ref.watch(clinicRepositoryProvider);
  if (!_watchSession(ref)) return const [];
  return repository.getServices();
});

final appointmentsProvider = FutureProvider<List<Appointment>>((ref) async {
  final repository = ref.watch(clinicRepositoryProvider);
  if (!_watchSession(ref)) return const [];
  final user = repository.currentUser;
  return repository.getAppointments(
    patientId: user?.role == UserRole.patient ? user?.id : null,
  );
});
