// ─────────────────────────────────────────────────────────────────────────────
// Customer patient edits → Jayamala/ASMX "patient_update".
// ─────────────────────────────────────────────────────────────────────────────
// A customer edits a patient (Profile / Family Members) → our server saves it
// (patientsController.updatePatient) → this sends the new details to ASMX so
// both systems hold the same patient. Without it the next login copies ASMX's
// old details back over the edit (authController verifyOtp).
//
// Settings (server/.env):
//   ASMX_PATIENT_UPDATE_URL    where to send. Empty → nothing is sent and the
//                              edit stays "pending" (retried once it is set).
//   ASMX_PATIENT_UPDATE_PARAM  optional. Set (e.g. "patientJson") when the real
//                              ASMX method takes the JSON as a form field, like
//                              the booking methods take "bookingJson". Unset →
//                              the JSON is the request body (the simulator,
//                              php/micro_patient_update.php, accepts both).
//
// Payload (agreed with Jayamala):
//   { mobile_no, user_type, timestamp, secure_id, action: "patient_update",
//     patient_id: <ASMX id = ip_patients.patient_id_ref, as text>,
//     patient_details: { name (CAPITALS), mobile, gender (lowercase), location,
//       address, email, date_of_birth (DD-MM-YY), age (text), relation,
//       health_condition, photo } }        — empty values are sent as null,
//                                             same as the booking sync.
// Reply: { status: "success" | "failure", patient_id, action | msg }
//
// ip_patients.asmx_sync_status (migration add_patient_asmx_sync.sql):
//   synced  — ASMX accepted it
//   pending — not delivered yet (no URL / ASMX down / 5xx) → retried every 5 min
//   failed  — ASMX refused it (4xx, e.g. validation / patient not found) → not
//             retried; see ip_asmx_logs
// Every column write is wrapped so the edit keeps working before the
// migration is run.
// ─────────────────────────────────────────────────────────────────────────────
const https = require('https');
const http  = require('http');
const fs    = require('fs');
const path  = require('path');
const db    = require('../config/db');
const { buildSecureId } = require('../utils/secureId');
const { getSecret, refreshSecret } = require('./secretCache');
const { logAsmx } = require('./asmxLogger');

const ENDPOINT_LABEL = 'PatientUpdate';   // ip_asmx_logs.endpoint
const TIMEOUT_MS     = 10000;

// server/logs/patient_sync.log — one block per patient update, same layout as
// the booking sync log (booking_sync.log). Never the secret or secure_id.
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

// Short one-off notes (warnings, retry-job runs) — same block layout.
const writeLog = (msg) => writeBlock([msg]);

const _f = (label, value) => `  ${label.padEnd(14)}: ${value == null || value === '' ? '-' : value}`;

// The REQUEST part of a block — every field sent, except secure_id.
function _requestLines(payload) {
  const d = payload.patient_details;
  return [
    'REQUEST',
    _f('mobile_no', payload.mobile_no),
    _f('user_type', payload.user_type),
    _f('timestamp', payload.timestamp),
    _f('action', payload.action),
    _f('patient_id', payload.patient_id),
    _f('name', d.name),
    _f('mobile', d.mobile),
    _f('gender', d.gender),
    _f('location', d.location),
    _f('address', d.address),
    _f('email', d.email),
    _f('date_of_birth', d.date_of_birth),
    _f('age', d.age),
    _f('relation', d.relation),
    _f('health_cond', d.health_condition),
    _f('photo', d.photo),
  ];
}

// "RESPONSE  status:200  action=patient_details_updated  patient_id=…"
function _responseLine(httpStatus, body, error) {
  if (!body) return `RESPONSE  status:${httpStatus ?? '-'}  no readable reply (${error ?? 'unknown'})`;
  const parts = [`status:${httpStatus ?? '-'}`];
  if (body.status) parts.push(`result=${body.status}`);
  if (body.action) parts.push(`action=${body.action}`);
  if (body.patient_id) parts.push(`patient_id=${body.patient_id}`);
  if (body.msg) parts.push(`msg=${body.msg}`);
  return `RESPONSE  ${parts.join('  ')}`;
}

// ── Formats ──────────────────────────────────────────────────────────────────

