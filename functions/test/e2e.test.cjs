// End-to-end database operations through the Auth, Firestore and Functions
// emulators, using the same calls and queries as the app.
const { test, before, after } = require('node:test');
const assert = require('node:assert/strict');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
const { initializeApp, deleteApp } = require('firebase/app');
const auth = require('firebase/auth');
const fs = require('firebase/firestore');
const { getFunctions, connectFunctionsEmulator, httpsCallable } = require('firebase/functions');

const projectId = 'demo-clinicflow';
const root = path.join(__dirname, '../..');
const clinicId = 'CLINIC-001';
const appointmentsPath = `clinics/${clinicId}/appointments`;
const date = `${new Date().getUTCFullYear() + 1}-01-10`;
const apps = [];

function client(name) {
  const app = initializeApp({ projectId, apiKey: 'demo-key', appId: 'demo' }, name);
  apps.push(app);
  const a = auth.getAuth(app);
  auth.connectAuthEmulator(a, 'http://127.0.0.1:9099', { disableWarnings: true });
  const db = fs.getFirestore(app);
  fs.connectFirestoreEmulator(db, '127.0.0.1', 8080);
  const functions = getFunctions(app);
  connectFunctionsEmulator(functions, '127.0.0.1', 5001);
  const call = async (fn, data = {}) => (await httpsCallable(functions, fn)(data)).data;
  const list = async (collectionPath, ...constraints) =>
    (await fs.getDocs(fs.query(fs.collection(db, collectionPath), ...constraints))).docs
      .map((d) => ({ id: d.id, ...d.data() }));
  return { auth: a, db, call, list };
}

function runTool(script, args = [], env = {}) {
  execFileSync('node', [path.join(root, 'tool', script), ...args], {
    env: { ...process.env, FIREBASE_PROJECT_ID: projectId, NODE_PATH: path.join(root, 'functions/node_modules'), ...env },
    stdio: 'inherit',
  });
}

const staff = async (name, role, doctorId) => {
  const email = `${name}@example.com`;
  runTool('provision_staff.js', [email, role, clinicId, name, ...(doctorId ? [doctorId] : [])], { STAFF_PASSWORD: 'Password-123' });
  const session = client(name);
  await auth.signInWithEmailAndPassword(session.auth, email, 'Password-123');
  return session;
};

let patient;
let reception;
let doctor;
let admin;
let appointmentId;

before(async () => {
  runTool('seed_demo_data.js');
  reception = await staff('reception', 'RECEPTION');
  doctor = await staff('doctor', 'DOCTOR', 'DOC-001');
  admin = await staff('admin', 'ADMIN');
});
after(async () => { await Promise.all(apps.map(deleteApp)); });

test('a visitor can find the clinic', async () => {
  const { clinics } = await client('visitor').call('listPublicClinics');
  assert.ok(clinics.some((c) => c.id === clinicId));
});

test('patient registration creates a profile that can sign in again', async () => {
  patient = client('patient');
  const { user } = await auth.signInAnonymously(patient.auth);
  await patient.call('startGuestProfile', { clinicId });
  await patient.call('updateGuestProfile', { name: 'Amina', phone: '0912000000', email: 'amina@example.com' });
  await auth.linkWithCredential(user, auth.EmailAuthProvider.credential('amina@example.com', 'Password-123'));
  await user.getIdToken(true);
  await patient.call('finalizeGuestAccountLink');

  const again = client('patient-again');
  const signedIn = await auth.signInWithEmailAndPassword(again.auth, 'amina@example.com', 'Password-123');
  assert.equal(signedIn.user.uid, user.uid);
  const profile = (await fs.getDoc(fs.doc(again.db, 'users', user.uid))).data();
  assert.equal(profile.name, 'Amina');
  assert.equal(profile.roleId, 'PATIENT');
  assert.equal(profile.isGuest, false);
});

test('a patient can load doctors and services, book, and see the booking', async () => {
  assert.equal((await patient.list(`clinics/${clinicId}/doctors`)).length, 3);
  assert.equal((await patient.list(`clinics/${clinicId}/services`)).length, 3);
  const uid = patient.auth.currentUser.uid;
  const request = {
    clinicId, patientId: uid, doctorId: 'DOC-001', serviceId: 'SERVICE-001',
    appointmentDate: date, startTime: '10:00', requestId: 'request-0000-0000-0001',
  };
  ({ appointmentId } = await patient.call('createAppointment', request));
  assert.equal((await patient.call('createAppointment', request)).appointmentId, appointmentId);
  const mine = await patient.list(appointmentsPath, fs.where('patientId', '==', uid), fs.orderBy('date'));
  assert.equal(mine.length, 1);
  assert.equal(mine[0].patientName, 'Amina');
});

test('two patients asking for one slot at once get exactly one booking', async () => {
  const rivals = await Promise.all(['rival-a', 'rival-b'].map(async (name) => {
    const session = client(name);
    await auth.signInAnonymously(session.auth);
    await session.call('startGuestProfile', { clinicId });
    return session;
  }));
  const results = await Promise.allSettled(rivals.map((session) => session.call('createAppointment', {
    clinicId, patientId: session.auth.currentUser.uid, doctorId: 'DOC-002',
    serviceId: 'SERVICE-002', appointmentDate: date, startTime: '11:00',
  })));
  assert.equal(results.filter((r) => r.status === 'fulfilled').length, 1);
});

test('reception and the assigned doctor complete the visit', async () => {
  assert.ok((await reception.list(appointmentsPath, fs.orderBy('date'))).length >= 1);
  await reception.call('updateAppointmentStatus', { clinicId, appointmentId, status: 'checkedIn' });
  const assigned = await doctor.list(appointmentsPath, fs.where('doctorId', '==', 'DOC-001'));
  assert.deepEqual(assigned.map((a) => a.id), [appointmentId]);
  await doctor.call('updateAppointmentStatus', { clinicId, appointmentId, status: 'inConsultation' });
  await doctor.call('saveConsultation', { clinicId, appointmentId, notes: 'Sample note', diagnosis: '' });
  await doctor.call('updateAppointmentStatus', { clinicId, appointmentId, status: 'completed' });
  const saved = (await fs.getDoc(fs.doc(doctor.db, `clinics/${clinicId}/consultations`, appointmentId))).data();
  assert.equal(saved.notes, 'Sample note');
});

test('reception records a payment once', async () => {
  const payment = { clinicId, appointmentId, amount: 35, method: 'cash', paymentId: 'payment-0000-0000-0001' };
  await reception.call('recordPayment', payment);
  await reception.call('recordPayment', payment);
  assert.equal((await reception.list(`clinics/${clinicId}/payments`)).length, 1);
});

test('an admin can add a doctor and a service', async () => {
  await admin.call('saveDoctor', { clinicId, name: 'Dr. New', specialty: 'General', durationMinutes: 20 });
  await admin.call('saveMedicalService', { clinicId, name: 'Follow up', price: 10 });
  assert.equal((await admin.list(`clinics/${clinicId}/doctors`)).length, 4);
  assert.equal((await admin.list(`clinics/${clinicId}/services`)).length, 4);
});
