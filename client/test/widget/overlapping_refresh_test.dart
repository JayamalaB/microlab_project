// Reloads that overlap (Step 6) and the Edit Tests / Saved Addresses messages:
// the real customer screens against a fake server whose replies the test
// releases one by one.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:microlab/screens/customer/my_bookings_screen.dart';
import 'package:microlab/screens/customer/reports_screen.dart';
import 'package:microlab/screens/customer/saved_addresses_screen.dart';
import 'package:microlab/services/customer_refresh_notifier.dart';
import 'package:microlab/utils/refresh_helper.dart';
import 'package:microlab/widgets/customer/cx_widgets.dart';

import '../helpers/fake_server.dart';

const _noTests = 'No tests found';
const _failText = KeepDataRefresh.failMessage;
const _savedNotReloaded = "Your change is saved, but the list couldn't be refreshed. Pull down to try again.";

Map<String, Object?> _booking(int id, {String name = 'Asha', int patient = 1, String items = '1:::CBC:::500:::test'}) => {
      'booking_id_num': id, 'booking_ref': 'REF$id', 'reference_no': 'NO$id', 'released_results_count': 1,
      'booking_status': 'pending', 'booking_type': 'home_collection', 'collection_date': '2099-12-20',
      'patient_id': patient, 'patient_name': name, 'slot_label': '9 AM', 'test_items': items, 'total_amount': '500',
    };
Map<String, Object?> _bookings(List<Map<String, Object?>> rows) => {'success': true, 'bookings': rows};
Map<String, Object?> _test(String id, String name) => {
      'id': id, 'name': name, 'type': 'single', 'category': 'General', 'description': '',
      'original_price': '500', 'final_price': '500', 'offer': 'no', 'doc_req': 0,
    };
Map<String, Object?> _address(int id, {bool isDefault = false}) =>
    {'address_id': id, 'label': 'L$id', 'full_address': 'Road $id', 'is_default': isDefault ? 1 : 0};
Map<String, Object?> _addresses(List<Map<String, Object?>> rows) => {'success': true, 'addresses': rows};
final _error = {'success': false, 'message': 'Server error'};

/// Holds every GET of [path] until the test answers it.
List<Completer<http.Response>> _hold(String path) {
  final held = <Completer<http.Response>>[];
  serverHandler = (req) {
    if (req.method != 'GET' || req.url.path != path) return null;
    held.add(Completer<http.Response>());
    return held.last.future;
  };
  return held;
}

Finder _rich(String text) => find.textContaining(text, findRichText: true);

