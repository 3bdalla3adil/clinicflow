import 'package:clinicflow/core/providers.dart';
import 'package:clinicflow/data/models/models.dart';
import 'package:clinicflow/data/repositories/clinic_repository.dart';
import 'package:clinicflow/data/repositories/demo_data.dart';
import 'package:clinicflow/features/auth/session_gate.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

class _FakeRepository extends DemoClinicRepository {
  _FakeRepository(this.session);
  final Stream<AppUser?> Function() session;

  @override
  Stream<AppUser?> watchCurrentUser() => session();
}

Future<void> _launch(
  WidgetTester tester,
  Stream<AppUser?> Function() session,
) async {
  final router = GoRouter(routes: [
    GoRoute(path: '/', builder: (_, __) => const SessionGate()),
    GoRoute(path: '/login', builder: (_, __) => const Text('login screen')),
    GoRoute(path: '/dashboard', builder: (_, __) => const Text('dashboard')),
  ]);
  await tester.pumpWidget(ProviderScope(
    overrides: [
      firebaseAvailableProvider.overrideWithValue(true),
      clinicRepositoryProvider.overrideWithValue(_FakeRepository(session)),
    ],
    child: MaterialApp.router(routerConfig: router),
  ));
  // A spinner animates forever on the error path, so avoid pumpAndSettle.
  for (var i = 0; i < 5; i++) {
    await tester.pump(const Duration(milliseconds: 300));
  }
}

void main() {
  testWidgets('a restored user goes to the dashboard', (tester) async {
    await _launch(tester, () => Stream.value(DemoData.user));
    expect(find.text('dashboard'), findsOneWidget);
  });

  testWidgets('a signed-out user goes to sign-in', (tester) async {
    await _launch(tester, () => Stream.value(null));
    expect(find.text('login screen'), findsOneWidget);
  });

  testWidgets('a load error offers a retry', (tester) async {
    await _launch(tester, () => Stream.error(Exception('offline')));
    expect(find.text('Try again'), findsOneWidget);
  });
}
