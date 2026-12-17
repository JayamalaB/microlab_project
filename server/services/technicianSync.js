// ─────────────────────────────────────────────────────────────────────────────
// Technician profile edits → Jayamala/ASMX "technician_update".
// ─────────────────────────────────────────────────────────────────────────────
// A technician edits their name, email, photo or branches. For a technician
// linked to ASMX (has technician_id_ref) the new details are sent to ASMX FIRST
// and saved here only when ASMX answers "success" (technicianController:
// _saveProfile). Every field is sent on every update.
// Same idea, request wrapper and reply handling as services/patientSync.js.
//
// Settings (server/.env):
//   ASMX_TECHNICIAN_UPDATE_URL    simulator (php/micro_technician_update.php) or
//                                 the real method. Empty → nothing is sent and
//                                 edits are saved on our side only.
//   ASMX_TECHNICIAN_UPDATE_PARAM  form field name, default "technicianJson".
//
// Request: POST, application/x-www-form-urlencoded, technicianJson=<JSON>
//   { mobile_no, user_type: "technician", timestamp, secure_id,
//     action: "technician_update", technician_id: <technician_id_ref, text>,
//     name, email, tech_photo: <base64 of an uploaded photo, else "">,
//     AssignBranchId: "<default branch code>", branch_Id: ["<code>", …] }
//   Empty values are "". Branch values are ASMX branch codes
//   (ip_branches.branch_code); the key names are the ASMX technician list's.
//
// Every attempt is written to ip_asmx_logs (endpoint TechnicianUpdate) and, as
// one block per update like patient_sync.log, to server/logs/technician_sync.log.
// Neither holds the secret or secure_id.
// ─────────────────────────────────────────────────────────────────────────────
const fs   = require('fs');
const path = require('path');
const { buildSecureId } = require('../utils/secureId');
const { getSecret, refreshSecret } = require('./secretCache');
const { logAsmx } = require('./asmxLogger');
const { postForm, parseReply, isSignatureError, failureMessage, responseJson } = require('./patientSync');

const ENDPOINT_LABEL = 'TechnicianUpdate';   // ip_asmx_logs.endpoint
const USER_TYPE      = 'technician';         // same as TechnicianLoginCheck
const DEFAULT_PARAM  = 'technicianJson';

const LOG_DIR  = path.join(__dirname, '..', 'logs');
const LOG_FILE = path.join(LOG_DIR, 'technician_sync.log');

const DIVIDER  = '-'.repeat(50);

// "15-12-2026 11:02:10 IST"
function _istStamp() {
  const ist = new Date(Date.now() + 5.5 * 60 * 60 * 1000).toISOString();
  return `${ist.slice(0, 10).split('-').reverse().join('-')} ${ist.slice(11, 19)} IST`;
}

function writeBlock(lines) {
  const block = `\n${DIVIDER}\n[${_istStamp()}]\n${lines.join('\n')}\n${DIVIDER}\n`;
  console.log(`[technicianSync]${block}`);
  try {
    if (!fs.existsSync(LOG_DIR)) fs.mkdirSync(LOG_DIR, { recursive: true });
    fs.appendFileSync(LOG_FILE, block, 'utf8');
  } catch { /* logging must never break the sync */ }
}

const _text = (v) => (v == null ? '' : String(v).trim());

const isConfigured = () => Boolean(process.env.ASMX_TECHNICIAN_UPDATE_URL);

// Reads a local technician photo and returns its base64 string: an app upload
// (technician_<id>_…) or the registry photo saved at login
// (asmx_technician_<id>.jpg/png, authController). Returns '' if the URL is
// neither or the file cannot be read.
const _LOCAL_PHOTO_RE = /\/uploads\/(technician_\d+_[A-Za-z0-9_.-]+|asmx_technician_\d+\.(?:jpg|png))$/;
async function _photoBase64(techPhotoUrl) {
  const m = _LOCAL_PHOTO_RE.exec(String(techPhotoUrl ?? ''));
  if (!m) return '';
  try {
    const buf = await fs.promises.readFile(path.join(__dirname, '..', 'uploads', m[1]));
    return buf.toString('base64');
  } catch {
    return '';
  }
}

