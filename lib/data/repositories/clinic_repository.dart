import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:cloud_functions/cloud_functions.dart';

import '../models/models.dart';
import 'demo_data.dart';

/// The requested time is already taken; the user needs to pick another one.
class SlotConflictException implements Exception {
  const SlotConflictException();
}

/// The server's answer never arrived, so the booking may or may not exist.
/// Retrying with the same request ID is safe.
class BookingUnconfirmedException implements Exception {
  const BookingUnconfirmedException();
}

/// The server refused the booking; [message] is safe to show to the user.
class BookingRejectedException implements Exception {
  const BookingRejectedException(this.message);
  final String message;
}

/// Mirrors `isAssignedDoctor` in the security rules and Cloud Functions.
bool isLinkedDoctorRecord(
  String doctorId,
  Map<String, dynamic> data,
  String uid,
) =>
    doctorId == uid ||
    const ['userId', 'uid', 'authUid', 'userUid']
        .any((field) => data[field] == uid);

/// A staff action was refused; [message] is safe to show to the user.
class ClinicActionException implements Exception {
  const ClinicActionException(this.message);
  final String message;
}

abstract interface class ClinicRepository {
  Stream<AppUser?> watchCurrentUser();
  AppUser? get currentUser;
  Future<void> signIn(String email, String password);
  Future<void> sendPasswordReset(String email);
  Future<void> linkGuestAccount(String email, String password);
  Future<void> signOut();
  Future<void> signInAsDemoGuest();
  Future<void> startGuestSession(String clinicId);
  Future<void> registerPatient({
    required String clinicId,
    required String name,
    required String phone,
    required String email,
    required String password,
  });
  Future<List<Doctor>> getDoctors();
  Future<List<MedicalService>> getServices();
  Future<List<Appointment>> getAppointments({String? patientId});
  Future<Appointment> createAppointment({
    required Doctor doctor,
    required MedicalService service,
    required DateTime date,
    required String startTime,
    required String requestId,
  });
  Future<void> cancelAppointment(String appointmentId);
  Future<void> rescheduleAppointment(
    String appointmentId, {
    required DateTime date,
    required String startTime,
  });
  Future<void> updateAppointmentStatus(
    String appointmentId,
    AppointmentStatus status,
  );
  Future<void> saveConsultation({
    required String appointmentId,
    required String notes,
    required String diagnosis,
  });
  Future<void> recordPayment({
    required String appointmentId,
    required String paymentId,
    required double amount,
    required String method,
  });
  Future<void> addDoctor({
    required String name,
    required String specialty,
    required int durationMinutes,
  });
  Future<void> addService({required String name, required double price});
}

class FirebaseClinicRepository implements ClinicRepository {
  FirebaseClinicRepository({FirebaseAuth? auth, FirebaseFirestore? firestore})
      : _auth = auth ?? FirebaseAuth.instance,
        _firestore = firestore ?? FirebaseFirestore.instance;

  final FirebaseAuth _auth;
  final FirebaseFirestore _firestore;

  AppUser? _currentUser;
  String? _clinicId;

  CollectionReference<Map<String, dynamic>> _collection(String name) {
    final id = _clinicId;
    if (id == null || id.isEmpty) {
      throw StateError('No clinic is assigned to this account.');
    }
    return _firestore.collection('clinics').doc(id).collection(name);
  }

  @override
  AppUser? get currentUser => _currentUser;

  @override
  Stream<AppUser?> watchCurrentUser() async* {
    await for (final u in _auth.authStateChanges()) {
      if (u == null) {
        _currentUser = null;
        _clinicId = null;
        yield null;
        continue;
      }

      final doc = await _firestore.collection('users').doc(u.uid).get();
      if (!doc.exists) {
        if (u.isAnonymous) {
          yield null;
          continue;
        }
        await _auth.signOut();
        throw StateError('Account is not provisioned in ClinicFlow.');
      }

      final data = doc.data();
      if (data == null) {
        await _auth.signOut();
        throw StateError('User document has no data.');
      }

      final user = AppUser.fromMap(
        u.uid,
        data,
        fallbackEmail: u.email ?? '',
      );
      _currentUser = user;
      _clinicId = user.clinicId;
      yield user;
    }
  }

