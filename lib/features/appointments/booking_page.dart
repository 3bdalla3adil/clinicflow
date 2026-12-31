import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:uuid/uuid.dart';

import '../../core/providers.dart';
import '../../data/models/models.dart';
import '../../data/repositories/clinic_repository.dart';

class BookingPage extends ConsumerStatefulWidget {
  const BookingPage({super.key});

  @override
  ConsumerState<BookingPage> createState() => _BookingPageState();
}

class _BookingPageState extends ConsumerState<BookingPage> {
  Doctor? doctor;
  MedicalService? service;
  DateTime date = DateTime.now();
  String time = '10:00';
  bool _submitting = false;
  // Kept across retries of the same selection, replaced when the selection changes.
  String? _requestId;
  // Times the server reported as taken for the current doctor and date.
  final Set<String> _takenTimes = {};

  void _change(VoidCallback update, {bool clearTaken = false}) {
    setState(() {
      update();
      _requestId = null;
      if (clearTaken) _takenTimes.clear();
    });
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _book() async {
    if (_submitting) return;
    setState(() => _submitting = true);
    final requestId = _requestId ??= const Uuid().v4();
    try {
      final appointment =
          await ref.read(clinicRepositoryProvider).createAppointment(
                doctor: doctor!,
                service: service!,
                date: date,
                startTime: time,
                requestId: requestId,
              );
      if (!mounted) return;
      ref.invalidate(appointmentsProvider);
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => AlertDialog(
          title: const Text('Appointment confirmed'),
          content: Text(
            '${appointment.number}\n'
            '${appointment.doctor.name}\n'
            '${appointment.service.name}\n'
            '${appointment.startTime}',
          ),
          actions: [
            TextButton(
              onPressed: () => context.go('/appointments'),
              child: const Text('View appointments'),
            ),
          ],
        ),
      );
    } on SlotConflictException {
      if (!mounted) return;
      setState(() {
        _takenTimes.add(time);
        _requestId = null;
      });
      _showMessage('That time was just taken. Choose another time.');
    } on BookingUnconfirmedException {
      if (!mounted) return;
      _showMessage(
        "We couldn't confirm your booking. Check your connection and tap "
        'Confirm again. You will not be booked twice.',
      );
    } on BookingRejectedException catch (e) {
      if (!mounted) return;
      _requestId = null;
      _showMessage(e.message);
    } catch (_) {
      if (!mounted) return;
      _showMessage('Something went wrong. Please try again.');
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Book appointment')),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          const Text('1. Select service'),
          const SizedBox(height: 8),
          ref.watch(servicesProvider).when(
                data: (xs) => DropdownButtonFormField<MedicalService>(
                  initialValue: service,
                  items: xs
                      .map(
                        (x) => DropdownMenuItem<MedicalService>(
                          value: x,
                          child: Text(
                            '${x.name} · ${x.price.toStringAsFixed(0)}',
                          ),
                        ),
                      )
                      .toList(),
                  onChanged: _submitting
                      ? null
                      : (x) => _change(() => service = x),
                  decoration: const InputDecoration(labelText: 'Service'),
                ),
                loading: () => const LinearProgressIndicator(),
                error: (e, _) => Text('Unable to load services: $e'),
              ),
          const SizedBox(height: 20),
          const Text('2. Select doctor'),
          const SizedBox(height: 8),
          ref.watch(doctorsProvider).when(
                data: (xs) => DropdownButtonFormField<Doctor>(
                  initialValue: doctor,
                  items: xs
                      .map(
                        (x) => DropdownMenuItem<Doctor>(
                          value: x,
                          child: Text('${x.name} · ${x.specialty}'),
                        ),
                      )
                      .toList(),
                  onChanged: _submitting
                      ? null
                      : (x) => _change(() => doctor = x, clearTaken: true),
                  decoration: const InputDecoration(labelText: 'Doctor'),
                ),
                loading: () => const LinearProgressIndicator(),
                error: (e, _) => Text('Unable to load doctors: $e'),
              ),
          const SizedBox(height: 20),
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Date'),
            subtitle: Text('${date.day}/${date.month}/${date.year}'),
            trailing: OutlinedButton(
              onPressed: _submitting ? null : () async {
                final selected = await showDatePicker(
                  context: context,
                  firstDate: DateTime.now(),
                  lastDate: DateTime.now().add(const Duration(days: 90)),
                  initialDate: date,
                );
                if (selected != null && mounted) {
                  _change(() => date = selected, clearTaken: true);
                }
              },
              child: const Text('Choose'),
            ),
          ),
          const SizedBox(height: 8),
          const Text('4. Available time'),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              '09:00',
              '10:00',
              '11:00',
              '14:00',
            ]
                .map<Widget>(
                  (x) => ChoiceChip(
                    label: Text(x),
                    selected: x == time,
                    onSelected: _submitting || _takenTimes.contains(x)
                        ? null
                        : (_) => _change(() => time = x),
                  ),
                )
                .toList(),
          ),
          const SizedBox(height: 28),
          FilledButton(
            onPressed: _submitting ||
                    doctor == null ||
                    service == null ||
                    _takenTimes.contains(time)
                ? null
                : _book,
            child: _submitting
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Text('Confirm appointment'),
          ),
        ],
      ),
    );
  }
}
