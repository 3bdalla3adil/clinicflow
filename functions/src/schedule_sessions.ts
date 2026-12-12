import { onCall, HttpsError } from 'firebase-functions/v2/https';
import { getFirestore, FieldValue } from 'firebase-admin/firestore';
import { getApps, initializeApp } from 'firebase-admin/app';

if (!getApps().length) initializeApp();

const db = getFirestore();
type Role = 'ADMIN' | 'RECEPTION' | 'DOCTOR' | 'ACCOUNTANT' | 'PATIENT';

async function actorFor(uid: string, requestedClinicId?: string): Promise<{ role: Role; clinicId: string }> {
  const snap = await db.collection('users').doc(uid).get();
  if (!snap.exists) throw new HttpsError('failed-precondition', 'ClinicFlow profile is not provisioned.');
  const data = snap.data()!;
  const role = String(data.roleId ?? data.role ?? 'PATIENT').toUpperCase() as Role;
  const primaryClinicId = String(data.clinicId ?? '');
  if (!primaryClinicId) throw new HttpsError('failed-precondition', 'Account is not assigned to a clinic.');
  if (requestedClinicId && requestedClinicId !== primaryClinicId) {
    const membership = await db.collection('clinic_memberships').doc(uid + '_' + requestedClinicId).get();
    if (!membership.exists || membership.data()?.active !== true ||
        String(membership.data()?.role ?? '').toUpperCase() !== role) {
      throw new HttpsError('permission-denied', 'You are not an active member of this clinic.');
    }
    return { role, clinicId: requestedClinicId };
  }
  return { role, clinicId: primaryClinicId };
}
function requiredText(value: unknown, field: string): string {
  if (typeof value !== 'string' || !value.trim()) throw new HttpsError('invalid-argument', field + ' is required.');
  return value.trim();
}
function assertTimezone(value: string): void {
  try { new Intl.DateTimeFormat('en', { timeZone: value }).format(); }
  catch { throw new HttpsError('invalid-argument', 'A valid IANA clinic timezone is required.'); }
}
function clinicLocalParts(date: Date, timezone: string): { date: string; time: string } {
  const parts = new Intl.DateTimeFormat('en-GB', {
    timeZone: timezone, year: 'numeric', month: '2-digit', day: '2-digit',
    hour: '2-digit', minute: '2-digit', hourCycle: 'h23',
  }).formatToParts(date);
  const value = (type: string) => parts.find((part) => part.type === type)?.value ?? '';
  return {
    date: value('year') + '-' + value('month') + '-' + value('day'),
    time: value('hour') + ':' + value('minute'),
  };
}
function parseInstant(value: string, field: string): Date {
  if (!/(Z|[+-](0\d|1\d|2[0-3]):[0-5]\d)$/.test(value)) {
    throw new HttpsError('invalid-argument', field + ' must include an explicit timezone offset.');
  }
  const date = new Date(value);
  if (!Number.isFinite(date.getTime())) throw new HttpsError('invalid-argument', field + ' is invalid.');
  return date;
}
const ACTIVE = ['submitted', 'confirmed', 'published', 'delayed', 'checked_in'];
const TRANSITIONS: Record<string, string[]> = {
  submitted: ['confirmed', 'rejected', 'cancelled'],
  confirmed: ['published', 'rejected', 'cancelled'],
  published: ['delayed', 'cancelled', 'rescheduled', 'checked_in'],
  delayed: ['published', 'cancelled', 'rescheduled', 'checked_in'],
  checked_in: ['completed', 'absent'],
  completed: [], rejected: [], cancelled: [], rescheduled: [], absent: [],
};