  @override
  Future<void> signIn(String email, String password) async {
    final credential = await _auth.signInWithEmailAndPassword(
      email: email.trim(),
      password: password,
    );

    final u = credential.user;
    if (u == null) {
      throw StateError('Authentication returned no user.');
    }

    final doc = await _firestore.collection('users').doc(u.uid).get();
    if (!doc.exists) {
      await _auth.signOut();
      throw StateError('Account is not provisioned in ClinicFlow.');
    }

    final data = doc.data();
    if (data == null) {
      await _auth.signOut();
      throw StateError('User document has no data.');
    }

    final user = AppUser.fromMap(
      u.uid,
      data,
      fallbackEmail: u.email ?? '',
    );
    _currentUser = user;
    _clinicId = user.clinicId;
  }

  @override
  Future<void> sendPasswordReset(String email) async {
    final normalized = email.trim().toLowerCase();
    if (normalized.isEmpty ||
        !RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$').hasMatch(normalized)) {
      throw ArgumentError('Enter a valid email address.');
    }
    await _auth.sendPasswordResetEmail(email: normalized);
  }

  @override
  Future<void> linkGuestAccount(String email, String password) async {
    final normalized = email.trim().toLowerCase();
    if (normalized.isEmpty ||
        !RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$').hasMatch(normalized)) {
      throw ArgumentError('Enter a valid email address.');
    }
    if (password.length < 8) {
      throw ArgumentError('Password must be at least 8 characters.');
    }

    var user = _auth.currentUser;
    if (user == null) {
      throw StateError('Your guest session has expired. Sign in again.');
    }

    final hasPasswordProvider =
        user.providerData.any((provider) => provider.providerId == 'password');
    if (user.isAnonymous) {
      final credential = EmailAuthProvider.credential(
        email: normalized,
        password: password,
      );
      final linked = await user.linkWithCredential(credential);
      user = linked.user;
      if (user == null) {
        throw StateError('Firebase did not return the linked account.');
      }
    } else if (!hasPasswordProvider ||
        (user.email ?? '').trim().toLowerCase() != normalized) {
      throw StateError(
        'This session is already linked to a different sign-in method or email.',
      );
    }

    // Finalization is intentionally safe to retry. If the Auth link succeeds
    // but the callable request fails, a second attempt resumes from this point
    // rather than trying to link the credential a second time.
    await user.getIdToken(true);
    await FirebaseFunctions.instance
        .httpsCallable('finalizeGuestAccountLink')
        .call();

    final profile = await _firestore.collection('users').doc(user.uid).get();
    final data = profile.data();
    if (!profile.exists || data == null) {
      throw StateError('The linked account profile could not be loaded.');
    }
    _currentUser = AppUser.fromMap(
      user.uid,
      data,
      fallbackEmail: user.email ?? normalized,
    );
    _clinicId = _currentUser!.clinicId;
  }

  @override
  Future<void> signOut() async {
    await _auth.signOut();
    _currentUser = null;
    _clinicId = null;
  }

  @override
  Future<void> signInAsDemoGuest() async {
    throw UnsupportedError('Demo guest sign-in is only available in demo mode.');
  }

  @override
  Future<void> startGuestSession(String clinicId) async {
    // Do not sign out if a later step fails. This may be a returning guest, and
    // an anonymous account cannot be recovered once signed out. Retrying reuses it.
    final credential = await _auth.signInAnonymously();
    await FirebaseFunctions.instance.httpsCallable('startGuestProfile').call({
      'clinicId': clinicId,
    });
    final user = credential.user;
    if (user == null) throw StateError('Guest authentication failed.');
    final doc = await _firestore.collection('users').doc(user.uid).get();
    final data = doc.data();
    if (!doc.exists || data == null) {
      throw StateError('Guest profile could not be initialized.');
    }
    _currentUser = AppUser.fromMap(user.uid, data, fallbackEmail: '');
    _clinicId = clinicId;
  }

