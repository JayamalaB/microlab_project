// Technician loading placeholders: the size of what replaces them, for the
// first load only, still with reduced motion. And overlapping requests on
// Home, History and Profile: an old reply never replaces newer data.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:microlab/models/technician_booking.dart';
import 'package:microlab/screens/technician/technician_booking_detail_screen.dart';
import 'package:microlab/screens/technician/technician_dashboard_screen.dart';
import 'package:microlab/screens/technician/technician_history_screen.dart';
import 'package:microlab/screens/technician/technician_profile_screen.dart';
import 'package:microlab/widgets/skeleton_loader.dart';
import 'package:microlab/widgets/tech/tech_summary_cards.dart';
import 'package:microlab/widgets/tech/tech_widgets.dart';

import '../helpers/fake_server.dart';
import '../helpers/technician.dart';

const _slow = Duration(seconds: 5);
const _home = MaterialApp(home: TechnicianDashboardScreen(mobile: '9000000000'));
Widget _scoped(Widget child) => MaterialApp(home: TechThemeScope(child: Scaffold(body: child)));
Finder _type(String name) => find.byWidgetPredicate((w) => w.runtimeType.toString() == name);

Future<void> _open(WidgetTester tester, Widget screen) async {
  await tester.pumpWidget(screen);
  await tester.pump(const Duration(milliseconds: 200));
}

Future<void> _arrive(WidgetTester tester) async {
  serverDelay = Duration.zero; // for requests that follow the slow ones
  await tester.pump(_slow);
  await tester.pump(_slow);
  await settle(tester);
}

void _same(String what, Rect skeleton, Rect real, {double top = 1, double height = 4}) {
  debugPrint('SIZE $what: skeleton $skeleton real $real');
  expect(skeleton.top, moreOrLessEquals(real.top, epsilon: top), reason: '$what top');
  expect(skeleton.height, moreOrLessEquals(real.height, epsilon: height), reason: '$what height');
}

/// Holds back the replies to [path] until they are released by hand.
List<Completer<http.Response>> _hold(String path) {
  final held = <Completer<http.Response>>[];
  serverHandler = (req) {
    if (req.method != 'GET' || req.url.path != path) return null;
    held.add(Completer());
    return held.last.future;
  };
  return held;
}

