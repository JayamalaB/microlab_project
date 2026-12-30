// Profile and Family Members: skeleton, error with Retry and pull-to-refresh.
// My Bookings and Reports: pulls from the error screen and from the filters.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:microlab/models.dart';
import 'package:microlab/screens/customer/customer_home_screen.dart';
import 'package:microlab/screens/customer/my_bookings_screen.dart';
import 'package:microlab/screens/customer/profile_screen.dart';
import 'package:microlab/screens/customer/reports_screen.dart';
import 'package:microlab/utils/refresh_helper.dart';
import 'package:microlab/widgets/customer/cx_widgets.dart';

import '../helpers/fake_server.dart';

Map<String, Object?> _patient(int id, String name, String relation) =>
    {'patient_id': id, 'name': name, 'relation': relation, 'mobile': '900000000$id', 'gender': 'Male'};
final _booking = {
  'booking_id_num': 501, 'booking_ref': 'REF501', 'released_results_count': 1, 'booking_status': 'pending',
  'booking_type': 'home_collection', 'collection_date': '2099-12-20', 'patient_id': 1, 'patient_name': 'Asha',
  'slot_label': '9 AM', 'test_items': '1:::CBC:::500:::test', 'total_amount': '500',
};
MemberModel _member(String id, String name) =>
    MemberModel(id: id, name: name, mobile: '9000000000', gender: 'Male', location: '', address: '', relation: 'Son');

int _calls(String path) => serverCalls.where((c) => c == 'GET $path').length;