  /// A new patient is a guest session that is immediately given a name and a
  /// password, so registration uses the same server checks and can be retried.
  @override
  Future<void> registerPatient({
    required String clinicId,
    required String name,
    required String phone,
    required String email,
    required String password,
  }) async {
    final address = email.trim().toLowerCase();
    final current = _auth.currentUser;
    // An earlier attempt may have linked the password and then lost the reply.
    final alreadyLinked = current != null &&
        !current.isAnonymous &&
        current.email?.toLowerCase() == address;
    if (!alreadyLinked) {
      await startGuestSession(clinicId);
      await FirebaseFunctions.instance
          .httpsCallable('updateGuestProfile')
          .call({'name': name.trim(), 'phone': phone.trim(), 'email': address});
    }
    await linkGuestAccount(address, password);
  }

  @override
  Future<List<Doctor>> getDoctors() async {
    final snapshot = await _collection('doctors').get();
    return snapshot.docs
        .map((d) => Doctor.fromMap(d.id, d.data()))
        .toList();
  }

  @override
  Future<List<MedicalService>> getServices() async {
    final snapshot = await _collection('services').get();
    return snapshot.docs
        .map((d) => MedicalService.fromMap(d.id, d.data()))
        .toList();
  }

  @override
  Future<List<Appointment>> getAppointments({String? patientId}) async {
    final current = _currentUser;
    if (current?.role == UserRole.doctor) {
      return _getAssignedAppointments(current!.id);
    }
    Query<Map<String, dynamic>> q = _collection('appointments');
    if (patientId != null) {
      q = q.where('patientId', isEqualTo: patientId);
    }
    final snapshot = await q.orderBy('date').get();
    return snapshot.docs.map(Appointment.fromDocument).toList();
  }

  /// Security rules are not filters: a doctor's query is rejected unless it can
  /// only return that doctor's appointments, so ask for each linked record.
  Future<List<Appointment>> _getAssignedAppointments(String uid) async {
    final doctors = await _collection('doctors').get();
    final ids = <String>{
      uid,
      for (final doc in doctors.docs)
        if (isLinkedDoctorRecord(doc.id, doc.data(), uid)) doc.id,
    };
    final snapshots = await Future.wait(ids.map(
      (id) => _collection('appointments').where('doctorId', isEqualTo: id).get(),
    ));
    // Sorted here so that no new composite index is needed.
    return [
      for (final snapshot in snapshots)
        ...snapshot.docs.map(Appointment.fromDocument),
    ]..sort((a, b) {
        final byDate = a.date.compareTo(b.date);
        return byDate != 0 ? byDate : a.startTime.compareTo(b.startTime);
      });
  }

  @override
  Future<Appointment> createAppointment({
    required Doctor doctor,
    required MedicalService service,
    required DateTime date,
    required String startTime,
    required String requestId,
  }) async {
    final u = _currentUser;
    if (u == null) {
      throw StateError('Sign in required.');
    }

    final timeParts = startTime.split(':');
    if (timeParts.length != 2) {
      throw ArgumentError.value(startTime, 'startTime', 'Expected HH:mm.');
    }
    final startMinutes = int.parse(timeParts[0]) * 60 + int.parse(timeParts[1]);
    final endMinutes = startMinutes + doctor.durationMinutes;
    if (endMinutes >= 24 * 60) {
      throw ArgumentError('Appointment duration must finish before midnight.');
    }
    String formatMinutes(int value) =>
        '${(value ~/ 60).toString().padLeft(2, '0')}:'
        '${(value % 60).toString().padLeft(2, '0')}';

    final datePart = '${date.year.toString().padLeft(4, '0')}-'
        '${date.month.toString().padLeft(2, '0')}-'
        '${date.day.toString().padLeft(2, '0')}';
    final HttpsCallableResult<Map<String, dynamic>> result;
    try {
      result = await FirebaseFunctions.instance
          .httpsCallable(
            'createAppointment',
            options: HttpsCallableOptions(timeout: const Duration(seconds: 20)),
          )
          .call<Map<String, dynamic>>({
        'clinicId': u.clinicId,
        'patientId': u.id,
        'doctorId': doctor.id,
        'serviceId': service.id,
        'appointmentDate': datePart,
        'startTime': startTime,
        'endTime': formatMinutes(endMinutes),
        'requestId': requestId,
      });
    } on FirebaseFunctionsException catch (e) {
      switch (e.code) {
        case 'already-exists':
          throw const SlotConflictException();
        case 'invalid-argument' ||
              'failed-precondition' ||
              'permission-denied' ||
              'not-found' ||
              'unauthenticated':
          throw BookingRejectedException(e.message ?? 'The booking was refused.');
        default:
          throw const BookingUnconfirmedException();
      }
    }
    final id = result.data['appointmentId'] as String?;
    if (id == null || id.isEmpty) {
      throw StateError('The booking service did not return an appointment ID.');
    }

    final dateCompact = datePart.replaceAll('-', '');
    return Appointment(
      id: id,
      number: 'APT-$dateCompact-${id.substring(0, id.length < 6 ? id.length : 6).toUpperCase()}',
      doctor: doctor,
      service: service,
      date: DateTime(date.year, date.month, date.day),
      startTime: startTime,
      status: AppointmentStatus.scheduled,
    );
  }

