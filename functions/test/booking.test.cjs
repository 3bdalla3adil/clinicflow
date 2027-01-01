// Logic tests for createAppointment against an in-memory Firestore stand-in.
// They do not exercise real transaction concurrency or security rules.
const { test, beforeEach } = require('node:test');
const assert = require('node:assert/strict');
const Module = require('node:module');

const store = new Map();
let auto = 0;
const snap = (p) => ({ id: p.split('/').pop(), ref: ref(p), exists: store.has(p), data: () => store.get(p) });
const col = (path, filters = []) => ({
  path,
  filters,
  isQuery: true,
  get: async () => tx.get(col(path, filters)),
  where: (field, _op, value) => col(path, [...filters, [field, value]]),
  doc: (id) => ref(`${path}/${id ?? `auto${String(++auto).padStart(20, '0')}`}`),
});
const update = (r, data) => store.set(r.path, { ...store.get(r.path), ...data });
const ref = (path) => ({
  path,
  id: path.split('/').pop(),
  get: async () => snap(path),
  update: async (data) => update({ path }, data),
  collection: (n) => col(`${path}/${n}`),
});
const tx = {
  get: async (r) => (r.isQuery
    ? { docs: [...store.keys()]
      .filter((k) => k.startsWith(`${r.path}/`) && !k.slice(r.path.length + 1).includes('/'))
      .filter((k) => r.filters.every(([f, v]) => store.get(k)[f] === v))
      .map(snap) }
    : snap(r.path)),
  set: (r, data) => store.set(r.path, data),
  update: (r, data) => store.set(r.path, { ...store.get(r.path), ...data }),
  delete: (r) => store.delete(r.path),
};
const db = {
  collection: (n) => col(n),
  runTransaction: async (fn) => fn(tx),
  batch: () => ({ update, commit: async () => {} }),
};
class HttpsError extends Error {
  constructor(code, message) { super(message); this.code = code; }
}

const load = Module._load;
Module._load = function (request, ...rest) {
  if (request === 'firebase-admin/app') return { initializeApp() {} };
  if (request === 'firebase-admin/firestore') return { getFirestore: () => db, FieldValue: { serverTimestamp: () => 'now' } };
  if (request === 'firebase-functions/v2/https') return { HttpsError, onCall: (handler) => handler };
  return load.call(this, request, ...rest);
};
const { cancelAppointment, createAppointment, recordPayment, rescheduleAppointment, updateGuestProfile } = require('../lib/index.js');

const year = new Date().getUTCFullYear() + 1;
const booking = (over = {}) => ({
  clinicId: 'c', patientId: 'p1', doctorId: 'd', serviceId: 's',
  appointmentDate: `${year}-01-10`, startTime: '10:00',
  requestId: 'request-0000-0000-0001', ...over,
});
const book = (data, uid = 'p1') => createAppointment({ auth: { uid, token: {} }, data });
const appointments = () => [...store.entries()].filter(([k]) => k.startsWith('clinics/c/appointments/'));

beforeEach(() => {
  store.clear();
  store.set('clinics/c', { timezone: 'Africa/Khartoum' });
  store.set('users/p1', { roleId: 'PATIENT', clinicId: 'c' });
  store.set('users/p2', { roleId: 'PATIENT', clinicId: 'c' });
  store.set('clinics/c/doctors/d', { durationMinutes: 30 });
  store.set('clinics/c/doctors/off', { durationMinutes: 30, active: false });
  store.set('clinics/c/services/s', { price: 35 });
  store.set('clinics/c/services/off', { price: 35, active: false });
});

test('a retry returns the original appointment without creating another', async () => {
  const first = await book(booking());
  const retry = await book(booking());
  assert.equal(retry.appointmentId, first.appointmentId);
  assert.equal(appointments().length, 1);
});

test('a request ID cannot be reused for a different booking', async () => {
  await book(booking());
  await assert.rejects(book(booking({ startTime: '11:00' })), { code: 'invalid-argument' });
});

test('a retry after cancellation is not reported as confirmed', async () => {
  await book(booking());
  appointments()[0][1].status = 'cancelled';
  await assert.rejects(book(booking()), { code: 'failed-precondition' });
});

test('another patient cannot take an overlapping time', async () => {
  await book(booking());
  await assert.rejects(
    book(booking({ patientId: 'p2', startTime: '10:15', requestId: 'request-0000-0000-0002' }), 'p2'),
    { code: 'already-exists' },
  );
});