void main() {
  setUp(() {
    resetServer();
    signInTechnician();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugin.csdcorp.com/speech_to_text'), (_) async => false);
  });

  group('same size as the real content', () {
    screenTest('Home card', (tester) async {
      serverReplies[jobsPath] = jobs([job(1, 'Asha')]);
      serverDelay = _slow;
      await _open(tester, _home);
      final skeleton = tester.getRect(find.byType(TechJobCardSkeleton).first);
      await _arrive(tester);
      expect(find.byType(TechJobCardSkeleton), findsNothing);
      // The summary comes in above the cards, so only the height is compared.
      final real = tester.getRect(_type('_PendingBookingCard').first);
      _same('home', skeleton, real, top: 400);
    });

    screenTest('History card, under the filters', (tester) async {
      serverReplies[historyPath] = {'success': true, 'data': [historyRow(1, 'Asha')..['collection_address'] = 'Lake Road']};
      serverDelay = _slow;
      await _open(tester, _scoped(const TechnicianHistoryScreen(mobile: '9', embedded: true)));
      expect(find.text('Completed'), findsOneWidget);
      expect(find.text('0'), findsNothing); // not known yet
      final skeleton = tester.getRect(find.byType(TechJobCardSkeleton).first);
      await _arrive(tester);
      _same('history', skeleton, tester.getRect(_type('_HistoryCard').first), top: 4);
    });

    screenTest('summary', (tester) async {
      serverDelay = _slow;
      await _open(tester, _scoped(TechSummaryCards(period: 'today', onPeriodChanged: (_) {})));
      final before = tester.getSize(find.byType(TechSummaryCards));
      expect(find.byType(TechSummarySkeleton), findsOneWidget);
      final skeleton = tester.getRect(find.byType(TechSummarySkeleton));
      await _arrive(tester);
      expect(find.byType(TechSummarySkeleton), findsNothing);
      final real = tester.getRect(find.ancestor(of: find.text('Assigned'), matching: find.byType(Row)).last);
      final end = tester.getRect(find.textContaining('All-time completed'));
      debugPrint('SIZE summary: $before $skeleton $real $end');
      expect(skeleton.top, moreOrLessEquals(real.top, epsilon: 1));
      expect(skeleton.bottom, moreOrLessEquals(end.bottom, epsilon: 3));
    });

    screenTest('branches', (tester) async {
      serverDelay = _slow;
      await _open(tester, _scoped(TechnicianProfileScreen(mobile: '9', embedded: true, onLogout: () {})));
      final skeleton = tester.getRect(find.byType(TechBranchListSkeleton));
      await _arrive(tester);
      final first = tester.getRect(_type('_BranchTile').first);
      final last = tester.getRect(_type('_BranchTile').last);
      _same('branches', skeleton, first.expandToInclude(last));
    });
  });

  group('Manage Booking', () {
    Widget detail() => MaterialApp(
          home: TechnicianBookingDetailScreen(
            booking: TechnicianBooking(
              id: '1', patientId: 10, customerName: 'ASHA', customerPhone: '9000000000', address: '12 Lake Road',
              city: 'Chennai', pincode: '600001', date: DateTime.now(), timeSlot: '09:00 AM', testNames: const [],
              mode: 'home', status: 'Confirmed', docRequired: true,
            ),
          ),
        );
    Map<String, Object?> item(int id, String name) =>
        {'booking_item_id': 100 + id, 'product_id': id, 'name': name, 'category': 'Test', 'price': '300', 'doc_required': 1};
    setUp(() {
      serverReplies.addAll({
        '/api/bookings/1': {'success': true, 'booking': {'payment_status': 'pending', 'amount_paid': '0', 'total_amount': '600', 'collection_status': 'assigned'}},
        '/api/bookings/1/items': {'success': true, 'items': [item(1, 'CBC'), item(2, 'Lipid')]},
        '/api/bookings/1/linked-patients': {'success': true, 'patients': []},
        '/api/prescriptions/1': {'success': true, 'docs': []},
        '/api/technicians/bookings/1/additional-charges': {'success': true, 'charges': []},
        '/api/bookings/1/collection-photo': {'success': true, 'doc': null},
        '/api/technicians/booking-family': {'success': true, 'members': [
          for (var i = 0; i < 4; i++) {'patient_id': 30 + i, 'patient_name': 'Chitra $i', 'patient_relation': 'Mother', 'patient_mobile': '9000000000'},
        ]},
      });
    });

    screenTest('first load shows placeholders, a refresh does not', (tester) async {
      ignoreOverflow();
      tester.view.physicalSize = const Size(1080, 6400);
      serverDelay = _slow;
      await _open(tester, detail());
      for (final t in [TechTestRowsSkeleton, TechMemberSkeleton, TechDocsSkeleton, TechBillSkeleton]) {
        expect(find.byType(t), findsOneWidget, reason: '$t');
      }
      final rows = tester.getSize(find.byType(TechTestRowsSkeleton));
      await _arrive(tester);
      expect(find.byType(TechShimmer), findsNothing);
      final real = tester.getSize(_type('_DividedList').first);
      debugPrint('SIZE tests: $rows $real');
      expect(rows.height, moreOrLessEquals(real.height, epsilon: 4));

      serverDelay = _slow;
      await tester.tap(find.byTooltip('Refresh'));
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(TechShimmer), findsNothing);
      expect(find.text('CBC'), findsWidgets);
      await _arrive(tester);
    });

    screenTest('add test: rows of the picker', (tester) async {
      ignoreOverflow();
      tester.view.physicalSize = const Size(1080, 6400);
      await _open(tester, detail());
      await settle(tester);
      final held = _hold('/api/tests');
      await tester.tap(find.text('Add'));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.enterText(find.byType(TextField).first, 'thy');
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.byType(TechPickerSkeleton), findsOneWidget);
      expect(tester.takeException(), isNull);
      held.last.complete(jsonReply({'success': true, 'data': []}));
      await settle(tester);
      expect(find.text('No tests found'), findsOneWidget);
    });

    screenTest('add member: rows of the family list', (tester) async {
      ignoreOverflow();
      tester.view.physicalSize = const Size(1080, 4000);
      await _open(tester, detail());
      await settle(tester);
      serverDelay = _slow;
      await tester.tap(find.text('Add member'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      final skeleton = tester.getRect(find.byType(TechFamilyListSkeleton));
      await _arrive(tester);
      final first = tester.getRect(find.ancestor(of: rich('0').last, matching: find.byType(InkWell)).first);
      debugPrint('SIZE family: $skeleton $first');
      expect(find.byType(TechFamilyListSkeleton), findsNothing);
      expect(rich('hitra 0'), findsWidgets);
    });
  });

  group('any phone', () {
    for (final (name, size, scale) in [('small, large text', const Size(320, 480), 1.6), ('tablet', const Size(1200, 1000), 1.0)]) {
      testWidgets(name, (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        for (final w in const [
          TechJobListSkeleton(label: 'x'), TechJobListSkeleton(label: 'x', actions: 1), TechSummarySkeleton(),
          TechBranchListSkeleton(), TechTestRowsSkeleton(), TechBillSkeleton(), TechMemberSkeleton(),
          TechDocsSkeleton(), TechPickerSkeleton(), TechFamilyListSkeleton(),
        ]) {
          await tester.pumpWidget(MaterialApp(
            home: MediaQuery(
              data: MediaQueryData(size: size, textScaler: TextScaler.linear(scale)),
              child: Scaffold(body: w),
            ),
          ));
          expect(tester.takeException(), isNull, reason: '${w.runtimeType}');
        }
      });
    }

    testWidgets('reduced motion: still', (tester) async {
      await tester.pumpWidget(const MaterialApp(
        home: MediaQuery(data: MediaQueryData(disableAnimations: true), child: Scaffold(body: TechBillSkeleton())),
      ));
      expect(find.byType(SkeletonBox), findsWidgets);
      expect(find.byType(SkeletonShimmer), findsNothing);
    });
  });

  group('late replies', () {
    screenTest('Home: an older list never replaces a newer one', (tester) async {
      serverReplies[jobsPath] = jobs([job(1, 'Asha')]);
      await tester.pumpWidget(_home);
      await settle(tester);
      final held = _hold(jobsPath);
      await tester.pump(const Duration(seconds: 60)); // timer
      await settle(tester);
      expect(held, hasLength(1));
      await pullDown(tester, rich('ASHA').first);
      expect(held, hasLength(2));
      held[1].complete(jsonReply(jobs([job(1, 'Asha'), job(2, 'Bala')])));
      await settle(tester);
      expect(rich('BALA'), findsWidgets);
      held[0].complete(jsonReply(jobs([job(1, 'Asha')])));
      await settle(tester);
      expect(rich('BALA'), findsWidgets);
    });

    screenTest('History: one request at a time, one more after a pull', (tester) async {
      final held = _hold(historyPath);
      final tick = ValueNotifier((0, 0));
      await tester.pumpWidget(_scoped(ValueListenableBuilder(
        valueListenable: tick,
        builder: (_, v, __) => TechnicianHistoryScreen(mobile: '9', embedded: true, refreshTick: v.$1, outdatedTick: v.$2),
      )));
      await settle(tester);
      // A job is finished while the first load runs, then the tab is opened.
      tick.value = (1, 1);
      await settle(tester);
      expect(held, hasLength(1));
      held[0].complete(jsonReply({'success': true, 'data': [historyRow(1, 'Asha')]}));
      await settle(tester);
      expect(held, hasLength(2));
      held[1].complete(jsonReply({'success': true, 'data': [historyRow(1, 'Asha'), historyRow(2, 'Bala')]}));
      await settle(tester);
      expect(rich('BALA'), findsWidgets);
      expect(held, hasLength(2));
    });

    screenTest('Profile: a reply from before a save does not undo it', (tester) async {
      final tick = ValueNotifier(0);
      await tester.pumpWidget(_scoped(ValueListenableBuilder(
        valueListenable: tick,
        builder: (_, v, __) => TechnicianProfileScreen(mobile: '9', embedded: true, refreshTick: v, onLogout: () {}),
      )));
      await settle(tester);
      serverReplies['/api/technicians/profile'] = {'success': true};
      final held = _hold(profilePath);
      tick.value = 1;
      await settle(tester);
      expect(held, hasLength(1));
      await tester.tap(find.byTooltip('Edit profile'));
      await settle(tester);
      await tester.enterText(find.byType(TextField).first, 'Ravi K');
      await tester.ensureVisible(find.text('Save Changes'));
      await tester.tap(find.text('Save Changes'));
      await settle(tester);
      expect(find.text('Ravi K'), findsWidgets);
      held[0].complete(jsonReply(profile())); // "Ravi Kumar"
      await settle(tester);
      expect(find.text('Ravi K'), findsWidgets);
      expect(find.text('Ravi Kumar'), findsNothing);
      expect(held.length, 2); // asked again
      final now = profile();
      (now['profile'] as Map)['user_name'] = 'Ravi K';
      held[1].complete(jsonReply(now));
      await settle(tester);
      expect(find.text('Ravi K'), findsWidgets);
    });
  });
}
