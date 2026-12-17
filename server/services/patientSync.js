// ─────────────────────────────────────────────────────────────────────────────
// Customer patient edits → Jayamala/ASMX "patient_update".
// ─────────────────────────────────────────────────────────────────────────────
// A customer edits a patient (Profile / Family Members). For a patient that is
// already in ASMX (has patient_id_ref) the new details are sent to ASMX FIRST
// (sendBeforeSave) and our ip_patients row is only updated when ASMX answers
// "success" — otherwise nothing is saved and the app shows ASMX's message
// (patientsController.updatePatient). A patient not in ASMX yet is saved
// locally only; it reaches ASMX with its first booking.
//
// Settings (server/.env):
//   ASMX_PATIENT_UPDATE_URL    where to send — switch between the simulator and
//                              the real server without a code change:
//     real:      https://microlabindiaonline.com/mobileapp/Neuralarc.asmx/PatientUpdate
//     simulator: https://jayamala.neuralarc.com/micro_patient_update.php
//                              Empty → nothing is sent and the edit is refused.
//   ASMX_PATIENT_UPDATE_PARAM  form field name, default "patientJson".
//
// Request: POST, application/x-www-form-urlencoded, one field
//   patientJson=<URL-encoded JSON>     (never a raw JSON body)
//   { mobile_no, user_type: "patient_user", timestamp, secure_id,
//     action: "patient_update", patient_id: <ip_patients.patient_id_ref, text>,
//     patient_details: { name (CAPITALS), mobile, gender (lowercase), location,
//       address, email, date_of_birth (dd/mm/yyyy), age (text), relation,
//       health_condition, photo } }       — empty values are sent as ""
//   secure_id = hex HMAC-SHA256("mobile_no|user_type|timestamp", secret).
//   The secret is the rotating ASMX key (secretCache — the same key every ASMX
//   sync uses); never hard-coded, never logged. A fresh timestamp is made for
//   every request, including the retry.
//
// Reply: ASMX XML <string xmlns="http://tempuri.org/">…</string>. The inner
// text is JSON { status: "success"|"failure", patient_id, action|msg } or a
// bare code such as "401". Only status "success" counts as success. A 401/403
// (or a signature msg) reloads the secret and resends once.
//
// Every attempt is written to ip_asmx_logs (endpoint PatientUpdate) as JSON
// only: request_payload = the JSON sent, response_payload = ASMX's JSON.
// server/logs/patient_sync.log also has the URL, signed string and raw XML.
// Never the secret.
//
// ip_patients.asmx_sync_status (migration add_patient_asmx_sync.sql):
//   synced  — ASMX accepted it
//   pending — left over from the old "save first, sync later" flow; the
//             5-minute retry job still resends these
//   failed  — ASMX refused a retried edit
// ─────────────────────────────────────────────────────────────────────────────
const https = require('https');
const http  = require('http');
const fs    = require('fs');
const path  = require('path');
const db    = require('../config/db');
const { buildSecureId } = require('../utils/secureId');
const { getSecret, refreshSecret } = require('./secretCache');

const ENDPOINT_LABEL = 'PatientUpdate';   // ip_asmx_logs.endpoint
const USER_TYPE      = 'patient_user';    // what ASMX expects for customer edits
const DEFAULT_PARAM  = 'patientJson';
// Per attempt. Two attempts (signature retry) stay inside the app's 15 s wait.
const TIMEOUT_MS     = 6000;

// server/logs/patient_sync.log — one block per patient update.
const LOG_DIR  = path.join(__dirname, '..', 'logs');
const LOG_FILE = path.join(LOG_DIR, 'patient_sync.log');
const DIVIDER  = '-'.repeat(50);

// "03-12-2026 18:42:10 IST"
function _istStamp() {
  const p = Object.fromEntries(new Intl.DateTimeFormat('en-GB', {
    timeZone: 'Asia/Kolkata', day: '2-digit', month: '2-digit', year: 'numeric',
    hour: '2-digit', minute: '2-digit', second: '2-digit', hour12: false,
  }).formatToParts(new Date()).map((x) => [x.type, x.value]));
  return `${p.day}-${p.month}-${p.year} ${p.hour}:${p.minute}:${p.second} IST`;
}