test('the doctor record sets the duration, whatever the client sends', async () => {
  await book(booking({ endTime: '18:00' }));
  assert.equal(appointments()[0][1].endTime, '10:30');
});

test('past dates are rejected', async () => {
  await assert.rejects(book(booking({ appointmentDate: '2001-01-01' })), { code: 'failed-precondition' });
});

test('inactive doctors and services are rejected', async () => {
  await assert.rejects(book(booking({ doctorId: 'off' })), { code: 'failed-precondition' });
  await assert.rejects(book(booking({ serviceId: 'off' })), { code: 'failed-precondition' });
});

test('older app builds without a request ID can still book', async () => {
  await book(booking({ requestId: undefined, endTime: '10:30' }));
  assert.equal(appointments().length, 1);
});

test('the appointment stores the patient name and no contact details', async () => {
  store.set('users/p1', { roleId: 'PATIENT', clinicId: 'c', name: 'Amina', phone: '0912', email: 'a@x.org' });
  await book(booking());
  const [[, saved]] = appointments();
  assert.equal(saved.patientName, 'Amina');
  assert.equal(saved.phone, undefined);
  assert.equal(saved.email, undefined);
});

test('a guest who adds a name later updates only their own appointments', async () => {
  await book(booking());
  await book(booking({ patientId: 'p2', startTime: '11:00', requestId: 'request-0000-0000-0002' }), 'p2');
  await updateGuestProfile({ auth: { uid: 'p1', token: {} }, data: { name: 'Amina' } });
  const byPatient = Object.fromEntries(appointments().map(([, a]) => [a.patientId, a.patientName]));
  assert.deepEqual(byPatient, { p1: 'Amina', p2: '' });
});

test('a payment retried with the same ID is recorded once', async () => {
  store.set('users/r1', { roleId: 'RECEPTION', clinicId: 'c' });
  const { appointmentId } = await book(booking());
  const pay = () => recordPayment({
    auth: { uid: 'r1', token: {} },
    data: { clinicId: 'c', appointmentId, amount: 35, method: 'cash', paymentId: 'payment-0000-0000-0001' },
  });
  await pay();
  await pay();
  assert.equal([...store.keys()].filter((k) => k.startsWith('clinics/c/payments/')).length, 1);
});

const as = (fn, uid, data) => fn({ auth: { uid, token: {} }, data: { clinicId: 'c', ...data } });
const second = (over) => book(booking({ patientId: 'p2', requestId: 'request-0000-0000-0002', ...over }), 'p2');

test('cancelling frees the time and can be retried', async () => {
  const { appointmentId } = await book(booking());
  await as(cancelAppointment, 'p1', { appointmentId });
  await as(cancelAppointment, 'p1', { appointmentId });
  await second();
  assert.equal(appointments().length, 2);
});

test('a patient cannot touch another patient\'s appointment', async () => {
  const { appointmentId } = await book(booking());
  await assert.rejects(as(cancelAppointment, 'p2', { appointmentId }), { code: 'not-found' });
  await assert.rejects(
    as(rescheduleAppointment, 'p2', { appointmentId, appointmentDate: `${year}-01-11`, startTime: '10:00' }),
    { code: 'not-found' },
  );
});

test('rescheduling releases the old time and holds the new one', async () => {
  const { appointmentId } = await book(booking());
  const move = { appointmentId, appointmentDate: `${year}-01-10`, startTime: '11:00' };
  await as(rescheduleAppointment, 'p1', move);
  await as(rescheduleAppointment, 'p1', move);
  await assert.rejects(second({ startTime: '11:00' }), { code: 'already-exists' });
  await second({ startTime: '10:00' });
  assert.equal(store.get(`clinics/c/appointments/${appointmentId}`).endTime, '11:30');
});

test('a visit can move to a time that overlaps its own current one', async () => {
  const { appointmentId } = await book(booking());
  await as(rescheduleAppointment, 'p1', { appointmentId, appointmentDate: `${year}-01-10`, startTime: '10:15' });
  const locks = [...store.keys()].filter((k) => k.startsWith('clinics/c/appointment_slots/'));
  assert.equal(locks.length, 30);
});

test('rescheduling onto another booking or into the past is refused', async () => {
  const { appointmentId } = await book(booking());
  await second({ startTime: '11:00' });
  const move = (appointmentDate, startTime) => as(rescheduleAppointment, 'p1', { appointmentId, appointmentDate, startTime });
  await assert.rejects(move(`${year}-01-10`, '11:00'), { code: 'already-exists' });
  await assert.rejects(move('2001-01-01', '10:00'), { code: 'failed-precondition' });
});
