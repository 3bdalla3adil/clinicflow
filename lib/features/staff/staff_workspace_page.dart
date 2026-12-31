import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/payment_request_ids.dart';
import '../../core/providers.dart';
import '../../data/models/models.dart';
import '../../data/repositories/clinic_repository.dart';
import '../../shared/widgets/status_badge.dart';

class StaffWorkspacePage extends ConsumerWidget {
  const StaffWorkspacePage({super.key});

  /// Returns true once the change is confirmed.
  Future<bool> _run(
    BuildContext context,
    WidgetRef ref,
    Future<void> Function(ClinicRepository repository) action,
  ) async {
    String message = 'Changes saved successfully.';
    var saved = false;
    final messenger = ScaffoldMessenger.of(context);
    try {
      await action(ref.read(clinicRepositoryProvider));
      saved = true;
      if (!context.mounted) return saved;
      ref.invalidate(appointmentsProvider);
      ref.invalidate(doctorsProvider);
      ref.invalidate(servicesProvider);
    } on ClinicActionException catch (e) {
      message = e.message;
    } catch (_) {
      message = 'Unable to save changes. Please try again.';
    }
    if (context.mounted) {
      messenger.showSnackBar(SnackBar(content: Text(message)));
    }
    return saved;
  }

  Future<void> _consult(
    BuildContext context,
    WidgetRef ref,
    AppUser user,
    Appointment appointment,
  ) async {
    final notes = TextEditingController();
    final diagnosis = TextEditingController();
    final formKey = GlobalKey<FormState>();
    final saved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Clinical consultation'),
        content: Form(
          key: formKey,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextFormField(
                  controller: diagnosis,
                  decoration: const InputDecoration(labelText: 'Diagnosis (optional)'),
                ),
                const SizedBox(height: 12),
                TextFormField(
                  controller: notes,
                  minLines: 3,
                  maxLines: 6,
                  decoration: const InputDecoration(labelText: 'Clinical notes'),
                  validator: (value) => value == null || value.trim().isEmpty
                      ? 'Clinical notes are required'
                      : null,
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('Cancel')),
          FilledButton(
            onPressed: () {
              if (formKey.currentState!.validate()) Navigator.pop(dialogContext, true);
            },
            child: const Text('Save notes'),
          ),
        ],
      ),
    );
    if (saved != true) {
      notes.dispose();
      diagnosis.dispose();
      return;
    }
    if (!context.mounted) {
      notes.dispose();
      diagnosis.dispose();
      return;
    }
    final noteText = notes.text.trim();
    final diagnosisText = diagnosis.text.trim();
    await _run(
      context,
      ref,
      (repository) => repository.saveConsultation(
        appointmentId: appointment.id,
        notes: noteText,
        diagnosis: diagnosisText,
      ),
    );
    notes.dispose();
    diagnosis.dispose();
  }

  Future<void> _payment(
    BuildContext context,
    WidgetRef ref,
    AppUser user,
    Appointment appointment,
  ) async {
    final amount = TextEditingController(text: appointment.service.price.toStringAsFixed(2));
    String method = 'cash';
    final paid = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setState) => AlertDialog(
          title: const Text('Record payment'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: amount,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: const InputDecoration(labelText: 'Amount'),
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<String>(
                initialValue: method,
                decoration: const InputDecoration(labelText: 'Payment method'),
                items: const [
                  DropdownMenuItem(value: 'cash', child: Text('Cash')),
                  DropdownMenuItem(value: 'card', child: Text('Card')),
                  DropdownMenuItem(value: 'insurance', child: Text('Insurance')),
                  DropdownMenuItem(value: 'transfer', child: Text('Bank transfer')),
                ],
                onChanged: (value) => setState(() => method = value ?? 'cash'),
              ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('Record')),
          ],
        ),
      ),
    );
    if (!context.mounted) {
      amount.dispose();
      return;
    }
    if (paid == true) {
      final parsed = double.tryParse(amount.text.trim());
      if (parsed == null || parsed <= 0) {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Enter a valid positive amount.')),
          );
        }
      } else {
        final requestIds = ref.read(paymentRequestIdsProvider);
        final paymentId = requestIds.idFor(appointment.id, parsed, method);
        final saved = await _run(
          context,
          ref,
          (repository) => repository.recordPayment(
            appointmentId: appointment.id,
            paymentId: paymentId,
            amount: parsed,
            method: method,
          ),
        );
        if (saved) requestIds.confirm(appointment.id, parsed, method);
      }
    }
    amount.dispose();
  }


  Future<void> _manageCatalog(
    BuildContext context,
    WidgetRef ref,
    AppUser user,
  ) async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Wrap(
            runSpacing: 12,
            children: [
              Text('Clinic catalog', style: Theme.of(sheetContext).textTheme.titleLarge),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: () {
                    Navigator.pop(sheetContext);
                    _editDoctor(context, ref, user);
                  },
                  icon: const Icon(Icons.person_add_alt_1),
                  label: const Text('Add doctor'),
                ),
              ),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: () {
                    Navigator.pop(sheetContext);
                    _editService(context, ref, user);
                  },
                  icon: const Icon(Icons.add_business),
                  label: const Text('Add medical service'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _editDoctor(BuildContext context, WidgetRef ref, AppUser user) async {
    final name = TextEditingController();
    final specialty = TextEditingController();
    final duration = TextEditingController(text: '30');
    final key = GlobalKey<FormState>();
    final saved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Add doctor'),
        content: Form(
          key: key,
          child: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              TextFormField(controller: name, decoration: const InputDecoration(labelText: 'Doctor name'), validator: _requiredField),
              TextFormField(controller: specialty, decoration: const InputDecoration(labelText: 'Specialty'), validator: _requiredField),
              TextFormField(
                controller: duration,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(labelText: 'Appointment duration (minutes)'),
                validator: (value) {
                  final parsed = int.tryParse(value ?? '');
                  return parsed == null || parsed < 5 || parsed > 480 ? 'Enter 5–480 minutes' : null;
                },
              ),
            ]),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('Cancel')),
          FilledButton(onPressed: () { if (key.currentState!.validate()) Navigator.pop(dialogContext, true); }, child: const Text('Save doctor')),
        ],
      ),
    );
    if (saved == true && context.mounted) {
      await _run(
        context,
        ref,
        (repository) => repository.addDoctor(
          name: name.text.trim(),
          specialty: specialty.text.trim(),
          durationMinutes: int.parse(duration.text),
        ),
      );
    }
    name.dispose(); specialty.dispose(); duration.dispose();
  }

  Future<void> _editService(BuildContext context, WidgetRef ref, AppUser user) async {
    final name = TextEditingController();
    final price = TextEditingController(text: '0');
    final key = GlobalKey<FormState>();
    final saved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Add medical service'),
        content: Form(
          key: key,
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            TextFormField(controller: name, decoration: const InputDecoration(labelText: 'Service name'), validator: _requiredField),
            TextFormField(
              controller: price,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: const InputDecoration(labelText: 'Price'),
              validator: (value) {
                final parsed = double.tryParse(value ?? '');
                return parsed == null || !parsed.isFinite || parsed < 0 ? 'Enter a valid non-negative price' : null;
              },
            ),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('Cancel')),
          FilledButton(onPressed: () { if (key.currentState!.validate()) Navigator.pop(dialogContext, true); }, child: const Text('Save service')),
        ],
      ),
    );
    if (saved == true && context.mounted) {
      await _run(
        context,
        ref,
        (repository) => repository.addService(
          name: name.text.trim(),
          price: double.parse(price.text),
        ),
      );
    }
    name.dispose(); price.dispose();
  }

  String? _requiredField(String? value) =>
      value == null || value.trim().isEmpty ? 'This field is required' : null;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final user = ref.watch(currentUserProvider).valueOrNull;
    if (user == null) {
      return const Scaffold(body: Center(child: Text('Your staff profile is loading.')));
    }

    final isPatient = user.role == UserRole.patient;
    // The security rules do not let accountants read appointments.
    if (user.role == UserRole.accountant) {
      return Scaffold(
        appBar: AppBar(title: const Text('Accountant workspace')),
        body: const Center(
          child: Padding(
            padding: EdgeInsets.all(24),
            child: Text(
              'A billing view for accountants is not available yet.',
              textAlign: TextAlign.center,
            ),
          ),
        ),
      );
    }
    return Scaffold(
      appBar: AppBar(
        title: Text(isPatient ? 'My appointments' : '${user.role.name[0].toUpperCase()}${user.role.name.substring(1)} workspace'),
        actions: user.role == UserRole.admin
            ? [
                IconButton(
                  tooltip: 'Manage clinic catalog',
                  icon: const Icon(Icons.medical_services_outlined),
                  onPressed: () => _manageCatalog(context, ref, user),
                ),
              ]
            : null,
      ),
      body: ref.watch(appointmentsProvider).when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (error, _) => Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text('Could not load appointments. Check your clinic assignment and Firestore permissions.\n$error', textAlign: TextAlign.center),
          ),
        ),
        data: (appointments) {
          if (appointments.isEmpty) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  user.role == UserRole.doctor
                      ? 'No appointments found. If you expect some, ask an administrator to link your account to your doctor profile.'
                      : 'No appointments found.',
                  textAlign: TextAlign.center,
                ),
              ),
            );
          }
          return ListView.separated(
            padding: const EdgeInsets.all(16),
            itemCount: appointments.length,
            separatorBuilder: (_, __) => const SizedBox(height: 12),
            itemBuilder: (context, index) {
              final appointment = appointments[index];
              final actions = <Widget>[];
              if (user.role == UserRole.reception || user.role == UserRole.admin) {
                if (appointment.status == AppointmentStatus.scheduled) {
                  actions.add(OutlinedButton.icon(
                    onPressed: () => _run(context, ref, (repository) => repository.updateAppointmentStatus(appointment.id, AppointmentStatus.checkedIn)),
                    icon: const Icon(Icons.how_to_reg), label: const Text('Check in'),
                  ));
                }
              }
              // Clinical notes are restricted to assigned doctors by the callable
              // backend. Do not expose an admin shortcut that the server rejects.
              if (user.role == UserRole.doctor) {
                if (appointment.status == AppointmentStatus.checkedIn) {
                  actions.add(OutlinedButton.icon(
                    onPressed: () => _run(context, ref, (repository) => repository.updateAppointmentStatus(appointment.id, AppointmentStatus.inConsultation)),
                    icon: const Icon(Icons.medical_services_outlined), label: const Text('Start consultation'),
                  ));
                }
                if (appointment.status == AppointmentStatus.inConsultation) {
                  actions.add(OutlinedButton.icon(
                    onPressed: () => _consult(context, ref, user, appointment),
                    icon: const Icon(Icons.note_alt_outlined), label: const Text('Clinical notes'),
                  ));
                  actions.add(OutlinedButton.icon(
                    onPressed: () => _run(context, ref, (repository) => repository.updateAppointmentStatus(appointment.id, AppointmentStatus.completed)),
                    icon: const Icon(Icons.check_circle_outline), label: const Text('Complete'),
                  ));
                }
              }
              if (user.role == UserRole.accountant || user.role == UserRole.reception || user.role == UserRole.admin) {
                actions.add(OutlinedButton.icon(
                  onPressed: () => _payment(context, ref, user, appointment),
                  icon: const Icon(Icons.payments_outlined), label: const Text('Record payment'),
                ));
              }
              return Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(children: [
                        Expanded(child: Text(appointment.service.name, style: Theme.of(context).textTheme.titleMedium)),
                        StatusBadge(appointment.status),
                      ]),
                      const SizedBox(height: 8),
                      if (!isPatient)
                        Text(
                          'Patient: ${appointment.patientName.isEmpty ? 'Name not recorded' : appointment.patientName}',
                        ),
                      Text('Doctor: ${appointment.doctor.name}'),
                      Text('Date: ${appointment.date.day.toString().padLeft(2, '0')}/${appointment.date.month.toString().padLeft(2, '0')}/${appointment.date.year} · ${appointment.startTime}'),
                      Text('Reference: ${appointment.number}'),
                      if (actions.isNotEmpty) ...[
                        const SizedBox(height: 12),
                        Wrap(spacing: 8, runSpacing: 8, children: actions),
                      ],
                    ],
                  ),
                ),
              );
            },
          );
        },
      ),
    );
  }
}
