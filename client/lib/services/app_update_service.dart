import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:in_app_update/in_app_update.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import 'package:microlab/constants/app_constants.dart';
import 'package:microlab/theme/app_theme.dart';

/// Result of the update check.
enum UpdateNeed { none, optional, required }

class UpdateCheck {
  final UpdateNeed need;
  final String? storeUrl;
  final String? message;
  const UpdateCheck(this.need, {this.storeUrl, this.message});
  static const none = UpdateCheck(UpdateNeed.none);
}

/// App update check (server: GET /api/app/version).
///
/// The server says, per platform, min_build (older builds MUST update) and
/// latest_build (older builds MAY update). This build's number is the "+N" in
/// pubspec's version. Any problem (offline, server down, web) → no prompt:
/// the app is never blocked because the check failed.
///
/// Update button: on Android, Google Play's in-app update when Play has the
/// new version (immediate for required, flexible for optional); otherwise —
/// iOS, sideloaded/debug builds, Play not ready — the store page opens.
class AppUpdateService {
  AppUpdateService._();

  static const _laterKey = 'app_update_later_until';
  static const _laterFor = Duration(hours: 24);

  static String? get _platform {
    if (kIsWeb) return null;
    switch (defaultTargetPlatform) {
      case TargetPlatform.android: return 'android';
      case TargetPlatform.iOS:     return 'ios';
      default:                     return null;
    }
  }

  /// Compares this build with the server's numbers. Never throws.
  static Future<UpdateCheck> check() async {
    final platform = _platform;
    if (platform == null) return UpdateCheck.none;
    try {
      final info  = await PackageInfo.fromPlatform();
      final build = int.tryParse(info.buildNumber) ?? 0;
      if (build <= 0) return UpdateCheck.none;

      final res = await http
          .get(Uri.parse('${AppConstants.serverUrl}/api/app/version'))
          .timeout(const Duration(seconds: 5));
      if (res.statusCode != 200) return UpdateCheck.none;

      final data = (jsonDecode(res.body) as Map<String, dynamic>)['data'] as Map<String, dynamic>?;
      final p    = data?[platform] as Map<String, dynamic>?;
      if (p == null) return UpdateCheck.none;

      final minBuild    = (p['min_build'] as num?)?.toInt() ?? 0;
      final latestBuild = (p['latest_build'] as num?)?.toInt() ?? 0;
      final storeUrl    = p['store_url'] as String?;
      final message     = data?['message'] as String?;
      debugPrint('[AppUpdate] build=$build min=$minBuild latest=$latestBuild');

      if (build < minBuild) {
        return UpdateCheck(UpdateNeed.required, storeUrl: storeUrl, message: message);
      }
      if (build < latestBuild && !await _snoozed()) {
        return UpdateCheck(UpdateNeed.optional, storeUrl: storeUrl, message: message);
      }
      return UpdateCheck.none;
    } catch (e) {
      debugPrint('[AppUpdate] check skipped: $e');
      return UpdateCheck.none;
    }
  }

  static Future<bool> _snoozed() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final until = prefs.getInt(_laterKey) ?? 0;
      return DateTime.now().millisecondsSinceEpoch < until;
    } catch (_) {
      return false;
    }
  }

  /// "Later" on the optional dialog: ask again after 24 hours.
  static Future<void> snooze() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_laterKey, DateTime.now().add(_laterFor).millisecondsSinceEpoch);
    } catch (_) {}
  }

  /// Starts the update: Play in-app update on Android when possible, else the store page.
  static Future<void> startUpdate(UpdateCheck check) async {
    if (_platform == 'android') {
      try {
        final info = await InAppUpdate.checkForUpdate();
        if (info.updateAvailability == UpdateAvailability.updateAvailable) {
          if (check.need == UpdateNeed.required && info.immediateUpdateAllowed) {
            final r = await InAppUpdate.performImmediateUpdate();
            if (r == AppUpdateResult.success) return;
          } else if (check.need == UpdateNeed.optional && info.flexibleUpdateAllowed) {
            final r = await InAppUpdate.startFlexibleUpdate();
            if (r == AppUpdateResult.success) {
              await InAppUpdate.completeFlexibleUpdate();   // installs and restarts the app
              return;
            }
            if (r == AppUpdateResult.userDeniedUpdate) return;
          }
        }
      } catch (e) {
        debugPrint('[AppUpdate] Play in-app update unavailable, opening the store: $e');
      }
    }
    await _openStore(check.storeUrl);
  }

  static Future<void> _openStore(String? url) async {
    if (url == null || url.isEmpty) return;
    try {
      await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
    } catch (e) {
      debugPrint('[AppUpdate] could not open the store: $e');
    }
  }

  /// Optional update: "New version available" with Later / Update.
  static Future<void> showOptionalDialog(BuildContext context, UpdateCheck check) {
    return showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Text('New version available'),
        content: Text(check.message ??
            'A new version of MicroLab is ready with improvements and fixes.'),
        actions: [
          TextButton(
            onPressed: () {
              snooze();
              Navigator.of(ctx).pop();
            },
            child: const Text('Later'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppColors.brandGreen),
            onPressed: () {
              Navigator.of(ctx).pop();
              startUpdate(check);
            },
            child: const Text('Update'),
          ),
        ],
      ),
    );
  }
}

/// Required update: blocks the app until it is updated. Back does nothing.
class UpdateRequiredScreen extends StatelessWidget {
  final UpdateCheck check;
  const UpdateRequiredScreen({super.key, required this.check});

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      child: Scaffold(
        backgroundColor: Colors.white,
        body: SafeArea(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 28),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Container(
                  width: 88,
                  height: 88,
                  decoration: BoxDecoration(
                    color: AppColors.brandGreen.withOpacity(0.1),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(Icons.system_update_rounded, size: 44, color: AppColors.brandGreen),
                ),
                const SizedBox(height: 24),
                const Text(
                  'Update required',
                  style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 10),
                Text(
                  check.message ?? 'A new version of MicroLab is needed to continue. Please update the app.',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 14.5, height: 1.45, color: Colors.grey.shade700),
                ),
                const SizedBox(height: 32),
                SizedBox(
                  width: double.infinity,
                  height: 50,
                  child: FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: AppColors.brandGreen,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                    ),
                    onPressed: () => AppUpdateService.startUpdate(check),
                    child: const Text('Update now', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
