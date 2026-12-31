import 'package:clinicflow/core/payment_request_ids.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the ID is reused until the payment is confirmed', () {
    final ids = PaymentRequestIds();
    final first = ids.idFor('a1', 35, 'cash');
    expect(ids.idFor('a1', 35, 'cash'), first);
    expect(ids.idFor('a1', 40, 'cash'), isNot(first));
    ids.confirm('a1', 35, 'cash');
    expect(ids.idFor('a1', 35, 'cash'), isNot(first));
  });
}
