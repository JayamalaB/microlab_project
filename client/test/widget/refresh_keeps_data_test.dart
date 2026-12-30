// A failed refresh must keep what is on screen: the real customer screens
// against a fake server that can be switched off.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:microlab/models.dart';
import 'package:microlab/screens/customer/customer_dashboard_screen.dart';
import 'package:microlab/screens/customer/customer_home_screen.dart';
import 'package:microlab/screens/customer/reports_screen.dart';
import 'package:microlab/screens/customer/saved_addresses_screen.dart';
import 'package:microlab/services/api_service.dart';
import 'package:microlab/utils/refresh_helper.dart';

import '../helpers/fake_server.dart';

const _addr = {'address_id': 7, 'label': 'My Home', 'full_address': '12 Lake Road', 'is_default': 1};
Map<String, Object?> _test(String id, String name) => {
      'id': id, 'name': name, 'type': 'single', 'category': 'General', 'description': '',
      'original_price': '500', 'final_price': '500', 'offer': 'no', 'doc_req': 0,
    };
final _booking = {
  'booking_id_num': 501, 'booking_ref': 'REF501', 'released_results_count': 1, 'booking_status': 'completed', 'booking_type': 'home_collection',
  'collection_date': '2026-12-20', 'patient_name': 'Asha', 'collection_city': 'Chennai',
  'test_items': '1:::CBC:::500:::test', 'total_amount': '500',
};
const _failText = KeepDataRefresh.failMessage;

