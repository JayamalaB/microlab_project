import 'dart:convert';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'api_service.dart';
import 'booking_notification_service.dart';
import 'customer_refresh_notifier.dart';
import 'socket_service.dart';

// ─── FCM background handler ───────────────────────────────────────────────────
//
// Runs in a SEPARATE Dart isolate when the app is killed or backgrounded.
// Cannot access main-isolate singletons (SocketService, BookingNotificationService).
// Creates its own FlutterLocalNotificationsPlugin to show the booking notification.
//
// For this to be called, the server must send a DATA-ONLY FCM message
// (no "notification" field). If "notification" is present, FCM shows it
// automatically and this handler is NEVER invoked.
@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  final type = message.data['type'];

  if (type == 'preferred_assignment') {
    // The server's push carries its own visible notification, which Android
    // already shows in the background — showing ours too gave two of the
    // same. Only build one when the push has no visible part.
    if (message.notification != null) return;
    const channelId   = 'booking_requests';
    const channelName = 'Booking Requests';
    final plugin = FlutterLocalNotificationsPlugin();
    await plugin
        .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
        ?.createNotificationChannel(const AndroidNotificationChannel(
      channelId,
      channelName,
      description: 'Incoming booking request alerts for technicians',
      importance: Importance.max,
      playSound: true,
      enableVibration: true,
    ));
    await plugin.initialize(
      const InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
      ),
      onDidReceiveBackgroundNotificationResponse: onBackgroundNotificationAction,
    );
    final bookingId = message.data['bookingId']?.toString() ?? '';
    // "Ref No. 183114" from the server (Admin No. before the lab sync).
    final ref = message.data['refLabel']?.toString().trim() ?? '';
    final byAdmin = message.data['source'] == 'admin';
    await plugin.show(
      bookingId.hashCode,
      byAdmin ? 'Booking Assigned by Admin' : 'Booking Assigned',
      'You have been assigned ${ref.isEmpty ? 'a booking' : 'booking $ref'}. Open the app to view.',
      const NotificationDetails(
        android: AndroidNotificationDetails(
          channelId,
          channelName,
          importance: Importance.max,
          priority: Priority.max,
          playSound: true,
          enableVibration: true,
        ),
      ),
    );
    return;
  }

  if (type != 'booking_request') return;

  const channelId   = 'booking_requests';
  const channelName = 'Booking Requests';

  final plugin = FlutterLocalNotificationsPlugin();

  // Channel must be created in every isolate that shows notifications.
  await plugin
      .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
      ?.createNotificationChannel(const AndroidNotificationChannel(
    channelId,
    channelName,
    description: 'Incoming booking request alerts for phlebotomists',
    importance: Importance.max,
    playSound: true,
    enableVibration: true,
  ));

  await plugin.initialize(
    const InitializationSettings(
      android: AndroidInitializationSettings('@mipmap/ic_launcher'),
      // Background isolate — never prompt for permission from here.
      iOS: DarwinInitializationSettings(
        requestAlertPermission: false,
        requestBadgePermission: false,
        requestSoundPermission: false,
      ),
    ),
    onDidReceiveBackgroundNotificationResponse: onBackgroundNotificationAction,
  );

  // FCM data values are all strings — SocketBooking.fromJson handles this.
  final data    = Map<String, dynamic>.from(message.data);
  final booking = SocketBooking.fromJson(data);
  final name    = booking.patientName.isEmpty ? 'Patient' : booking.patientName;
  final address = booking.patientAddress.isEmpty ? 'Location pending' : booking.patientAddress;
  // Ref No. (lab) or Admin No. — never our internal booking id.
  final ref     = booking.refLabel;
  final heading = ref == null ? name : '$name · $ref';

  await plugin.show(
    booking.bookingId,
    'New Booking Request',
    heading,
    NotificationDetails(
      android: AndroidNotificationDetails(
        channelId,
        channelName,
        importance: Importance.max,
        priority: Priority.max,
        playSound: true,
        enableVibration: true,
        timeoutAfter: 40000,
        styleInformation: BigTextStyleInformation(
          '$heading\n'
          '📍 $address\n'
          '🕐 ${appointmentLabel(booking)}'
          '${booking.notes != null ? '\n📝 Note: ${booking.notes}' : ''}',
        ),
        actions: const [
          AndroidNotificationAction(
            'accept_booking',
            'Accept',
            showsUserInterface: true,
            cancelNotification: true,
          ),
          AndroidNotificationAction(
            'decline_booking',
            'Decline',
            // Declines without opening the app — handled in the background
            // by onBackgroundNotificationAction (REST decline).
            showsUserInterface: false,
            cancelNotification: true,
          ),
        ],
      ),
    ),
    payload: jsonEncode(data),
  );

  // Bridge to main isolate: SharedPreferences is the only cross-isolate
  // store available here. The main isolate reads and clears this on resume.
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('pending_fcm_booking', jsonEncode(data));
  } catch (_) {}
}

