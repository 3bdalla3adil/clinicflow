# ClinicFlow

ClinicFlow is a Flutter + Firebase clinic-management MVP for Android and iOS. Its central purpose is coordinating clinic-confirmed doctor sessions with patient appointments. It is a development foundation, not a claim of HIPAA compliance or clinical certification.

## Product direction: doctor–clinic–patient coordination

A doctor's proposed availability is not public availability. The clinic must approve and publish a dated session before patients can book it. Actual attendance is recorded separately.

The domain boundaries, session lifecycle, conflict rules, Odoo integration architecture, delivery sequence and go-live gates are documented in [ClinicFlow coordination and Odoo integration foundation](docs/clinicflow-coordination-odoo-foundation.md).

## Current capabilities

- Firebase email/password sign-in and isolated local demo mode.
- Patient appointment booking with server-calculated availability, clinic-local timezone handling, schedule/holiday/leave checks, and transaction-protected overlap prevention; appointment history.
- Anonymous guest entry with clinic selection; guests can book first and add their name/contact details later from My Profile.
- Role-aware dashboard and staff appointment workspace.
- Reception check-in, doctor consultation workflow and clinical notes, and payment recording.
- Server-side role and clinic validation for booking, appointment status changes, consultations, payments, and audit events.
- Transaction-based appointment-slot reservation to prevent concurrent double booking.
- Firestore rules that block direct client writes to appointment workflow records and keep role/clinic assignment server-controlled.
- Riverpod state management, repository abstractions, Material 3 UI, and English/Arabic localization resources.

Roles supported by the data model: `ADMIN`, `RECEPTION`, `DOCTOR`, `ACCOUNTANT`, and `PATIENT`. Each authenticated user has a server-provisioned `users/{uid}` profile. Doctor membership in additional clinics is represented by server-owned `clinic_memberships/{uid}_{clinicId}` records.

## Configure Firebase

1. Install Flutter, Node.js 20, and the Firebase CLI.
2. Configure the existing Firebase project `clinic-app-v4` with FlutterFire CLI. Generate `lib/firebase_options.dart` locally if needed; do not commit service-account credentials.
3. Enable Email/Password and Anonymous Authentication, plus Firestore.
4. Provision staff roles, primary clinic memberships and doctor accounts through trusted server-side administration. Never let clients choose their own role or clinic membership.
5. Configure each clinic's IANA `timezone` (for example `Asia/Riyadh`), doctor records and service durations.
6. Build and deploy only after reviewing the environment:

   ```bash
   firebase use clinic-app-v4
   cd functions && npm install --no-audit --no-fund && npm run build && cd ..
   firebase deploy --only firestore,functions
   ```

The guest flow creates a Firebase anonymous session and provisions a minimum patient profile on the server. Guests can book before completing contact details and can link an email/password credential later. The booking callable validates clinic scope and profile ownership and reserves minute-level slot locks in a Firestore transaction. Clients must not receive direct write access to appointments, slot locks, consultations, payments, schedule sessions or audit logs.

## Appointment scheduling

The availability engine calculates slots in the clinic's local timezone. Clinic documents require a valid IANA `timezone` and may include `holidays: ["YYYY-MM-DD"]`.

For legacy/non-session-managed doctors, doctor documents under `clinics/{clinicId}/doctors/{doctorId}` can publish weekly schedules using JavaScript weekday numbers (Sunday = 0 through Saturday = 6):

```json
{
  "active": true,
  "durationMinutes": 30,
  "slotIntervalMinutes": 15,
  "weeklySchedule": [
    { "dayOfWeek": 0, "startTime": "09:00", "endTime": "13:00" },
    { "dayOfWeek": 2, "startTime": "14:00", "endTime": "18:00" }
  ],
  "leaveDates": ["2026-12-01"],
  "scheduleOverrides": {
    "2026-12-02": [{ "startTime": "10:00", "endTime": "14:00" }]
  }
}
```

For doctors assigned through `saveDoctorClinicAssignment`, ClinicFlow switches the doctor to session-managed availability. In this mode, weekly hours are not used as a booking fallback: only clinic-published `schedule_sessions` are translated into date-specific schedule overrides consumed by the existing `getAppointmentAvailability` and `createAppointment` callables. Submissions and clinic-confirmed-but-unpublished sessions are not bookable. Cancelling or delaying a session removes its windows from the bookable schedule.

### Schedule backend callables

- `saveDoctorClinicAssignment` — ADMIN assigns a clinic doctor to a provisioned DOCTOR account; creates a clinic membership so a doctor can work at multiple clinics.
- `submitDoctorScheduleSession` — DOCTOR/ADMIN submits a dated session with explicit-offset timestamps and an IANA clinic timezone. Cross-clinic provider overlaps and same-clinic room overlaps are rejected.
- `transitionDoctorScheduleSession` — ADMIN moves sessions through approval/publication and exception states. Only confirmed sessions can be published.

The app's existing availability callable remains the patient-facing source of slots. The new admin/doctor scheduling management screens, live clinic board, push notifications and attendance check-in/out UI are still required before the complete coordination workflow is ready for real clinics.

## Odoo 19 integration

The initial Odoo connector uses the Odoo 19 External JSON-2 API. It currently supports an ADMIN connectivity check and a retryable patient-contact upsert into `res.partner`. It uses stable `ref=CLINICFLOW:PATIENT:{uid}` keys and a server-side outbox. Appointment, service, invoice and accounting synchronization are not yet implemented.

Set Firebase Functions secrets; never put the API key in Flutter or Firestore:

```bash
firebase functions:secrets:set ODOO_BASE_URL
firebase functions:secrets:set ODOO_DATABASE
firebase functions:secrets:set ODOO_API_KEY
```

Use an HTTPS Odoo 19 URL, the database name when required by the host, and a dedicated least-privilege integration bot user's API key. Odoo's external API access requires an eligible Custom plan. Validate the API entitlement and bot user's access rights before enabling integration.

## Run and test

```bash
flutter pub get
flutter run
flutter analyze
flutter test
cd functions && npm install --no-audit --no-fund && npm run build
npm run test:scheduling
npm run test:rules
```

Use **Try Demo** to explore the UI without Firebase credentials. Demo records are local/in-memory and are not real clinic data.

## Release and production readiness

The GitHub Actions workflow runs Flutter analysis/tests, Cloud Functions build, scheduling unit tests and Firestore Emulator security tests. Android APK and unsigned iOS IPA builds are separate manual jobs. The unsigned iOS IPA is not App Store-ready and requires appropriate signing/provisioning for normal installation.

Before handling real patient information, complete staff provisioning, the remaining admin/doctor scheduling screens, patient notifications, attendance, triage/queue, full medical records, prescriptions, telehealth, payment history/reconciliation/refunds, Arabic/RTL review, monitoring, backups, and independent security/clinical/legal review. Existing consultation notes and payment recording are only starting subsets—not full clinical-record management or accounting. Do not use public demo identities or demo data for real patient records.
