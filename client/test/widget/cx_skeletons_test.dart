// Loading placeholders: the same size as what replaces them, on any screen,
// and Retry when the first load fails.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:microlab/models.dart';
import 'package:microlab/screens/customer/checkout_screen.dart';
import 'package:microlab/screens/customer/customer_dashboard_screen.dart';
import 'package:microlab/screens/customer/my_bookings_screen.dart';
import 'package:microlab/screens/customer/reports_screen.dart';
import 'package:microlab/screens/customer/saved_addresses_screen.dart';
import 'package:microlab/widgets/customer/cx_widgets.dart';
import 'package:microlab/widgets/skeleton_loader.dart';

import '../helpers/fake_server.dart';

final _member = MemberModel(id: '1', name: 'Asha', mobile: '9000000000', gender: 'Female', location: '', address: '');
Finder _type(String name) => find.byWidgetPredicate((w) => w.runtimeType.toString() == name);
Map<String, Object?> _test(String id, {int? params}) => {
      'id': id, 'name': 'CBC $id', 'type': 'single', 'category': 'General', 'description': '', 'offer': 'no',
      'original_price': '500', 'final_price': '500', 'doc_req': 0, 'report_sts': '24', 'param_count': params,
    };
final _booking = {
  'booking_id_num': 501, 'booking_ref': 'REF501', 'released_results_count': 1, 'booking_status': 'pending', 'reference_no': '1000',
  'booking_type': 'home_collection', 'collection_date': '2099-12-20', 'patient_name': 'Asha', 'slot_label': '9 AM',
  'test_items': '1:::CBC:::500:::test', 'total_amount': '500',
};

Future<void> _open(WidgetTester tester, Widget screen) async {
  await tester.pumpWidget(MaterialApp(home: screen));
  await tester.pump(const Duration(milliseconds: 200));
}

const _slow = Duration(seconds: 5);
Future<void> _arrive(WidgetTester tester) async {
  await tester.pump(_slow);
  await settle(tester);
}

