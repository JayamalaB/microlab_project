// Manage Booking: what each section shows while loading, when its request
// fails, and when an old reply arrives late. The real screen against the fake
// server.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:microlab/models/technician_booking.dart';
import 'package:microlab/screens/technician/technician_booking_detail_screen.dart';
import 'package:microlab/services/api_service.dart';
import 'package:microlab/utils/refresh_helper.dart';
import 'package:microlab/widgets/tech/tech_widgets.dart';

import '../helpers/fake_server.dart';
import '../helpers/technician.dart';

const _booking = '/api/bookings/1';
const _items = '/api/bookings/1/items';
const _members = '/api/bookings/1/linked-patients';
const _memberItems = '/api/bookings/2/items';
const _docs = '/api/prescriptions/1';
const _charges = '/api/technicians/bookings/1/additional-charges';
const _photo = '/api/bookings/1/collection-photo';
const _family = '/api/technicians/booking-family';
const _billError = "We couldn't load the bill. Check the amount before collecting a payment.";
const _refreshed = 'Booking details refreshed';

Map<String, Object?> _item(int id, String name, int price) => {
      'booking_item_id': 100 + id, 'product_id': id, 'name': name, 'category': 'Test', 'price': '$price',
      'item_status': 'pending', 'doc_required': 0,
    };
Map<String, Object?> _bill({int total = 700, int paid = 0, String step = 'assigned'}) => {
      'success': true,
      'booking': {
        'payment_status': paid == 0 ? 'pending' : paid < total ? 'partial' : 'paid',
        'amount_paid': '$paid', 'total_amount': '$total', 'amount_due': '${total - paid}', 'collection_status': step,
      },
    };
Map<String, Object?> _doc(int id) => {
      'doc_id': id, 'file_path': 'http://x/$id.jpg', 'file_name': 'rx$id.jpg', 'created_at': '2026-12-01T10:00:00Z',
      'doc_status': 'pending_review', 'patient_id': 10, 'uploaded_by_role': 'customer',
    };

TechnicianBooking _job({String status = 'Confirmed', bool docRequired = false}) => TechnicianBooking(
      id: '1', bookingRef: 'BK1', patientId: 10, customerName: 'ASHA', customerPhone: '9000000000',
      address: '12 Lake Road', city: 'Chennai', pincode: '600001', date: DateTime.now(), timeSlot: '09:00 AM',
      testNames: const ['CBC'], mode: 'home', status: status, docRequired: docRequired,
    );

Future<void> _open(WidgetTester tester, {String status = 'Confirmed', bool docRequired = false}) async {
  ignoreOverflow();
  tester.view.physicalSize = const Size(1080, 6400); // every section on screen at once
  await tester.pumpWidget(
      MaterialApp(home: TechnicianBookingDetailScreen(booking: _job(status: status, docRequired: docRequired))));
}

Future<void> _refresh(WidgetTester tester) async {
  await tester.tap(find.byTooltip('Refresh'));
  await settle(tester);
}