  /// Both changes are safe to retry: the server treats a repeat as success.
  Future<void> _changeAppointment(String name, Map<String, dynamic> data) async {
    final user = _currentUser;
    if (user == null) throw StateError('Sign in required.');
    try {
      await FirebaseFunctions.instance
          .httpsCallable(
            name,
            options: HttpsCallableOptions(timeout: const Duration(seconds: 20)),
          )
          .call({'clinicId': user.clinicId, ...data});
    } on FirebaseFunctionsException catch (e) {
      switch (e.code) {
        case 'already-exists':
          throw const SlotConflictException();
        case 'invalid-argument' ||
              'failed-precondition' ||
              'permission-denied' ||
              'not-found' ||
              'unauthenticated':
          throw BookingRejectedException(e.message ?? 'The change was refused.');
        default:
          throw const BookingUnconfirmedException();
      }
    }
  }

  @override
  Future<void> cancelAppointment(String appointmentId) =>
      _changeAppointment('cancelAppointment', {'appointmentId': appointmentId});

  @override
  Future<void> rescheduleAppointment(
    String appointmentId, {
    required DateTime date,
    required String startTime,
  }) =>
      _changeAppointment('rescheduleAppointment', {
        'appointmentId': appointmentId,
        'appointmentDate': '${date.year.toString().padLeft(4, '0')}-'
            '${date.month.toString().padLeft(2, '0')}-'
            '${date.day.toString().padLeft(2, '0')}',
        'startTime': startTime,
      });

  Future<void> _staffCall(String name, Map<String, dynamic> data) async {
    final user = _currentUser;
    if (user == null) throw StateError('Sign in required.');
    try {
      await FirebaseFunctions.instance
          .httpsCallable(name)
          .call({'clinicId': user.clinicId, ...data});
    } on FirebaseFunctionsException catch (e) {
      throw ClinicActionException(e.message ?? 'The operation was rejected.');
    }
  }

  @override
  Future<void> updateAppointmentStatus(
    String appointmentId,
    AppointmentStatus status,
  ) =>
      _staffCall('updateAppointmentStatus', {
        'appointmentId': appointmentId,
        'status': status.name,
      });

  @override
  Future<void> saveConsultation({
    required String appointmentId,
    required String notes,
    required String diagnosis,
  }) =>
      _staffCall('saveConsultation', {
        'appointmentId': appointmentId,
        'notes': notes,
        'diagnosis': diagnosis,
      });

  @override
  Future<void> recordPayment({
    required String appointmentId,
    required String paymentId,
    required double amount,
    required String method,
  }) =>
      _staffCall('recordPayment', {
        'appointmentId': appointmentId,
        'paymentId': paymentId,
        'amount': amount,
        'method': method,
      });

  @override
  Future<void> addDoctor({
    required String name,
    required String specialty,
    required int durationMinutes,
  }) =>
      _staffCall('saveDoctor', {
        'name': name,
        'specialty': specialty,
        'durationMinutes': durationMinutes,
      });

  @override
  Future<void> addService({required String name, required double price}) =>
      _staffCall('saveMedicalService', {'name': name, 'price': price});
}

class DemoClinicRepository implements ClinicRepository {
  final List<Appointment> _appointments = [];
  final Map<String, Appointment> _byRequestId = {};
  final List<Doctor> _doctors = [...DemoData.doctors];
  final List<MedicalService> _services = [...DemoData.services];
  final Set<String> _paymentIds = {};