void main() {
  setUp(resetServer);

  group('same height as the real widget', () {
    screenTest('booking card', (tester) async {
      serverReplies['/api/bookings/mine'] = {'success': true, 'bookings': [_booking]};
      serverDelay = _slow;
      await _open(tester, const MyBookingsScreen());
      final skeleton = tester.getRect(find.byType(CxBookingCardSkeleton).first);
      expect(find.text('Upcoming'), findsOneWidget); // filters already in place
      await _arrive(tester);
      expect(find.byType(CxBookingCardSkeleton), findsNothing);
      final real = tester.getRect(_type('_BookingCard').first);
      debugPrint('booking: skeleton $skeleton real $real');
      expect(skeleton.top, moreOrLessEquals(real.top, epsilon: 4));
      expect(skeleton.height, moreOrLessEquals(real.height - 10, epsilon: 20)); // 10 = gap under a card; the wide
      // test font also wraps the date in its box (15 px)
    });

    screenTest('report card, then the report inside', (tester) async {
      serverReplies['/api/bookings/mine'] = {'success': true, 'bookings': [_booking]};
      serverReplies['/api/bookings/501/results'] = {
        'success': true,
        'results': [{'result_id': 9, 'test_name': 'CBC', 'report_url': '/r.pdf', 'released_at': '2026-12-21'}],
      };
      serverDelay = _slow;
      await _open(tester, const ReportsScreen());
      final skeleton = tester.getRect(find.byType(CxReportCardSkeleton).first);
      await _arrive(tester);
      Rect card(String text) => tester.getRect(find.ancestor(
          of: find.text(text), matching: find.byWidgetPredicate((w) => w is Container && w.margin != null)).first);
      final real = card('View Reports');
      debugPrint('report: skeleton $skeleton real $real');
      expect(skeleton.top, moreOrLessEquals(real.top, epsilon: 4));
      expect(skeleton.height, moreOrLessEquals(real.height - 12, epsilon: 4));

      await tester.tap(find.text('View Reports'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      final file = tester.getRect(find.byType(CxReportFileSkeleton).first);
      await _arrive(tester);
      final realFile = card('Download');
      debugPrint('file: skeleton $file real $realFile');
      expect(file.top, moreOrLessEquals(realFile.top, epsilon: 4));
      expect(file.height, moreOrLessEquals(realFile.height - 12, epsilon: 4));
    });

    screenTest('saved addresses, with and without "Set as Default"', (tester) async {
      Map<String, Object?> addr(int id) => {
            'address_id': id, 'label': 'Home', 'full_address': 'Lake Road', 'city': 'Chennai', 'is_default': id == 1 ? 1 : 0,
          };
      serverReplies['/api/addresses'] = {'success': true, 'addresses': [addr(1), addr(2)]};
      serverDelay = _slow;
      await _open(tester, const SavedAddressesScreen());
      final skeletons = [for (var i = 0; i < 2; i++) tester.getRect(find.byType(CxAddressCardSkeleton).at(i))];
      await _arrive(tester);
      for (var i = 0; i < 2; i++) {
        final real = tester.getRect(_type('_AddressCard').at(i));
        debugPrint('address $i: skeleton ${skeletons[i]} real $real');
        expect(skeletons[i].top, moreOrLessEquals(real.top, epsilon: 4));
        expect(skeletons[i].height, moreOrLessEquals(real.height, epsilon: 4));
      }
    });

    screenTest('catalogue rows', (tester) async {
      serverReplies['/api/tests'] = {'success': true, 'data': [_test('1'), _test('2')], 'total': 2, 'hasMore': false};
      serverDelay = _slow;
      await _open(tester, _catalogue());
      final skeleton = tester.getRect(find.byType(CxSkeletonRow).first);
      await _arrive(tester);
      final real = tester.getRect(_type('_TestCard').first);
      debugPrint('catalogue: skeleton $skeleton real $real');
      expect(skeleton.top, moreOrLessEquals(real.top, epsilon: 4));
      expect(skeleton.height, moreOrLessEquals(real.height, epsilon: 4));
    });

    screenTest('test details rows', (tester) async {
      serverReplies['/api/tests/1/components'] = {
        'success': true, 'sections': [], 'flatItems': [{'testName': 'Haemoglobin'}, {'testName': 'RBC'}],
      };
      serverDelay = _slow;
      await _open(tester, Scaffold(body: _details(skeleton: true)));
      // From the title bar: the sheet itself grows upwards with its content.
      double below(Finder f) => tester.getRect(f).top - tester.getRect(find.text('Profile')).bottom;
      final skeleton = below(find.byType(CxTestDetailsSkeleton)) + 12;
      final left = tester.getRect(find.byType(SkeletonBox).first).left;
      await _arrive(tester);
      expect(left, tester.getRect(find.text('Haemoglobin')).left);
      final real = below(find.text('Haemoglobin'));
      debugPrint('details: skeleton $skeleton real $real');
      expect(skeleton, moreOrLessEquals(real, epsilon: 4));
    });
  });

  group('fits', () {
    for (final (width, scale) in [(320.0, 1.0), (320.0, 1.6), (412.0, 1.0), (900.0, 1.3)]) {
      testWidgets('every placeholder at $width px, text x$scale', (tester) async {
        tester.view.physicalSize = Size(width, 700);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        for (final w in <Widget>[
          CxSkeletonCardList(itemBuilder: (_, __) => const CxBookingCardSkeleton()),
          CxSkeletonCardList(itemBuilder: (_, __) => const CxReportCardSkeleton()),
          CxSkeletonCardList(itemBuilder: (_, __) => const CxReportFileSkeleton()),
          CxSkeletonCardList(itemBuilder: (_, i) => CxAddressCardSkeleton(hasAction: i > 0)),
          CxSkeletonCardList(itemBuilder: (_, __) => const CxTestCardSkeleton()),
          const CxSkeletonViewport(child: CxTestListSkeleton()),
          const CxSkeletonViewport(child: CxTestListSkeleton(style: CxTestRowStyle.sheet, count: 30)),
          const CxTestDetailsSkeleton(),
          const CxSlotGridSkeleton(),
          const CxSlotGridSkeleton(count: 6, spacing: 8, minHeight: 44, verticalPadding: 11, fontSize: 14),
        ]) {
          await tester.pumpWidget(MaterialApp(
            home: MediaQuery(
              data: MediaQueryData(size: Size(width, 700), textScaler: TextScaler.linear(scale)),
              child: Scaffold(body: w),
            ),
          ));
          await tester.pump(const Duration(milliseconds: 300));
          expect(tester.takeException(), isNull, reason: '$w');
        }
      });
    }
  });

  group('animation', () {
    testWidgets('one shimmer for a whole list of rows', (tester) async {
      await tester.pumpWidget(const MaterialApp(home: Scaffold(body: CxTestListSkeleton())));
      expect(find.byType(SkeletonShimmer), findsOneWidget);
    });

    testWidgets('reduced motion: nothing animates, so pumpAndSettle ends', (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: Scaffold(body: CxSkeletonCardList(itemBuilder: (_, __) => const CxBookingCardSkeleton())),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.byType(SkeletonShimmer), findsNothing);
      expect(find.byType(SkeletonBox), findsWidgets);
    });

    testWidgets('stops when the placeholder goes away', (tester) async {
      await tester.pumpWidget(const MaterialApp(home: Scaffold(body: CxTestListSkeleton())));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpWidget(const MaterialApp(home: Scaffold(body: Text('loaded'))));
      await tester.pumpAndSettle();
      expect(tester.hasRunningAnimations, isFalse);
    });
  });

  group('first load fails', () {
    screenTest('catalogue: Retry, not "No tests found"', (tester) async {
      serverMode = ServerMode.offline;
      await _open(tester, _catalogue());
      await settle(tester);
      expect(find.text("Couldn't load tests"), findsOneWidget);
      expect(find.text('No tests found'), findsNothing);
      serverMode = ServerMode.ok;
      serverReplies['/api/tests'] = {'success': true, 'data': [_test('1')], 'total': 1, 'hasMore': false};
      await tester.tap(find.text('Retry'));
      await settle(tester);
      expect(_type('_TestCard'), findsOneWidget);
    });

    screenTest('catalogue: a failed search does not show the old list as its result', (tester) async {
      serverReplies['/api/tests'] = {'success': true, 'data': [_test('1')], 'total': 1, 'hasMore': false};
      await _open(tester, _catalogue());
      await settle(tester);
      expect(_type('_TestCard'), findsOneWidget);
      serverMode = ServerMode.serverError;
      await tester.enterText(find.byType(TextField).first, 'thyroid');
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect(_type('_TestCard'), findsNothing);
      expect(find.text("Couldn't load tests"), findsOneWidget);
    });

    screenTest('test details: Retry for customers', (tester) async {
      serverMode = ServerMode.offline;
      await _open(tester, Scaffold(body: _details(skeleton: true)));
      await settle(tester);
      serverMode = ServerMode.ok;
      serverReplies['/api/tests/1/components'] = {'success': true, 'sections': [], 'flatItems': [{'testName': 'Haemoglobin'}]};
      await tester.tap(find.text('Retry'));
      await settle(tester);
      expect(find.text('Haemoglobin'), findsOneWidget);
    });

    screenTest('test details opened by a technician: exactly as before', (tester) async {
      serverMode = ServerMode.offline;
      serverDelay = _slow;
      await _open(tester, Scaffold(body: _details(skeleton: false)));
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.byType(CxTestDetailsSkeleton), findsNothing);
      await _arrive(tester);
      expect(find.text('Retry'), findsNothing);
      expect(find.text('Profile'), findsNothing);
    });

    screenTest('checkout slots: placeholder, then Retry', (tester) async {
      serverReplies['/api/slots'] = {
        'success': true,
        'slots': [{'time_slot_id': 5, 'slot_id': 1, 'label': '9 AM', 'time': '09:00', 'timeIntervals': []}],
      };
      // "Tomorrow" wraps in the test font only: ignore that overflow.
      final onError = FlutterError.onError;
      FlutterError.onError = (d) => '$d'.contains('overflowed') ? null : onError?.call(d);
      addTearDown(() => FlutterError.onError = onError);
      await _open(tester, CheckoutScreen(
        member: _member, cart: [TestModel.fromJson(_test('1'))], mode: 'Home Collection', branchId: 1,
      ));
      await settle(tester);
      serverMode = ServerMode.offline;
      serverDelay = _slow;
      await tester.tap(find.text('Tomorrow'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(CxSlotGridSkeleton), findsOneWidget);
      await _arrive(tester);
      expect(find.byType(CxRetryBanner), findsOneWidget);
      serverMode = ServerMode.ok;
      serverDelay = Duration.zero;
      await tester.tap(find.text('Retry'));
      await settle(tester);
      expect(find.byType(CxRetryBanner), findsNothing);
      expect(find.text('9 AM'), findsWidgets);
      FlutterError.onError = onError;
    });
  });
}

Widget _catalogue() => CustomerDashboardScreen(
      member: _member,
      initialDraft: BookingDraft(mode: 'Home Collection', modeChosen: true, city: 'Chennai', pincode: '600001'),
    );

Widget _details({required bool skeleton}) => TestDetailSheet(
      test: TestModel.fromJson({..._test('1', params: 2), 'test_code': 'P1', 'package_type': 'Group'}),
      inCart: false,
      onToggleCart: () {},
      skeletonLoading: skeleton,
    );
