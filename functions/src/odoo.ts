import { onCall, HttpsError } from 'firebase-functions/v2/https';
import { onSchedule } from 'firebase-functions/v2/scheduler';
import { defineSecret } from 'firebase-functions/params';
import { getFirestore, FieldValue, Timestamp } from 'firebase-admin/firestore';
import { getApps, initializeApp } from 'firebase-admin/app';

if (!getApps().length) initializeApp();

const db = getFirestore();
const ODOO_BASE_URL = defineSecret('ODOO_BASE_URL');
const ODOO_DATABASE = defineSecret('ODOO_DATABASE');
const ODOO_API_KEY = defineSecret('ODOO_API_KEY');

type Role = 'ADMIN' | 'RECEPTION' | 'DOCTOR' | 'ACCOUNTANT' | 'PATIENT';
async function actorFor(uid: string): Promise<{ role: Role; clinicId: string }> {
  const snap = await db.collection('users').doc(uid).get();
  if (!snap.exists) throw new HttpsError('failed-precondition', 'ClinicFlow profile is not provisioned.');
  const data = snap.data()!;
  const role = String(data.roleId ?? data.role ?? 'PATIENT').toUpperCase() as Role;
  const clinicId = String(data.clinicId ?? '');
  if (!clinicId) throw new HttpsError('failed-precondition', 'Account is not assigned to a clinic.');
  return { role, clinicId };
}
function requiredText(value: unknown, field: string): string {
  if (typeof value !== 'string' || !value.trim()) throw new HttpsError('invalid-argument', field + ' is required.');
  return value.trim();
}
function odooConfiguration() {
  const base = ODOO_BASE_URL.value().trim().replace(/\/+$/, '');
  const key = ODOO_API_KEY.value().trim();
  const database = ODOO_DATABASE.value().trim();
  let parsed: URL;
  try { parsed = new URL(base); } catch { throw new HttpsError('failed-precondition', 'ODOO_BASE_URL is not a valid URL.'); }
  if (parsed.protocol !== 'https:' || !key) throw new HttpsError('failed-precondition', 'Odoo must use HTTPS and a configured API key.');
  return { base, key, database };
}
async function odooCall<T>(model: string, method: string, params: Record<string, unknown> = {}): Promise<T> {
  const config = odooConfiguration();
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), 15_000);
  try {
    const response = await fetch(config.base + '/json/2/' + encodeURIComponent(model) + '/' + encodeURIComponent(method), {
      method: 'POST',
      headers: {
        Authorization: 'bearer ' + config.key,
        'Content-Type': 'application/json; charset=utf-8',
        ...(config.database ? { 'X-Odoo-Database': config.database } : {}),
        'User-Agent': 'ClinicFlow/1.0 Odoo19-JSON2',
      },
      body: JSON.stringify(params),
      signal: controller.signal,
    });
    const raw = await response.text();
    let body: unknown = null;
    try { body = raw ? JSON.parse(raw) : null; } catch { body = null; }
    if (!response.ok) {
      const message = body && typeof body === 'object' && 'message' in body
        ? String((body as { message: unknown }).message).slice(0, 300)
        : 'Odoo returned HTTP ' + response.status + '.';
      throw new Error('Odoo API ' + response.status + ': ' + message);
    }
    return body as T;
  } catch (error) {
    if (error instanceof HttpsError) throw error;
    if (error instanceof Error && error.name === 'AbortError') throw new Error('Odoo request timed out.');
    throw error;
  } finally { clearTimeout(timeout); }
}