/** Admin creates a clinic-scoped relationship; doctor records remain clinic-local catalog entries. */
export const saveDoctorClinicAssignment = onCall(async (request) => {
  if (!request.auth) throw new HttpsError('unauthenticated', 'Sign-in is required.');
  const actor = await actorFor(request.auth.uid);
  if (actor.role !== 'ADMIN') throw new HttpsError('permission-denied', 'Only clinic admins can manage doctor assignments.');
  const clinicId = requiredText(request.data?.clinicId, 'clinicId');
  const doctorId = requiredText(request.data?.doctorId, 'doctorId');
  if (clinicId !== actor.clinicId) throw new HttpsError('permission-denied', 'Clinic scope mismatch.');
  const assignmentId = String(request.data?.assignmentId ?? '').trim();
  const clinic = db.collection('clinics').doc(clinicId);
  const doctorRef = clinic.collection('doctors').doc(doctorId);
  const assignmentRef = assignmentId ? clinic.collection('doctor_assignments').doc(assignmentId) : clinic.collection('doctor_assignments').doc();
  await db.runTransaction(async (tx) => {
    const [doctor, existing] = await Promise.all([tx.get(doctorRef), tx.get(assignmentRef)]);
    if (!doctor.exists || doctor.data()?.active === false) throw new HttpsError('failed-precondition', 'An active clinic doctor is required.');
    const doctorData = doctor.data()!;
    const userId = String(doctorData.userId ?? doctorData.uid ?? doctorData.authUid ?? doctorData.userUid ?? '');
    if (!userId) throw new HttpsError('failed-precondition', 'Link the doctor catalog record to a provisioned doctor account before assigning schedules.');
    const linkedUser = await tx.get(db.collection('users').doc(userId));
    if (!linkedUser.exists || String(linkedUser.data()?.roleId ?? linkedUser.data()?.role ?? '').toUpperCase() !== 'DOCTOR') {
      throw new HttpsError('failed-precondition', 'The linked account must have the DOCTOR role.');
    }
    tx.update(doctorRef, { sessionManaged: true, updatedAt: FieldValue.serverTimestamp() });
    tx.set(db.collection('clinic_memberships').doc(userId + '_' + clinicId), {
      uid: userId, clinicId, role: 'DOCTOR', active: true,
      source: 'doctor_clinic_assignment', assignmentId: assignmentRef.id,
      updatedAt: FieldValue.serverTimestamp(),
    }, { merge: true });
    tx.set(assignmentRef, {
      clinicId, doctorId, providerKey: userId, userId,
      status: request.data?.active === false ? 'inactive' : 'active',
      serviceIds: Array.isArray(request.data?.serviceIds) ? request.data.serviceIds.filter((v: unknown) => typeof v === 'string').slice(0, 50) : [],
      effectiveFrom: request.data?.effectiveFrom ?? null,
      effectiveTo: request.data?.effectiveTo ?? null,
      updatedAt: FieldValue.serverTimestamp(),
      ...(existing.exists ? {} : { createdAt: FieldValue.serverTimestamp(), createdBy: request.auth!.uid }),
    }, { merge: true });
    tx.set(clinic.collection('audit_logs').doc(), {
      clinicId, entityType: 'doctor_clinic_assignment', entityId: assignmentRef.id,
      action: existing.exists ? 'updated' : 'created', actorId: request.auth!.uid,
      timestamp: FieldValue.serverTimestamp(),
    });
  });
  return { assignmentId: assignmentRef.id };
});

