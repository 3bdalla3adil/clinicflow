/*
 * Creates a sample clinic with doctors and services, where the app reads them.
 *   cd functions && npm install && cd ..
 *   FIREBASE_PROJECT_ID=<project> NODE_PATH=functions/node_modules node tool/seed_demo_data.js
 * Needs Application Default Credentials for a real project. Use a development
 * project, never one that holds real patient data.
 */
const { initializeApp } = require('firebase-admin/app');
const { getFirestore } = require('firebase-admin/firestore');

if (process.env.NODE_ENV === 'production' || !process.env.FIREBASE_PROJECT_ID) {
  throw new Error('Refusing to seed: set a non-production FIREBASE_PROJECT_ID explicitly.');
}
initializeApp({ projectId: process.env.FIREBASE_PROJECT_ID });
const db = getFirestore();

const clinicId = 'CLINIC-001';
const clinic = {
  clinicId, name: 'ClinicFlow Medical Center', city: 'Khartoum', currency: 'USD',
  timezone: 'Africa/Khartoum', active: true, publicBookingEnabled: true, isDemo: true,
};
const doctors = {
  'DOC-001': { name: 'Dr. Sara Ahmed', specialty: 'General Medicine', durationMinutes: 30 },
  'DOC-002': { name: 'Dr. Mohamed Ali', specialty: 'Dermatology', durationMinutes: 30 },
  'DOC-003': { name: 'Dr. Huda Osman', specialty: 'Dental', durationMinutes: 45 },
};
const services = {
  'SERVICE-001': { name: 'General Consultation', price: 35 },
  'SERVICE-002': { name: 'Dermatology Consultation', price: 50 },
  'SERVICE-003': { name: 'Dental Consultation', price: 60 },
};

(async () => {
  const batch = db.batch();
  const root = db.collection('clinics').doc(clinicId);
  batch.set(root, clinic, { merge: true });
  for (const [id, data] of Object.entries(doctors)) {
    batch.set(root.collection('doctors').doc(id), { ...data, active: true, isDemo: true }, { merge: true });
  }
  for (const [id, data] of Object.entries(services)) {
    batch.set(root.collection('services').doc(id), { ...data, active: true, isDemo: true }, { merge: true });
  }
  await batch.commit();
  console.log(`Seeded ${clinicId} with sample doctors and services.`);
})();