// DATE column (Date object or 'YYYY-MM-DD') → 'DD-MM-YY'. null when empty.
function formatDobShort(d) {
  if (!d) return null;
  let y, m, day;
  if (d instanceof Date) {
    y = d.getFullYear(); m = d.getMonth() + 1; day = d.getDate();
  } else {
    const match = /^(\d{4})-(\d{2})-(\d{2})/.exec(String(d));
    if (!match) return null;
    [, y, m, day] = match.map(Number);
  }
  if (!y || Number.isNaN(y)) return null;
  const pad = (n) => String(n).padStart(2, '0');
  return `${pad(day)}-${pad(m)}-${String(y).slice(-2)}`;
}

const _orNull = (v) => {
  if (v == null) return null;
  const s = String(v).trim();
  return s === '' ? null : s;
};

// ip_patients row → the agreed patient_details block.
function buildPatientDetails(p) {
  return {
    name:             _orNull(p.patient_name)?.toUpperCase() ?? null,
    mobile:           _orNull(p.patient_mobile),
    gender:           _orNull(p.patient_gender)?.toLowerCase() ?? null,
    location:         _orNull(p.patient_city),
    address:          _orNull(p.patient_address),
    email:            _orNull(p.patient_email),
    date_of_birth:    formatDobShort(p.patient_dob),
    age:              p.patient_age != null && String(p.patient_age).trim() !== '' ? String(p.patient_age) : null,
    relation:         _orNull(p.patient_relation),
    health_condition: _orNull(p.health_conditions),
    photo:            _orNull(p.patient_photo),
  };
}


function buildPayload(patient, initiator, secret, timestamp = Math.floor(Date.now() / 1000)) {
  const ts = String(timestamp);
  return {
    mobile_no:  initiator.mobile,
    user_type:  initiator.type,
    timestamp:  ts,
    secure_id:  buildSecureId(initiator.mobile, initiator.type, ts, secret),
    action:     'patient_update',
    patient_id: String(patient.patient_id_ref),   // text — keeps leading zeros
    patient_details: buildPatientDetails(patient),
  };
}

// ── HTTP ─────────────────────────────────────────────────────────────────────

// POST and read the reply. JSON body, or a form field when `param` is set
// (ASMX style). Accepts plain JSON or ASMX's <string>{json}</string> reply.
// Resolves { httpStatus, body } — body null when unreadable / no response.
function _post(url, payload, param) {
  return new Promise((resolve) => {
    let parsed;
    try { parsed = new URL(url); } catch { resolve({ httpStatus: null, body: null, error: 'bad URL' }); return; }
    const json = JSON.stringify(payload);
    const body = param ? `${param}=${encodeURIComponent(json)}` : json;
    const lib  = parsed.protocol === 'https:' ? https : http;
    const req  = lib.request({
      hostname: parsed.hostname,
      port:     parsed.port || (parsed.protocol === 'https:' ? 443 : 80),
      path:     parsed.pathname + parsed.search,
      method:   'POST',
      headers:  {
        'Content-Type':   param ? 'application/x-www-form-urlencoded' : 'application/json',
        'Content-Length': Buffer.byteLength(body),
      },
    }, (res) => {
      let data = '';
      res.on('data', (c) => (data += c));
      res.on('end', () => {
        const xml = /<string[^>]*>([\s\S]*?)<\/string>/.exec(data);
        try { resolve({ httpStatus: res.statusCode, body: JSON.parse(xml ? xml[1] : data) }); }
        catch { resolve({ httpStatus: res.statusCode, body: null, error: `unreadable reply: ${data.slice(0, 200)}` }); }
      });
    });
    req.setTimeout(TIMEOUT_MS, () => { req.destroy(); resolve({ httpStatus: null, body: null, error: 'timeout' }); });
    req.on('error', (e) => resolve({ httpStatus: null, body: null, error: e.message }));
    req.write(body);
    req.end();
  });
}

const _isSignatureError = (httpStatus, body) =>
  httpStatus === 401 || httpStatus === 403 || /secure_id|signature|secret/i.test(body?.msg ?? '');

// ── Status columns (tolerant before the migration) ───────────────────────────

