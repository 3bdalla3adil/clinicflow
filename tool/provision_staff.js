/*
 * Gives a person a staff role in a clinic. Run by whoever administers the project.
 *   FIREBASE_PROJECT_ID=<project> NODE_PATH=functions/node_modules \
 *   STAFF_PASSWORD=<only for a new account> \
 *   node tool/provision_staff.js <email> <ADMIN|RECEPTION|DOCTOR|ACCOUNTANT> <clinicId> <name> [doctorId]
 */
const { initializeApp } = require('firebase-admin/app');
const { getAuth } = require('firebase-admin/auth');
const { getFirestore, FieldValue } = require('firebase-admin/firestore');

const [email, role, clinicId, name, doctorId] = process.argv.slice(2);
const roles = ['ADMIN', 'RECEPTION', 'DOCTOR', 'ACCOUNTANT'];
if (!process.env.FIREBASE_PROJECT_ID || !email || !roles.includes(role) || !clinicId || !name) {
  console.error('Usage: provision_staff.js <email> <role> <clinicId> <name> [doctorId], with FIREBASE_PROJECT_ID set.');
  process.exit(1);
}
initializeApp({ projectId: process.env.FIREBASE_PROJECT_ID });

(async () => {
  const auth = getAuth();
  const db = getFirestore();
  const clinic = db.collection('clinics').doc(clinicId);
  if (!(await clinic.get()).exists) throw new Error(`Clinic ${clinicId} does not exist.`);
  const doctor = doctorId ? clinic.collection('doctors').doc(doctorId) : null;
  if (doctor && (role !== 'DOCTOR' || !(await doctor.get()).exists)) {
    throw new Error('A doctorId needs the DOCTOR role and an existing doctor record.');
  }

  let user;
  try {
    user = await auth.getUserByEmail(email);
  } catch (error) {
    if (error.code !== 'auth/user-not-found') throw error;
    if (!process.env.STAFF_PASSWORD) throw new Error('Set STAFF_PASSWORD to create a new account.');
    user = await auth.createUser({ email, password: process.env.STAFF_PASSWORD, displayName: name });
  }

  const ref = db.collection('users').doc(user.uid);
  const existing = await ref.get();
  if (existing.exists && existing.data().clinicId !== clinicId) {
    throw new Error('This account already belongs to another clinic.');
  }
  await ref.set({ name, email, roleId: role, clinicId, updatedAt: FieldValue.serverTimestamp() }, { merge: true });
  if (doctor) await doctor.set({ userId: user.uid }, { merge: true });
  console.log(`${email} is now ${role} in ${clinicId}.`);
})().catch((error) => {
  console.error(error.message);
  process.exit(1);
});