/** Doctor proposes a dated session. It is not bookable until clinic admin confirms and publishes it. */
export const submitDoctorScheduleSession = onCall(async (request) => {
  if (!request.auth) throw new HttpsError('unauthenticated', 'Sign-in is required.');
  const clinicId = requiredText(request.data?.clinicId, 'clinicId');
  const actor = await actorFor(request.auth.uid, clinicId);
  if (!['ADMIN', 'DOCTOR'].includes(actor.role)) throw new HttpsError('permission-denied', 'Only doctors and clinic admins can submit sessions.');
  const assignmentId = requiredText(request.data?.assignmentId, 'assignmentId');
  const timezone = requiredText(request.data?.timezone, 'timezone');
  const startAtText = requiredText(request.data?.startAt, 'startAt');
  const endAtText = requiredText(request.data?.endAt, 'endAt');
  const startAt = parseInstant(startAtText, 'startAt');
  const endAt = parseInstant(endAtText, 'endAt');
  assertTimezone(timezone);
  const localStart = clinicLocalParts(startAt, timezone);
  const localEnd = clinicLocalParts(endAt, timezone);
  if (localStart.date !== localEnd.date || localEnd.time <= localStart.time) {
    throw new HttpsError('invalid-argument', 'A clinic session must start and end on the same local clinic date.');
  }
  const duration = endAt.getTime() - startAt.getTime();
  if (clinicId !== actor.clinicId) throw new HttpsError('permission-denied', 'Clinic scope mismatch.');
  if (duration < 15 * 60_000 || duration > 12 * 60 * 60_000 || startAt <= new Date()) {
    throw new HttpsError('invalid-argument', 'Session must be in the future and between 15 minutes and 12 hours.');
  }
  const clinic = db.collection('clinics').doc(clinicId);
  const assignmentRef = clinic.collection('doctor_assignments').doc(assignmentId);
  const sessionRef = clinic.collection('schedule_sessions').doc();
  const globalRef = db.collection('doctor_schedule_sessions').doc(sessionRef.id);
  const roomId = String(request.data?.roomId ?? '').trim();
  await db.runTransaction(async (tx) => {
    const assignmentSnap = await tx.get(assignmentRef);
    if (!assignmentSnap.exists || assignmentSnap.data()?.status !== 'active') {
      throw new HttpsError('failed-precondition', 'An active doctor-clinic assignment is required.');
    }
    const assignment = assignmentSnap.data()!;
    if (actor.role === 'DOCTOR' && String(assignment.userId ?? '') !== request.auth!.uid) {
      throw new HttpsError('permission-denied', 'Doctors can only submit sessions for their own assignments.');
    }
    const providerKey = String(assignment.providerKey ?? assignment.userId ?? '');
    const [providerSessions, roomSessions] = await Promise.all([
      tx.get(db.collection('doctor_schedule_sessions').where('providerKey', '==', providerKey)),
      roomId ? tx.get(clinic.collection('schedule_sessions').where('roomId', '==', roomId)) : Promise.resolve(null),
    ]);
    for (const doc of providerSessions.docs) {
      const item = doc.data();
      if (!ACTIVE.includes(String(item.status))) continue;
      const existingStart = (item.startAt as FirebaseFirestore.Timestamp).toMillis();
      const existingEnd = (item.endAt as FirebaseFirestore.Timestamp).toMillis();
      const bufferMinutes = Math.max(0, Math.min(240, Number(item.travelBufferMinutes ?? 0)));
      if (startAt.getTime() < existingEnd + bufferMinutes * 60_000 &&
          existingStart < endAt.getTime() + bufferMinutes * 60_000) {
        throw new HttpsError('already-exists', 'This doctor has an overlapping or travel-buffer-conflicting clinic session.');
      }
    }
    if (roomSessions) for (const doc of roomSessions.docs) {
      const item = doc.data();
      if (!ACTIVE.includes(String(item.status))) continue;
      const existingStart = (item.startAt as FirebaseFirestore.Timestamp).toMillis();
      const existingEnd = (item.endAt as FirebaseFirestore.Timestamp).toMillis();
      if (startAt.getTime() < existingEnd && existingStart < endAt.getTime()) {
        throw new HttpsError('already-exists', 'This room is already assigned to an overlapping session.');
      }
    }
    const payload = {
      sessionId: sessionRef.id, clinicId, assignmentId, doctorId: String(assignment.doctorId),
      providerKey, userId: String(assignment.userId), roomId: roomId || null,
      timezone, startAt, endAt, localDate: localStart.date,
      startTime: localStart.time, endTime: localEnd.time,
      status: 'submitted', version: 1,
      serviceIds: Array.isArray(request.data?.serviceIds) ? request.data.serviceIds.filter((v: unknown) => typeof v === 'string').slice(0, 50) : [],
      travelBufferMinutes: Math.max(0, Math.min(240, Number(request.data?.travelBufferMinutes ?? 0))),
      capacity: Math.max(1, Math.min(100, Number.isInteger(request.data?.capacity) ? request.data.capacity : 1)),
      createdBy: request.auth!.uid, createdAt: FieldValue.serverTimestamp(), updatedAt: FieldValue.serverTimestamp(),
    };
    tx.create(sessionRef, payload);
    tx.create(globalRef, payload);
    tx.set(clinic.collection('audit_logs').doc(), {
      clinicId, entityType: 'schedule_session', entityId: sessionRef.id,
      action: 'submitted', actorId: request.auth!.uid, timestamp: FieldValue.serverTimestamp(),
    });
  });
  return { sessionId: sessionRef.id, status: 'submitted' };
});