async function markEdited(patientId, editedVia) {
  try {
    await db.execute(
      `UPDATE ip_patients SET edited_via = ?, asmx_sync_status = IF(patient_id_ref IS NULL, NULL, 'pending')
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

// ── Send ─────────────────────────────────────────────────────────────────────

/**
 * Sends one patient's current details to ASMX. Never throws.
 * @param {number} patientId  ip_patients.patient_id
 * @param {{ mobile: string, type: string }} initiator  account login number + 'customer'
 * @returns {Promise<'synced'|'pending'|'failed'|'local'>}
 *   local = patient not in ASMX yet (no patient_id_ref) — it reaches ASMX with
 *   its first booking, as today.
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
    const head = [`PATIENT UPDATE  our_patient_id=${patientId}  by=${initiator.type}:${initiator.mobile}`];
    if (!patient) {
      writeBlock([...head, 'RESULT    FAILED - patient not found (deleted?), nothing sent']);
      return 'failed';
    }
    if (!patient.patient_id_ref) {
      writeBlock([...head, 'RESULT    LOCAL - not in ASMX yet (no patient_id_ref); saved locally only, goes with its first booking']);
      return 'local';
    }

    const url = process.env.ASMX_PATIENT_UPDATE_URL;
    if (!url) {
      await _setStatus(patientId, 'pending');
      writeBlock([...head, `RESULT    PENDING - ASMX_PATIENT_UPDATE_URL is not set in server/.env (ref=${patient.patient_id_ref})`]);
      return 'pending';
    }
    const param  = process.env.ASMX_PATIENT_UPDATE_PARAM || null;
    const sentTo = `  sent to       : ${new URL(url).host}${new URL(url).pathname} (${param ? `form field "${param}"` : 'JSON body'})`;

    let payload = buildPayload(patient, initiator, await getSecret());
    let { httpStatus, body, error } = await _post(url, payload, param);
    const lines = [...head, ..._requestLines(payload), sentTo, _responseLine(httpStatus, body, error)];

    // Secret rotated? Refresh once and resend (same as the booking sync).
    if (_isSignatureError(httpStatus, body)) {
      lines.push('RETRY     signature refused - secret refreshed from ip_key_rotations, resent once');
      payload = buildPayload(patient, initiator, await refreshSecret());
      ({ httpStatus, body, error } = await _post(url, payload, param));
      lines.push(_responseLine(httpStatus, body, error));
    }
    const ok = body?.status === 'success';
    // Not delivered (no reply / 5xx / signature) → pending, retried later.
    // ASMX refused the data (other 4xx) → failed, not retried.
    const status = ok ? 'synced'
      : (httpStatus == null || httpStatus >= 500 || _isSignatureError(httpStatus, body)) ? 'pending'
      : 'failed';
    await _setStatus(patientId, status);

    const { secure_id: _omit, ...loggedRequest } = payload;   // never log the signature
    await logAsmx(ENDPOINT_LABEL, {
      mobileNo: initiator.mobile, request: loggedRequest, response: body, httpStatus,
      success: ok, errorMessage: ok ? null : (body?.msg ?? error ?? `HTTP ${httpStatus}`),
    });
    const why = status === 'synced' ? 'ASMX accepted the update'
      : status === 'pending' ? 'not delivered, will retry every 5 minutes'
      : 'ASMX refused the data, not retried - see msg above';
    lines.push(`RESULT    ${status.toUpperCase()} - ${why}`);
    writeBlock(lines);
    return status;
  } catch (e) {
    writeBlock([`PATIENT UPDATE  our_patient_id=${patientId}`, `RESULT    PENDING - send error: ${e.message}`]);
    await _setStatus(patientId, 'pending');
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
    // Column missing until the migration is run — nothing to retry yet.
    return 0;
  }
  if (!rows.length) return 0;
  if (!process.env.ASMX_PATIENT_UPDATE_URL) {
    writeLog(`RETRY JOB  ${rows.length} pending patient update(s) waiting - ASMX_PATIENT_UPDATE_URL is not set`);
    return 0;
  }
  writeLog(`RETRY JOB  resending ${rows.length} pending patient update(s)`);
  for (const r of rows) {
    await sendPatientUpdate(r.patient_id, { mobile: r.account_mobile, type: 'customer' });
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
  sendPatientUpdate, retryPendingPatientUpdates, pendingPatientIds, markEdited,
  // exported for tests
  buildPatientDetails, buildPayload, formatDobShort,
};