/** Admin-only connectivity check using Odoo 19 External JSON-2 API. */
export const testOdoo19Connection = onCall({ secrets: [ODOO_BASE_URL, ODOO_DATABASE, ODOO_API_KEY], timeoutSeconds: 30 }, async (request) => {
  if (!request.auth) throw new HttpsError('unauthenticated', 'Sign-in is required.');
  const actor = await actorFor(request.auth.uid);
  if (actor.role !== 'ADMIN') throw new HttpsError('permission-denied', 'Only clinic admins can test the ERP connection.');
  try {
    const context = await odooCall<Record<string, unknown>>('res.users', 'context_get', {});
    return { connected: true, api: 'Odoo 19 JSON-2', language: String(context.lang ?? '') };
  } catch (error) {
    // Do not return server tracebacks, credentials, or raw request details to the client.
    throw new HttpsError('failed-precondition', error instanceof Error ? error.message.slice(0, 300) : 'Odoo connection failed.');
  }
});

/** Queue patient contact synchronization; the scheduled worker performs idempotent Odoo writes. */
export const queueOdooPatientContactSync = onCall(async (request) => {
  if (!request.auth) throw new HttpsError('unauthenticated', 'Sign-in is required.');
  const actor = await actorFor(request.auth.uid);
  if (!['ADMIN', 'RECEPTION'].includes(actor.role)) throw new HttpsError('permission-denied', 'Only clinic admins and reception can synchronize patient contacts.');
  const clinicId = requiredText(request.data?.clinicId, 'clinicId');
  const patientId = requiredText(request.data?.patientId, 'patientId');
  if (clinicId !== actor.clinicId) throw new HttpsError('permission-denied', 'Clinic scope mismatch.');
  const patientSnap = await db.collection('users').doc(patientId).get();
  if (!patientSnap.exists || String(patientSnap.data()?.clinicId ?? '') !== clinicId ||
      String(patientSnap.data()?.roleId ?? patientSnap.data()?.role ?? '').toUpperCase() !== 'PATIENT') {
    throw new HttpsError('not-found', 'Patient was not found in this clinic.');
  }
  const patient = patientSnap.data()!;
  const name = requiredText(patient.name, 'patient name');
  if (name.length > 120) throw new HttpsError('invalid-argument', 'Patient name is too long.');
  const eventId = 'patient_' + clinicId + '_' + patientId;
  const outboxRef = db.collection('odoo_integration_outbox').doc(eventId);
  await db.runTransaction(async (tx) => {
    const existing = await tx.get(outboxRef);
    const attempts = Number(existing.data()?.attempts ?? 0);
    tx.set(outboxRef, {
      eventId, eventType: 'patient.contact.upsert.v1', clinicId, patientId,
      status: 'pending', attempts: 0, requestedBy: request.auth!.uid,
      requestedAt: FieldValue.serverTimestamp(), nextAttemptAt: Timestamp.now(),
      ...(existing.exists ? { previousAttempts: attempts } : {}),
    });
    tx.set(db.collection('clinics').doc(clinicId).collection('audit_logs').doc(), {
      clinicId, entityType: 'odoo_patient_sync', entityId: patientId,
      action: 'queued', actorId: request.auth!.uid, timestamp: FieldValue.serverTimestamp(),
    });
  });
  return { queued: true, eventId };
});

async function syncPatientContact(clinicId: string, patientId: string): Promise<number> {
  const patientSnap = await db.collection('users').doc(patientId).get();
  if (!patientSnap.exists || String(patientSnap.data()?.clinicId ?? '') !== clinicId) {
    throw new Error('Patient no longer exists in the expected clinic.');
  }
  const patient = patientSnap.data()!;
  const externalRef = 'CLINICFLOW:PATIENT:' + patientId;
  const vals: Record<string, unknown> = {
    name: String(patient.name ?? 'ClinicFlow Patient').slice(0, 120),
    ref: externalRef,
    customer_rank: 1,
  };
  const email = String(patient.email ?? '').trim();
  const phone = String(patient.phone ?? '').trim();
  if (email) vals.email = email;
  if (phone) vals.phone = phone;
  const matches = await odooCall<Array<{ id: number }>>('res.partner', 'search_read', {
    domain: [['ref', '=', externalRef]], fields: ['id'], limit: 2,
  });
  if (matches.length > 1) throw new Error('Multiple Odoo contacts share the ClinicFlow external reference; manual reconciliation is required.');
  let partnerId: number;
  if (matches.length === 1) {
    partnerId = matches[0].id;
    await odooCall<boolean>('res.partner', 'write', { ids: [partnerId], vals });
  } else {
    partnerId = await odooCall<number>('res.partner', 'create', { vals });
  }
  await db.collection('clinics').doc(clinicId).collection('odoo_mappings').doc('patient_' + patientId).set({
    clinicId, localType: 'patient', localId: patientId,
    externalSystem: 'odoo19', externalModel: 'res.partner', externalId: partnerId,
    externalRef, syncStatus: 'synced', lastSyncedAt: FieldValue.serverTimestamp(),
    updatedAt: FieldValue.serverTimestamp(),
  }, { merge: true });
  return partnerId;
}