  // Same transitions as the Cloud Function.
  static const _transitions = {
    AppointmentStatus.scheduled: {
      AppointmentStatus.checkedIn,
      AppointmentStatus.cancelled,
      AppointmentStatus.noShow,
    },
    AppointmentStatus.checkedIn: {
      AppointmentStatus.inConsultation,
      AppointmentStatus.cancelled,
    },
    AppointmentStatus.inConsultation: {AppointmentStatus.completed},
  };

  /// Lets a visitor see the app as each role without any account.
  void switchRole(UserRole role) {
    if (_user == null) throw StateError('Enter demo mode first.');
    _user = DemoData.userFor(role);
    _userChanges.add(_user);
  }

  int _indexOf(String appointmentId) {
    final index = _appointments.indexWhere((a) => a.id == appointmentId);
    if (index < 0) throw const ClinicActionException('Appointment not found.');
    return index;
  }

  Appointment _scheduled(String appointmentId) {
    final appointment = _appointments[_indexOf(appointmentId)];
    if (appointment.status != AppointmentStatus.scheduled) {
      throw const BookingRejectedException(
        'Only a scheduled appointment can be changed.',
      );
    }
    return appointment;
  }

  @override
  Future<void> cancelAppointment(String appointmentId) async {
    final current = _appointments[_indexOf(appointmentId)];
    if (current.status == AppointmentStatus.cancelled) return;
    _scheduled(appointmentId);
    await updateAppointmentStatus(appointmentId, AppointmentStatus.cancelled);
  }

  @override
  Future<void> rescheduleAppointment(
    String appointmentId, {
    required DateTime date,
    required String startTime,
  }) async {
    final current = _scheduled(appointmentId);
    int minutes(String time) {
      final parts = time.split(':');
      return int.parse(parts[0]) * 60 + int.parse(parts[1]);
    }

    final start = minutes(startTime);
    final taken = _appointments.any((a) =>
        a.id != appointmentId &&
        a.doctor.id == current.doctor.id &&
        a.status != AppointmentStatus.cancelled &&
        a.date.year == date.year &&
        a.date.month == date.month &&
        a.date.day == date.day &&
        start < minutes(a.startTime) + a.doctor.durationMinutes &&
        minutes(a.startTime) < start + current.doctor.durationMinutes);
    if (taken) throw const SlotConflictException();
    _appointments[_indexOf(appointmentId)] = Appointment(
      id: current.id,
      number: current.number,
      doctor: current.doctor,
      service: current.service,
      date: date,
      startTime: startTime,
      status: current.status,
      patientName: current.patientName,
    );
  }

  @override
  Future<void> updateAppointmentStatus(
    String appointmentId,
    AppointmentStatus status,
  ) async {
    final index = _indexOf(appointmentId);
    final current = _appointments[index];
    if (!(_transitions[current.status]?.contains(status) ?? false)) {
      throw ClinicActionException(
        'Cannot move an appointment from ${statusLabel(current.status)} '
        'to ${statusLabel(status)}.',
      );
    }
    _appointments[index] = Appointment(
      id: current.id,
      number: current.number,
      doctor: current.doctor,
      service: current.service,
      date: current.date,
      startTime: current.startTime,
      status: status,
      patientName: current.patientName,
    );
  }

  @override
  Future<void> saveConsultation({
    required String appointmentId,
    required String notes,
    required String diagnosis,
  }) async {
    final status = _appointments[_indexOf(appointmentId)].status;
    if (status != AppointmentStatus.checkedIn &&
        status != AppointmentStatus.inConsultation) {
      throw const ClinicActionException(
        'The patient must be checked in before a consultation is recorded.',
      );
    }
    // Demo notes are deliberately not kept.
  }

  @override
  Future<void> recordPayment({
    required String appointmentId,
    required String paymentId,
    required double amount,
    required String method,
  }) async {
    _indexOf(appointmentId);
    if (amount <= 0) {
      throw const ClinicActionException('Payment amount must be positive.');
    }
    _paymentIds.add(paymentId);
  }