/** The signed request JSON. A fresh timestamp unless one is given (tests). */
function buildPayload(tech, secret, timestamp = Math.floor(Date.now() / 1000)) {
  const ts     = String(timestamp);
  const mobile = String(tech.mobile);
  return {
    mobile_no:     mobile,
    user_type:     USER_TYPE,
    timestamp:     ts,
    secure_id:     buildSecureId(mobile, USER_TYPE, ts, secret),
    action:        'technician_update',
    technician_id: String(tech.technician_id_ref),   // text — keeps leading zeros
    name:          _text(tech.name),
    email:         _text(tech.email),
    tech_photo:    _text(tech.tech_photo),            // base64 bytes or ''
    AssignBranchId: _text(tech.default_branch_code),  // default branch code
    branch_Id:     (Array.isArray(tech.branch_codes) ? tech.branch_codes : [])
      .map(_text).filter(Boolean),                     // every branch code, default first
  };
}

// `lines` collects this update's log block.
async function _attempt(tech, secret, lines) {
  const url     = process.env.ASMX_TECHNICIAN_UPDATE_URL;
  const param   = process.env.ASMX_TECHNICIAN_UPDATE_PARAM || DEFAULT_PARAM;
  const payload = buildPayload(tech, secret);
  const { httpStatus, raw, error } = await postForm(url, payload, param);
  const reply   = parseReply(raw);
  const ok      = reply.json?.status === 'success';
  const message = ok ? null : failureMessage(httpStatus, reply, error);

  await logAsmx(ENDPOINT_LABEL, {
    mobileNo: payload.mobile_no, request: payload, response: responseJson(raw, reply),
    httpStatus, success: ok, errorMessage: message,
  });
  const { secure_id: _signature, ...shown } = payload;
  // Truncate base64 photo in log — it can be hundreds of KB.
  const photoVal = shown.tech_photo ?? '';
  const shownLog = photoVal.length > 60
    ? { ...shown, tech_photo: `[base64 ${photoVal.length} chars]` }
    : shown;
  lines.push(
    `  endpoint      : ${url} (form field "${param}")`,
    `  timestamp     : ${payload.timestamp}`,
    `  signed string : ${payload.mobile_no}|${payload.user_type}|${payload.timestamp}`,
    `  payload       : ${JSON.stringify(shownLog)}`,
    `RESPONSE  http:${httpStatus ?? '-'}${error ? `  error: ${error}` : ''}`,
    `  raw body      : ${raw == null ? '-' : raw}`,
    `  parsed        : ${ok ? 'success' : message}`,
  );
  return { ok, httpStatus, reply, message };
}

/**
 * Sends the details about to be saved. The caller saves only when ok. Never throws.
 * @param {{ technician_id_ref, mobile, name, email, tech_photo,
 *           default_branch_code, branch_codes }} tech  the NEW values
 * @returns {Promise<{ ok: boolean, kind: 'success'|'refused'|'down', message: string|null }>}
 */
async function sendBeforeSave(tech) {
  const photoBase64 = await _photoBase64(tech.tech_photo);
  const techWithPhoto = { ...tech, tech_photo: photoBase64 };
  const lines = [`TECHNICIAN UPDATE  ref=${tech.technician_id_ref}  by=${USER_TYPE}:${tech.mobile}`];
  try {
    let r = await _attempt(techWithPhoto, await getSecret(), lines);
    if (!r.ok && isSignatureError(r.httpStatus, r.reply)) {
      lines.push('RETRY     signature refused - secret reloaded, new timestamp, resent once');
      r = await _attempt(techWithPhoto, await refreshSecret(), lines);
    }
    const kind = r.ok ? 'success'
      : (r.httpStatus == null || r.httpStatus >= 500) ? 'down'
      : 'refused';
    lines.push(`RESULT    ${kind.toUpperCase()}${r.ok ? ' - ASMX accepted the update' : ` - ${r.message}`}`);
    return { ok: r.ok, kind, message: r.message };
  } catch (e) {
    lines.push(`RESULT    ERROR - ${e.message}`);
    return { ok: false, kind: 'down', message: e.message };
  } finally {
    writeBlock(lines);
  }
}

module.exports = { isConfigured, sendBeforeSave, buildPayload };
