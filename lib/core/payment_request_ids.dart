import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

/// Keeps one request ID per payment until the server confirms it, so entering
/// the same payment again after a lost reply cannot record it twice.
class PaymentRequestIds {
  final Map<String, String> _pending = {};

  String _key(String appointmentId, double amount, String method) =>
      '$appointmentId|$amount|$method';

  String idFor(String appointmentId, double amount, String method) => _pending
      .putIfAbsent(_key(appointmentId, amount, method), () => const Uuid().v4());

  void confirm(String appointmentId, double amount, String method) =>
      _pending.remove(_key(appointmentId, amount, method));
}

final paymentRequestIdsProvider = Provider((ref) => PaymentRequestIds());
