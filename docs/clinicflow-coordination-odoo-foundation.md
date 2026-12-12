# ClinicFlow coordination and Odoo integration foundation

## Product invariant

ClinicFlow coordinates a doctor, a clinic and a patient around a clinic-confirmed session. A doctor's proposed availability is not bookable until the clinic confirms the session and the session is published. A published session is still not proof of physical attendance; attendance is recorded separately.

## System boundaries

- **ClinicFlow / Firebase:** identity and authorization for the mobile product; clinic-scoped doctor-to-clinic assignments; schedule proposals and approvals; published sessions; availability calculation; appointment slot reservation; check-in/out; patient notifications and operational status.
- **Odoo:** ERP records selected by the clinic (contacts/patients, service catalog and pricing, invoices, payments/accounting, and management reporting). Odoo is not allowed to independently publish a doctor session or bypass ClinicFlow's availability/booking transaction.
- **Integration service:** trusted Cloud Functions only. Odoo credentials are stored in server secret/configuration, never in Flutter, Firestore client-readable documents, logs, or source control.

## Scheduling domain model

Use clinic-scoped records and stable IDs:

1. `doctors/{doctorId}`: clinician identity/catalog data for a clinic; may link to a provisioned doctor user.
2. `doctor_clinic_assignments/{assignmentId}`: doctor, clinic, effective dates, status, services/locations, and optional travel constraints. One doctor can have multiple assignments.
3. `availability_templates/{templateId}`: recurring clinic-local weekly working windows attached to an assignment.
4. `schedule_sessions/{sessionId}`: dated session with clinic timezone, start/end, status, assigned room, capacity and source assignment.
5. `schedule_exceptions/{exceptionId}`: leave, holiday, cancellation, delay or reschedule, with actor/reason and affected session references.
6. `appointments/{appointmentId}` and server-owned slot locks: patient booking against a published session; transactional overlap protection remains mandatory.
7. `attendance/{sessionId}`: actual check-in/out events, actor, timestamps and optional manager correction audit.

Do not use a doctor-level weekly schedule as the canonical schedule when a doctor can work at multiple clinics. Existing doctor schedule fields are compatibility inputs only and must be migrated/translated to assignment-scoped sessions before they become authoritative.

## Session state machine

- `draft`: doctor/manager is editing; not visible to public booking.
- `submitted`: awaiting clinic approval; not bookable.
- `confirmed`: clinic approved the session and required resources; still not bookable until published.
- `published`: eligible for server-calculated appointment slots.
- `checked_in`: actual arrival recorded.
- `completed`: session ended; attendance can be reconciled.

Exceptional terminal or intervention states: `rejected`, `cancelled`, `delayed`, `rescheduled`, `absent`. Keep the original session and append an audited exception rather than silently overwriting history. Define explicit transition permissions in Cloud Functions.

## Scheduling invariants

- All wall-clock session values are interpreted in the clinic's IANA timezone; store canonical timestamps plus the timezone and local date/time used to create them.
- A doctor cannot have overlapping active sessions across any clinic assignment. Where clinics differ, validate configured travel/buffer time as well as time overlap.
- A room cannot be allocated to overlapping sessions at the same clinic.
- Patient slots are generated only from published sessions and active doctor/service/clinic records.
- Appointment creation revalidates the session and slot inside the same trusted transaction that reserves slot locks.
- Schedule edits that affect existing appointments require an explicit impact plan (notify, rebook, cancel/refund workflow); never silently invalidate bookings.
- Keep immutable audit events for proposal, approval, publication, changes, check-in/out and exception handling.
- Prevent stale clients from overwriting newer schedules using a version/revision field.

## Odoo integration strategy

Use an anti-corruption adapter: ClinicFlow's domain model must not depend on Odoo model names or version-specific API response shapes.

### Initial integration scope

1. Resolve or create Odoo contacts for patients and clinics using stable external IDs.
2. Synchronize the clinic service catalog and price references from an agreed authoritative owner (avoid two-way field ownership).
3. After a ClinicFlow appointment is confirmed, create/update the corresponding Odoo appointment/operational record if the clinic's Odoo modules support it; otherwise use a dedicated integration model.
4. Create invoices and register/reconcile payments in Odoo through explicit accounting workflows. Never treat a mobile-side payment record as an Odoo posted payment.
5. Send Odoo record references back to ClinicFlow as external mappings, not as primary IDs.

### Transport and reliability

- Implement Odoo calls only in trusted Cloud Functions using HTTPS.
- Support the clinic's actual Odoo API version and configured API transport (JSON-2 where available, otherwise the version's supported JSON-RPC/XML-RPC integration). Keep the transport behind an adapter.
- Store endpoint, database/tenant identifier and API credential in managed secrets/configuration. Do not store credentials in Firestore or return them to clients.
- Use a per-clinic integration configuration with enabled/disabled status, connection test, allowed capabilities and last successful sync timestamp.
- Use a transactional outbox: write the ClinicFlow domain change and an outbox event atomically; process asynchronously with bounded retries, exponential backoff, idempotency keys and dead-letter/error state.
- Persist `external_system`, `external_model`, `external_id`, `clinicId`, `local_id`, `sync_status`, `last_synced_at` and a redacted error summary in an integration mapping/status record.
- Do not log patient clinical notes, tokens, passwords, API keys or full sensitive payloads.
- Define conflict ownership per field. Schedule/session/slot/attendance remain ClinicFlow-owned; accounting documents and posted accounting state remain Odoo-owned.
- Provide reconciliation reports for failed, duplicate, stale and orphaned mappings.

### Suggested event contract

Events are versioned and contain only the minimum required data:

- `patient.contact.upsert.v1`
- `clinic.service.reference.sync.v1`
- `appointment.confirmed.v1`
- `appointment.cancelled.v1`
- `payment.recorded.v1` (request Odoo accounting action; not proof of posting)
- `invoice.status.changed.v1` (Odoo-to-ClinicFlow status update)

Each event includes `eventId`, `occurredAt`, `clinicId`, `aggregateId`, `aggregateVersion`, `eventType` and a schema-versioned payload. Handlers must be idempotent.

## Delivery sequence

### P0 — Reliable coordination
- Clinic-specific doctor assignments and recurring templates.
- Clinic approval/publication workflow.
- Cross-clinic doctor overlap and room conflict detection.
- Published-session availability and transactional booking.
- Cancellation/reschedule impact workflow and patient notifications.
- Doctor check-in/out and clinic live board.

### P1 — Odoo bridge
- Per-clinic integration configuration and connection diagnostics.
- Secret-backed server adapter for the confirmed Odoo version/API.
- External ID mapping and outbox/retry worker.
- Patient/contact and service reference synchronization.
- Appointment synchronization, then invoice/payment workflows with Odoo accounting validation.

### P2 — Operational intelligence
- Schedule adherence, waiting-time, no-show and utilization metrics.
- Travel/buffer-aware scheduling.
- Reconciliation and integration health dashboards.

## Go-live gates

- Unit and emulator tests for state transitions, timezone/DST edges, overlap across clinics, room conflicts, stale revisions and booking races.
- Authorization tests for every role and cross-clinic access attempt.
- Odoo contract tests against a non-production Odoo database using the clinic's actual version and modules.
- Retry/idempotency tests, outage recovery and reconciliation.
- No production Firebase deployment or live Odoo writes until the clinic's endpoint, version, API method, test account and field ownership are explicitly configured and validated.