/// Holds back the replies to GET [path] until they are released by hand.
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
    serverReplies.addAll({
      _booking: _bill(),
      _items: {'success': true, 'items': [_item(1, 'CBC', 400), _item(2, 'Lipid', 300)]},
      _members: {
        'success': true,
        'patients': [
          {'booking_id': 2, 'patient_id': 20, 'patient_name': 'Bala', 'total_amount': '250', 'amount_due': '250', 'payment_status': 'pending'},
        ],
      },
      _memberItems: {'success': true, 'items': [_item(3, 'Thyroid', 250)]},
      _docs: {'success': true, 'docs': [_doc(7)]},
      '/api/prescriptions/2': {'success': true, 'docs': []},
      _charges: {'success': true, 'charges': [], 'serviceChargeProductName': null, 'serviceCharge': null},
      _photo: {'success': true, 'doc': null},
      '/api/bookings/2/collection-photo': {'success': true, 'doc': null},
      _family: {'success': true, 'members': [{'patient_id': 30, 'patient_name': 'Chitra', 'relation': 'Mother'}]},
    });
  });

  group('first load', () {
    screenTest('loading: never "Fully Paid" or "Booking Paid"', (tester) async {
      serverDelay = const Duration(seconds: 1);
      await _open(tester);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Fully Paid'), findsNothing);
      expect(find.text('Booking Paid ✓'), findsNothing);
      expect(find.byType(TechBillSkeleton), findsOneWidget);
      expect(find.text('Loading bill…'), findsOneWidget); // the payment row
      expect(find.text('No tests on this booking yet.'), findsNothing);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1)); // the member's own tests
      await settle(tester);
      expect(find.text('Grand Total'), findsOneWidget);
      expect(find.text('₹950'), findsNWidgets(2)); // total and due: 700 + 250
      expect(find.text('Loading bill…'), findsNothing);
    });

    screenTest('really paid: says so', (tester) async {
      serverReplies[_booking] = _bill(paid: 700);
      serverReplies[_members] = {'success': true, 'patients': []};
      await _open(tester);
      await settle(tester);
      expect(find.text('Fully Paid'), findsOneWidget);
      expect(find.text('Booking Paid ✓'), findsOneWidget);
    });

    screenTest('everything fails: every section says so, and Retry loads it', (tester) async {
      serverMode = ServerMode.offline;
      await _open(tester);
      await settle(tester);
      expect(find.text(_billError), findsOneWidget);
      expect(find.text('Bill not loaded'), findsOneWidget);
      expect(find.text('Booking Paid ✓'), findsNothing);
      expect(find.text("We couldn't load the tests of this booking."), findsOneWidget);
      expect(find.text('No tests on this booking yet.'), findsNothing);
      expect(find.text("We couldn't load the family members of this visit."), findsOneWidget);
      expect(find.textContaining("We couldn't load the prescriptions."), findsOneWidget);
      serverMode = ServerMode.ok;
      while (find.text('Retry').evaluate().isNotEmpty) {
        await tester.tap(find.text('Retry').first);
        await settle(tester);
      }
      expect(find.text('CBC'), findsWidgets);
      expect(find.text('Thyroid'), findsOneWidget);
      expect(find.text('Grand Total'), findsOneWidget);
      expect(find.text('Uploaded by customer'), findsOneWidget);
    });

    screenTest("a member's tests fail: said on their card", (tester) async {
      failWhen((req) => req.url.path == _memberItems);
      await _open(tester);
      await settle(tester);
      expect(find.text("We couldn't load this member's tests."), findsOneWidget);
      serverHandler = null;
      await tester.tap(find.text('Retry'));
      await settle(tester);
      expect(find.text('Thyroid'), findsOneWidget);
    });

    screenTest('only the filter chips fail: the tests are still shown', (tester) async {
      failWhen((req) => req.url.path == '/api/tests/categories');
      await _open(tester);
      await settle(tester);
      expect(find.text('CBC'), findsWidgets);
    });

    screenTest('the photo check fails: says so, and a photo can still be taken', (tester) async {
      failWhen((req) => req.url.path == _photo);
      await _open(tester, status: 'Collection Started');
      await settle(tester);
      expect(find.text('Not loaded\nRetry'), findsOneWidget);
      expect(find.text('Take'), findsNWidgets(2));
      serverHandler = null;
      await tester.tap(find.text('Not loaded\nRetry'));
      await settle(tester);
      expect(find.text('Not loaded\nRetry'), findsNothing);
    });
  });

  group('refresh', () {
    for (final mode in [ServerMode.offline, ServerMode.serverError]) {
      screenTest('fails (${mode.name}): everything stays, and no "refreshed" message', (tester) async {
        await _open(tester);
        await settle(tester);
        serverMode = mode;
        await _refresh(tester);
        expect(find.text('CBC'), findsWidgets);
        expect(find.text('Thyroid'), findsOneWidget);
        expect(find.text('₹950'), findsNWidgets(2));
        expect(find.text('Uploaded by customer'), findsOneWidget);
        expect(find.text(_refreshed), findsNothing);
        expect(find.text(KeepDataRefresh.failMessage), findsOneWidget);
      });
    }

    screenTest('works: new data, each document once', (tester) async {
      await _open(tester);
      await settle(tester);
      serverReplies[_booking] = _bill(paid: 200, step: 'arrived');
      await _refresh(tester);
      expect(find.text(_refreshed), findsOneWidget);
      expect(find.text('₹750'), findsOneWidget); // due
      expect(find.text('Uploaded by customer'), findsOneWidget);
      // The next step is now a button too.
      expect(find.text('Collection Started').evaluate().length, greaterThan(find.text('Sample Collected').evaluate().length));
    });

    screenTest('"Refresh payment status" says how it went', (tester) async {
      await _open(tester);
      await settle(tester);
      serverMode = ServerMode.offline;
      await tester.tap(find.text('Refresh payment status'));
      await settle(tester);
      expect(find.text(KeepDataRefresh.failMessage), findsOneWidget);
      expect(find.text('₹950'), findsNWidgets(2));
    });
  });

  group('late replies', () {
    screenTest('an older bill never replaces a newer one', (tester) async {
      await _open(tester);
      await settle(tester);
      final held = _hold(_booking); // the bill and the journey step both read it
      await tester.tap(find.text('Refresh payment status'));
      await settle(tester);
      expect(held, hasLength(1));
      await tester.tap(find.byTooltip('Refresh'));
      await settle(tester);
      expect(held, hasLength(3));
      held[1].complete(jsonReply(_bill(paid: 700)));
      held[2].complete(jsonReply(_bill(paid: 700)));
      await settle(tester);
      expect(find.text('₹250'), findsWidgets);
      held[0].complete(jsonReply(_bill())); // asked for before the payment
      await settle(tester);
      expect(find.text('₹950'), findsOneWidget); // the total only
    });

    screenTest('a test removed during a refresh does not come back', (tester) async {
      await _open(tester);
      await settle(tester);
      final held = _hold(_items);
      await tester.tap(find.byTooltip('Refresh'));
      await settle(tester);
      expect(find.text('Lipid'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.close_rounded).at(find.byIcon(Icons.close_rounded).evaluate().length - 2)); // the last is the document
      await settle(tester);
      expect(serverCalls.where((c) => c.startsWith('DELETE')), ['DELETE $_items/102']);
      expect(find.text('Lipid'), findsNothing);
      held.first.complete(jsonReply(serverReplies[_items])); // still holds the test
      await settle(tester);
      expect(find.text('Lipid'), findsNothing);
      expect(held, hasLength(2)); // asked again, after the removal
      held.last.complete(jsonReply({'success': true, 'items': [_item(1, 'CBC', 400)]}));
      await settle(tester);
      expect(find.text('CBC'), findsWidgets);
      expect(find.text('Lipid'), findsNothing);
      expect(find.text(_refreshed), findsOneWidget);
    });

    screenTest('a step reached during a refresh is not taken back', (tester) async {
      await _open(tester, status: 'Destination Reached');
      serverReplies[_booking] = _bill(step: 'arrived');
      await settle(tester);
      final held = _hold(_booking);
      await tester.tap(find.byTooltip('Refresh'));
      await settle(tester);
      await tester.tap(find.text('Collection Started').last);
      await settle(tester);
      await tester.tap(find.text('Confirm'));
      await settle(tester);
      expect(find.text('Take'), findsWidgets); // the checklist and photos of this step
      for (final h in held) {
        h.complete(jsonReply(_bill(step: 'arrived')));
      }
      await settle(tester);
      expect(find.text('Take'), findsWidgets);
    });
  });

  group('sheets', () {
    screenTest('add test: a failed list says so, an empty one too', (tester) async {
      failWhen((req) => req.url.path == '/api/tests');
      await _open(tester);
      await settle(tester);
      await tester.tap(find.text('Add'));
      await settle(tester);
      expect(find.text("We couldn't load the test list."), findsOneWidget);
      expect(find.text('No tests found'), findsNothing);
      serverHandler = null;
      await tester.tap(find.text('Retry'));
      await settle(tester);
      expect(find.text('No tests found'), findsOneWidget);
    });

    screenTest("a member's add test sheet: a failed list says so", (tester) async {
      failWhen((req) => req.url.path == '/api/tests');
      await _open(tester);
      await settle(tester);
      await tester.tap(find.text('Add test'));
      await settle(tester);
      expect(find.text("We couldn't load the test list."), findsOneWidget);
      serverHandler = null;
      await tester.tap(find.text('Retry'));
      await settle(tester);
      expect(find.text('No tests found'), findsOneWidget);
    });

    screenTest('add member: a failed list says so, does not open the empty form', (tester) async {
      failWhen((req) => req.url.path == _family);
      await _open(tester);
      await settle(tester);
      await tester.tap(find.text('Add member'));
      await settle(tester);
      expect(find.textContaining("We couldn't load the family members. The person"), findsOneWidget);
      expect(find.text('Add new customer'), findsOneWidget); // still possible
      serverHandler = null;
      await tester.tap(find.text('Retry'));
      await settle(tester);
      expect(rich('hitra'), findsWidgets);
    });
  });

  test('ApiService: old loaders keep their behaviour, new ones report failure', () async {
    await http.runWithClient(() async {
      for (final mode in [ServerMode.serverError, ServerMode.offline]) {
        serverMode = mode;
        expect(await ApiService.getLinkedPatients(1), isEmpty);
        expect(await ApiService.getPrescriptions(1), isEmpty);
        expect(await ApiService.getBookingFamily(1), isEmpty);
        await expectLater(ApiService.getLinkedPatientsOrThrow(1), throwsA(anything));
        await expectLater(ApiService.getPrescriptionsOrThrow(1), throwsA(anything));
        await expectLater(ApiService.getBookingFamilyOrThrow(1), throwsA(anything));
      }
    }, () => fakeServer);
  });
}
