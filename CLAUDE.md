# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Commands

### Server (Node.js)
```bash
cd server
npm run dev          # nodemon, restarts on file changes
npm start            # production start
npm test             # full Jest suite
npx jest tests/api/bookings.test.js        # one file
npx jest --testNamePattern="cancel"        # one test by name
npm test -- --watch  # watch mode
```
Check health: `GET /health` → `{"status":"ok"}`.

### Flutter app
```bash
cd client
flutter pub get
flutter run                                              # against production server
flutter run --dart-define=MICROLAB_SERVER_URL=http://<ip>:3000  # local server
flutter build apk --release                             # release APK
flutter test                                            # unit tests in client/test/
```

### Database migrations
Migrations are plain `.sql` files in `server/migrations/`. Run each **by hand** (phpMyAdmin or `mysql` CLI), never automatically. Most use `ADD COLUMN IF NOT EXISTS` / `CREATE TABLE IF NOT EXISTS`, so running twice is safe. Note every new migration in the PR description so the person deploying runs it before uploading code.

## Architecture

### System overview
Two apps in one Flutter codebase (customer and technician mode), driven by a Node.js/Socket.IO server. After OTP login, the server returns the user's role and `screens/shared/splash_screen.dart` routes to either dashboard. All `ip_*` tables are MySQL; application state is in `ip_bookings`, `ip_technician_collection`, and in-memory inside `bookingSocket.js`.

### Critical non-obvious constraint: single-process state
Active booking searches live **in memory** in `socket/bookingSocket.js`. A second server instance would split that state. The design assumes **one process**. On restart, `initDispatchState()` rebuilds assignments from the DB; then 60 s later `recoverPendingDispatches()` restarts any searches that were in flight. If you change dispatch state, it must be reflected in the DB too so it survives a restart.

### Server request path
```
routes/*  →  middleware (auth | rolloutAuth | adminAuth/HMAC)  →  controllers/*
```
- **`auth.js`** – full JWT + DB session check. Token must equal `ip_users.user_auth_token` (single active session per role).
- **`rolloutAuth.js`** – allows tokenless calls while `ip_settings.api_auth_required = false` (older app versions on users' phones). Logs them as `AUTH_ROLLOUT`.
- **`adminAuth.js`** / `adminHmacAuth.js` – server-to-server routes for the admin panel, authenticated by HMAC shared secret, not JWT.
- **`access.js`** – scope guard: technicians only reach bookings they were offered or assigned; customers only reach their own. Returns **404**, not 403, to prevent id probing.
- **Never return 401 for a business error** (wrong OTP, failed validation). 401 triggers an app-side sign-out. Use 400.

### Dispatch engine (`socket/bookingSocket.js`)
Offers the booking to one technician at a time, 40 s per offer, up to 3 silent retries before moving on. Lane progression: socket-online technicians at the branch → DB-online technicians (FCM push) → slot constraint lifted → slot owner offline (push) → cross-branch fallback. A `_claiming` placeholder and an `acceptedBookings` set prevent double-acceptance.

### Business settings without deploys
`ip_settings` table (key/value) is cached at startup in `config/settings.js`. Business rules that change frequently live here: `api_auth_required`, `family_booking_max_members`, cancellation/reschedule windows, `DISPATCH_LEAD_MINUTES`, `technician_offline_timeout_sec`, etc.

### ASMX (lab billing system) integration
`services/clientSync.js` syncs every booking, cancellation, reschedule, payment, package change, and completed visit to the lab's ASMX web service. It can be disabled with `ip_settings.client_sync_enabled`. Every ASMX call carries a `secure_id` (HMAC-SHA256 of `mobile|user_type|timestamp` with a shared secret from `services/secretCache.js`). If ASMX rejects the signature, the server reloads the secret and retries once.

### Service charge (home collection)
Not calculated at booking time — calculated when a technician accepts (distance customer → serving branch × 2, matched to an `ip_products` range row). Applied to `total_amount` when the technician marks arrival. See `services/serviceCharge.js`.

### Flutter app structure
- `lib/constants/app_constants.dart` – server URL (`MICROLAB_SERVER_URL` dart-define, defaults to production `https://microlab.neuralarc.com`), Razorpay key ID, Google Maps key.
- `lib/models.dart` – all data classes, one file.
- `lib/services/api_service.dart` – all REST calls. Use `ApiService.authClient` (the `_AuthClient` wrapper) for authenticated calls; it handles 401→sign-out automatically. Plain `http.get` is for public endpoints only (e.g. `/api/tests`).
- `lib/services/socket_service.dart` – Socket.IO singleton.
- `lib/services/package_pager.dart` – paginated test/package catalog loader (`ChangeNotifier`), used by the checkout "Add Test" sheet and family-member test sheet.
- `screens/customer/customer_dashboard_screen.dart` – the main customer screen (~4 k lines). Owns the cart, mode (home/lab), address, and branch state. Opens as a full-screen sheet from `customer_home_screen.dart`.
- `screens/customer/checkout_screen.dart` – booking confirmation, family bookings, success/scheduled screens. Contains `_BookingSuccessScreen`, `_BookingScheduledScreen`, `_AddTestToCartSheet`, `_AddMemberSheet`.

### Test mock pattern (server)
Tests mock `config/__mocks__/db.js`. Each SQL call must have a row queued in the order the handler issues queries. **When you add a query to a handler, the mock order shifts — update the test in the same change.** `tests/setupEnv.js` supplies fake env vars so tests run with no real `.env`.

## Branch and deploy workflow
- Each developer works on their own branch (e.g. `jaya`). Merge `main` into your branch before pushing; merge your branch into `main` to deploy.
- Server runs on a VPS under `~/public_html/<domain>/server` with `nohup node server.js`. Restart manually; check `GET /health` after.
- App changes require a new APK build. The server must remain backward-compatible with older app versions already installed.
- Never commit: `server/.env`, `firebase-service-account.json`, `google-services.json`, `server/logs/`, `server/uploads/`, zip archives.