void main() {
  setUp(() {
    resetServer();
  });

  group('ApiService: old loaders keep their behaviour, new ones report failure', () {
    Future<void> run(Future<void> Function() f) => http.runWithClient(f, () => fakeServer);

    test('server error: old → empty list, new → throws', () => run(() async {
          serverMode = ServerMode.serverError;
          expect(await ApiService.getAddresses(), isEmpty);
          expect(await ApiService.getPatients(), isEmpty);
          expect(await ApiService.getBookingResults(1), isEmpty);
          expect(await ApiService.getSliders('home'), isEmpty);
          expect(await ApiService.getPackageCategories(), isEmpty);
          final failed = throwsA(isA<ApiRequestFailed>());
          await expectLater(ApiService.getAddressesOrThrow(), failed);
          await expectLater(ApiService.getPatientsOrThrow(), failed);
          await expectLater(ApiService.getBookingResultsOrThrow(1), failed);
          await expectLater(ApiService.getSlidersOrThrow('home'), failed);
          await expectLater(ApiService.getPackageCategoriesOrThrow(), failed);
        }));

    test('offline: each old loader answers as it did before', () => run(() async {
          serverMode = ServerMode.offline;
          expect(await ApiService.getAddresses(), isEmpty);
          expect(await ApiService.getBookingResults(1), isEmpty);
          expect(await ApiService.getSliders('home'), isEmpty);
          // These two always threw when offline.
          await expectLater(ApiService.getPatients(), throwsA(isA<http.ClientException>()));
          await expectLater(ApiService.getPackageCategories(), throwsA(isA<http.ClientException>()));
        }));
  });

  group('Saved addresses', () {
    setUp(() => serverReplies['/api/addresses'] = {'success': true, 'addresses': [_addr]});

    for (final mode in [ServerMode.offline, ServerMode.serverError]) {
      screenTest('a failed pull (${mode.name}) keeps the list and says so every time', (tester) async {
        await tester.pumpWidget(const MaterialApp(home: SavedAddressesScreen()));
        await settle(tester);
        expect(find.text('12 Lake Road'), findsOneWidget);
        serverMode = mode;
        for (var i = 0; i < 2; i++) {
          await pullDown(tester, find.byType(ListView));
          expect(find.text('12 Lake Road'), findsOneWidget);
          expect(find.text(_failText), findsOneWidget);
          await tester.pump(const Duration(seconds: 10));
          await tester.pump(const Duration(seconds: 1));
          expect(find.text(_failText), findsNothing);
        }
      });
    }

    screenTest('first load fails: error with Retry, and Retry works', (tester) async {
      serverMode = ServerMode.offline;
      await tester.pumpWidget(const MaterialApp(home: SavedAddressesScreen()));
      await settle(tester);
      expect(find.text("Couldn't load addresses"), findsOneWidget);
      expect(find.text('No saved addresses'), findsNothing);
      serverMode = ServerMode.ok;
      await tester.tap(find.text('Retry'));
      await settle(tester);
      expect(find.text('12 Lake Road'), findsOneWidget);
    });

    screenTest('no addresses: the empty state, not an error', (tester) async {
      serverReplies['/api/addresses'] = {'success': true, 'addresses': []};
      await tester.pumpWidget(const MaterialApp(home: SavedAddressesScreen()));
      await settle(tester);
      expect(find.text('No saved addresses'), findsOneWidget);
    });
  });

  group('Test catalogue', () {
    Future<void> open(WidgetTester tester) async {
      serverReplies['/api/tests'] = {'success': true, 'data': [_test('1', 'CBC Test')], 'total': 1, 'hasMore': false};
      serverReplies['/api/tests/categories'] = {'success': true, 'data': [{'id': 1, 'name': 'Heart'}]};
      await tester.pumpWidget(MaterialApp(
        home: CustomerDashboardScreen(
          member: MemberModel(id: '1', name: 'Asha', mobile: '9000000000', gender: 'Female', location: '', address: ''),
          initialDraft: BookingDraft(mode: 'Home Collection', modeChosen: true, city: 'Chennai', pincode: '600001'),
        ),
      ));
      await settle(tester);
      expect(find.text('CBC Test'), findsOneWidget);
    }

    screenTest('a pull keeps the list while loading, then updates it', (tester) async {
      await open(tester);
      serverReplies['/api/tests'] = {'success': true, 'data': [_test('2', 'Lipid Test')], 'total': 1, 'hasMore': false};
      serverDelay = const Duration(seconds: 3);
      await tester.fling(find.text('CBC Test'), const Offset(0, 400), 1200);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('CBC Test'), findsOneWidget);
      expect(find.text('Loading tests…'), findsNothing);
      await tester.pump(const Duration(seconds: 3));
      await settle(tester);
      expect(find.text('Lipid Test'), findsOneWidget);
      expect(find.text('CBC Test'), findsNothing);
    });

    screenTest('a failed pull keeps the tests and the categories', (tester) async {
      await open(tester);
      serverMode = ServerMode.serverError;
      await pullDown(tester, find.text('CBC Test'));
      expect(find.text('CBC Test'), findsOneWidget);
      expect(find.text('Heart'), findsOneWidget);
      expect(find.text(_failText), findsOneWidget);
    });
  });

  group('Report detail', () {
    Future<void> open(WidgetTester tester) async {
      serverReplies['/api/bookings/mine'] = {'success': true, 'bookings': [_booking]};
      serverReplies['/api/bookings/501/results'] = {
        'success': true,
        'results': [{'result_id': 9, 'test_name': 'CBC Report', 'report_url': '/r.pdf', 'source': 'upload'}],
      };
      await tester.pumpWidget(const MaterialApp(home: ReportsScreen()));
      await settle(tester);
    }

    Future<void> openDetail(WidgetTester tester) async {
      await tester.tap(find.text('View Reports'));
      await settle(tester);
      expect(find.text('Lab Report'), findsOneWidget);
    }

    screenTest('a failed pull keeps the reports', (tester) async {
      await open(tester);
      await openDetail(tester);
      expect(find.textContaining('CBC Report'), findsOneWidget);
      serverMode = ServerMode.offline;
      await pullDown(tester, find.textContaining('CBC Report'));
      expect(find.textContaining('CBC Report'), findsOneWidget);
      expect(find.text(_failText), findsOneWidget);
    });

    screenTest('first load fails: error with Retry, not "not available yet"', (tester) async {
      await open(tester);
      serverMode = ServerMode.offline;
      await openDetail(tester);
      expect(find.text("Couldn't load reports"), findsOneWidget);
      expect(find.text('Reports not available yet'), findsNothing);
      serverMode = ServerMode.ok;
      await tester.tap(find.text('Retry'));
      await settle(tester);
      expect(find.textContaining('CBC Report'), findsOneWidget);
    });
  });

  group('Home', () {
    void data() {
      serverReplies['/api/bookings/mine'] = {'success': true, 'bookings': [_booking]};
      serverReplies['/api/patients'] = {
        'success': true,
        'data': [{'patient_id': 1, 'name': 'Asha Kumar', 'relation': 'Self', 'mobile': '9000000000'}],
      };
    }

    const home = MaterialApp(home: CustomerHomeScreen(mobile: '9000000000'));

    screenTest('a failed pull keeps the member and the recent booking, one message', (tester) async {
      data();
      await tester.pumpWidget(home);
      await settle(tester);
      expect(find.textContaining('ASHA KUMAR', findRichText: true), findsWidgets);
      expect(find.textContaining('No bookings yet'), findsNothing);
      serverMode = ServerMode.serverError;
      await pullDown(tester, find.byType(CustomScrollView).first);
      expect(find.textContaining('ASHA KUMAR', findRichText: true), findsWidgets);
      expect(find.textContaining('No bookings yet'), findsNothing);
      expect(find.textContaining('Tap to retry', findRichText: true), findsNothing);
      expect(find.text(_failText), findsOneWidget);
    });

    screenTest('first load fails: tap to retry, not "No bookings yet"', (tester) async {
      data();
      serverMode = ServerMode.offline;
      await tester.pumpWidget(home);
      await settle(tester);
      expect(find.textContaining('No bookings yet'), findsNothing);
      expect(find.textContaining('Add member', findRichText: true), findsNothing);
      serverMode = ServerMode.ok;
      await tester.tap(find.textContaining("Couldn't load your bookings"));
      await settle(tester);
      expect(find.textContaining("Couldn't load your bookings"), findsNothing);
      await tester.tap(find.textContaining('Tap to retry', findRichText: true));
      await settle(tester);
      expect(find.textContaining('ASHA KUMAR', findRichText: true), findsWidgets);
    });
  });
}
