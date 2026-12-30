import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:microlab/utils/refresh_helper.dart';

// A small list screen wired like My Bookings / Reports / Technician history:
// full-screen spinner and error only before the first successful load.
class _Harness extends StatefulWidget {
  const _Harness({required this.loader});
  final Future<List<String>> Function() loader;
  @override
  State<_Harness> createState() => HarnessState();
}

class HarnessState extends State<_Harness> {
  final refresh = KeepDataRefresh();
  List<String> rows = [];
  bool loadedOnce = false;
  bool loading = false;
  String? error;

  Future<void> load() async {
    if (KeepDataRefresh.fullLoading(hasData: loadedOnce)) setState(() { loading = true; error = null; });
    await refresh.run(
      context: context,
      hasData: loadedOnce,
      load: () async {
        final r = await widget.loader();
        setState(() { rows = r; loading = false; loadedOnce = true; });
      },
      onEmptyError: (_) => setState(() { loading = false; error = 'full error screen'; }),
    );
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => load());
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        body: loading
            ? const Center(child: CircularProgressIndicator())
            : error != null
                ? Text(error!)
                : ListView(children: [for (final r in rows) Text(r)]),
      );
}

Future<HarnessState> _pumpHarness(WidgetTester tester, Future<List<String>> Function() loader) async {
  await tester.pumpWidget(MaterialApp(home: _Harness(loader: loader)));
  await tester.pumpAndSettle();
  return tester.state<HarnessState>(find.byType(_Harness));
}

void main() {
  group('KeepDataRefresh', () {
    testWidgets('data stays on screen while reloading (no full-screen spinner)', (tester) async {
      Completer<List<String>>? pending;
      var first = true;
      final state = await _pumpHarness(tester, () {
        if (first) { first = false; return Future.value(['Booking A', 'Booking B']); }
        pending = Completer<List<String>>();
        return pending!.future;
      });
      expect(find.text('Booking A'), findsOneWidget);

      unawaited(state.load()); // pull / return to app / live event
      await tester.pump();
      expect(find.text('Booking A'), findsOneWidget);
      expect(find.text('Booking B'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);

      pending!.complete(['Booking C']);
      await tester.pumpAndSettle();
      expect(find.text('Booking C'), findsOneWidget);
      expect(find.text('Booking A'), findsNothing);
    });

    testWidgets('a failed reload keeps the data and shows the short message', (tester) async {
      var calls = 0;
      final state = await _pumpHarness(tester, () async {
        if (calls++ == 0) return ['Booking A'];
        throw Exception('no internet');
      });

      await state.load();
      await tester.pump();
      expect(find.text('Booking A'), findsOneWidget);
      expect(find.text(KeepDataRefresh.failMessage), findsOneWidget);
      expect(find.text("Couldn't refresh. Check your internet and try again."), findsOneWidget);
      expect(find.text('full error screen'), findsNothing);
    });

    testWidgets('the message is not repeated until a reload succeeds again', (tester) async {
      var calls = 0;
      final state = await _pumpHarness(tester, () async {
        calls++;
        if (calls == 1 || calls == 4) return ['Booking A'];
        throw Exception('no internet');
      });

      await state.load(); // fails → message
      await tester.pump();
      expect(find.text(KeepDataRefresh.failMessage), findsOneWidget);
      ScaffoldMessenger.of(tester.element(find.byType(Scaffold))).removeCurrentSnackBar();
      await tester.pumpAndSettle();

      await state.load(); // fails again (e.g. the 60 s timer) → no second message
      await tester.pump();
      expect(find.text(KeepDataRefresh.failMessage), findsNothing);

      await state.load(); // succeeds → resets
      await tester.pumpAndSettle();
      expect(state.refresh.lastOk, isTrue);
    });

    testWidgets('nothing on screen yet: the full error screen, no short message', (tester) async {
      await _pumpHarness(tester, () async => throw Exception('no internet'));
      expect(find.text('full error screen'), findsOneWidget);
      expect(find.text(KeepDataRefresh.failMessage), findsNothing);
    });

    test('full-screen spinner only before anything was shown', () {
      expect(KeepDataRefresh.fullLoading(hasData: false), isTrue);
      expect(KeepDataRefresh.fullLoading(hasData: true), isFalse);
    });
  });

  group('ResumeReloadGate', () {
    late DateTime now;
    late ResumeReloadGate gate;
    setUp(() {
      now = DateTime(2026, 12, 30, 10);
      gate = ResumeReloadGate(clock: () => now);
    });

    void away(Duration d) {
      gate.shouldReload(AppLifecycleState.inactive);
      gate.shouldReload(AppLifecycleState.hidden);
      gate.shouldReload(AppLifecycleState.paused);
      now = now.add(d);
    }

    test('a short return (under 30 s) does not reload', () {
      away(const Duration(seconds: 10));
      expect(gate.shouldReload(AppLifecycleState.resumed), isFalse);
      away(const Duration(seconds: 29));
      expect(gate.shouldReload(AppLifecycleState.resumed), isFalse);
    });

    test('30 s or more away reloads, once', () {
      away(const Duration(seconds: 30));
      expect(gate.shouldReload(AppLifecycleState.resumed), isTrue);
      expect(gate.shouldReload(AppLifecycleState.resumed), isFalse); // no new trip away
      away(const Duration(minutes: 5));
      expect(gate.shouldReload(AppLifecycleState.resumed), isTrue);
    });

    test('time away is counted from the first moment the app left', () {
      gate.shouldReload(AppLifecycleState.inactive);
      now = now.add(const Duration(seconds: 20));
      gate.shouldReload(AppLifecycleState.paused); // later step of the same trip
      now = now.add(const Duration(seconds: 15));
      expect(gate.shouldReload(AppLifecycleState.resumed), isTrue); // 35 s in all
    });

    test('a resume without leaving first does not reload', () {
      expect(gate.shouldReload(AppLifecycleState.resumed), isFalse);
    });
  });

  group('RefreshQueue', () {
    late List<Completer<void>> loads;
    late RefreshQueue queue;
    setUp(() {
      loads = [];
      queue = RefreshQueue(() {
        loads.add(Completer<void>());
        return loads.last.future;
      });
    });

    test('many requests during a reload: one follow-up, never two at once', () async {
      final first = queue.request();
      var laterDone = false;
      final later = Future.wait([queue.request(), queue.request(), queue.request()]).then((_) => laterDone = true);
      expect(loads, hasLength(1));

      loads[0].complete();
      await first;
      await pumpEventQueue();
      expect(loads, hasLength(2));
      expect(laterDone, isFalse); // they wait for the reload that is new enough

      loads[1].complete();
      await later;
      await pumpEventQueue();
      expect(loads, hasLength(2));
    });

    test('a request during the follow-up gets its own follow-up', () async {
      unawaited(queue.request());
      unawaited(queue.request());
      loads[0].complete();
      await pumpEventQueue();
      unawaited(queue.request());
      loads[1].complete();
      await pumpEventQueue();
      expect(loads, hasLength(3));
    });

    test('nothing asked meanwhile: no follow-up, and the next request runs at once', () async {
      final first = queue.request();
      loads[0].complete();
      await first;
      await pumpEventQueue();
      expect(loads, hasLength(1));
      unawaited(queue.request());
      expect(loads, hasLength(2));
    });

    test('a failed reload does not block the follow-up', () async {
      final first = expectLater(queue.request(), throwsStateError);
      final later = queue.request();
      loads[0].completeError(StateError('x'));
      await first;
      await pumpEventQueue();
      expect(loads, hasLength(2));
      loads[1].complete();
      await later;
    });
  });
}