void main() {
  setUp(() {
    resetServer();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugin.csdcorp.com/speech_to_text'), (_) async => false);
  });

  // Both screens load the same list and listen to a push of their own kind.
  final screens = <String, ({Widget Function(ValueNotifier<int>) build, CustomerRefreshEvent push})>{
    'My Bookings': (
      build: (t) => MyBookingsScreen(refreshTrigger: t),
      push: CustomerRefreshEvent.bookingStatusChanged,
    ),
    'Reports': (
      build: (t) => ReportsScreen(refreshTrigger: t),
      push: CustomerRefreshEvent.reportReady,
    ),
  };
  screens.forEach((name, screen) {
    group(name, () {
      late ValueNotifier<int> tab;
      setUp(() => tab = ValueNotifier(0));

      Future<List<Completer<http.Response>>> open(WidgetTester tester, List<Map<String, Object?>> rows) async {
        final held = _hold('/api/bookings/mine');
        await tester.pumpWidget(MaterialApp(home: screen.build(tab)));
        await tester.pump();
        held[0].complete(jsonReply(_bookings(rows)));
        await settle(tester);
        return held;
      }

      screenTest('many refreshes at once: one request, then one follow-up with the live update', (tester) async {
        final held = await open(tester, [_booking(501)]);
        expect(_rich('ASHA'), findsWidgets);

        tab.value++;
        CustomerRefreshNotifier.instance.fire(screen.push);
        CustomerRefreshNotifier.instance.fire(screen.push);
        tab.value++;
        await settle(tester);
        expect(held, hasLength(2), reason: 'first load + one reload, however many asked');

        // The reply on its way is older than the pushes: the update is only in
        // the follow-up.
        held[1].complete(jsonReply(_bookings([_booking(501)])));
        await settle(tester);
        expect(held, hasLength(3));
        held[2].complete(jsonReply(_bookings([_booking(501, name: 'Updated')])));
        await settle(tester);
        expect(_rich('UPDATED'), findsWidgets);
        expect(_rich('ASHA'), findsNothing);
        expect(held, hasLength(3), reason: 'no reload without a request');
      });

      screenTest('a failed reload still runs the follow-up', (tester) async {
        final held = await open(tester, [_booking(501)]);
        tab.value++;
        CustomerRefreshNotifier.instance.fire(screen.push);
        await settle(tester);
        held[1].complete(jsonReply(_error, 500));
        await settle(tester);
        expect(_rich('ASHA'), findsWidgets);
        held[2].complete(jsonReply(_bookings([_booking(501, name: 'Updated')])));
        await settle(tester);
        expect(_rich('UPDATED'), findsWidgets);
      });

      screenTest('the selected patient stays selected', (tester) async {
        final rows = [_booking(501), _booking(502, name: 'Bala', patient: 2)];
        final held = await open(tester, rows);
        await tester.tap(find.byType(DropdownButton<String?>).first);
        await settle(tester);
        await tester.tap(find.text('BALA').last);
        await settle(tester);
        String? selected() => tester.widget<DropdownButton<String?>>(find.byType(DropdownButton<String?>).first).value;
        final before = selected();
        expect(before, isNotNull);
        tab.value++;
        tab.value++;
        await settle(tester);
        held[1].complete(jsonReply(_bookings(rows)));
        await settle(tester);
        held[2].complete(jsonReply(_bookings(rows)));
        await settle(tester);
        expect(selected(), before);
      });

      screenTest('leaving the screen during a reload: no follow-up, no error', (tester) async {
        final held = await open(tester, [_booking(501)]);
        tab.value++;
        tab.value++;
        await tester.pump();
        await tester.pumpWidget(const SizedBox());
        held[1].complete(jsonReply(_bookings([])));
        await settle(tester);
        expect(held, hasLength(2));
        expect(tester.takeException(), isNull);
      });
    });
  });

  group('Saved addresses', () {
    final two = [_address(1, isDefault: true), _address(2)];

    /// GETs are held; a change answers success.
    Future<List<Completer<http.Response>>> open(WidgetTester tester) async {
      final held = _hold('/api/addresses');
      await tester.pumpWidget(const MaterialApp(home: SavedAddressesScreen()));
      await tester.pump();
      held[0].complete(jsonReply(_addresses(two)));
      await settle(tester);
      return held;
    }

    Future<void> deleteSecond(WidgetTester tester) async {
      await tester.tap(find.byIcon(Icons.delete_outline_rounded).last);
      await settle(tester);
      await tester.tap(find.text('Delete').last);
      await tester.pump(const Duration(milliseconds: 500));
    }

    Future<void> pull(WidgetTester tester) async {
      unawaited(tester.widget<RefreshIndicator>(find.byType(RefreshIndicator)).onRefresh());
      await tester.pump();
    }

    bool isDefault(int id) => find
        .descendant(
          of: find.ancestor(of: find.text('L$id'), matching: find.byType(Row)).first,
          matching: find.text('Default'),
        )
        .evaluate()
        .isNotEmpty;

    screenTest('a refresh from before a delete does not bring the address back', (tester) async {
      final held = await open(tester);
      await pull(tester);
      expect(held, hasLength(2));
      await deleteSecond(tester);
      expect(find.text('Road 2'), findsNothing);
      expect(held, hasLength(2), reason: 'the reload waits for the one on its way');

      held[1].complete(jsonReply(_addresses(two))); // out of date
      await tester.pump();
      await tester.pump();
      expect(find.text('Road 2'), findsNothing);
      expect(held, hasLength(3));
      held[2].complete(jsonReply(_addresses([_address(1, isDefault: true), _address(3)])));
      await settle(tester);
      expect(find.text('Road 2'), findsNothing);
      expect(find.text('Road 3'), findsOneWidget);
    });

    screenTest('a refresh from before a set-default does not undo it', (tester) async {
      final held = await open(tester);
      await pull(tester);
      await tester.tap(find.text('Set as Default'));
      await tester.pump(const Duration(milliseconds: 100));
      expect(isDefault(2), isTrue);
      held[1].complete(jsonReply(_addresses(two))); // out of date
      await tester.pump();
      await tester.pump();
      expect(isDefault(2), isTrue);
      expect(isDefault(1), isFalse);
      held[2].complete(jsonReply(_addresses([_address(2, isDefault: true), _address(1)])));
      await settle(tester);
      expect(isDefault(2), isTrue);
    });

    screenTest('an outdated refresh that fails says nothing', (tester) async {
      final held = await open(tester);
      await pull(tester);
      await deleteSecond(tester);
      held[1].complete(jsonReply(_error, 500));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Address deleted successfully'), findsOneWidget);
      held[2].complete(jsonReply(_addresses([_address(1, isDefault: true)])));
      await tester.pump(const Duration(seconds: 3));
      await settle(tester);
      expect(find.text(_failText), findsNothing);
      expect(find.text(_savedNotReloaded), findsNothing);
    });

    for (final change in ['delete', 'set-default']) {
      screenTest('$change works but the reload fails: the success message, then a separate one', (tester) async {
        final held = await open(tester);
        final success = change == 'delete' ? 'Address deleted successfully' : 'Default address updated';
        if (change == 'delete') {
          await deleteSecond(tester);
        } else {
          await tester.tap(find.text('Set as Default'));
          await tester.pump(const Duration(milliseconds: 100));
        }
        held[1].complete(jsonReply(_error, 500));
        await tester.pump(const Duration(milliseconds: 500));
        expect(find.text(success), findsOneWidget);
        expect(find.text(_savedNotReloaded), findsNothing);
        await tester.pump(const Duration(seconds: 2));
        await settle(tester);
        expect(find.text(success), findsNothing);
        expect(find.text(_savedNotReloaded), findsOneWidget);
        expect(find.text(_failText), findsNothing);
        // The screen shows the change all the same.
        if (change == 'delete') {
          expect(find.text('Road 2'), findsNothing);
        } else {
          expect(isDefault(2), isTrue);
        }
        // A later pull that fails is an ordinary failed pull again.
        await tester.pump(const Duration(seconds: 5));
        await settle(tester);
        await pull(tester);
        held[2].complete(jsonReply(_error, 500));
        await settle(tester);
        expect(find.text(_failText), findsOneWidget);
      });
    }
  });

  group('Edit Tests', () {
    late bool catalogFails;
    late Duration catalogDelay;
    late List<Map<String, Object?>> known; // what the server returns for the booking's test ids
    setUp(() {
      catalogFails = false;
      catalogDelay = Duration.zero;
      known = [_test('1', 'CBC')];
    });

    Future<void> open(WidgetTester tester, {String items = '1:::CBC:::500:::test'}) async {
      final old = FlutterError.onError; // the test font is too wide for the booking sheet
      FlutterError.onError = (d) => '${d.exception}'.contains('overflowed') ? null : old?.call(d);
      addTearDown(() => FlutterError.onError = old);
      serverReplies['/api/bookings/mine'] = _bookings([_booking(501, items: items)]);
      serverHandler = (req) {
        if (req.url.path != '/api/tests') return null;
        final Object body;
        final query = req.url.queryParameters;
        if (query.containsKey('ids')) {
          body = {'success': true, 'data': known};
        } else if (catalogFails) {
          return Future.delayed(catalogDelay, () => jsonReply(_error, 500));
        } else {
          body = {'success': true, 'data': [_test('2', 'Lipid')], 'total': 1, 'hasMore': false};
        }
        return Future.delayed(catalogDelay, () => jsonReply(body));
      };
      await tester.pumpWidget(const MaterialApp(home: MyBookingsScreen()));
      await settle(tester);
      await tester.tap(find.text('View'));
      await settle(tester);
      final edit = find.text('Edit Tests / Packages');
      await tester.scrollUntilVisible(edit, 200, scrollable: find.byType(Scrollable).last);
      await tester.tap(edit);
      await settle(tester);
      FlutterError.onError = old;
    }

    Finder checked() => find.byIcon(Icons.check_circle_rounded);
    Future<void> search(WidgetTester tester, String text) async {
      await tester.enterText(find.byType(TextField).last, text);
      await tester.pump(const Duration(milliseconds: 500));
      await settle(tester);
    }

    screenTest('Retry shows loading cards, never "No tests found"', (tester) async {
      await open(tester);
      catalogFails = true;
      await search(tester, 'lip');
      expect(find.text("Couldn't load tests"), findsOneWidget);
      catalogFails = false;
      catalogDelay = const Duration(seconds: 2);
      await tester.tap(find.text('Retry'));
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 150));
        expect(find.text(_noTests), findsNothing);
        expect(find.byType(CxTestCardSkeleton), findsWidgets);
      }
      await settle(tester);
      expect(_rich('Lipid'), findsOneWidget);
      expect(find.byType(CxTestCardSkeleton), findsNothing);
      await search(tester, '');
      expect(checked(), findsOneWidget); // the booking's test, still selected
    });

    screenTest('only the catalogue fails: the booking tests, a message and Retry', (tester) async {
      catalogFails = true;
      await open(tester);
      expect(_rich('CBC'), findsWidgets);
      expect(checked(), findsOneWidget);
      expect(find.textContaining("couldn't load the other tests"), findsOneWidget);

      catalogFails = false;
      catalogDelay = const Duration(seconds: 1);
      await tester.tap(find.text('Retry'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(checked(), findsOneWidget);
      expect(find.byType(CxTestCardSkeleton), findsWidgets);
      await settle(tester);
      expect(find.textContaining("couldn't load the other tests"), findsNothing);
      expect(find.byType(CxTestCardSkeleton), findsNothing);
      expect(_rich('Lipid'), findsOneWidget);
      expect(checked(), findsOneWidget);
    });

    screenTest('a booking test unticked by mistake can be ticked again', (tester) async {
      catalogFails = true;
      await open(tester);
      await tester.tap(checked());
      await tester.pump();
      expect(checked(), findsNothing);
      expect(find.text('Select at least one test'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.circle_outlined));
      await tester.pump();
      expect(checked(), findsOneWidget);
      expect(find.textContaining('Update Booking'), findsOneWidget);
    });

    screenTest('a failed search does not show the matches of an older one', (tester) async {
      await open(tester);
      expect(_rich('Lipid'), findsOneWidget);
      catalogFails = true;
      await search(tester, 'thyroid');
      expect(_rich('Lipid'), findsNothing);
      expect(find.text("Couldn't load tests"), findsOneWidget);
    });

    screenTest('a booked test that left the catalogue stays selected', (tester) async {
      await open(tester, items: '1:::CBC:::300:::test|||9:::Old Test:::200:::test');
      expect(_rich('Old Test'), findsWidgets);
      expect(checked(), findsNWidgets(2));
    });
  });
}
