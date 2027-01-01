import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/providers.dart';

/// First screen at launch: sends a signed-in user (including a guest) straight
/// to the dashboard, and everyone else to sign-in.
class SessionGate extends ConsumerWidget {
  const SessionGate({super.key});

  void _goTo(BuildContext context, String location) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (context.mounted) context.go(location);
    });
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    const loading = Scaffold(body: Center(child: CircularProgressIndicator()));

    // Without Firebase configuration only demo mode works.
    if (!ref.watch(firebaseAvailableProvider) && !ref.watch(demoModeProvider)) {
      _goTo(context, '/login');
      return loading;
    }

    final session = ref.watch(currentUserProvider);
    if (session.isLoading) return loading;

    if (session.hasError) {
      // Stay signed in. A poor connection must not end a guest session.
      return Scaffold(
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                  "We couldn't load your account. Check your connection and try again.",
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 16),
                FilledButton(
                  onPressed: () => ref.invalidate(currentUserProvider),
                  child: const Text('Try again'),
                ),
                TextButton(
                  onPressed: () => context.go('/login'),
                  child: const Text('Go to sign in'),
                ),
              ],
            ),
          ),
        ),
      );
    }

    _goTo(context, session.valueOrNull == null ? '/login' : '/dashboard');
    return loading;
  }
}
