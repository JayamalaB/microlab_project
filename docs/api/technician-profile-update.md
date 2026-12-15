# Technician profile update: API and handover

**Last updated:** 15 December 2026

A technician can change their name, email and photo through one endpoint. If the technician is linked to ASMX, our server sends the new details to ASMX first and saves them only when ASMX answers `success`.

```mermaid
sequenceDiagram
  participant App as Technician app
  participant API as MicroLab server
  participant ASMX as ASMX (or simulator)
  participant DB as MySQL
  App->>API: PUT /api/technicians/profile
  API->>API: Check login and validate
  API->>ASMX: technician_update (signed)
  ASMX-->>API: success / failure
  API->>DB: Save, only on success
  API-->>App: Saved profile + asmxSync
```

## 1. Status

| Part | Status |
|---|---|
| Server endpoint and ASMX sync | Built, automated tests pass |
| Name and email, server → simulator | Tested on `chat.neuralarc.com`, 15 Dec 2026 |
| Photo upload and removal | Automated tests pass; not yet confirmed on the VPS |
| Technician app | Code changed; not yet analysed, built or run |
| Real ASMX method | Waiting for the ASMX team: URL, form field name, whether `technician_code` is needed |
| `microlab.neuralarc.com` (the app's default server) | Not deployed |

## 2. Update the profile (app → our server)

| | |
|---|---|
| **Method** | `PUT` |
| **Endpoint** | `{BASE_URL}/api/technicians/profile` |
| **Who** | A logged-in technician, for their own profile only. The technician comes from the token. |

### Headers

| Header | Value |
|---|---|
| `Authorization` | `Bearer <technician token>` from `POST /api/auth/verify-otp` (section 4) |
| `Content-Type` | `application/json`, or `multipart/form-data` when sending a photo. Let the client set the multipart header, because it adds the boundary. |

### Body

| Field | Type | Rules |
|---|---|---|
| `name` | text | 2–100 characters, starting with a letter: English letters, spaces and `. ' -`. Required unless the request uploads or removes the photo. |
| `email` | text | Valid email, up to 150 characters. `""` clears it. |
| `photo` | file | JPG, JPEG, PNG, WEBP or HEIC, up to 5 MB. Multipart only. |
| `remove_photo` | text | `true` removes the photo. Cannot be sent together with `photo`. |

A field that is left out keeps its current value.

Name and email (JSON):

```json
{ "name": "Ravi Kumar", "email": "ravi.kumar@example.com" }
```

Remove the photo (JSON):

```json
{ "remove_photo": true }
```

Everything in one call (`multipart/form-data`):

```text
name  = Ravi Kumar
email = ravi.kumar@example.com
photo = <file: profile.jpg>
```

### Success: 200

```json
{
  "success": true,
  "message": "Profile updated",
  "profile": {
    "technician_id": 12,
    "user_name": "Ravi Kumar",
    "user_email": "ravi.kumar@example.com",
    "tech_photo": "https://<server>/uploads/technician_12_1796302976000_ab12cd.jpg"
  },
  "asmxSync": "synced"
}
```

`user_email` and `tech_photo` are `null` when empty.

| `asmxSync` | Meaning |
|---|---|
| `synced` | ASMX (or the simulator) accepted it, and it is saved here |
| `local` | Saved here only: the technician has no `technician_id_ref`, or `ASMX_TECHNICIAN_UPDATE_URL` is not set |
| `failed` | Sent with a 422 or 502 error: nothing was saved |

### Errors

Every error has the form `{ "success": false, "message": "..." }`.

| Status | `message` | Cause |
|---|---|---|
| 400 | `Enter your full name (letters only, 2–100 characters)` | Name missing or invalid |
| 400 | `Enter a valid email address` | Email invalid |
| 400 | `Send either a new photo or remove_photo, not both` | Both were sent |
| 401 | `Unauthorized` | No token |
| 401 | `Invalid token` | Token wrong or expired |
| 401 | `Session expired or logged in elsewhere. Please log in again.` | A newer login replaced this one, or the user logged out |
| 403 | `Phlebotomist access only` | Customer token |
| 404 | `Phlebotomist not found` | No technician record |
| 422 | `Only photos (JPG, PNG, WEBP, HEIC) can be uploaded` | Wrong file type |
| 422 | `File too large` | Photo over 5 MB |
| 422 | `Could not update: <ASMX message>` (with `"asmxSync": "failed"`) | ASMX refused. Nothing saved. |
| 502 | `Something went wrong on our side. Please try again in a moment.` (with `"asmxSync": "failed"`) | ASMX unreachable, timed out or returned a 5xx. Nothing saved. |
| 500 | `Something went wrong on our side. Please try again in a moment.` | Server or database error |

If our database save fails after ASMX accepted the update, the app gets a 500 and ASMX already has the new details. Sending the same update again fixes it.

## 3. Technician update (our server → ASMX)

This is the contract proposed to the ASMX team. The simulator follows it.

| | |
|---|---|
| **Method** | `POST` |
| **Endpoint** | The URL in `ASMX_TECHNICIAN_UPDATE_URL` |
| **Header** | `Content-Type: application/x-www-form-urlencoded` |
| **Body** | One form field, `technicianJson`, holding the JSON below |
| **Timeout** | 6 seconds per attempt |

```json
{
  "mobile_no": "9888888888",
  "user_type": "technician",
  "timestamp": "1796302976",
  "secure_id": "<hmac-sha256 hex>",
  "action": "technician_update",
  "technician_id": "T00045",
  "technician_details": {
    "name": "Ravi Kumar",
    "email": "ravi.kumar@example.com",
    "tech_photo": "https://<server>/uploads/technician_photo.jpg"
  }
}
```

| Field | Notes |
|---|---|
| `mobile_no` | The technician's login number |
| `timestamp` | Unix time in seconds, as text. ASMX should reject it when it is more than 5 minutes off. |
| `secure_id` | Lowercase hex HMAC-SHA256 of `mobile_no\|user_type\|timestamp`, using the shared ASMX secret |
| `technician_id` | The ID that `TechnicianLoginCheck` returns, stored as `ip_technicians.technician_id_ref` |
| `technician_details` | Always all three fields. The names match `TechnicianLoginCheck`. An empty `email` or `tech_photo` is sent as `""`. |

Success:

```xml
<string xmlns="http://tempuri.org/">{"status":"success","technician_id":"T00045","action":"technician_details_updated"}</string>
```

Failure:

```xml
<string xmlns="http://tempuri.org/">{"status":"failure","technician_id":"T00045","msg":"Technician not found"}</string>
```

Plain JSON without the `<string>` wrapper also works. Only `"status": "success"` counts as success. If ASMX refuses the signature, the server reloads the secret and sends once more.

## 4. Getting a token

Both requests use `Content-Type: application/json`.

`POST {BASE_URL}/api/auth/send-otp`

```json
{ "mobile": "9888888888", "role": "technician", "forceLogout": true }
```

```json
{ "success": true, "message": "OTP sent to 9888888888" }
```

`POST {BASE_URL}/api/auth/verify-otp`

```json
{ "mobile": "9888888888", "otp": "<code from SMS>", "role": "technician", "forceLogout": true }
```

The token is in `data.token` (response shortened):

```json
{
  "success": true,
  "message": "Login successful",
  "data": { "token": "<token>", "user": { "technician_id": 12, "user_name": "Ravi Kumar" }, "sessionId": 345 }
}
```

`forceLogout: true` signs the technician out on their other devices.

## 5. Older photo endpoints

These are kept for app versions already installed. They follow the same ASMX-first rule and return the same body as section 2, plus a top-level `tech_photo`. Remove them once those app versions are gone.

| Method and endpoint | Body | Success message |
|---|---|---|
| `POST /api/technicians/profile/photo` | multipart `photo` (422 `No photo uploaded` if missing) | `Photo updated` |
| `DELETE /api/technicians/profile/photo` | none | `Photo removed` |

## 6. Code changes

| File | Change |
|---|---|
| `server/controllers/technicianController.js` | `updateProfile` handles name, email and photo. `_saveProfile` sends to ASMX, then saves. The older photo endpoints use it too. |
| `server/routes/technicians.js` | `PUT /profile` accepts a photo upload |
| `server/services/technicianSync.js` | **New.** Builds, signs, sends and logs `technician_update` |
| `server/services/patientSync.js` | Exports its request and reply helpers for `technicianSync.js`. Patient behaviour is unchanged. |
| `client/lib/services/api_service.dart` | One method, `updateTechnicianProfile`, replaces three |
| `client/lib/screens/technician/technician_profile_screen.dart` | Photo upload and removal use that method |
| `php/micro_technician_update.php` | **New.** ASMX simulator |
| `server/scripts/testTechnicianUpdateSimulator.js` | **New.** Checks the simulator with 10 signed requests |
| `server/tests/services/technicianSync.test.js`, `server/tests/api/technician.profileUpdate.test.js` | **New.** Automated tests |
| `server/tests/api/technician.profile.test.js` | Update tests moved to the new file above |
| `docs/postman/technician-profile.postman_collection.json` | **New.** Postman collection |

There is no database migration and no new npm package. The update writes `ip_users.user_name`, `ip_users.user_email` and `ip_technicians.tech_photo`.

## 7. Settings (`server/.env`)

| Variable | Purpose |
|---|---|
| `ASMX_TECHNICIAN_UPDATE_URL` | Simulator or real ASMX URL. Empty: edits are saved on our server only. |
| `ASMX_TECHNICIAN_UPDATE_PARAM` | Form field name. Default `technicianJson`. |
| `BASE_URL` | Public address of this server, used to build photo links. ASMX must be able to open them. |

The simulator reads its secret from the `CLIENT_SERVER_SECRET` environment variable on its own host. It must match the secret our server signs with: the latest confirmed key in `ip_key_rotations`, or `CLIENT_SERVER_SECRET` if there is none.

Restart Node after changing `.env`.

## 8. Logs

| Where | What |
|---|---|
| `server/logs/technician_sync.log` | One block per update: request, raw reply and result |
| `server/logs/technician.log` | What was saved, or why it was not |
| `ip_asmx_logs` table, `endpoint = 'TechnicianUpdate'` | One row per attempt |
| Simulator: `logs/technician_update.log` | Every request the simulator received |
| Simulator: `logs/technicians_updated.json` | Latest details per technician |

The secret and `secure_id` are never logged. An update with `asmxSync: "local"` appears only in `technician.log`, because nothing was sent.

```sql
SELECT log_id, mobile_no, request_payload, response_payload, http_status, success, error_message, created_at
FROM ip_asmx_logs
WHERE endpoint = 'TechnicianUpdate'
ORDER BY log_id DESC LIMIT 10;
```

## 9. Testing

- **Automated:** `cd server`, then `npx jest technicianSync technician.profile`
- **Simulator:** set `CLIENT_SERVER_SECRET` in the shell, then run `node scripts/testTechnicianUpdateSimulator.js` from `server/`
- **Postman:** import the collection listed in section 6

The simulator gives fixed replies for these `technician_id` values: `notfound` (404), `error500` (500) and `slow` (answers after 10 seconds, longer than our server waits).

The full server suite also has 32 failing tests in fares, OTP login, bookings, catalog and visit sync. The same 32 fail without this change.

## 10. Deployment

1. Merge `main` first. It also changes `technicianController.js`, so uploading an unmerged copy would undo other work.
2. Upload the four changed files under `server/controllers`, `server/routes` and `server/services`.
3. Set the variables in section 7 and restart Node. Check `GET /health`.
4. Release the new app only after `microlab.neuralarc.com` has the new server code. The old server cannot read the new app's request.

To stop sending to ASMX, empty `ASMX_TECHNICIAN_UPDATE_URL` and restart. Edits are then saved on our server only.

## 11. Remaining work

- [ ] Get the URL, form field name and `technician_code` answer from the ASMX team
- [ ] Set the real URL and test with one linked technician, then log in again and confirm `TechnicianLoginCheck` returns the new details
- [ ] Turn the simulator URL off on the VPS until then. While it is on, `synced` only means the simulator accepted the update.
- [ ] Confirm photo upload and removal on the VPS
- [ ] Run `flutter analyze`, then build and test the app
- [ ] Merge with `main`, then deploy to `microlab.neuralarc.com`