void main() {
  setUp(resetServer);

  group('Home → Profile', () {
    const failed = "We couldn't load your profile. Check your internet and try again.";
    setUp(() {
      serverReplies['/api/patients'] = {
        'success': true,
        'data': [_patient(0, 'Asha', 'Self'), _patient(2, 'Bala', 'Son')],
      };
      serverReplies['/api/bookings/mine'] = {'success': true, 'bookings': []};
    });

    Future<void> openProfile(WidgetTester tester) async {
      await tester.pumpWidget(const MaterialApp(home: CustomerHomeScreen(mobile: '9000000000')));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.text('Profile').last);
      await tester.pump(const Duration(milliseconds: 300));
    }

    screenTest('skeleton while loading, then the details', (tester) async {
      serverDelay = const Duration(seconds: 1);
      await openProfile(tester);
      final skeletons = find.descendant(of: find.byType(ProfileScreen), matching: find.byType(CxShimmer));
      expect(skeletons, findsWidgets);
      expect(find.text('+91 9000000000'), findsOneWidget); // known without the server
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect(skeletons, findsNothing);
      expect(find.descendant(of: find.byType(ProfileScreen), matching: find.text('ASHA')), findsOneWidget);
    });

    screenTest('first load fails: a message, and Retry shows the skeleton then the details', (tester) async {
      serverMode = ServerMode.offline;
      await openProfile(tester);
      await settle(tester);
      expect(find.text(failed), findsOneWidget);
      serverMode = ServerMode.ok;
      serverDelay = const Duration(seconds: 1);
      await tester.tap(find.text('Retry'));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text(failed), findsNothing);
      expect(find.descendant(of: find.byType(ProfileScreen), matching: find.byType(CxShimmer)), findsWidgets);
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect(find.descendant(of: find.byType(ProfileScreen), matching: find.text('ASHA')), findsOneWidget);
    });

    screenTest('Family Members after a failed load: Retry loads them, without the account holder', (tester) async {
      serverMode = ServerMode.offline;
      await openProfile(tester);
      await settle(tester);
      await tester.tap(find.text('Family Members'));
      await settle(tester);
      expect(find.text("Couldn't load family members"), findsOneWidget);
      expect(find.text('No family members added yet'), findsNothing);
      serverMode = ServerMode.ok;
      await tester.tap(find.text('Retry').last);
      await settle(tester);
      expect(find.text('BALA'), findsOneWidget);
      expect(find.descendant(of: find.byType(FamilyMembersScreen), matching: find.text('ASHA')), findsNothing);
    });
  });

  group('Family Members', () {
    late List<Completer<List<MemberModel>>> reloads;
    setUp(() => reloads = []);

    Widget screen({List<MemberModel> members = const [], bool loaded = true}) => MaterialApp(
          home: FamilyMembersScreen(
            initialMembers: members,
            initiallyLoaded: loaded,
            selfId: '1',
            onAdd: () async => _member('9', 'NEW'),
            onEdit: (m) async => null,
            onRemove: (m) async => true,
            onReload: () {
              reloads.add(Completer());
              return reloads.last.future;
            },
          ),
        );
    Future<void> pull(WidgetTester tester) async {
      await tester.flingFrom(const Offset(300, 300), const Offset(0, 400), 1500);
      await settle(tester);
    }

    screenTest('not loaded yet: skeleton, then the members', (tester) async {
      await tester.pumpWidget(screen(loaded: false));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(CxMemberCardSkeleton), findsWidgets);
      final skeleton = tester.getRect(find.byType(CxMemberCardSkeleton).first);
      reloads[0].complete([_member('2', 'BALA')]);
      await settle(tester);
      expect(find.byType(CxMemberCardSkeleton), findsNothing);
      final card = tester.getRect(find.ancestor(of: find.text('BALA'), matching: find.byType(InkWell)).first);
      debugPrint('member card $card skeleton $skeleton');
      expect(card.top, closeTo(skeleton.top, 2));
    });

    screenTest('a pull updates the list; a failed one keeps it and says so', (tester) async {
      await tester.pumpWidget(screen(members: [_member('2', 'BALA')]));
      await pull(tester);
      reloads[0].complete([_member('2', 'BALA'), _member('3', 'CHITRA')]);
      await settle(tester);
      expect(find.text('CHITRA'), findsOneWidget);
      await pull(tester);
      reloads[1].completeError(http.ClientException('offline'));
      await settle(tester);
      expect(find.text('CHITRA'), findsOneWidget);
      expect(find.text(KeepDataRefresh.failMessage), findsOneWidget);
    });

    screenTest('the empty screen can be pulled', (tester) async {
      await tester.pumpWidget(screen());
      expect(find.text('No family members added yet'), findsOneWidget);
      await pull(tester);
      reloads[0].complete([_member('2', 'BALA')]);
      await settle(tester);
      expect(find.text('BALA'), findsOneWidget);
    });

    screenTest('a reload from before a remove does not bring the member back', (tester) async {
      await tester.pumpWidget(screen(members: [_member('2', 'BALA'), _member('3', 'CHITRA')]));
      await pull(tester);
      await tester.tap(find.byTooltip('Remove').last);
      await tester.pump();
      expect(find.text('CHITRA'), findsNothing);
      reloads[0].complete([_member('2', 'BALA'), _member('3', 'CHITRA')]); // out of date
      await settle(tester);
      expect(find.text('CHITRA'), findsNothing);
      expect(reloads, hasLength(2));
      reloads[1].complete([_member('2', 'BALA')]);
      await settle(tester);
      expect(find.text('BALA'), findsOneWidget);
      expect(find.text('CHITRA'), findsNothing);
    });

    screenTest('adding a member while the list could not load reloads it', (tester) async {
      await tester.pumpWidget(screen(loaded: false));
      reloads[0].completeError(http.ClientException('offline'));
      await settle(tester);
      expect(find.text("Couldn't load family members"), findsOneWidget);
      await tester.tap(find.text('Add'));
      await tester.pump(const Duration(milliseconds: 100));
      reloads[1].complete([_member('2', 'BALA'), _member('9', 'NEW')]);
      await settle(tester);
      expect(find.text('BALA'), findsOneWidget);
      expect(find.text('NEW'), findsOneWidget);
    });
  });

  for (final (name, screen) in [('My Bookings', const MyBookingsScreen()), ('Reports', const ReportsScreen())]) {
    screenTest('$name: the error screen can be pulled', (tester) async {
      serverReplies['/api/bookings/mine'] = {'success': true, 'bookings': [_booking]};
      serverMode = ServerMode.offline;
      await tester.pumpWidget(MaterialApp(home: screen));
      await settle(tester);
      expect(find.byType(CxErrorState), findsOneWidget);
      serverMode = ServerMode.ok;
      await tester.flingFrom(const Offset(300, 500), const Offset(0, 500), 1500);
      await settle(tester);
      expect(find.byType(CxErrorState), findsNothing);
      expect(find.textContaining('ASHA', findRichText: true), findsWidgets);
    });
  }

  screenTest('My Bookings: a pull from the filters refreshes, and they stay on top when scrolling', (tester) async {
    serverReplies['/api/bookings/mine'] = {
      'success': true,
      'bookings': [for (var i = 0; i < 12; i++) {..._booking, 'booking_id_num': 600 + i, 'booking_ref': 'REF${600 + i}'}],
    };
    await tester.pumpWidget(const MaterialApp(home: MyBookingsScreen()));
    await settle(tester);
    final before = _calls('/api/bookings/mine');
    await tester.flingFrom(tester.getCenter(find.text('Upcoming').first), const Offset(0, 500), 1500);
    await settle(tester);
    expect(_calls('/api/bookings/mine'), before + 1);

    final top = tester.getTopLeft(find.text('Cancelled').first).dy;
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -900));
    await settle(tester);
    expect(find.text('12 bookings').hitTestable(), findsNothing); // scrolled away
    expect(tester.getTopLeft(find.text('Cancelled').first).dy, top);
    await tester.tap(find.text('Cancelled').first);
    await settle(tester);
    expect(find.text('No Cancelled bookings'), findsOneWidget);
  });
}