// ─── NotificationService ──────────────────────────────────────────────────────

class NotificationService {
  NotificationService._();
  static final NotificationService instance = NotificationService._();

  final _localNotifs = FlutterLocalNotificationsPlugin();

  static const _channelId        = 'booking_requests';
  static const _channelName      = 'Booking Requests';
  static const _updatesChannelId   = 'booking_updates';
  static const _updatesChannelName = 'Booking Updates';

  Future<void> initialize() async {
    final androidPlugin = _localNotifs
        .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();

    // HIGH-priority channel for technician booking request alerts.
    await androidPlugin?.createNotificationChannel(const AndroidNotificationChannel(
      _channelId,
      _channelName,
      description: 'Incoming booking request alerts for phlebotomists',
      importance: Importance.max,
      playSound: true,
      enableVibration: true,
    ));

    // Default-priority channel for customer booking status updates.
    await androidPlugin?.createNotificationChannel(const AndroidNotificationChannel(
      _updatesChannelId,
      _updatesChannelName,
      description: 'Booking confirmation and status updates',
      importance: Importance.defaultImportance,
      playSound: true,
    ));

    await _localNotifs.initialize(
      InitializationSettings(
        android: const AndroidInitializationSettings('@mipmap/ic_launcher'),
        // Required on iOS — without it initialize() throws and local
        // booking notifications never work. Requests alert/badge/sound
        // permission on first launch (Android asks via FCM below).
        iOS: DarwinInitializationSettings(
          // Accept / Decline buttons on the booking_request push — the server
          // sends aps.category = BOOKING_REQUEST. Both open the app, like
          // showsUserInterface on Android. Presses are handled in
          // AppDelegate.swift → BookingNotificationService.
          notificationCategories: [
            DarwinNotificationCategory(
              'BOOKING_REQUEST',
              actions: [
                DarwinNotificationAction.plain(
                  'accept_booking',
                  'Accept',
                  options: {DarwinNotificationActionOption.foreground},
                ),
                DarwinNotificationAction.plain(
                  'decline_booking',
                  'Decline',
                  options: {
                    DarwinNotificationActionOption.foreground,
                    DarwinNotificationActionOption.destructive,
                  },
                ),
              ],
            ),
          ],
        ),
      ),
      // Fires when user taps a notification or action button while app is running
      // (foreground or background). Does NOT fire for cold-start taps — handled
      // below via getNotificationAppLaunchDetails().
      onDidReceiveNotificationResponse: (response) {
        BookingNotificationService.instance.handleNotificationAction(response);
      },
      // Accept opens the app (main-isolate callback above). Decline doesn't
      // (showsUserInterface: false on Android): when the app isn't running it
      // lands here, in a background isolate, and declines over REST.
      onDidReceiveBackgroundNotificationResponse: onBackgroundNotificationAction,
    );

    // Cold-start: app was killed and user tapped the local notification.
    // onDidReceiveNotificationResponse does NOT fire in this case on Android —
    // the launch detail must be read explicitly before the dashboard mounts.
    final launchDetails = await _localNotifs.getNotificationAppLaunchDetails();
    if (launchDetails?.didNotificationLaunchApp == true) {
      final response = launchDetails!.notificationResponse;
      if (response != null) {
        BookingNotificationService.instance.handleNotificationAction(response);
      }
    }

    // Android 13+ explicit runtime permission.
    final settings = await FirebaseMessaging.instance.requestPermission(
      alert: true,
      badge: true,
      sound: true,
    );
    debugPrint('[FCM] permission: ${settings.authorizationStatus}');

    // Foreground FCM messages (data-only — no notification field from server).
    FirebaseMessaging.onMessage.listen(_onForeground);

    // Keep token fresh if Firebase rotates it.
    FirebaseMessaging.instance.onTokenRefresh.listen((token) {
      SocketService.instance.updateFcmToken(token);
      ApiService.registerFcmToken(token);
      debugPrint('[FCM] token refreshed');
    });

    debugPrint('[FCM] NotificationService initialized');
  }