function writeBlock(lines) {
  const block = `\n${DIVIDER}\n[${_istStamp()}]\n${lines.join('\n')}\n${DIVIDER}\n`;
  console.log(`[patientSync]${block}`);
  try {
    if (!fs.existsSync(LOG_DIR)) fs.mkdirSync(LOG_DIR, { recursive: true });
    fs.appendFileSync(LOG_FILE, block, 'utf8');
  } catch { /* logging must never break the sync */ }
}

const writeLog = (msg) => writeBlock([msg]);

// ── Formats ──────────────────────────────────────────────────────────────────

// DATE column / 'YYYY-MM-DD' / Date → 'dd/mm/yyyy'. '' when empty or unreadable.
function formatDob(d) {
  if (!d) return '';
  let y, m, day;
  if (d instanceof Date) {
    y = d.getFullYear(); m = d.getMonth() + 1; day = d.getDate();
  } else {
    const match = /^(\d{4})-(\d{2})-(\d{2})/.exec(String(d));
    if (!match) return '';
    [, y, m, day] = match.map(Number);
  }
  if (!y || Number.isNaN(y)) return '';
  const pad = (n) => String(n).padStart(2, '0');
  return `${pad(day)}/${pad(m)}/${y}`;
}

const _text = (v) => (v == null ? '' : String(v).trim());

