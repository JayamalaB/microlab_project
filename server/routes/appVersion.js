// ─────────────────────────────────────────────────────────────────────────────
// App update check — GET /api/app/version (public, no login).
// ─────────────────────────────────────────────────────────────────────────────
// The app (customer + technician, same build) calls this at start and compares
// its own build number (pubspec "version: x.y.z+BUILD") with:
//   min_build    — older builds MUST update: blocking "Update required" screen
//   latest_build — older builds MAY update: "New version available" (Later / Update)
//
// Set in server/.env — after each store release, raise the numbers and restart.
// No code change, no new build:
//   APP_ANDROID_MIN_BUILD=9          APP_ANDROID_LATEST_BUILD=10
//   APP_ANDROID_STORE_URL=https://play.google.com/store/apps/details?id=com.neuralarc.microlab
//   APP_IOS_MIN_BUILD=9              APP_IOS_LATEST_BUILD=10
//   APP_IOS_STORE_URL=https://apps.apple.com/app/id<APP_ID>
//   APP_UPDATE_MESSAGE=We've improved booking and payments. Please update.
// Unset → 0 → never asks for an update (safe default).
// ─────────────────────────────────────────────────────────────────────────────
const express = require('express');
const router  = express.Router();

const DEFAULT_ANDROID_URL = 'https://play.google.com/store/apps/details?id=com.neuralarc.microlab';

const _build = (v) => {
  const n = parseInt(v ?? '', 10);
  return Number.isFinite(n) && n > 0 ? n : 0;
};

function platformConfig(prefix, defaultUrl) {
  const min    = _build(process.env[`APP_${prefix}_MIN_BUILD`]);
  const latest = Math.max(min, _build(process.env[`APP_${prefix}_LATEST_BUILD`]));
  return {
    min_build:    min,
    latest_build: latest,
    store_url:    (process.env[`APP_${prefix}_STORE_URL`] || defaultUrl || '').trim() || null,
  };
}

function versionInfo() {
  return {
    android: platformConfig('ANDROID', DEFAULT_ANDROID_URL),
    ios:     platformConfig('IOS', null),
    message: (process.env.APP_UPDATE_MESSAGE || '').trim() || null,
  };
}

router.get('/version', (req, res) => {
  res.set('Cache-Control', 'no-store');
  res.json({ success: true, data: versionInfo() });
});

module.exports = router;
module.exports.versionInfo = versionInfo;
