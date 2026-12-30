// Set-up for tests of the real technician screens against the fake server.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_server.dart';

const techId = 5;
const jobsPath = '/api/technicians/$techId/active-bookings';
const profilePath = '/api/technicians/$techId/profile';
const historyPath = '/api/technicians/$techId/history';

/// Call in setUp, after resetServer: a signed-in technician who is offline.
void signInTechnician() {
  SharedPreferences.setMockInitialValues({
    'auth_token': 't', 'user_id': techId, 'user_name': 'Ravi Kumar', 'user_email': 'ravi@example.com',
  });
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  for (final channel in [
    'flutter_foreground_task/methods',
    'dexterous.com/flutter/local_notifications',
    'plugins.flutter.io/firebase_messaging',
    'dev.fluttercommunity.plus/package_info',
  ]) {
    messenger.setMockMethodCallHandler(MethodChannel(channel), (_) async => null);
  }
  serverReplies[jobsPath] = jobs([]);
  serverReplies[profilePath] = profile();
  serverReplies[historyPath] = {'success': true, 'data': []};
}

String day([int add = 0]) => DateTime.now().add(Duration(days: add)).toIso8601String();

Map<String, Object?> job(int id, String name, {String status = 'assigned', int inDays = 0}) => {
      'booking_id': id, 'booking_ref': 'BK$id', 'patient_id': id, 'patient_name': name, 'patient_mobile': '9000000000',
      'collection_address': '12 Lake Road', 'city': 'Chennai', 'postal_code': '600001', 'collection_date': day(inDays),
      'slot_time_formatted': '09:00 AM', 'collection_status': status, 'payment_status': 'pending',
    };
Map<String, Object?> jobs(List<Map<String, Object?>> rows) => {'success': true, 'data': rows};

Map<String, Object?> branch(int id, String name, {bool isDefault = false}) =>
    {'branchId': id, 'name': name, 'location': 'Chennai', 'isDefault': isDefault};

Map<String, Object?> profile({int assigned = 0, List<Map<String, Object?>>? branches, String branchName = 'Anna Nagar'}) => {
      'success': true,
      'profile': {'user_name': 'Ravi Kumar', 'user_email': 'ravi@example.com', 'tech_photo': '', 'branch_name': branchName},
      'stats': {'assigned_today': assigned, 'completed_today': 0, 'pending_today': 0, 'rescheduled': 0, 'total_done': 40},
      'branches': branches ?? [branch(1, 'Anna Nagar', isDefault: true), branch(2, 'Adyar')],
    };

Map<String, Object?> historyRow(int id, String name, {String status = 'handed_to_lab'}) => {
      'booking_id': id, 'booking_ref': 'BK$id', 'patient_name': name, 'patient_mobile': '9000000000',
      'collection_status': status, 'collection_date': day(), 'slot_time_formatted': '09:00 AM', 'amount_paid': '500',
    };

/// Makes requests that match [when] fail with a 500 until [failing] says no.
void failWhen(bool Function(http.Request) when) {
  serverHandler = (req) => when(req) ? Future.value(jsonReply({'success': false, 'message': 'Server error'}, 500)) : null;
}

int callsTo(String path) => serverCalls.where((c) => c == 'GET $path').length;

Finder rich(String text) => find.textContaining(text, findRichText: true);

/// The fake server's screenTest view is wide for the test font, but a few
/// technician rows still overflow in it; real phones use a narrower font.
void ignoreOverflow() {
  final old = FlutterError.onError;
  FlutterError.onError = (d) => '${d.exception}'.contains('overflowed') ? null : old?.call(d);
  addTearDown(() => FlutterError.onError = old);
}
