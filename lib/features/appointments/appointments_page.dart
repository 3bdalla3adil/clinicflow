import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/providers.dart';
import '../../data/models/models.dart';
import '../../data/repositories/clinic_repository.dart';
import '../../shared/widgets/status_badge.dart';

/// Only a visit that has not started yet can be moved or cancelled. The server
/// makes the final decision using the clinic's clock.
bool canChange(Appointment appointment, DateTime now) {
  final parts = appointment.startTime.split(':');
  if (appointment.status != AppointmentStatus.scheduled || parts.length != 2) {
    return false;
  }
  final start = DateTime(
    appointment.date.year,
    appointment.date.month,
    appointment.date.day,
    int.tryParse(parts[0]) ?? 0,
    int.tryParse(parts[1]) ?? 0,
  );
  return start.isAfter(now);
}

class AppointmentsPage extends ConsumerStatefulWidget {
  const AppointmentsPage({super.key});

  @override
  ConsumerState<AppointmentsPage> createState() => _AppointmentsPageState();
}

class _AppointmentsPageState extends ConsumerState<AppointmentsPage> {
  bool _busy = false;

  Future<void> _change(
    Future<void> Function(ClinicRepository repository) action,
    String success,
  ) async {
    setState(() => _busy = true);
    final messenger = ScaffoldMessenger.of(context);
    var message = success;
    try {
      await action(ref.read(clinicRepositoryProvider));
    } on SlotConflictException {
      message = 'That time was just taken. Choose another time.';
    } on BookingUnconfirmedException {
      message = "We couldn't confirm the change. Check your connection and "
          'try again.';
    } on BookingRejectedException catch (e) {
      message = e.message;
    } catch (_) {
      message = 'Something went wrong. Please try again.';
    }
    if (!mounted) return;
    setState(() => _busy = false);
    ref.invalidate(appointmentsProvider);
    messenger.showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _cancel(Appointment appointment) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Cancel this appointment?'),
        content: Text(
          '${appointment.service.name} with ${appointment.doctor.name}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Keep it'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Cancel appointment'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _change(
      (repository) => repository.cancelAppointment(appointment.id),
      'Appointment cancelled.',
    );
  }

  Future<void> _reschedule(Appointment appointment) async {
    final today = DateUtils.dateOnly(DateTime.now());
    final horizon = today.add(const Duration(days: 180));
    final date = await showDatePicker(
      context: context,
      helpText: 'Choose a new date',
      firstDate: today,
      lastDate: appointment.date.isAfter(horizon) ? appointment.date : horizon,
      initialDate: appointment.date.isBefore(today) ? today : appointment.date,
    );
    if (date == null || !mounted) return;
    final time = await showDialog<String>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: const Text('Choose a new time'),
        children: [
          for (final option in bookingTimes)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(dialogContext, option),
              child: Text(option),
            ),
        ],
      ),
    );
    if (time == null || !mounted) return;
    await _change(
      (repository) => repository.rescheduleAppointment(
        appointment.id,
        date: date,
        startTime: time,
      ),
      'Appointment moved.',
    );
  }

  @override
  Widget build(BuildContext context) {
    final localizations = MaterialLocalizations.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('My appointments')),
      body: ref.watch(appointmentsProvider).when(
            data: (xs) {
              if (xs.isEmpty) {
                return const Center(child: Text('No appointments yet.'));
              }

              return ListView.separated(
                padding: const EdgeInsets.all(16),
                itemCount: xs.length,
                separatorBuilder: (_, __) => const SizedBox(height: 12),
                itemBuilder: (_, i) {
                  final appointment = xs[i];

                  return Card(
                    child: Column(
                      children: [
                        ListTile(
                          title: Text(appointment.service.name),
                          subtitle: Text(
                            '${appointment.doctor.name}\n'
                            '${localizations.formatMediumDate(appointment.date)}'
                            ' · ${appointment.startTime}\n'
                            '${appointment.number}',
                          ),
                          isThreeLine: true,
                          trailing: StatusBadge(appointment.status),
                        ),
                        if (canChange(appointment, DateTime.now()))
                          OverflowBar(
                            alignment: MainAxisAlignment.end,
                            children: [
                              TextButton(
                                onPressed: _busy
                                    ? null
                                    : () => _reschedule(appointment),
                                child: const Text('Reschedule'),
                              ),
                              TextButton(
                                onPressed:
                                    _busy ? null : () => _cancel(appointment),
                                child: const Text('Cancel'),
                              ),
                            ],
                          ),
                      ],
                    ),
                  );
                },
              );
            },
            loading: () => const Center(
              child: CircularProgressIndicator(),
            ),
            error: (_, __) => Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('Unable to load appointments.'),
                  TextButton(
                    onPressed: () => ref.invalidate(appointmentsProvider),
                    child: const Text('Try again'),
                  ),
                ],
              ),
            ),
          ),
    );
  }
}