/** Clinic admin approves/publishes sessions; only published sessions can drive patient availability. */
export const transitionDoctorScheduleSession = onCall(async (request) => {
  if (!request.auth) throw new HttpsError('unauthenticated', 'Sign-in is required.');
  const clinicId = requiredText(request.data?.clinicId, 'clinicId');
  const actor = await actorFor(request.auth.uid, clinicId);
  const sessionId = requiredText(request.data?.sessionId, 'sessionId');
  const nextStatus = requiredText(request.data?.status, 'status');
  const attendanceAction = ['checked_in', 'completed'].includes(nextStatus);
  if (actor.role !== 'ADMIN' &&
      !(attendanceAction && ['DOCTOR', 'RECEPTION'].includes(actor.role))) {
    throw new HttpsError('permission-denied', 'Only clinic admins manage approvals; assigned doctors or reception record attendance.');
  }
  const reason = String(request.data?.reason ?? '').trim().slice(0, 500);
  if (clinicId !== actor.clinicId) throw new HttpsError('permission-denied', 'Clinic scope mismatch.');
  if (!Object.hasOwn(TRANSITIONS, nextStatus)) throw new HttpsError('invalid-argument', 'Unknown session state.');
  const clinic = db.collection('clinics').doc(clinicId);
  const sessionRef = clinic.collection('schedule_sessions').doc(sessionId);
  const globalRef = db.collection('doctor_schedule_sessions').doc(sessionId);
  await db.runTransaction(async (tx) => {
    const sessionSnap = await tx.get(sessionRef);
    if (!sessionSnap.exists) throw new HttpsError('not-found', 'Schedule session not found.');
    const session = sessionSnap.data()!;
    const current = String(session.status);
    if (!TRANSITIONS[current]?.includes(nextStatus)) {
      throw new HttpsError('failed-precondition', 'Invalid schedule transition: ' + current + ' to ' + nextStatus + '.');
    }
    if (nextStatus === 'published' && current !== 'confirmed') {
      throw new HttpsError('failed-precondition', 'Only a clinic-confirmed session can be published.');
    }
    const doctorId = String(session.doctorId ?? '');
    const doctorRef = clinic.collection('doctors').doc(doctorId);
    const attendanceRef = clinic.collection('attendance').doc(sessionId);
    const [doctorSnap, sameDoctorSessions, attendanceSnap] = await Promise.all([
      tx.get(doctorRef),
      tx.get(clinic.collection('schedule_sessions').where('doctorId', '==', doctorId)),
      tx.get(attendanceRef),
    ]);
    if (!doctorSnap.exists) throw new HttpsError('failed-precondition', 'The assigned doctor record no longer exists.');
    if (actor.role === 'DOCTOR' && String(session.userId ?? '') !== request.auth!.uid) {
      throw new HttpsError('permission-denied', 'Doctors can only record attendance for their own sessions.');
    }
    if (actor.role === 'RECEPTION' && !attendanceAction) {
      throw new HttpsError('permission-denied', 'Reception cannot approve, reject or publish doctor sessions.');
    }
    const localDate = String(session.localDate ?? '');
    const publishedWindows = sameDoctorSessions.docs
      .filter((doc) => String(doc.data().localDate ?? '') === localDate)
      .flatMap((doc) => {
        const itemStatus = doc.id === sessionId ? nextStatus : String(doc.data().status ?? '');
        if (!['published', 'checked_in'].includes(itemStatus)) return [];
        return [{ startTime: String(doc.data().startTime ?? ''), endTime: String(doc.data().endTime ?? '') }];
      })
      .filter((window) => window.startTime && window.endTime)
      .sort((a, b) => a.startTime.localeCompare(b.startTime));
    const patch = {
      status: nextStatus, version: Number(session.version ?? 1) + 1,
      reason: reason || null, updatedBy: request.auth!.uid, updatedAt: FieldValue.serverTimestamp(),
      ...(nextStatus === 'confirmed' ? { confirmedBy: request.auth!.uid, confirmedAt: FieldValue.serverTimestamp() } : {}),
      ...(nextStatus === 'published' ? { publishedBy: request.auth!.uid, publishedAt: FieldValue.serverTimestamp() } : {}),
    };
    // The existing availability callable reads this override. A session-managed doctor has no
    // bookable weekly fallback: only published (or checked-in) sessions create slots.
    tx.update(doctorRef, {
      [`scheduleOverrides.${localDate}`]: publishedWindows,
      updatedAt: FieldValue.serverTimestamp(),
    });
    tx.update(sessionRef, patch);
    tx.set(globalRef, patch, { merge: true });
    if (nextStatus === 'checked_in') {
      tx.set(attendanceRef, {
        clinicId, sessionId, doctorId, userId: String(session.userId ?? ''),
        status: 'checked_in', checkedInAt: FieldValue.serverTimestamp(),
        checkedInBy: request.auth!.uid, updatedAt: FieldValue.serverTimestamp(),
        ...(attendanceSnap.exists ? {} : { createdAt: FieldValue.serverTimestamp() }),
      }, { merge: true });
    } else if (nextStatus === 'completed') {
      tx.set(attendanceRef, {
        clinicId, sessionId, doctorId, userId: String(session.userId ?? ''),
        status: 'completed', checkedOutAt: FieldValue.serverTimestamp(),
        checkedOutBy: request.auth!.uid, updatedAt: FieldValue.serverTimestamp(),
        ...(attendanceSnap.exists ? {} : { createdAt: FieldValue.serverTimestamp() }),
      }, { merge: true });
    }
    tx.set(clinic.collection('audit_logs').doc(), {
      clinicId, entityType: 'schedule_session', entityId: sessionId,
      action: 'status:' + current + '->' + nextStatus, actorId: request.auth!.uid,
      reason: reason || null, timestamp: FieldValue.serverTimestamp(),
    });
  });
  return { ok: true, status: nextStatus };
});
