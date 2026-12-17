import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:microlab/utils/app_messages.dart';

/// Public privacy policy (also entered in App Store Connect / Play Console).
const String kPrivacyPolicyUrl = 'https://www.microlabindia.com/privacy-policy/';

/// Opens the privacy policy in an in-app browser (Safari view on iOS).
Future<void> openPrivacyPolicy(BuildContext context) async {
  final ok = await launchUrl(Uri.parse(kPrivacyPolicyUrl),
      mode: LaunchMode.inAppBrowserView);
  if (!ok && context.mounted) {
    AppMessages.error(context, 'Could not open the Privacy Policy.');
  }
}