  @override
  Future<void> addDoctor({
    required String name,
    required String specialty,
    required int durationMinutes,
  }) async {
    _doctors.add(Doctor(
      id: 'DEMO-DOC-${_doctors.length + 1}',
      name: name,
      specialty: specialty,
      durationMinutes: durationMinutes,
    ));
  }

  @override
  Future<void> addService({required String name, required double price}) async {
    _services.add(MedicalService(
      id: 'DEMO-SERVICE-${_services.length + 1}',
      name: name,
      price: price,
    ));
  }
  AppUser? _user;
  final _userChanges = StreamController<AppUser?>.broadcast();

  @override
  AppUser? get currentUser => _user;

  @override
  Stream<AppUser?> watchCurrentUser() => Stream<AppUser?>.multi((controller) {
        controller.add(_user);
        final subscription = _userChanges.stream.listen(controller.add);
        controller.onCancel = subscription.cancel;
      });

  @override
  Future<void> signIn(String email, String password) async {
    throw UnsupportedError(
      'Use Try Demo to enter the isolated demo environment.',
    );
  }

  @override
  Future<void> sendPasswordReset(String email) async {
    throw UnsupportedError('Password recovery is unavailable in offline demo mode.');
  }

  @override
  Future<void> linkGuestAccount(String email, String password) async {
    throw UnsupportedError('Account linking is unavailable in offline demo mode.');
  }

  @override
  Future<void> signInAsDemoGuest() async {
    _user = DemoData.user;
    _byRequestId.clear();
    _paymentIds.clear();
    _doctors
      ..clear()
      ..addAll(DemoData.doctors);
    _services
      ..clear()
      ..addAll(DemoData.services);
    _appointments
      ..clear()
      ..addAll(DemoData.appointments());
    _userChanges.add(_user);
  }

  @override
  Future<void> startGuestSession(String clinicId) async {
    throw UnsupportedError('Choose Try Demo for the offline sample environment.');
  }

  @override
  Future<void> registerPatient({
    required String clinicId,
    required String name,
    required String phone,
    required String email,
    required String password,
  }) async {
    throw UnsupportedError('Registration is unavailable in demo mode.');
  }

  @override
  Future<void> signOut() async {
    _user = null;
    _appointments.clear();
    _userChanges.add(null);
  }

  @override
  Future<List<Doctor>> getDoctors() async => List.of(_doctors);

  @override
  Future<List<MedicalService>> getServices() async => List.of(_services);

  @override
  Future<List<Appointment>> getAppointments({String? patientId}) async {
    final user = _user;
    return List.unmodifiable(_appointments.where((a) => switch (user?.role) {
          UserRole.patient => a.patientName == user!.name,
          UserRole.doctor => a.doctor.id == DemoData.doctors.first.id,
          _ => true,
        }));
  }

  @override
  Future<Appointment> createAppointment({
    required Doctor doctor,
    required MedicalService service,
    required DateTime date,
    required String startTime,
    required String requestId,
  }) async {
    if (_user == null) throw StateError('Enter demo mode first.');
    final previous = _byRequestId[requestId];
    if (previous != null) return previous;

    int minutes(String time) {
      final parts = time.split(':');
      return int.parse(parts[0]) * 60 + int.parse(parts[1]);
    }

    final start = minutes(startTime);
    final taken = _appointments.any((a) =>
        a.doctor.id == doctor.id &&
        a.status != AppointmentStatus.cancelled &&
        a.date.year == date.year &&
        a.date.month == date.month &&
        a.date.day == date.day &&
        start < minutes(a.startTime) + a.doctor.durationMinutes &&
        minutes(a.startTime) < start + doctor.durationMinutes);
    if (taken) throw const SlotConflictException();

    final datePart = date.toIso8601String().substring(0, 10).replaceAll('-', '');
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final appointment = Appointment(
      id: 'DEMO-APT-$timestamp',
      number: 'APT-$datePart-$timestamp',
      doctor: doctor,
      service: service,
      date: date,
      startTime: startTime,
      status: AppointmentStatus.scheduled,
      patientName: _user!.name,
    );
    _appointments.add(appointment);
    _byRequestId[requestId] = appointment;
    return appointment;
  }
}