// Convert a patient photo URL to base64. Tries the local uploads directory
// first; falls back to an HTTP fetch for external URLs.
function _photoBase64(url) {
  if (!url || typeof url !== 'string') return Promise.resolve('');
  const m = /\/uploads\/([^/?#\s]+)$/.exec(url);
  if (m) {
    return fs.promises.readFile(path.join(__dirname, '..', 'uploads', m[1]))
      .then((buf) => buf.toString('base64'))
      .catch(() => _fetchPhotoBase64(url));
  }
  return _fetchPhotoBase64(url);
}

function _fetchPhotoBase64(url) {
  return new Promise((resolve) => {
    if (!/^https?:\/\//.test(url)) { resolve(''); return; }
    let parsed;
    try { parsed = new URL(url); } catch { resolve(''); return; }
    const lib = parsed.protocol === 'https:' ? https : http;
    const req = lib.get(url, (res) => {
      const chunks = [];
      res.on('data', (c) => chunks.push(c));
      res.on('end', () => resolve(Buffer.concat(chunks).toString('base64')));
      res.on('error', () => resolve(''));
    });
    req.setTimeout(8000, () => { req.destroy(); resolve(''); });
    req.on('error', () => resolve(''));
  });
}

// ip_patients row (or the same fields about to be saved) → patient_details.
function buildPatientDetails(p) {
  return {
    name:             _text(p.patient_name).toUpperCase(),
    mobile:           _text(p.patient_mobile),
    gender:           _text(p.patient_gender).toLowerCase(),
    location:         _text(p.patient_city),
    address:          _text(p.patient_address),
    email:            _text(p.patient_email),
    date_of_birth:    formatDob(p.patient_dob),
    age:              _text(p.patient_age),
    relation:         _text(p.patient_relation),
    health_condition: _text(p.health_conditions),
    photo:            _text(p.patient_photo),
  };
}

/** The signed request JSON. A fresh timestamp unless one is given (tests). */
function buildPayload(patient, mobileNo, secret, timestamp = Math.floor(Date.now() / 1000)) {
  const ts = String(timestamp);
  return {
    mobile_no:  String(mobileNo),
    user_type:  USER_TYPE,
    timestamp:  ts,
    secure_id:  buildSecureId(String(mobileNo), USER_TYPE, ts, secret),
    action:     'patient_update',
    patient_id: String(patient.patient_id_ref),   // text — keeps leading zeros
    patient_details: buildPatientDetails(patient),
  };
}

// ── Reply ────────────────────────────────────────────────────────────────────

const _decodeXml = (s) => s
  .replace(/&quot;/g, '"').replace(/&apos;/g, "'")
  .replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&amp;/g, '&');

/**
 * Raw HTTP body → { inner, json, code }.
 *   inner — text inside <string>…</string> (or the whole body), decoded
 *   json  — the parsed object when the inner text is a JSON object
 *   code  — a bare code such as "401" when that is all ASMX sent
 */
function parseReply(raw) {
  if (raw == null) return { inner: null, json: null, code: null };
  const m = /<string[^>]*>([\s\S]*?)<\/string>/.exec(raw);
  const inner = _decodeXml(m ? m[1] : String(raw)).trim();
  if (/^\d{3}$/.test(inner)) return { inner, json: null, code: inner };
  try {
    const parsed = JSON.parse(inner);
    if (parsed && typeof parsed === 'object') return { inner, json: parsed, code: null };
    return { inner, json: null, code: String(parsed) };
  } catch {
    return { inner, json: null, code: null };
  }
}

const _isSignatureError = (httpStatus, reply) =>
  httpStatus === 401 || httpStatus === 403
  || reply.code === '401' || reply.code === '403'
  || /secure_id|signature|secret|unauthori/i.test(reply.json?.msg ?? '');

// What to tell the customer / store as error_message.
function _failureMessage(httpStatus, reply, error) {
  if (reply.json?.msg) return String(reply.json.msg);
  if (reply.code) return `ASMX returned code ${reply.code}`;
  if (error) return error;
  if (reply.inner) return `Unexpected reply: ${reply.inner.slice(0, 200)}`;
  return `HTTP ${httpStatus ?? '-'} with no reply`;
}

// ── HTTP ─────────────────────────────────────────────────────────────────────

// POST the JSON as one form field. Resolves { httpStatus, raw, error }.
function _post(url, payload, param) {
  return new Promise((resolve) => {
    let parsed;
    try { parsed = new URL(url); } catch { resolve({ httpStatus: null, raw: null, error: 'bad URL' }); return; }
    const body = `${param}=${encodeURIComponent(JSON.stringify(payload))}`;
    const lib  = parsed.protocol === 'https:' ? https : http;
    const req  = lib.request({
      hostname: parsed.hostname,
      port:     parsed.port || (parsed.protocol === 'https:' ? 443 : 80),
      path:     parsed.pathname + parsed.search,
      method:   'POST',
      headers:  {
        'Content-Type':   'application/x-www-form-urlencoded',
        'Content-Length': Buffer.byteLength(body),
      },
    }, (res) => {
      let data = '';
      res.on('data', (c) => (data += c));
      res.on('end', () => resolve({ httpStatus: res.statusCode, raw: data, error: null }));
    });
    req.setTimeout(TIMEOUT_MS, () => { req.destroy(); resolve({ httpStatus: null, raw: null, error: 'timeout' }); });
    req.on('error', (e) => resolve({ httpStatus: null, raw: null, error: e.message }));
    req.write(body);
    req.end();
  });
}

// ASMX's reply as JSON for ip_asmx_logs: its own JSON object, or — when it
// sent no JSON — { code } / { reply }. null when nothing came back.
function _responseJson(raw, reply) {
  if (raw == null || !reply.inner) return null;
  if (reply.json) return reply.json;
  if (reply.code) return { code: reply.code };
  return { reply: reply.inner ?? '' };
}

// One row in ip_asmx_logs per attempt: request_payload = the exact JSON sent
// in patientJson, response_payload = ASMX's JSON (no XML wrapper). The URL,
// signed string and raw XML are in patient_sync.log. Never the secret.
async function _logAttempt({ payload, httpStatus, raw, reply, ok, errorMessage }) {
  const request  = payload;
  const response = _responseJson(raw, reply);
  try {
    await db.execute(
      `INSERT INTO ip_asmx_logs
         (endpoint, booking_ref, booking_id, mobile_no,
          request_payload, response_payload, http_status, success, error_message)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      [
        ENDPOINT_LABEL, null, null, payload.mobile_no,
        JSON.stringify(request),
        response ? JSON.stringify(response) : null,
        httpStatus, ok ? 1 : 0,
        errorMessage ? String(errorMessage).slice(0, 500) : null,
      ]
    );
  } catch (e) {
    console.error('[patientSync] ip_asmx_logs insert failed:', e.message);
  }
}

// ── Deliver (shared by the save-first flow and the retry job) ────────────────

/**
 * Signs, sends, retries once on a signature error, logs every attempt.
 * @returns {Promise<{ ok: boolean, kind: 'success'|'down'|'refused'|'not_configured',
 *                     message: string|null, httpStatus: number|null }>}
 */
async function deliver(patient, mobileNo, label) {
  const url = process.env.ASMX_PATIENT_UPDATE_URL;
  const head = [`PATIENT UPDATE  ${label}  ref=${patient.patient_id_ref}  by=${USER_TYPE}:${mobileNo}`];
  if (!url) {
    writeBlock([...head, 'RESULT    NOT SENT - ASMX_PATIENT_UPDATE_URL is not set in server/.env']);
    return { ok: false, kind: 'not_configured', message: 'Patient update is not available right now', httpStatus: null };
  }
  const param = process.env.ASMX_PATIENT_UPDATE_PARAM || DEFAULT_PARAM;
  const lines = [...head];

  const photoBase64 = await _photoBase64(patient.patient_photo);
  const patientWithPhoto = { ...patient, patient_photo: photoBase64 };

  const attempt = async (secret, note) => {
    const payload = buildPayload(patientWithPhoto, mobileNo, secret);   // fresh timestamp each time
    const { httpStatus, raw, error } = await _post(url, payload, param);
    const reply = parseReply(raw);
    const ok = reply.json?.status === 'success';
    const errorMessage = ok ? null : _failureMessage(httpStatus, reply, error);
    await _logAttempt({ payload, httpStatus, raw, reply, ok, errorMessage });
    const shown = JSON.parse(JSON.stringify(payload));
    if (shown.patient_details?.photo?.length > 80)
      shown.patient_details.photo = shown.patient_details.photo.slice(0, 80) + '…[base64]';
    lines.push(
      ...(note ? [note] : []),
      `  endpoint      : ${url} (form field "${param}")`,
      `  timestamp     : ${payload.timestamp}`,
      `  signed string : ${payload.mobile_no}|${payload.user_type}|${payload.timestamp}`,
      `  secure_id     : ${payload.secure_id}`,
      `  payload       : ${JSON.stringify(shown)}`,
      `RESPONSE  http:${httpStatus ?? '-'}${error ? `  error: ${error}` : ''}`,
      `  raw body      : ${raw == null ? '-' : raw}`,
      `  parsed        : ${ok ? 'success' : errorMessage}`,
    );
    return { ok, httpStatus, reply, errorMessage };
  };

  let r = await attempt(await getSecret());
  if (!r.ok && _isSignatureError(r.httpStatus, r.reply)) {
    r = await attempt(await refreshSecret(), 'RETRY     signature refused - secret reloaded, new timestamp, resent once');
  }

  const kind = r.ok ? 'success'
    : (r.httpStatus == null || r.httpStatus >= 500) ? 'down'
    : 'refused';
  lines.push(`RESULT    ${kind.toUpperCase()}${r.ok ? ' - ASMX accepted the update' : ` - ${r.errorMessage}`}`);
  writeBlock(lines);
  return { ok: r.ok, kind, message: r.errorMessage, httpStatus: r.httpStatus };
}

// ── Save-first flow (patientsController.updatePatient) ───────────────────────

/**
 * Sends the details about to be saved. The caller saves only when ok.
 * @param {object} patient  ip_patients-shaped fields with the NEW values + patient_id_ref
 * @param {string} mobileNo the account's login number (signs the request)
 */
async function sendBeforeSave(patient, mobileNo) {
  try {
    return await deliver(patient, mobileNo, `our_patient_id=${patient.patient_id}`);
  } catch (e) {
    writeBlock([`PATIENT UPDATE  our_patient_id=${patient.patient_id}`, `RESULT    ERROR - ${e.message}`]);
    return { ok: false, kind: 'down', message: e.message, httpStatus: null };
  }
}

// ── Status columns (tolerant before the migration) ───────────────────────────

async function markEdited(patientId, editedVia) {
  try {
    await db.execute(
      `UPDATE ip_patients SET edited_via = ?, asmx_sync_status = IF(patient_id_ref IS NULL, NULL, 'synced'),
              asmx_synced_at = IF(patient_id_ref IS NULL, asmx_synced_at, NOW())
       WHERE patient_id = ?`,
      [editedVia, patientId]
    );
  } catch (e) {
    writeLog(`WARNING  our_patient_id=${patientId} edit not marked (run migration add_patient_asmx_sync.sql?) - ${e.message}`);
  }
}

async function _setStatus(patientId, status) {
  try {
    await db.execute(
      `UPDATE ip_patients SET asmx_sync_status = ?, asmx_synced_at = IF(? = 'synced', NOW(), asmx_synced_at)
       WHERE patient_id = ?`,
      [status, status, patientId]
    );
  } catch (e) {
    writeLog(`WARNING  our_patient_id=${patientId} status '${status}' not saved (run migration add_patient_asmx_sync.sql?) - ${e.message}`);
  }
}

// ── Retry job (edits left pending by the old flow) ───────────────────────────

/**
 * Sends one saved patient's details to ASMX. Never throws.
 * @returns {Promise<'synced'|'pending'|'failed'|'local'>}
 */
async function sendPatientUpdate(patientId, initiator) {
  try {
    const [[patient]] = await db.execute(
      `SELECT patient_id, patient_id_ref, patient_name, patient_mobile, patient_gender,
              patient_city, patient_address, patient_email, patient_dob, patient_age,
              patient_relation, health_conditions, patient_photo
       FROM ip_patients WHERE patient_id = ? AND deleted_at IS NULL LIMIT 1`,
      [patientId]
    );
    if (!patient) {
      writeLog(`PATIENT UPDATE  our_patient_id=${patientId}\nRESULT    FAILED - patient not found (deleted?), nothing sent`);
      return 'failed';
    }
    if (!patient.patient_id_ref) return 'local';

    const r = await deliver(patient, initiator.mobile, `our_patient_id=${patientId} (retry job)`);
    const status = r.ok ? 'synced' : r.kind === 'refused' ? 'failed' : 'pending';
    await _setStatus(patientId, status);
    return status;
  } catch (e) {
    writeLog(`PATIENT UPDATE  our_patient_id=${patientId}\nRESULT    PENDING - send error: ${e.message}`);
    return 'pending';
  }
}

/** Resends up to 20 pending patient edits. Called by the 5-minute retry job. */
async function retryPendingPatientUpdates() {
  let rows;
  try {
    [rows] = await db.execute(
      `SELECT p.patient_id,
              COALESCE((SELECT u.user_mobile_no FROM ip_users u
                        WHERE u.client_id = p.client_id AND u.deleted_at IS NULL
                        ORDER BY u.user_id LIMIT 1), p.patient_mobile) AS account_mobile
       FROM ip_patients p
       WHERE p.asmx_sync_status = 'pending' AND p.patient_id_ref IS NOT NULL AND p.deleted_at IS NULL
       ORDER BY p.patient_id ASC
       LIMIT 20`
    );
  } catch (e) {
    return 0;   // column missing until the migration is run
  }
  if (!rows.length) return 0;
  if (!process.env.ASMX_PATIENT_UPDATE_URL) {
    writeLog(`RETRY JOB  ${rows.length} pending patient update(s) waiting - ASMX_PATIENT_UPDATE_URL is not set`);
    return 0;
  }
  writeLog(`RETRY JOB  resending ${rows.length} pending patient update(s)`);
  for (const r of rows) {
    await sendPatientUpdate(r.patient_id, { mobile: r.account_mobile });
  }
  return rows.length;
}

/** patient_ids of this account whose edit hasn't reached ASMX yet (login guard). */
async function pendingPatientIds(clientId) {
  try {
    const [rows] = await db.execute(
      `SELECT patient_id FROM ip_patients
       WHERE client_id = ? AND asmx_sync_status = 'pending' AND deleted_at IS NULL`,
      [clientId]
    );
    return new Set(rows.map((r) => Number(r.patient_id)));
  } catch {
    return new Set();   // before the migration: nothing is pending
  }
}

module.exports = {
  sendBeforeSave, sendPatientUpdate, retryPendingPatientUpdates, pendingPatientIds, markEdited,
  // ASMX request/reply handling, shared with services/technicianSync.js
  postForm: _post, parseReply, isSignatureError: _isSignatureError,
  failureMessage: _failureMessage, responseJson: _responseJson,
  // exported for tests
  buildPatientDetails, buildPayload, formatDob,
};
