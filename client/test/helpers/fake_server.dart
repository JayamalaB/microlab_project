// A fake MicroLab server for tests of the real customer screens: replies are
// set per path, and it can be slow, offline or answering 500.
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum ServerMode { ok, offline, serverError }

ServerMode serverMode = ServerMode.ok;
Duration serverDelay = Duration.zero;
Map<String, Object?> serverReplies = {};
List<String> serverCalls = [];

/// Answers a request itself (e.g. when a test releases it); null = as usual.
Future<http.Response>? Function(http.Request req)? serverHandler;

http.Response jsonReply(Object? body, [int status = 200]) =>
    http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json; charset=utf-8'});

// One client for the whole file: ApiService keeps the first one it creates.
final fakeServer = MockClient((req) async {
  serverCalls.add('${req.method} ${req.url.path}');
  final own = serverHandler?.call(req);
  if (own != null) return own;
  if (serverDelay > Duration.zero) await Future<void>.delayed(serverDelay);
  switch (serverMode) {
    case ServerMode.offline:
      throw http.ClientException('Connection refused');
    case ServerMode.serverError:
      return http.Response('{"success":false,"message":"Server error"}', 500);
    case ServerMode.ok:
      final body = serverReplies[req.url.path] ?? {'success': true, 'data': []};
      return jsonReply(body);
  }
});

void screenTest(String name, Future<void> Function(WidgetTester) body) {
  testWidgets(name, (tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 1.8; // wide: the test font is wider than the real one
    addTearDown(tester.view.reset);
    await http.runWithClient(() => body(tester), () => fakeServer);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });
}

// Not pumpAndSettle: skeletons and spinners never settle.
Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 150));
  }
}

Future<void> pullDown(WidgetTester tester, Finder at) async {
  await tester.fling(at, const Offset(0, 400), 1200);
  await settle(tester);
}

/// Call in setUp.
void resetServer() {
  SharedPreferences.setMockInitialValues({'auth_token': 't', 'user_name': 'Asha'});
  serverMode = ServerMode.ok;
  serverDelay = Duration.zero;
  serverCalls = [];
  serverReplies = {};
  serverHandler = null;
}
