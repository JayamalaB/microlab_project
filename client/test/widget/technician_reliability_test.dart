// Technician Home, summary, History and Profile: what they show while loading
// and when a request fails. Real screens against the fake server.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:microlab/screens/technician/technician_dashboard_screen.dart';
import 'package:microlab/screens/technician/technician_history_screen.dart';
import 'package:microlab/screens/technician/technician_profile_screen.dart';
import 'package:microlab/services/api_service.dart';
import 'package:microlab/services/socket_service.dart';
import 'package:microlab/utils/refresh_helper.dart';
import 'package:microlab/widgets/tech/tech_summary_cards.dart';
import 'package:microlab/widgets/tech/tech_widgets.dart';

import '../helpers/fake_server.dart';
import '../helpers/technician.dart';

const _failText = KeepDataRefresh.failMessage;
const _jobsError = "Couldn't load your bookings";
const _summaryError = "We couldn't load the summary.";
const _home = MaterialApp(home: TechnicianDashboardScreen(mobile: '9000000000'));

Widget _scoped(Widget child) => MaterialApp(home: TechThemeScope(child: Scaffold(body: child)));

void main() {
  setUp(() {
    resetServer();
    signInTechnician();
  });

  group('Home', () {
    screenTest('first load: says it is loading, not "offline" or "no bookings"', (tester) async {
      serverReplies[jobsPath] = jobs([job(1, 'Asha')]);
      serverDelay = const Duration(seconds: 1);
      await tester.pumpWidget(_home);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(TechJobListSkeleton), findsOneWidget);
      expect(find.text('You are Offline'), findsNothing);
      expect(find.text('No pending bookings'), findsNothing);
      expect(find.text('Go Online'), findsOneWidget); // still reachable
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect(find.byType(TechJobListSkeleton), findsNothing);
      expect(rich('ASHA'), findsWidgets);
    });

    screenTest('really no bookings: the usual offline screen', (tester) async {
      await tester.pumpWidget(_home);
      await settle(tester);
      expect(find.text('You are Offline'), findsOneWidget);
      expect(find.text(_jobsError), findsNothing);
    });

    for (final mode in [ServerMode.offline, ServerMode.serverError]) {
      screenTest('first load fails (${mode.name}): error, and Retry loads the jobs', (tester) async {
        serverReplies[jobsPath] = jobs([job(1, 'Asha')]);
        serverMode = mode;
        await tester.pumpWidget(_home);
        await settle(tester);
        expect(find.text(_jobsError), findsOneWidget);
        expect(find.text('You are Offline'), findsNothing);
        final home = tester.state(find.byType(TechnicianDashboardScreen));
        serverMode = ServerMode.ok;
        await tester.tap(find.text('Retry').first);
        await settle(tester);
        expect(find.text(_jobsError), findsNothing);
        expect(rich('ASHA'), findsWidgets);
        expect(tester.state(find.byType(TechnicianDashboardScreen)), same(home));
      });
    }

    screenTest('a failed refresh keeps the jobs; the timer recovers', (tester) async {
      serverReplies[jobsPath] = jobs([job(1, 'Asha')]);
      await tester.pumpWidget(_home);
      await settle(tester);
      serverMode = ServerMode.offline;
      await pullDown(tester, rich('ASHA').first);
      expect(rich('ASHA'), findsWidgets);
      expect(find.text(_failText), findsOneWidget);
      expect(find.text(_jobsError), findsNothing);
      serverMode = ServerMode.ok;
      serverReplies[jobsPath] = jobs([job(1, 'Asha'), job(2, 'Bala')]);
      await tester.pump(const Duration(seconds: 61));
      await settle(tester);
      expect(rich('BALA'), findsWidgets);
    });

    screenTest('the filter hides jobs: says so, not an error', (tester) async {
      serverReplies[jobsPath] = jobs([job(1, 'Asha', inDays: 3)]);
      await tester.pumpWidget(_home);
      await settle(tester);
      expect(find.text('No bookings for Today'), findsOneWidget);
      expect(find.textContaining('1 pending booking is on other dates'), findsOneWidget);
    });

    screenTest('loading, failing and refreshing never touch the online state or remount Home', (tester) async {
      serverMode = ServerMode.offline;
      await tester.pumpWidget(_home);
      final home = tester.state(find.byType(TechnicianDashboardScreen));
      await settle(tester);
      serverMode = ServerMode.ok;
      serverReplies[jobsPath] = jobs([job(1, 'Asha')]);
      await tester.pump(const Duration(seconds: 61));
      await settle(tester);
      expect(rich('ASHA'), findsWidgets);
      expect(tester.state(find.byType(TechnicianDashboardScreen)), same(home));
      expect(SocketService.instance.isAvailable, isFalse);
      expect(find.text('Offline'), findsOneWidget);
    });
  });

  group('Summary cards', () {
    late ValueNotifier<(String, int)> input; // period, refresh tick
    setUp(() => input = ValueNotifier(('today', 0)));
    Widget cards() => _scoped(ValueListenableBuilder(
          valueListenable: input,
          builder: (_, v, __) => TechSummaryCards(period: v.$1, refreshTick: v.$2, onPeriodChanged: (_) {}),
        ));
    void byPeriod() {
      serverHandler = (req) => req.url.path == profilePath && serverMode == ServerMode.ok
          ? Future.value(jsonReply(profile(assigned: req.url.queryParameters['period'] == 'today' ? 11 : 77)))
          : null;
    }

    screenTest('first load fails: a message with Retry, no zeros', (tester) async {
      byPeriod();
      serverMode = ServerMode.serverError;
      await tester.pumpWidget(cards());
      await settle(tester);
      expect(find.text(_summaryError), findsOneWidget);
      expect(find.text('0'), findsNothing);
      serverMode = ServerMode.ok;
      await tester.tap(find.text('Retry'));
      await settle(tester);
      expect(find.text('11'), findsOneWidget);
      expect(find.text(_summaryError), findsNothing);
    });

    screenTest('another period fails: never shows the numbers of the old one', (tester) async {
      byPeriod();
      await tester.pumpWidget(cards());
      await settle(tester);
      expect(find.text('11'), findsOneWidget);
      serverMode = ServerMode.offline;
      input.value = ('this_week', 0);
      await settle(tester);
      expect(find.text('This Week'), findsOneWidget);
      expect(find.text('11'), findsNothing);
      expect(find.text(_summaryError), findsOneWidget);
      serverMode = ServerMode.ok;
      await tester.tap(find.text('Retry'));
      await settle(tester);
      expect(find.text('77'), findsOneWidget);
    });

    screenTest('a failed refresh keeps the numbers and offers Retry', (tester) async {
      byPeriod();
      await tester.pumpWidget(cards());
      await settle(tester);
      serverMode = ServerMode.offline;
      input.value = ('today', 1);
      await settle(tester);
      expect(find.text('11'), findsOneWidget);
      expect(find.text("Couldn't update the summary"), findsOneWidget);
      serverMode = ServerMode.ok;
      await tester.tap(find.text('Retry'));
      await settle(tester);
      expect(find.text('11'), findsOneWidget);
      expect(find.text("Couldn't update the summary"), findsNothing);
    });
  });

  group('History', () {
    late ValueNotifier<(int, int)> ticks; // tab opened, list out of date
    setUp(() {
      ticks = ValueNotifier((0, 0));
      serverReplies[historyPath] = {'success': true, 'data': [historyRow(1, 'Asha')]};
    });
    Widget history() => _scoped(ValueListenableBuilder(
          valueListenable: ticks,
          builder: (_, v, __) =>
              TechnicianHistoryScreen(mobile: '9', embedded: true, refreshTick: v.$1, outdatedTick: v.$2),
        ));

    screenTest('opening the tab again and again: no extra requests', (tester) async {
      await tester.pumpWidget(history());
      ticks.value = (1, 0); // while the first load runs
      await settle(tester);
      ticks.value = (2, 0);
      await settle(tester);
      ticks.value = (3, 0);
      await settle(tester);
      expect(callsTo(historyPath), 1);
    });

    screenTest('a finished job is there the next time the tab opens', (tester) async {
      await tester.pumpWidget(history());
      await settle(tester);
      serverReplies[historyPath] = {'success': true, 'data': [historyRow(1, 'Asha'), historyRow(2, 'Bala')]};
      ticks.value = (0, 1);
      await settle(tester);
      expect(callsTo(historyPath), 1); // only when it is opened
      ticks.value = (1, 1);
      await settle(tester);
      expect(callsTo(historyPath), 2);
      expect(rich('BALA'), findsWidgets);
      expect(rich('ASHA'), findsWidgets);
    });

    screenTest('a failed reload keeps the records', (tester) async {
      await tester.pumpWidget(history());
      await settle(tester);
      serverMode = ServerMode.offline;
      ticks.value = (1, 1);
      await settle(tester);
      expect(rich('ASHA'), findsWidgets);
      expect(find.text(_failText), findsOneWidget);
    });

    screenTest('first load fails: error that can be pulled', (tester) async {
      serverMode = ServerMode.serverError;
      await tester.pumpWidget(history());
      await settle(tester);
      expect(find.text("Couldn't load history"), findsOneWidget);
      expect(find.text('No records yet'), findsNothing);
      serverMode = ServerMode.ok;
      await pullDown(tester, find.text("Couldn't load history"));
      expect(rich('ASHA'), findsWidgets);
    });

    screenTest('empty: no records at all, or none for the filter', (tester) async {
      serverReplies[historyPath] = {'success': true, 'data': []};
      await tester.pumpWidget(history());
      await settle(tester);
      expect(find.text('No records yet'), findsOneWidget);
      await tester.tap(find.text('Today'));
      await settle(tester);
      expect(find.text('No records for this period'), findsOneWidget);
    });

    screenTest('details: a failed load says so, and Retry works', (tester) async {
      ignoreOverflow();
      serverReplies['/api/bookings/1/items'] = {'success': true, 'items': [{'name': 'CBC', 'price': '500'}]};
      serverReplies['/api/bookings/1/collection-photo'] = {'success': true, 'doc': null};
      await tester.pumpWidget(history());
      await settle(tester);
      serverMode = ServerMode.offline;
      await tester.tap(rich('ASHA').first);
      await settle(tester);
      expect(find.text("We couldn't load the tests."), findsOneWidget);
      expect(find.text('No test details available'), findsNothing);
      expect(find.text('No collection photo captured'), findsNothing);
      serverMode = ServerMode.ok;
      await tester.tap(find.text('Retry').first);
      await settle(tester);
      expect(find.text('CBC'), findsOneWidget);
      expect(find.text("We couldn't load the photo."), findsOneWidget);
    });

    screenTest('opening the tab from Home reloads it', (tester) async {
      await tester.pumpWidget(_home);
      await settle(tester);
      expect(callsTo(historyPath), 1);
      await tester.tap(find.text('History').last);
      await settle(tester);
      expect(callsTo(historyPath), 1); // loaded a moment ago
      expect(rich('ASHA'), findsWidgets);
    });
  });

  group('Profile', () {
    late List<String> saved; // the form sent with each save
    setUp(() {
      saved = [];
      serverReplies['/api/technicians/branch-options'] = {
        'success': true,
        'data': [
          for (final (id, name) in [(1, 'Anna Nagar'), (2, 'Adyar'), (3, 'Tambaram')])
            {'branch_id': id, 'branch_name': name, 'city': 'Chennai'},
        ],
      };
    });
    bool profileFails = true;
    // Records what is saved; the profile (with the branches) can fail alone.
    void server() {
      serverHandler = (req) {
        if (req.method != 'GET') {
          saved.add(req.body);
          return Future.value(jsonReply({'success': true}));
        }
        return req.url.path == profilePath && profileFails ? Future.value(jsonReply({'success': false}, 500)) : null;
      };
    }

    Widget screen() => _scoped(TechnicianProfileScreen(mobile: '9000000000', embedded: true, onLogout: () {}));
    Future<void> edit(WidgetTester tester) async {
      await tester.tap(find.byTooltip('Edit profile'));
      await settle(tester);
    }

    Future<void> save(WidgetTester tester) async {
      await tester.ensureVisible(find.text('Save Changes'));
      await tester.tap(find.text('Save Changes'));
      await settle(tester);
    }

    screenTest('branches: loading, then the list', (tester) async {
      serverDelay = const Duration(seconds: 1);
      await tester.pumpWidget(screen());
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Ravi Kumar'), findsOneWidget); // known without the server
      expect(find.byType(TechBranchListSkeleton), findsOneWidget);
      expect(find.textContaining('No branch assigned'), findsNothing);
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect(find.byType(TechBranchListSkeleton), findsNothing);
      expect(find.text('Adyar'), findsOneWidget);
    });

    screenTest('branches fail: message, and Retry loads them', (tester) async {
      profileFails = true;
      server();
      await tester.pumpWidget(screen());
      await settle(tester);
      expect(find.text("We couldn't load your branches."), findsOneWidget);
      expect(find.text("Couldn't load"), findsOneWidget);
      profileFails = false;
      await tester.tap(find.text('Retry'));
      await settle(tester);
      expect(find.text('Adyar'), findsOneWidget);
    });

    screenTest('the server lost only the branch list: not "no branch assigned"', (tester) async {
      serverReplies[profilePath] = profile(branches: []);
      await tester.pumpWidget(screen());
      await settle(tester);
      expect(find.textContaining('No branch assigned'), findsNothing);
      expect(find.text("We couldn't load your branches."), findsOneWidget);
    });

    screenTest('really no branch: says so', (tester) async {
      serverReplies[profilePath] = profile(branches: [], branchName: '');
      await tester.pumpWidget(screen());
      await settle(tester);
      expect(find.textContaining('No branch assigned'), findsOneWidget);
    });

    screenTest('editing without branches: name is saved, branches are not sent', (tester) async {
      profileFails = true;
      server();
      await tester.pumpWidget(screen());
      await settle(tester);
      await edit(tester);
      expect(find.byType(Checkbox), findsNothing);
      expect(find.textContaining("so they can't be changed now"), findsOneWidget);
      await tester.enterText(find.byType(TextField).first, 'Ravi K');
      await save(tester);
      expect(saved, hasLength(1));
      expect(saved.single, contains('Ravi K'));
      expect(saved.single, isNot(contains('branch')));
    });

    screenTest('branches arrive while editing: the saved ones are ticked, typed text stays', (tester) async {
      profileFails = true;
      server();
      await tester.pumpWidget(screen());
      await settle(tester);
      await edit(tester);
      await tester.enterText(find.byType(TextField).first, 'Ravi K');
      profileFails = false;
      await tester.ensureVisible(find.text('Retry'));
      await tester.tap(find.text('Retry'));
      await settle(tester);
      expect(find.text('2 selected'), findsOneWidget);
      expect(find.text('Ravi K'), findsOneWidget);
      // Add a third: all three are sent.
      await tester.ensureVisible(find.text('Tambaram'));
      await tester.tap(find.text('Tambaram'));
      await tester.pump();
      await save(tester);
      expect(saved.single, contains('[1,2,3]'));
    });

    screenTest('a failed pull keeps the profile and says so', (tester) async {
      profileFails = false;
      server();
      await tester.pumpWidget(screen());
      await settle(tester);
      profileFails = true;
      await pullDown(tester, find.text('Ravi Kumar'));
      expect(find.text('Adyar'), findsOneWidget);
      expect(find.text(_failText), findsOneWidget);
    });
  });

  test('ApiService: old loaders keep their behaviour, new ones report failure', () async {
    await http.runWithClient(() async {
      for (final mode in [ServerMode.serverError, ServerMode.offline]) {
        serverMode = mode;
        expect(await ApiService.getBookingItems(1), isEmpty);
        expect(await ApiService.getCollectionProofPhoto(1), isNull);
        await expectLater(ApiService.getBookingItemsOrThrow(1), throwsA(anything));
        await expectLater(ApiService.getCollectionProofPhotoOrThrow(1), throwsA(anything));
      }
    }, () => fakeServer);
  });
}