/** Retryable outbox worker. It never runs in the Flutter client and is idempotent by res.partner.ref. */
export const processOdooIntegrationOutbox = onSchedule({
  schedule: 'every 5 minutes', timeZone: 'Etc/UTC',
  secrets: [ODOO_BASE_URL, ODOO_DATABASE, ODOO_API_KEY],
  timeoutSeconds: 120, memory: '256MiB',
}, async () => {
  const snapshot = await db.collection('odoo_integration_outbox').limit(100).get();
  for (const doc of snapshot.docs) {
    const event = doc.data();
    const due = event.nextAttemptAt?.toMillis ? event.nextAttemptAt.toMillis() : 0;
    const lockUntil = event.lockUntil?.toMillis ? event.lockUntil.toMillis() : 0;
    if (!['pending', 'processing'].includes(String(event.status)) ||
        (String(event.status) === 'pending' && due > Date.now()) ||
        (String(event.status) === 'processing' && lockUntil > Date.now())) continue;
    const attempts = Number(event.attempts ?? 0) + 1;
    const claimed = await db.runTransaction(async (tx) => {
      const latest = await tx.get(doc.ref);
      if (!latest.exists) return false;
      const current = latest.data()!;
      const currentStatus = String(current.status ?? '');
      const currentDue = current.nextAttemptAt?.toMillis ? current.nextAttemptAt.toMillis() : 0;
      const currentLock = current.lockUntil?.toMillis ? current.lockUntil.toMillis() : 0;
      if ((currentStatus !== 'pending' && currentStatus !== 'processing') ||
          (currentStatus === 'pending' && currentDue > Date.now()) ||
          (currentStatus === 'processing' && currentLock > Date.now())) return false;
      tx.update(doc.ref, {
        status: 'processing', attempts: Number(current.attempts ?? 0) + 1,
        lockUntil: Timestamp.fromMillis(Date.now() + 3 * 60_000),
        lastAttemptAt: FieldValue.serverTimestamp(),
      });
      return true;
    });
    if (!claimed) continue;
    const actualAttempts = attempts;
    try {
      const partnerId = await syncPatientContact(String(event.clinicId), String(event.patientId));
      await doc.ref.set({ status: 'synced', externalModel: 'res.partner', externalId: partnerId, syncedAt: FieldValue.serverTimestamp(), lastError: null, lockUntil: null }, { merge: true });
    } catch (error) {
      const terminal = actualAttempts >= 10;
      const delayMs = Math.min(6 * 60 * 60_000, 60_000 * (2 ** Math.min(actualAttempts - 1, 8)));
      await doc.ref.set({
        status: terminal ? 'failed' : 'pending', lockUntil: null,
        nextAttemptAt: Timestamp.fromMillis(Date.now() + delayMs),
        lastError: error instanceof Error ? error.message.slice(0, 300) : 'Unknown Odoo synchronization error.',
        failedAt: terminal ? FieldValue.serverTimestamp() : null,
      }, { merge: true });
    }
  }
});
