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

abstract interface class ClinicRepository {
  Stream<AppUser?> watchCurrentUser();
  AppUser? get currentUser;
  Future<void> signIn(String email, String password);
  Future<void> sendPasswordReset(String email);
  Future<void> linkGuestAccount(String email, String password);
  Future<void> signOut();
  Future<void> signInAsDemoGuest();
  Future<void> startGuestSession(String clinicId);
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
}

class DemoClinicRepository implements ClinicRepository {
  final List<Appointment> _appointments = [];
  final Map<String, Appointment> _byRequestId = {};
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
  Future<void> signOut() async {
    _user = null;
    _appointments.clear();
    _userChanges.add(null);
  }

  @override
  Future<List<Doctor>> getDoctors() async => DemoData.doctors;

  @override
  Future<List<MedicalService>> getServices() async => DemoData.services;

  @override
  Future<List<Appointment>> getAppointments({String? patientId}) async =>
      List.unmodifiable(_appointments);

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