  // On iOS, getToken() throws apns-token-not-set until Apple has delivered
  // the APNs device token, which arrives a moment after launch. Wait for it
  // (up to ~10 s) before asking Firebase for the FCM token.
  Future<String?> _getFcmToken() async {
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      String? apns;
      for (var i = 0; i < 10 && apns == null; i++) {
        apns = await FirebaseMessaging.instance.getAPNSToken();
        if (apns == null) await Future.delayed(const Duration(seconds: 1));
      }
      debugPrint('[FCM] APNs token ${apns == null ? 'NOT available' : 'ready'}');
      if (apns == null) return null;
    }
    return FirebaseMessaging.instance.getToken();
  }

  // Call once after technician login.
  Future<void> loadToken() async {
    try {
      final token = await _getFcmToken();
      if (token != null) {
        SocketService.instance.updateFcmToken(token);
        // Logout clears the technician push token on the server, so send it
        // again now — pushes then work even before the technician goes online.
        await ApiService.registerFcmToken(token);
        debugPrint('[FCM] token loaded: ...${token.substring(token.length - 10)}');
      }
    } catch (e) {
      debugPrint('[FCM] getToken failed: $e');
    }
  }

  // Call once after customer login so the server can send push notifications.
  Future<void> loadCustomerToken() async {
    try {
      final token = await _getFcmToken();
      if (token != null) {
        await ApiService.registerFcmToken(token);
        debugPrint('[FCM] customer token registered');
      }
    } catch (e) {
      debugPrint('[FCM] loadCustomerToken failed: $e');
    }
  }

  // Fires when an FCM message arrives while the app is in FOREGROUND.
  // Android does not auto-show notification-type FCM messages in foreground —
  // we must call _localNotifs.show() manually.
  void _onForeground(RemoteMessage message) {
    final type = message.data['type'];

    if (type == 'preferred_assignment') {
      final bookingId = int.tryParse(message.data['bookingId']?.toString() ?? '') ?? 0;
      // "Ref No. 183114" from the server (Admin No. before the lab sync).
      final ref = message.data['refLabel']?.toString().trim() ?? '';
      final byAdmin = message.data['source'] == 'admin';
      // Show a simple heads-up notification (no Accept/Decline — already
      // assigned). Android doesn't show the server's notification while the
      // app is open, so show it here — with the server's exact text, so it
      // reads the same as in the background.
      _localNotifs.show(
        bookingId,
        message.notification?.title ?? (byAdmin ? 'Booking Assigned by Admin' : 'Booking Assigned'),
        message.notification?.body ??
            'You have been assigned ${ref.isEmpty ? 'a booking' : 'booking $ref'}'
            '${byAdmin ? ' by admin. Open the app to start the journey.' : '. No action needed.'}',
        const NotificationDetails(
          android: AndroidNotificationDetails(
            _channelId,
            _channelName,
            importance: Importance.max,
            priority: Priority.max,
            playSound: true,
            enableVibration: true,
          ),
        ),
      );
      // Trigger dashboard to refresh active bookings list immediately.
      BookingNotificationService.instance.firePreferredAssignment(bookingId, ref);
      return;
    }

    if (type == 'booking_request') {
      // If socket is connected, _listenToSocket() on the dashboard handles it
      // (overlay or notification) — skip to avoid duplicate heads-up.
      if (SocketService.instance.isConnected) return;
      final data    = Map<String, dynamic>.from(message.data);
      final booking = SocketBooking.fromJson(data);
      BookingNotificationService.instance.showBookingNotification(booking);
      return;
    }

    if (type == 'booking_cancelled') {
      final title = message.notification?.title ?? 'Booking Cancelled';
      final body  = message.notification?.body  ?? 'A booking has been cancelled.';
      _localNotifs.show(
        message.data['booking_id'].hashCode,
        title,
        body,
        const NotificationDetails(
          android: AndroidNotificationDetails(
            _updatesChannelId,
            _updatesChannelName,
            importance: Importance.high,
            priority: Priority.high,
            playSound: true,
            enableVibration: true,
          ),
        ),
      );
      return;
    }

    // Technician alerts from the server's reminder scheduler: "Upcoming
    // booking in 60 min" and "You're 5 / 10 minutes late". Same foreground
    // gap as booking_cancelled — Android only auto-shows these in the
    // background, so show them here too.
    if (type == 'booking_reminder' || type == 'booking_late_alert') {
      final isLate = type == 'booking_late_alert';
      final title = message.notification?.title ?? (isLate ? 'You\'re running late' : 'Upcoming booking');
      final body  = message.notification?.body  ??
          (isLate ? 'Start your journey now — the customer is waiting.' : 'You have a booking coming up soon.');
      _localNotifs.show(
        '${message.data['booking_id']}_$type'.hashCode,
        title,
        body,
        const NotificationDetails(
          android: AndroidNotificationDetails(
            _updatesChannelId,
            _updatesChannelName,
            importance: Importance.max,
            priority: Priority.high,
            playSound: true,
            enableVibration: true,
          ),
        ),
      );
      return;
    }

    if (type == 'booking_rescheduled') {
      final title = message.notification?.title ?? 'Booking Rescheduled';
      final body  = message.notification?.body  ?? 'A booking has been rescheduled. You are no longer assigned.';
      _localNotifs.show(
        message.data['booking_id'].hashCode,
        title,
        body,
        const NotificationDetails(
          android: AndroidNotificationDetails(
            _updatesChannelId,
            _updatesChannelName,
            importance: Importance.high,
            priority: Priority.high,
            playSound: true,
            enableVibration: true,
          ),
        ),
      );
      return;
    }

    if (type == 'booking_unassigned') {
      // Technician was released from a job — either the patient rescheduled
      // it, or the technician cancelled it themselves and it's being
      // re-dispatched to someone else. Same foreground-visibility gap as
      // booking_rescheduled: Android won't auto-show this while the app is
      // open, so it needs the same manual _localNotifs.show() here.
      final title = message.notification?.title ?? 'Booking Unassigned';
      final body  = message.notification?.body  ?? 'You are no longer assigned to this booking.';
      _localNotifs.show(
        message.data['booking_id'].hashCode,
        title,
        body,
        const NotificationDetails(
          android: AndroidNotificationDetails(
            _updatesChannelId,
            _updatesChannelName,
            importance: Importance.high,
            priority: Priority.high,
            playSound: true,
            enableVibration: true,
          ),
        ),
      );
      return;
    }

    if (type == 'refund_processed') {
      final title = message.notification?.title ?? 'Refund Initiated';
      final body  = message.notification?.body  ?? 'Your refund has been initiated and will be credited within 5–7 working days.';
      _localNotifs.show(
        message.data['booking_id']?.hashCode ?? 'refund_processed'.hashCode,
        title,
        body,
        const NotificationDetails(
          android: AndroidNotificationDetails(
            _updatesChannelId,
            _updatesChannelName,
            importance: Importance.high,
            priority: Priority.high,
            playSound: true,
            enableVibration: true,
          ),
        ),
      );
      CustomerRefreshNotifier.instance.fire(CustomerRefreshEvent.bookingStatusChanged);
      return;
    }

    if (type == 'report_ready') {
      final title = message.notification?.title ?? 'Report Ready';
      final body  = message.notification?.body  ?? 'Your lab report is ready. Tap to view.';
      _localNotifs.show(
        message.data['booking_id']?.hashCode ?? 'report_ready'.hashCode,
        title,
        body,
        const NotificationDetails(
          android: AndroidNotificationDetails(
            _updatesChannelId,
            _updatesChannelName,
            importance: Importance.high,
            priority: Priority.high,
            playSound: true,
            enableVibration: true,
          ),
        ),
      );
      CustomerRefreshNotifier.instance.fire(CustomerRefreshEvent.reportReady);
      return;
    }

    if (type == 'booking_confirmed' ||
        type == 'technician_assigned' ||
        type == 'technician_en_route' ||
        type == 'technician_arrived' ||
        type == 'sample_received_at_lab' ||
        type == 'results_released') {
      final title = message.notification?.title ?? 'Booking Update';
      final body  = message.notification?.body  ?? '';
      _localNotifs.show(
        message.data['booking_id'].hashCode,
        title,
        body,
        const NotificationDetails(
          android: AndroidNotificationDetails(
            _updatesChannelId,
            _updatesChannelName,
            importance: Importance.defaultImportance,
            priority: Priority.defaultPriority,
            playSound: true,
          ),
        ),
      );
      // Fire in-process bus so foregrounded screens reload immediately.
      final event = type == 'results_released'
          ? CustomerRefreshEvent.reportReady
          : CustomerRefreshEvent.bookingStatusChanged;
      CustomerRefreshNotifier.instance.fire(event);
    }
  }
}
