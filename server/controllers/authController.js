const db = require('../config/db');
const jwt = require('jsonwebtoken');
const crypto = require('crypto');
const fs = require('fs');
const path = require('path');
const { forceTechnicianOffline, emitForceLogout } = require('../socket/bookingSocket');
const { getSecret, refreshSecret } = require('../services/secretCache');
const dbLogger = require('../utils/dbLogger');
const { logAsmx } = require('../services/asmxLogger');
const { resolveBranchIdByCode } = require('../services/branchCodes');
const sessions = require('../services/userSessions');
const { pendingPatientIds } = require('../services/patientSync');

const LOG_DIR  = path.join(__dirname, '..', 'logs');
const LOG_FILE = path.join(LOG_DIR, 'otp.log');
if (!fs.existsSync(LOG_DIR)) fs.mkdirSync(LOG_DIR);

function writeLog(msg) {
  const ist = new Date().toLocaleString('en-IN', { timeZone: 'Asia/Kolkata', hour12: false })
                .replace(',', '') + ' IST';
  const line = `[${ist}] ${msg}\n`;
  process.stdout.write(line);
  fs.appendFileSync(LOG_FILE, line, 'utf8');
  dbLogger.logOtpEvent(msg);
}


const sms = require('../utils/sms');

const generateOtp = () => Math.floor(1000 + Math.random() * 9000).toString();

exports.testSms = async (req, res) => {
  const { mobile } = req.query;
  if (!mobile) return res.json({ error: 'Pass ?mobile=10digitnumber' });
  try {
    const response = await sms.sendLoginOtp(mobile, '25.5');
    res.json({ success: true, sms_response: response });
  } catch (err) {
    res.json({ success: false, error: err.message });
  }
};

exports.sendOtp = async (req, res) => {
  const t0 = Date.now();
  const elapsed = () => `${Date.now() - t0}ms`;
  let step = 'init';
  try {
    const { mobile, role = 'customer', forceLogout = false } = req.body;

    if (!/^[6-9]\d{9}$/.test(mobile)) {
      return res.status(422).json({ success: false, message: 'Invalid mobile number' });
    }

    const dbUserType = role === 'technician' ? 'technician' : 'patient_user';

    // ── Technician: verify against get_technician.php before issuing OTP ─────
    let technicianInfo = null;
    if (role === 'technician') {
      step = 'fetchRegistry';
      writeLog(`[sendOtp] fetching technician registry for ${mobile}`);
      try {
        const phpResult = await fetchFromRegistry(_technicianLoginUrl(), mobile, 'technician');
        writeLog(`[sendOtp] registry response — ${elapsed()} | status: ${phpResult.body.status}`);
        if (phpResult.body.status !== 'success') {
          // Not found in Jayamala — fall back to local ip_users before rejecting.
          step = 'local_fallback_lookup';
          const localTech = await _findLocalTechnicianUser(mobile);
          if (!localTech) {
            // The registry's own msg (e.g. "Invalid secure_id") is for the log,
            // not the technician.
            writeLog(`[sendOtp] registry rejected — mobile=${mobile} msg=${phpResult.body.msg ?? '—'}`);
            return res.status(403).json({
              success: false,
              message: 'This mobile number is not registered as a MicroLab phlebotomist. Please contact your admin.',
            });
          }
          writeLog(`[sendOtp] not found in Jayamala but found locally — user_id=${localTech.user_id} — ${elapsed()}`);
          // technicianInfo stays null — falls through to the OTP flow below
          // exactly like a Jayamala-confirmed technician (response just omits
          // the registry-sourced name/specialization/photo fields).
        } else {
          technicianInfo = phpResult.body.technician;
        }
      } catch (regErr) {
        writeLog(`[sendOtp] registry unreachable — ${regErr.message}`);
        return res.status(502).json({ success: false, code: 'REGISTRY_UNAVAILABLE', message: 'We couldn\'t verify your account right now. Please try again in a moment.' });
      }
    }

    // Demo accounts for Play Store review — fixed OTP, never expires, no SMS
    const isDemo = process.env.DEMO_OTP && (
      (process.env.DEMO_MOBILE     && mobile === process.env.DEMO_MOBILE) ||
      (process.env.DEMO_TECH_MOBILE && mobile === process.env.DEMO_TECH_MOBILE)
    );
    const otp       = isDemo ? process.env.DEMO_OTP : generateOtp();
    const expiresAt = isDemo ? new Date('2099-12-31T23:59:59Z') : new Date(Date.now() + 10 * 60 * 1000);

    step = 'select_user';
    writeLog(`[sendOtp] SELECT ip_users — ${elapsed()}`);
    // The account, plus the login session of the app being logged in to
    // (customer or technician) — services/userSessions.js.
    const [existing] = await sessions.findUserForLogin(mobile, role, db);
    writeLog(`[sendOtp] select done — found=${existing.length} — ${elapsed()}`);

    // Soft-deleted account — reject immediately, before any of the
    // existing/new-user branching below. Deliberately NOT filtered out of
    // the SELECT above (e.g. "AND deleted_at IS NULL") — doing that would
    // make this row invisible to the query entirely, and the code below
    // would then treat this mobile number as brand new and create a second,
    // duplicate account for it. Checking it explicitly here, first, is what
    // actually blocks the number instead of silently working around it.
    if (existing.length > 0 && existing[0].deleted_at) {
      writeLog(`[sendOtp] rejected — mobile=${mobile} account is soft-deleted (deleted_at=${existing[0].deleted_at})`);
      return res.status(403).json({
        success: false,
        message: 'This account has been deleted. Please contact support.',
      });
    }

    // Inactive account: "Delete account" in the app (see deleteAccount) or an
    // admin set user_active = 0. verifyOtp already refuses these, so stop here
    // instead of sending an OTP that can never work. The admin panel's
    // Active switch (user_active = 1) lets the number log in again.
    if (existing.length > 0 && existing[0].user_active !== undefined
        && Number(existing[0].user_active) !== 1) {
      writeLog(`[sendOtp] rejected — mobile=${mobile} account is inactive (user_active=${existing[0].user_active})`);
      return res.status(403).json({
        success: false,
        message: 'Your account is inactive. Please contact support to reactivate it.',
      });
    }

    // Customer side closed by "Delete account" on a number that is also a
    // technician (see deleteAccount) — the technician login still works.
    if (role !== 'technician' && existing.length > 0 && existing[0].role_closed_at) {
      writeLog(`[sendOtp] rejected — mobile=${mobile} customer account was deleted (technician login still active)`);
      return res.status(403).json({
        success: false,
        message: 'This account has been deleted. Please contact support.',
      });
    }

    // One number can be both a customer and a technician once each role has
    // its own session (ip_user_sessions). Until that table exists, the old
    // rule stays: technician numbers can't log in as customer.
    if (!sessions.dualRoleEnabled()
        && role !== 'technician' && existing.length > 0 && existing[0].user_microlab_type === 'technician') {
      writeLog(`[sendOtp] rejected — mobile=${mobile} is a technician account`);
      return res.status(403).json({
        success: false,
        message: 'This number is registered as a phlebotomist account. Please use another number to login as customer.',
      });
    }




    // Single-active-session guard at send-OTP — one device per number, across
    // both apps: a login to this app OR the other app (customer ↔
    // technician) on another device blocks, and the message names the other
    // app. Shows the message before the OTP screen so the user knows early.
    // forceLogout=true (set when the user taps "Log out & continue")
    // bypasses this; verifyOtp then logs the other device out.
    // Demo accounts bypass unconditionally.
    // Uses OR: fires if EITHER is_logged_in=1 OR user_auth_token is set —
    // defensive against the DB having only one of the two updated.
    if (!isDemo && !forceLogout && existing.length > 0) {
      const sameApp  = sessions.isActive(existing[0].is_logged_in, existing[0].user_auth_token);
      const otherApp = sessions.isActive(existing[0].other_is_logged_in, existing[0].other_auth_token);
      if (sameApp || otherApp) {
        const otherRole = sameApp ? null : sessions.otherRoleOf(role);
        writeLog(`[sendOtp] blocked — mobile=${mobile} already logged in on another device${otherRole ? ` as ${otherRole}` : ''} (user_id=${existing[0].user_id})`);
        return res.status(409).json({
          success: false,
          message: sessions.alreadyLoggedInMessage(otherRole),
        });
      }
    }

    if (existing.length === 0) {
      step = 'insert_user';
      writeLog(`[sendOtp] new user — inserting ip_users — ${elapsed()}`);
      const [insertResult] = await db.query(
        `INSERT INTO ip_users
           (user_name, user_email, user_mobile_no, user_otp, user_otp_expiry,
            user_microlab_type, access_type,
            user_date_created, user_date_modified, user_password, user_type, user_all_clients, role_id)
         VALUES (?, ?, ?, ?, ?, ?, 'mobile_app', NOW(), NOW(), '', 0, 0, 0)`,
        [`user_${mobile}`, null, mobile, otp, expiresAt, dbUserType]
      );
      const newUserId = insertResult.insertId;
      writeLog(`[sendOtp] ip_users inserted — user_id=${newUserId} — ${elapsed()}`);

      step = 'insert_client';
      const [clientResult] = await db.query(
        `INSERT INTO ip_clients
           (client_name, client_mobile_no, client_reg_source, client_date_created, client_date_modified)
         VALUES (?, ?, 'mobile_app', NOW(), NOW())`,
        [`user_${mobile}`, mobile]
      );
      const newClientId = clientResult.insertId;
      writeLog(`[sendOtp] ip_clients inserted — client_id=${newClientId} — ${elapsed()}`);

      step = 'link_client';
      await db.query(
        'UPDATE ip_users SET client_id = ? WHERE user_id = ?',
        [newClientId, newUserId]
      );
      writeLog(`[sendOtp] client_id linked — ${elapsed()}`);
    } else {
      step = 'update_otp';
      // A technician login marks the account as a technician; a customer
      // login never turns a technician back into a customer (the same person
      // may use both apps).
      await db.query(
        `UPDATE ip_users
         SET user_otp = ?, user_otp_expiry = ?,
             user_microlab_type = CASE WHEN ? = 'technician' THEN 'technician' ELSE user_microlab_type END,
             user_date_modified = NOW()
         WHERE user_mobile_no = ?`,
        [otp, expiresAt, dbUserType, mobile]
      );
      writeLog(`[sendOtp] otp updated — ${elapsed()}`);
    }

    step = 'sms';
    writeLog(`[sendOtp] OTP stored — value=**** expires=${expiresAt.toLocaleString('en-IN', { timeZone: 'Asia/Kolkata' })} IST`);
    if (isDemo) {
      writeLog(`[sendOtp] demo account — SMS skipped`);
    } else {
      writeLog(`[sendOtp] SMS env — api_key=${process.env.PING4SMS_API_KEY ? 'SET' : 'MISSING'} sender=${process.env.PING4SMS_SENDER_ID ?? 'MISSING'} template=${process.env.PING4SMS_LOGIN_TEMPLATE_ID ?? 'MISSING'}`);
      try {
        writeLog(`[sendOtp] calling SMS gateway — target=91${mobile} — ${elapsed()}`);
        const smsResponse = await sms.sendLoginOtp(mobile, otp);
        const raw = String(smsResponse ?? '').trim();
        const isSuccess = /^\d+$/.test(raw);
        const meaning = isSuccess
          ? `✅ delivered — message_id=${raw}`
          : `❌ gateway error — ${raw}`;
        writeLog(`[sendOtp] SMS response — ${elapsed()} | raw="${raw}" | ${meaning}`);
      } catch (smsErr) {
        writeLog(`[sendOtp] SMS failed (non-fatal) — ${elapsed()} | ${smsErr.message}`);
      }
    }

    writeLog(`[sendOtp] done — total ${elapsed()}`);
    
    res.json({
      success: true,
      message: `OTP sent to ${mobile}`,
    });
  } catch (err) {
    const errDetail = `step=${step} | ${err.message} | code=${err.code} | sqlState=${err.sqlState} | sql=${err.sql}`;
    writeLog(`[sendOtp] ERROR — ${errDetail}`);
    console.error('sendOtp error:', err);
    res.status(500).json({ success: false, message: 'Server error', debug: errDetail });
  }
};

// ── HMAC helper — matches verifySecureId() in the PHP/ASMX scripts ───────────
function buildSecureId(mobileNo, userType, timestamp, secret) {
  const message = `${mobileNo}|${userType}|${timestamp}`;
  return crypto.createHmac('sha256', secret).update(message).digest('hex');
}

function _isSignatureError(body) {
  if (typeof body === 'number') return body === 401 || body === 403;
  const msg = (body?.msg ?? body?.message ?? '').toLowerCase();
  return msg.includes('sign') || msg.includes('secret') ||
         msg.includes('unauthor') || msg.includes('invalid') || msg.includes('auth');
}

// ASMX method name for ip_asmx_logs.endpoint — the last path segment of the
// URL (…/Neuralarc.asmx/TechnicianLoginCheck → "TechnicianLoginCheck").
function _asmxMethodName(url) {
  try {
    return new URL(url).pathname.split('/').filter(Boolean).pop() || 'unknown';
  } catch {
    return 'unknown';
  }
}

// ── HTTP POST to ASMX registry ────────────────────────────────────────────────
// Every call is logged to ip_asmx_logs — including calls that fail with a
// network/parse error (logged, then rethrown so callers behave as before).
async function fetchFromRegistry(url, mobileNo, userType) {
  const endpoint  = _asmxMethodName(url);
  const secret    = await getSecret();
  const timestamp = Math.floor(Date.now() / 1000).toString();
  const secure_id = buildSecureId(mobileNo, userType, timestamp, secret);
  const params    = new URLSearchParams({ mobile_no: mobileNo, user_type: userType, timestamp, secure_id });
  const logRequest = { mobile_no: mobileNo, user_type: userType, timestamp };

  const _post = async (body) => {
    const res  = await fetch(url, { method: 'POST', headers: { 'Content-Type': 'application/x-www-form-urlencoded' }, body });
    const text = await res.text();
    const xmlMatch = /<string[^>]*>([\s\S]*?)<\/string>/.exec(text);
    return { httpStatus: res.status, body: JSON.parse(xmlMatch ? xmlMatch[1] : text) };
  };

  let result;
  try {
    result = await _post(params.toString());

    // Auto-recover on signature failure
    if (_isSignatureError(result.body)) {
      console.warn('[authController] signature error — refreshing secret and retrying');
      const newSecret    = await refreshSecret();
      const newSecureId  = buildSecureId(mobileNo, userType, timestamp, newSecret);
      const retryParams  = new URLSearchParams({ mobile_no: mobileNo, user_type: userType, timestamp, secure_id: newSecureId });
      result = await _post(retryParams.toString());
    }
  } catch (err) {
    await logAsmx(endpoint, {
      mobileNo,
      request:  logRequest,
      response: null,
      httpStatus: null,
      success:  false,
      errorMessage: err.message,
    });
    throw err;
  }

  await logAsmx(endpoint, {
    mobileNo,
    request:  logRequest,
    response: _withoutPhotoBase64(result.body),
    httpStatus: result.httpStatus,
    success:  result.body != null && !_isSignatureError(result.body),
    errorMessage: result.body == null ? 'no response'
      : _isSignatureError(result.body) ? 'signature error'
      : result.body.status !== 'success' ? (result.body.msg ?? null)
      : null,
  });

  return result;
}

// ── Technician registry (ASMX TechnicianLoginCheck) ──────────────────────────
// TECHNICIAN_LOGIN_URL points at …/Neuralarc.asmx/TechnicianLoginCheck.
// No fallback: JAYAMALA_URL is the customer UserLoginCheck, which doesn't
// return technician details. Missing → throw, so the caller fails with its
// "registry unreachable" response instead of calling the wrong method.
function _technicianLoginUrl() {
  const url = process.env.TECHNICIAN_LOGIN_URL;
  if (!url) throw new Error('TECHNICIAN_LOGIN_URL not set in .env');
  return url;
}

// "" / whitespace / undefined → null, so COALESCE(?, col) keeps the existing
// DB value instead of overwriting it with an empty string.
function _blankToNull(v) {
  if (v === undefined || v === null) return null;
  if (typeof v === 'string') {
    const s = v.trim();
    return s === '' ? null : s;
  }
  return v;
}

// ── Registry photo (TechnicianLoginCheck tech_photo) ─────────────────────────
// The ASMX sends tech_photo either as a link or as the photo itself in base64
// (optionally with a "data:image/…;base64," prefix). ip_technicians.tech_photo
// holds a link only (VARCHAR(500)), so a base64 photo is saved as
// uploads/asmx_technician_<technician_id>.<jpg|png> and its link stored. The
// name deliberately differs from an app upload (technician_<id>_…), which
// always wins over the registry photo.
const UPLOAD_DIR          = path.join(__dirname, '..', 'uploads');
const MAX_REGISTRY_PHOTO  = 5 * 1024 * 1024; // same limit as an app upload
const PHOTO_URL_MAX_LEN   = 500;             // ip_technicians.tech_photo
const APP_UPLOADED_PHOTO_RE = /\/uploads\/technician_\d+_/;

// A link: http(s)://… or a /uploads/… path. Not just "starts with /": JPEG
// base64 always starts with "/9j/".
function _isPhotoUrl(v) {
  return typeof v === 'string' && /^(https?:\/\/|\/uploads\/)/i.test(v.trim());
}

// For log lines: a link as it is, base64 as its length only.
function _photoLogLabel(v) {
  if (v == null || v === '') return 'null';
  if (_isPhotoUrl(v)) return String(v);
  return `[base64 ${String(v).length} chars]`;
}

// base64 text → { buffer, ext } for a JPEG or PNG, else null.
function _decodeBase64Photo(value) {
  if (typeof value !== 'string') return null;
  const b64 = value.trim()
    .replace(/^data:image\/[a-z0-9.+-]+;base64,/i, '')
    .replace(/\s+/g, '');
  if (b64 === '' || !/^[A-Za-z0-9+/]+={0,2}$/.test(b64)) return null;
  if (b64.length > Math.ceil(MAX_REGISTRY_PHOTO / 3) * 4) return null;
  const buffer = Buffer.from(b64, 'base64');
  if (buffer.length < 8) return null;
  if (buffer[0] === 0xFF && buffer[1] === 0xD8 && buffer[2] === 0xFF) return { buffer, ext: 'jpg' };
  if (buffer.subarray(0, 8).equals(Buffer.from([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))) {
    return { buffer, ext: 'png' };
  }
  return null;
}

// The registry's tech_photo → the link to store, or null (keep the stored
// photo). Never throws: a bad photo must not stop the login.
async function _registryPhotoToUrl(value, technicianId) {
  try {
    if (value == null || String(value).trim() === '') return null;
    if (_isPhotoUrl(value)) {
      const url = String(value).trim();
      return url.length <= PHOTO_URL_MAX_LEN ? url : null;
    }
    const photo = _decodeBase64Photo(value);
    if (!photo || !Number.isInteger(Number(technicianId))) {
      writeLog(`[verifyOtp] registry photo ignored — technician_id=${technicianId} not a valid JPEG/PNG base64 (${_photoLogLabel(value)})`);
      return null;
    }
    const base = `asmx_technician_${Number(technicianId)}`;
    await fs.promises.mkdir(UPLOAD_DIR, { recursive: true });
    await fs.promises.writeFile(path.join(UPLOAD_DIR, `${base}.${photo.ext}`), photo.buffer);
    // Only one registry photo per technician: drop the other format's file.
    const other = photo.ext === 'jpg' ? 'png' : 'jpg';
    await fs.promises.unlink(path.join(UPLOAD_DIR, `${base}.${other}`)).catch(() => {});
    const baseUrl = process.env.BASE_URL || `http://localhost:${process.env.PORT || 3000}`;
    const url = `${baseUrl}/uploads/${base}.${photo.ext}`;
    writeLog(`[verifyOtp] registry photo saved — technician_id=${technicianId} file=${base}.${photo.ext} bytes=${photo.buffer.length}`);
    return url;
  } catch (err) {
    writeLog(`[verifyOtp] registry photo not saved — technician_id=${technicianId} error=${err.message}`);
    return null;
  }
}

// A copy of an ASMX reply for ip_asmx_logs, with a base64 tech_photo
// replaced by its length.
function _withoutPhotoBase64(body) {
  const photo = body?.technician?.tech_photo;
  if (photo == null || photo === '' || _isPhotoUrl(photo)) return body;
  return { ...body, technician: { ...body.technician, tech_photo: _photoLogLabel(photo) } };
}

// Turns the registry's technician object into the fields ip_technicians uses.
// Handles both shapes:
//   TechnicianLoginCheck — branch_id: ["03","04","07"], default_branch_id: "07"
//   legacy registry      — branch_id: 7
// The registry's branch values are ASMX branch CODES, matched against
// ip_branches.branch_code to find our branch_id (see verifyOtp and
// services/branchCodes.js) — branch_id is set there, not here.
// With several branches and no default_branch_id, no branch is picked
// (never guessed). Returns null when there is no usable object.
function _normalizeRegistryTechnician(raw) {
  if (!raw || typeof raw !== 'object') return null;

  const branchCodes = (Array.isArray(raw.branch_id) ? raw.branch_id : [raw.branch_id])
    .map(_blankToNull)
    .filter(v => v != null)
    .map(String);
  const branchCode = _blankToNull(raw.default_branch_id) != null
    ? String(_blankToNull(raw.default_branch_id))
    : (branchCodes.length === 1 ? branchCodes[0] : null);

  const maxDaily = Number(raw.max_daily_bookings);

  return {
    externalId:         _blankToNull(raw.technician_id) != null ? String(raw.technician_id) : null,
    name:               _blankToNull(raw.name),
    email:              _blankToNull(raw.email),
    branchCodes,
    branchCode,
    branch_id:          null, // resolved from branchCode via ip_branches.branch_code
    technician_code:    _blankToNull(raw.technician_code),
    specialization:     _blankToNull(raw.specialization),
    tech_photo:         _blankToNull(raw.tech_photo),
    tech_city:          _blankToNull(raw.tech_city),
    max_daily_bookings: Number.isInteger(maxDaily) && maxDaily > 0 ? maxDaily : null,
  };
}

// ASMX branch codes as a JSON string for ip_technicians.branch_ids, e.g.
// '["03","04","07"]'. null when there are none, so COALESCE keeps the
// stored list (local-fallback logins never clear it).
function _asmxBranchIdsJson(t) {
  return t?.branchCodes?.length ? JSON.stringify(t.branchCodes) : null;
}

// ASMX branch code ("07") → our branch_id, via ip_branches.branch_code
// (non-deleted branches only). Unknown code, or the lookup failing (e.g.
// branch_code column not added yet) → null, so the technician's existing
// branch is kept instead of the login failing.
async function _resolveBranchIdFromCode(code) {
  if (code == null) return null;
  try {
    return await resolveBranchIdByCode(code, 'query');
  } catch (err) {
    writeLog(`[verifyOtp] branch_code lookup failed — code=${code} error=${err.code ?? err.message}`);
    return null;
  }
}

// branch_id when it is a real branch in ip_branches, else null — so a stale or
// mistyped ip_users.user_branch_id never becomes a technician's branch.
async function _validBranchId(branchId) {
  if (branchId == null || branchId === '') return null;
  const [[row]] = await db.query(
    'SELECT branch_id FROM ip_branches WHERE branch_id = ? AND deleted_at IS NULL LIMIT 1',
    [branchId]
  );
  return row ? Number(row.branch_id) : null;
}

// ── Local technician fallback lookup ──────────────────────────────────────────
// Used only when the Jayamala registry responds "not found" for a technician
// login. Checks whether this mobile is already known locally as a technician
// (ip_users.user_microlab_type = 'technician'). Shared by sendOtp and
// verifyOtp so the fallback condition is defined in exactly one place.
async function _findLocalTechnicianUser(mobile) {
  const [rows] = await db.query(
    `SELECT user_id, user_branch_id, user_city
     FROM ip_users
     WHERE user_mobile_no = ? AND user_microlab_type = 'technician'
     LIMIT 1`,
    [mobile]
  );
  return rows[0] ?? null;
}

// After "Log out & continue": the number was logged in to the OTHER app
// (customer ↔ technician) on another device. One device per number, so that
// login ends now — its token stops working and the app is sent back to the
// login screen. A technician is also taken offline, the same as logout().
// Never fails the login that is happening now.
async function _endOtherAppSession(userId, role, sessionRow, mobile) {
  if (!sessionRow || !sessions.isActive(sessionRow.other_is_logged_in, sessionRow.other_auth_token)) return;
  const other = sessions.otherRoleOf(role);
  try {
    await sessions.clearLogin(userId, other, db);
    if (other === 'technician') {
      const [[tech]] = await db.query(
        'SELECT technician_id FROM ip_technicians WHERE user_id = ? LIMIT 1', [userId]);
      if (tech) {
        await db.query(
          `UPDATE ip_technician_sessions SET ended_at = NOW(), session_status = 'ended'
           WHERE technician_id = ? AND ended_at IS NULL`, [tech.technician_id]);
        await db.query(
          `UPDATE ip_technician_live_location SET online_status = 'offline', socket_id = NULL, updated_at = NOW()
           WHERE technician_id = ?`, [tech.technician_id]);
        await sessions.clearTechnicianPushToken(tech.technician_id, db);
        try { forceTechnicianOffline(Number(tech.technician_id)); } catch (_) {}
      }
    }
    try { emitForceLogout(userId, other); } catch (_) {}
    writeLog(`[verifyOtp] mobile=${mobile} — "Log out & continue": ${other} login on the other device ended`);
  } catch (err) {
    writeLog(`[verifyOtp] ending the ${other} login failed (non-fatal) — ${err.message}`);
  }
}

exports.verifyOtp = async (req, res) => {
  try {
    const { mobile, otp, role = 'customer', forceLogout = false } = req.body;

    if (!mobile || !otp) {
      return res.status(422).json({ success: false, message: 'Mobile and OTP required' });
    }

    // Demo account bypass — fixed OTP for Play Store review, never expires
    const isDemo = process.env.DEMO_OTP && otp === process.env.DEMO_OTP && (
      (process.env.DEMO_MOBILE      && mobile === process.env.DEMO_MOBILE) ||
      (process.env.DEMO_TECH_MOBILE && mobile === process.env.DEMO_TECH_MOBILE)
    );

    let dbUser;
    if (isDemo) {
      // Look up by mobile only — skip OTP and expiry check, don't consume the OTP
      // so the fixed code remains reusable across Play Store review sessions.
      const [[demoUser]] = await db.query(
        `SELECT user_id, client_id, user_name, user_microlab_type, user_mobile_no
         FROM ip_users WHERE user_mobile_no = ? AND user_active = 1 AND deleted_at IS NULL LIMIT 1`,
        [mobile]
      );
      if (!demoUser) {
        return res.status(401).json({ success: false, message: 'Invalid or expired OTP' });
      }
      dbUser = demoUser;
      writeLog(`[verifyOtp] demo account login — mobile=${mobile}`);
    } else {
      // Atomic claim-and-consume: fold the validity check into the UPDATE's WHERE clause so
      // MySQL serializes concurrent requests to the same row — only one request can ever
      // clear a given OTP, closing the SELECT-then-UPDATE race that allowed double sessions.
      const [claim] = await db.query(
        `UPDATE ip_users
         SET user_otp = NULL, user_otp_expiry = NULL,
             user_last_active_at = NOW(), user_date_modified = NOW()
         WHERE user_mobile_no = ? AND user_otp = ? AND user_otp_expiry > NOW()
           AND user_active = 1 AND deleted_at IS NULL`,
        [mobile, otp]
      );

      if (claim.affectedRows === 0) {
        return res.status(401).json({ success: false, message: 'Invalid or expired OTP' });
      }

      // Safe to fetch by mobile alone — the UPDATE above proved this request exclusively
      // consumed a valid OTP for this number.
      const [[fetchedUser]] = await db.query(
        `SELECT user_id, client_id, user_name, user_microlab_type, user_mobile_no
         FROM ip_users WHERE user_mobile_no = ? AND deleted_at IS NULL LIMIT 1`,
        [mobile]
      );
      dbUser = fetchedUser;
    }

    const tokenExpiry = new Date(Date.now() + 30 * 24 * 60 * 60 * 1000);

    // ── Single-active-session guard ───────────────────────────────────────────
    // After OTP proves ownership, before issuing a new token.
    // Skip for demo logins and when the user explicitly confirmed force-logout.
    // Uses OR (same reasoning as sendOtp's guard above): fires if EITHER
    // is_logged_in=1 OR user_auth_token is set.
    // This app's session and the other app's (customer ↔ technician): one
    // device per number, so either one blocks unless the user confirmed
    // "Log out & continue" — then the other device is logged out below.
    let sessionRow;
    if ((!isDemo && !forceLogout) || sessions.dualRoleEnabled()) {
      sessionRow = await sessions.sessionState(dbUser.user_id, role, db);
    }
    // Customer side closed by deleteAccount (the technician login still
    // works). sendOtp refuses it too; this also covers an OTP that was
    // requested through the technician login.
    if (role !== 'technician' && sessionRow?.closed_at) {
      writeLog(`[verifyOtp] rejected — mobile=${mobile} customer account was deleted`);
      return res.status(403).json({ success: false, message: 'This account has been deleted. Please contact support.' });
    }
    if (!isDemo && !forceLogout) {
      const sameApp  = sessions.isActive(sessionRow?.is_logged_in, sessionRow?.user_auth_token);
      const otherApp = sessions.isActive(sessionRow?.other_is_logged_in, sessionRow?.other_auth_token);
      if (sameApp || otherApp) {
        const otherRole = sameApp ? null : sessions.otherRoleOf(role);
        writeLog(`[verifyOtp] blocked — mobile=${mobile} already logged in on another device${otherRole ? ` as ${otherRole}` : ''} (user_id=${dbUser.user_id})`);
        return res.status(409).json({
          success: false,
          message: sessions.alreadyLoggedInMessage(otherRole),
        });
      }
    }

    // ── Technician path ───────────────────────────────────────────────────────
    if (role === 'technician') {
      // Look up PHP registry for canonical technician data.
      // t: registry technician object — set only when Jayamala confirms this number.
      // localTech: ip_users fallback row — set only when Jayamala says not-found
      //   but this mobile is already known locally as a technician.
      let t = null;
      let localTech = null;
      let phpResult;
      try {
        phpResult = await fetchFromRegistry(_technicianLoginUrl(), mobile, 'technician');
      } catch (err) {
        writeLog(`[verifyOtp] technician registry unreachable — ${err.message}`);
        return res.status(502).json({ success: false, code: 'REGISTRY_UNAVAILABLE', message: 'We couldn\'t verify your account right now. Please try again in a moment.' });
      }
      if (phpResult.body.status === 'success') {
        t = _normalizeRegistryTechnician(phpResult.body.technician);
      }
      if (t) {
        // Registry default branch CODE → our branch_id through
        // ip_branches.branch_code. Unknown/missing → null, so the existing
        // branch is kept.
        const resolvedBranchId = await _resolveBranchIdFromCode(t.branchCode);
        writeLog(`[verifyOtp] registry success — mobile=${mobile} external_technician_id=${t.externalId ?? 'none'} branch_codes=[${t.branchCodes.join(',')}] default_branch=${t.branchCode ?? 'none'} resolved_branch_id=${resolvedBranchId ?? 'none(keep existing)'} technician_code=${t.technician_code} specialization=${t.specialization} tech_photo=${_photoLogLabel(t.tech_photo)} tech_city=${t.tech_city} max_daily_bookings=${t.max_daily_bookings}`);
        t.branch_id = resolvedBranchId;
      } else {
        // Not found in Jayamala — fall back to local ip_users before rejecting.
        localTech = await _findLocalTechnicianUser(mobile);
        if (!localTech) {
          writeLog(`[verifyOtp] registry rejected — mobile=${mobile} msg=${phpResult.body.msg ?? '—'}`);
          return res.status(404).json({ success: false, message: 'This mobile number is not registered as a MicroLab phlebotomist. Please contact your admin.' });
        }
        writeLog(`[verifyOtp] not found in Jayamala but found locally — user_id=${localTech.user_id}`);
      }

      // Find or auto-create ip_technicians row — same lookup regardless of
      // whether the technician was confirmed via Jayamala or the local fallback.
      //
      // Match order: the external ASMX technician ID (technician_id_ref) first,
      // then this mobile number. Our own technician_id primary key is never
      // changed — technician_id_ref is only the link to the external API.
      let existingRows = [];
      let matchedBy = 'none';
      if (t?.externalId) {
        const [refRows] = await db.query(
          `SELECT tech.user_id, tech.technician_id, tech.branch_id, tech.default_branch_id, tech.tech_photo
           FROM ip_technicians tech
           WHERE tech.technician_id_ref = ?
           LIMIT 1`,
          [t.externalId]
        );
        if (refRows.length > 0) {
          if (Number(refRows[0].user_id) !== Number(dbUser.user_id)) {
            // The external technician is already linked to a different
            // MicroLab user. Never re-link silently — that would move one
            // person's technician record onto another account.
            writeLog(`[verifyOtp] technician_id_ref conflict — ref=${t.externalId} is linked to technician_id=${refRows[0].technician_id} user_id=${refRows[0].user_id}, but this login is user_id=${dbUser.user_id} mobile=${mobile}`);
            return res.status(409).json({
              success: false,
              message: 'This phlebotomist is already linked to another account. Contact admin.',
            });
          }
          existingRows = refRows;
          matchedBy = 'technician_id_ref';
        }
      }
      if (existingRows.length === 0) {
        [existingRows] = await db.query(
          `SELECT u.user_id, tech.technician_id, tech.branch_id, tech.default_branch_id, tech.tech_photo
           FROM ip_users u
           JOIN ip_technicians tech ON tech.user_id = u.user_id
           WHERE u.user_mobile_no = ? AND u.user_microlab_type = 'technician'
           ORDER BY tech.technician_id ASC LIMIT 1`,
          [mobile]
        );
        if (existingRows.length > 0) matchedBy = 'mobile';
      }
      writeLog(`[verifyOtp] existingRows found=${existingRows.length} matched_by=${matchedBy} technician_id=${existingRows[0]?.technician_id ?? 'none'} technician_id_ref=${t?.externalId ?? 'none'} branch_id=${existingRows[0]?.branch_id ?? 'none'}`);

      let dbTechnicianId, dbBranchId;
      if (existingRows.length > 0) {
        dbTechnicianId = existingRows[0].technician_id;
        dbBranchId     = existingRows[0].branch_id;

        // Refresh the registry-sourced columns on every login so admin-side
        // changes (Jayamala, or ip_users in the local-fallback case) reach
        // ip_technicians instead of being frozen at first-ever login.
        // COALESCE keeps the existing DB value whenever this login's source
        // has nothing for that field — an update here can never blank out
        // previously-set data with NULL. Only these 6 columns have any real
        // data source in this flow; everything else (tech_address, gps_data,
        // is_available, technician_active, etc.) is left untouched.
        // Local fallback (registry didn't return this technician): the default
        // branch code saved at an earlier registry login first, then
        // ip_users.user_branch_id — each only when it is a real branch.
        // Neither → null, which keeps the existing branch.
        let newBranchId = t?.branch_id ?? null;
        if (!t) {
          newBranchId = (await _resolveBranchIdFromCode(existingRows[0].default_branch_id))
            ?? (await _validBranchId(localTech?.user_branch_id));
        }
        const newTechCity = t?.tech_city ?? localTech?.user_city    ?? null;
        // Registry photo → a link (base64 is saved as a file first). Skipped
        // when the technician uploaded their own photo in the app: that one wins.
        if (t) {
          t.tech_photo = APP_UPLOADED_PHOTO_RE.test(String(existingRows[0].tech_photo ?? ''))
            ? null
            : await _registryPhotoToUrl(t.tech_photo, dbTechnicianId);
        }
        writeLog(`[verifyOtp] refreshing ip_technicians technician_id=${dbTechnicianId} source=${t ? 'jayamala' : 'local_fallback'} newBranchId=${newBranchId} technician_code=${t?.technician_code ?? 'null(coalesce keeps existing)'} tech_photo=${t?.tech_photo ?? 'null(coalesce keeps existing)'} tech_city=${newTechCity} max_daily_bookings=${t?.max_daily_bookings ?? 'null(coalesce keeps existing)'}`);
        const [updResult] = await db.query(
          `UPDATE ip_technicians
           SET technician_id_ref  = COALESCE(?, technician_id_ref),
               branch_id          = COALESCE(?, branch_id),
               branch_ids         = COALESCE(?, branch_ids),
               default_branch_id  = COALESCE(?, default_branch_id),
               technician_code    = COALESCE(?, technician_code),
               specialization     = COALESCE(?, specialization),
               -- A photo the technician uploaded in the app (technicianController.
               -- uploadProfilePhoto, file technician_<id>_…) wins over the registry's.
               tech_photo         = IF(tech_photo LIKE '%/uploads/technician\\_%', tech_photo, COALESCE(?, tech_photo)),
               tech_city          = COALESCE(?, tech_city),
               max_daily_bookings = COALESCE(?, max_daily_bookings)
           WHERE technician_id = ?`,
          [t?.externalId ?? null, newBranchId, _asmxBranchIdsJson(t), t?.branchCode ?? null,
           t?.technician_code ?? null, t?.specialization ?? null,
           t?.tech_photo ?? null, newTechCity, t?.max_daily_bookings ?? null,
           dbTechnicianId]
        );
        writeLog(`[verifyOtp] refresh UPDATE result — affectedRows=${updResult.affectedRows} changedRows=${updResult.changedRows}`);
        dbBranchId = newBranchId ?? dbBranchId;
      } else if (t) {
        // Registry-sourced insert. ip_technicians.branch_id is NOT NULL, so
        // when the registry branch couldn't be resolved, fall back to
        // ip_users.user_branch_id; if that is empty too, refuse (never guess).
        let insertBranchId = t.branch_id;
        if (insertBranchId == null) {
          const localRow = await _findLocalTechnicianUser(mobile);
          insertBranchId = await _validBranchId(localRow?.user_branch_id);
        }
        if (insertBranchId == null) {
          writeLog(`[verifyOtp] registry insert blocked — no valid branch (codes=[${t.branchCodes.join(',')}] default=${t.branchCode ?? 'none'}) and ip_users.user_branch_id is empty — user_id=${dbUser.user_id}`);
          return res.status(422).json({
            success: false,
            message: 'Your account isn\'t linked to a MicroLab branch yet. Please contact your admin.',
          });
        }
        // max_daily_bookings is left out when the registry doesn't send it,
        // so the schema default applies instead of NULL.
        const hasMax = t.max_daily_bookings != null;
        // The file name needs our technician_id, known only after the insert:
        // a link is inserted as it is, a base64 photo is saved just below.
        const registryPhoto = t.tech_photo;
        t.tech_photo = _isPhotoUrl(registryPhoto) && String(registryPhoto).trim().length <= PHOTO_URL_MAX_LEN
          ? String(registryPhoto).trim() : null;
        const [techResult] = await db.query(
          `INSERT INTO ip_technicians
             (user_id, technician_id_ref, branch_id, branch_ids, default_branch_id, technician_code, specialization,
              tech_photo, tech_city, is_available${hasMax ? ', max_daily_bookings' : ''}, technician_active)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 1${hasMax ? ', ?' : ''}, 1)`,
          [dbUser.user_id, t.externalId, insertBranchId, _asmxBranchIdsJson(t), t.branchCode,
           t.technician_code, t.specialization,
           t.tech_photo, t.tech_city, ...(hasMax ? [t.max_daily_bookings] : [])]
        );
        dbTechnicianId = techResult.insertId;
        dbBranchId     = insertBranchId;
        if (t.tech_photo == null && registryPhoto != null && !_isPhotoUrl(registryPhoto)) {
          t.tech_photo = await _registryPhotoToUrl(registryPhoto, dbTechnicianId);
          if (t.tech_photo) {
            await db.query('UPDATE ip_technicians SET tech_photo = ? WHERE technician_id = ?', [t.tech_photo, dbTechnicianId]);
          }
        }
      } else {
        // Local-fallback insert. ip_technicians.branch_id is NOT NULL with no
        // schema default, so it must come from ip_users.user_branch_id — the
        // only field with no Jayamala equivalent that cannot be left NULL.
        // technician_code/specialization/tech_photo are nullable (no local
        // source, left NULL); max_daily_bookings/technician_active are omitted
        // so the schema's own defaults (8 / 1) apply — no invented values.
        const localBranchId = await _validBranchId(localTech.user_branch_id);
        if (localBranchId == null) {
          writeLog(`[verifyOtp] local fallback blocked — ip_users.user_branch_id=${localTech.user_branch_id ?? 'NULL'} is not a branch in ip_branches for user_id=${localTech.user_id}, cannot satisfy ip_technicians.branch_id (NOT NULL, no default)`);
          return res.status(422).json({
            success: false,
            message: 'Your account isn\'t linked to a MicroLab branch yet. Please contact your admin.',
          });
        }
        const [techResult] = await db.query(
          `INSERT INTO ip_technicians
             (user_id, branch_id, technician_code, specialization, tech_photo, tech_city, is_available)
           VALUES (?, ?, NULL, NULL, NULL, ?, 1)`,
          [localTech.user_id, localBranchId, localTech.user_city ?? null]
        );
        dbTechnicianId = techResult.insertId;
        dbBranchId     = localBranchId;
      }

      // Registry name/email → ip_users, only filling placeholders: the name
      // only while it is still the sendOtp placeholder "user_<mobile>", the
      // email only while empty. Never overwrites a real local value.
      if (t && (t.name || t.email)) {
        await db.query(
          `UPDATE ip_users
           SET user_name  = CASE WHEN user_name = ? AND ? IS NOT NULL THEN ? ELSE user_name END,
               user_email = CASE WHEN (user_email IS NULL OR user_email = '') AND ? IS NOT NULL THEN ? ELSE user_email END
           WHERE user_id = ?`,
          [`user_${mobile}`, t.name, t.name, t.email, t.email, dbUser.user_id]
        );
      }

      // Re-read branch_id from DB (admin may have changed it)
      const [[dbTech]] = await db.query(
        `SELECT t.branch_id, t.technician_code, t.specialization,
                t.tech_photo, t.tech_city,
                u.user_name, u.user_email
         FROM ip_technicians t JOIN ip_users u ON u.user_id = t.user_id
         WHERE t.technician_id = ?`,
        [dbTechnicianId]
      );
      dbBranchId = dbTech?.branch_id ?? dbBranchId;

      const token = jwt.sign(
        { id: dbTechnicianId, userId: dbUser.user_id, mobile, role, branchId: dbBranchId },
        process.env.JWT_SECRET,
        { expiresIn: '30d' }
      );

      // Session claim — unconditional. Whatever was previously in
      // user_auth_token belonged to an old session (a different device, or
      // this same device's earlier login); a real OTP has already proven
      // this request owns the number (the atomic claim above this
      // function's OTP check made sure of that), so it always wins,
      // silently invalidating that old token. That old token still LOOKS
      // well-formed to jwt.verify elsewhere in the app, but every
      // authenticated route re-checks it against this exact column
      // (grep authMiddleware.js) — once overwritten here, the old token no
      // longer matches what's on file and every request using it is
      // rejected from that point on. That is the actual revocation; there
      // is no separate "blocklist" to maintain.
      await db.query(
        `UPDATE ip_users
         SET user_auth_token = ?, user_token_expiry = ?, is_logged_in = 1, user_date_modified = NOW()
         WHERE user_id = ?`,
        [token, tokenExpiry, dbUser.user_id]
      );
      await sessions.saveLogin(dbUser.user_id, 'technician', token, tokenExpiry, db);
      writeLog(`[verifyOtp] technician_id=${dbTechnicianId} — new technician session claimed for mobile=${mobile}, any previous technician session on this number is now invalid`);
      try { emitForceLogout(dbUser.user_id, 'technician'); } catch (_) {}
      await _endOtherAppSession(dbUser.user_id, 'technician', sessionRow, mobile);

      // Create session + live_location rows
      let sessionId = null;
      try {
        const [sr] = await db.query(
          `INSERT INTO ip_technician_sessions
             (technician_id, branch_id, session_date, duty_start_at, session_status, availability_status)
           VALUES (?, ?, CURDATE(), NOW(), 'active', 'offline')`,
          [dbTechnicianId, dbBranchId]
        );
        sessionId = sr.insertId;
      } catch (_) {}

      try {
        await db.query(
          `INSERT INTO ip_technician_live_location
             (technician_id, session_id, online_status, task_status, last_ping_at)
           VALUES (?, ?, 'offline', 'idle', NOW())
           ON DUPLICATE KEY UPDATE
             session_id = VALUES(session_id), online_status = 'offline',
             task_status = 'idle', socket_id = NULL, booking_id = NULL, last_ping_at = NOW()`,
          [dbTechnicianId, sessionId]
        );
      } catch (_) {}

      return res.json({
        success: true,
        message: 'Login successful',
        data: {
          token,
          user: {
            technician_id:   dbTechnicianId,
            user_id:         dbUser.user_id,
            user_name:       dbTech?.user_name ?? t?.name,
            user_email:      dbTech?.user_email ?? t?.email,
            user_mobile_no:  mobile,
            branch_id:       dbBranchId,
            technician_code: dbTech?.technician_code ?? t?.technician_code ?? null,
            specialization:  dbTech?.specialization  ?? t?.specialization  ?? null,
            tech_photo:      dbTech?.tech_photo      ?? t?.tech_photo     ?? null,
            tech_city:       dbTech?.tech_city       ?? t?.tech_city      ?? null,
          },
          sessionId,
        },
      });
    }

    // ── Customer / patient path ───────────────────────────────────────────────
    // A technician account created outside the app (admin / registry) may
    // have no ip_clients row. Customer bookings need one, so a technician
    // logging in to the customer app for the first time gets it here —
    // the same rows sendOtp creates for a brand-new number.
    if (!dbUser.client_id) {
      const [clientResult] = await db.query(
        `INSERT INTO ip_clients
           (client_name, client_mobile_no, client_reg_source, client_date_created, client_date_modified)
         VALUES (?, ?, 'mobile_app', NOW(), NOW())`,
        [dbUser.user_name || `user_${mobile}`, mobile]
      );
      dbUser.client_id = clientResult.insertId;
      await db.query('UPDATE ip_users SET client_id = ? WHERE user_id = ?', [dbUser.client_id, dbUser.user_id]);
      writeLog(`[verifyOtp] customer login on an account with no client — ip_clients created client_id=${dbUser.client_id} user_id=${dbUser.user_id}`);
    }

    let patients = [];
    try {
      [patients] = await db.query('SELECT * FROM ip_patients WHERE patient_mobile = ?', [mobile]);
    } catch (_) {
      try {
        [patients] = await db.query('SELECT * FROM ip_patients WHERE patient_phone = ?', [mobile]);
      } catch (_2) {}
    }

    let patient;
    const isNewUser = patients.length === 0;
    if (isNewUser) {
      const [result] = await db.query(
        `INSERT INTO ip_patients (client_id, patient_name, patient_mobile, patient_relation, created_by)
         VALUES (?, ?, ?, 'Self', ?)`,
        [dbUser.client_id, `user_${mobile}`, mobile, `user_${mobile}`]
      );
      patient = { patient_id: result.insertId, patient_mobile: mobile, patient_relation: 'Self' };
    } else {
      patient = patients[0];
    }

    // UserLoginCheck — determine if customer is existing or new patient on ASMX
    let isExistingOnAsmx = false;
    try {
      const loginCheck = await fetchFromRegistry(process.env.CLIENT_SERVER_URL, mobile, 'patient_user');
      isExistingOnAsmx = loginCheck.body.status === 'success';
      writeLog(`[verifyOtp] UserLoginCheck — mobile=${mobile} existing=${isExistingOnAsmx} msg=${loginCheck.body.msg ?? ''}`);
    } catch (err) {
      console.warn('[verifyOtp] UserLoginCheck unreachable (non-fatal):', err.message);
    }

    // Fetch patient list from ASMX web service (GetPatientList) — only for existing patients
    let phpPatients = [];
    if (isExistingOnAsmx) {
      try {
        const phpResult = await fetchFromRegistry(process.env.CLIENT_PATIENT_URL, mobile, 'patient');
        if (phpResult.body.status === 'success') {
          phpPatients = Array.isArray(phpResult.body.patient) ? phpResult.body.patient : [];
        }
      } catch (err) {
        console.warn('[verifyOtp] GetPatientList unreachable (non-fatal):', err.message);
      }
    }

    // Sync all ASMX patients into ip_patients (upsert by patient_id_ref, runs every login)
    let profileAutoFilled = false;
    if (phpPatients.length > 0) {
      const selfP = phpPatients.find(p => p.relation === 'Self') || phpPatients[0];
      // Patients the customer edited whose change hasn't reached ASMX yet —
      // ASMX still has the old details, so don't copy them over the edit.
      const pendingIds = await pendingPatientIds(dbUser.client_id);

      for (const p of phpPatients) {
        const dobParts = p.date_of_birth ? p.date_of_birth.split('-') : null;
        const dob = dobParts && dobParts.length === 3
          ? (dobParts[0].length <= 2 ? `${dobParts[2]}-${dobParts[1]}-${dobParts[0]}` : p.date_of_birth)
          : null;
        const isSelf      = p === selfP;
        const patientIdRef = String(p.patient_id);

        // Check if this ASMX patient is already stored (by patient_id_ref + client_id)
        const [existing] = await db.query(
          'SELECT patient_id FROM ip_patients WHERE client_id = ? AND patient_id_ref = ? LIMIT 1',
          [dbUser.client_id, patientIdRef]
        );

        if (existing.length > 0 && pendingIds.has(Number(existing[0].patient_id))) {
          writeLog(`[verifyOtp] patient_id=${existing[0].patient_id} ref=${patientIdRef} has an edit pending for ASMX — not overwritten`);
        } else if (existing.length > 0) {
          // Update the already-synced row
          await db.query(
            `UPDATE ip_patients
             SET patient_name=?, patient_gender=?, patient_city=?, patient_address=?,
                 patient_email=?, patient_dob=?, patient_age=?, patient_relation=?,
                 health_conditions=?, patient_photo=?, updated_at=NOW()
             WHERE patient_id=?`,
            [p.name, p.gender || null, p.location || null, p.address || null,
             p.email || null, dob, p.age || null, p.relation || (isSelf ? 'Self' : null),
             p.health_condition || null, p.photo || null, existing[0].patient_id]
          );
        } else if (isSelf) {
          // Update the primary patient row and stamp its patient_id_ref
          await db.query(
            `UPDATE ip_patients
             SET patient_name=?, patient_gender=?, patient_city=?, patient_address=?,
                 patient_email=?, patient_dob=?, patient_age=?, patient_relation=?,
                 health_conditions=?, patient_photo=?, patient_id_ref=?, updated_at=NOW()
             WHERE patient_id=?`,
            [p.name, p.gender || null, p.location || null, p.address || null,
             p.email || null, dob, p.age || null, p.relation || 'Self',
             p.health_condition || null, p.photo || null, patientIdRef, patient.patient_id]
          );
          if (isNewUser) {
            await db.query(
              'UPDATE ip_users SET user_name=?, user_email=?, user_date_modified=NOW() WHERE user_id=?',
              [p.name, p.email || null, dbUser.user_id]
            );
            await db.query(
              'UPDATE ip_clients SET client_name=?, client_date_modified=NOW() WHERE client_id=?',
              [p.name, dbUser.client_id]
            );
            patient = { ...patient, patient_name: p.name, patient_gender: p.gender,
                        patient_city: p.location, patient_relation: p.relation || 'Self' };
            profileAutoFilled = true;
          }
          writeLog(`[verifyOtp] self patient synced from ASMX — mobile=${mobile} name=${p.name}`);
        } else {
          // Insert new family member
          await db.query(
            `INSERT INTO ip_patients
               (client_id, patient_name, patient_gender, patient_city, patient_address,
                patient_email, patient_dob, patient_age, patient_relation,
                health_conditions, patient_photo, patient_id_ref, patient_mobile, created_by)
             VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'asmx_sync')`,
            [dbUser.client_id, p.name, p.gender || null, p.location || null, p.address || null,
             p.email || null, dob, p.age || null, p.relation || null,
             p.health_condition || null, p.photo || null, patientIdRef, mobile]
          );
          writeLog(`[verifyOtp] family member inserted from ASMX — name=${p.name} ref=${patientIdRef}`);
        }
      }
    }

    const token = jwt.sign(
      {
        id:        patient.patient_id,
        user_id:   dbUser.user_id,
        client_id: dbUser.client_id,
        mobile,
        role,
        // Always the customer type here: for a number that is also a
        // technician, user_microlab_type says 'technician', but this token
        // is for the customer app (it becomes the clientSync initiator type).
        user_type: 'patient_user',
      },
      process.env.JWT_SECRET,
      { expiresIn: '30d' }
    );

    // Session claim — unconditional. See the identical technician-branch
    // claim above for the full reasoning: a real OTP already proved this
    // request owns the number, so it always wins, and authMiddleware's own
    // live comparison against this column (not just JWT signature
    // validity) is what makes that overwrite the actual revocation of
    // whatever token was here before — old device, or this device's own
    // earlier login.
    await db.query(
      `UPDATE ip_users
       SET user_auth_token = ?, user_token_expiry = ?, is_logged_in = 1, user_date_modified = NOW()
       WHERE user_id = ?`,
      [token, tokenExpiry, dbUser.user_id]
    );
    await sessions.saveLogin(dbUser.user_id, 'customer', token, tokenExpiry, db);
    writeLog(`[verifyOtp] client_id=${dbUser.client_id} — new customer session claimed for mobile=${mobile}, any previous customer session on this number is now invalid`);
    try { emitForceLogout(dbUser.user_id, 'customer'); } catch (_) {}
    await _endOtherAppSession(dbUser.user_id, 'customer', sessionRow, mobile);

    return res.json({
      success: true,
      message: 'Login successful',
      data: { token, user: patient, patients: phpPatients, is_new_user: isNewUser && !profileAutoFilled, ip_user_id: dbUser.user_id },
    });

  } catch (err) {
    const errDetail = `${err.message} | code=${err.code} | sql=${err.sql}`;
    writeLog(`[verifyOtp] ERROR — ${errDetail}`);
    console.error('verifyOtp error:', err);
    res.status(500).json({ success: false, message: 'Server error', debug: errDetail });
  }
};

exports.registerFcmToken = async (req, res) => {
  try {
    const { user_id } = req.user;
    const { token } = req.body;
    if (!token) return res.status(422).json({ success: false, message: 'token required' });

    await db.query(
      `UPDATE ip_users SET user_notification_token = ? WHERE user_id = ?`,
      [token, user_id]
    );
    // Also kept per app, so customer notifications go to the customer app and
    // technician notifications to the technician app on the same number.
    await sessions.saveFcmToken(user_id ?? req.user.userId, sessions.roleOfToken(req.user), token, db);
    res.json({ success: true });
  } catch (err) {
    console.error('registerFcmToken error:', err);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

exports.logout = async (req, res) => {
  try {
    const { user_id, role, id: technicianId } = req.user;

    await db.query(
      `UPDATE ip_users
       SET user_auth_token = NULL, user_token_expiry = NULL,
           session_id = NULL, is_logged_in = 0, user_date_modified = NOW()
       WHERE user_id = ?`,
      [user_id]
    );
    // Ends this app's session only; the same number stays logged in to the
    // other app (customer / technician).
    await sessions.clearLogin(user_id ?? req.user.userId, sessions.roleOfToken(req.user), db);

    // Technician logout: close active session, mark offline, remove from dispatch pool.
    if (role === 'technician' && technicianId) {
      const connection = await db.getConnection();
      try {
        await connection.beginTransaction();
        await connection.query(
          `UPDATE ip_technician_sessions
           SET ended_at = NOW(), session_status = 'ended'
           WHERE technician_id = ? AND ended_at IS NULL`,
          [technicianId]
        );
        await connection.query(
          `UPDATE ip_technician_live_location
           SET online_status = 'offline', socket_id = NULL, updated_at = NOW()
           WHERE technician_id = ?`,
          [technicianId]
        );
        await connection.query(
          `UPDATE ip_users u
           JOIN ip_technicians t ON t.user_id = u.user_id
           SET u.is_logged_in = 0, u.user_date_modified = NOW()
           WHERE t.technician_id = ?`,
          [technicianId]
        );
        await connection.commit();
      } catch (e) {
        await connection.rollback();
        console.error('[logout] technician cleanup error:', e.message);
      } finally {
        connection.release();
      }
      // A logged-out phone must not keep getting technician pushes.
      try { await sessions.clearTechnicianPushToken(technicianId, db); }
      catch (e) { console.error('[logout] push token not cleared:', e.message); }
      forceTechnicianOffline(Number(technicianId));
      console.log(`🚪 [logout] technician_id=${technicianId} fully logged out`);
    }

    res.json({ success: true, message: 'Logged out successfully' });
  } catch (err) {
    console.error('logout error:', err);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

// The patient side of the admin panel's "Deactivate" (MicroLab doc "fields to
// update when deactivating an account"): ip_clients.client_active = 0 and the
// Self patient's patient_active = 0. Family members stay active.
async function _deactivatePatientRows(connection, clientId) {
  if (clientId == null) return;
  await connection.query(
    'UPDATE ip_clients SET client_active = 0 WHERE client_id = ?', [clientId]);
  await connection.query(
    `UPDATE ip_patients SET patient_active = 0, updated_at = NOW()
     WHERE client_id = ? AND patient_relation = 'Self'`,
    [clientId]
  );
}

exports.deleteAccount = async (req, res) => {
  try {
    const { user_id } = req.user;

    const [[tech]] = await db.query(
      'SELECT technician_id FROM ip_technicians WHERE user_id = ? LIMIT 1', [user_id]);
    const [[me]] = await db.query(
      'SELECT client_id FROM ip_users WHERE user_id = ? LIMIT 1', [user_id]);
    const clientId = me?.client_id ?? null;

    // A number that is also a technician: close the customer side and mark
    // the patient rows inactive (same as the admin panel), but keep
    // ip_users.user_active, so the technician app keeps working. In one
    // transaction. Without ip_user_sessions (legacy) nothing is changed here
    // and the whole account is deactivated below, as before.
    if (tech) {
      const conn = await db.getConnection();
      let closed = false;
      try {
        await conn.beginTransaction();
        closed = await sessions.closeCustomerSide(user_id, conn);
        if (closed) {
          await _deactivatePatientRows(conn, clientId);
          await conn.commit();
        } else {
          await conn.rollback();
        }
      } catch (txErr) {
        await conn.rollback();
        throw txErr;
      } finally {
        conn.release();
      }
      if (closed) {
        writeLog(`[deleteAccount] user_id=${user_id} is also technician_id=${tech.technician_id} — customer side closed, client_id=${clientId ?? '-'} client_active=0, Self patient_active=0, technician login kept`);
        try { emitForceLogout(user_id, 'customer'); } catch (_) {}
        return res.json({ success: true, message: 'Account deleted' });
      }
    }

    // Soft-delete = the admin panel's "Deactivate" for a patient account
    // (MicroLab doc "fields to update when deactivating an account"):
    //   ip_clients.client_active = 0, the Self patient's patient_active = 0,
    //   ip_users.user_active = 0 — in one transaction. Family members stay
    //   active. Admin-panel logins (user_type 1 or 2) and active technicians
    //   keep user_active, so their admin panel / technician app still work.
    // sendOtp / verifyOtp and the per-request check refuse inactive numbers;
    // the rows are kept, so the admin panel's Activate brings the account back.
    const usersWhere = clientId != null ? 'client_id = ?' : 'user_id = ?';

    const connection = await db.getConnection();
    try {
      await connection.beginTransaction();
      await _deactivatePatientRows(connection, clientId);
      await connection.query(
        `UPDATE ip_users SET user_active = 0, user_date_modified = NOW()
         WHERE ${usersWhere}
           AND COALESCE(user_type, 0) NOT IN (1, 2)
           AND NOT EXISTS (SELECT 1 FROM ip_technicians t
                           WHERE t.user_id = ip_users.user_id AND t.technician_active = 1)`,
        [clientId ?? user_id]
      );
      // This login ends either way.
      await connection.query(
        `UPDATE ip_users
         SET user_auth_token = NULL, user_token_expiry = NULL,
             is_logged_in = 0, user_date_modified = NOW()
         WHERE user_id = ?`,
        [user_id]
      );
      await connection.commit();
    } catch (txErr) {
      await connection.rollback();
      throw txErr;
    } finally {
      connection.release();
    }
    // Also end the customer session row, which is what the auth middleware checks.
    await sessions.clearLogin(user_id, 'customer', db);
    try { emitForceLogout(user_id, 'customer'); } catch (_) {}
    writeLog(`[deleteAccount] user_id=${user_id} client_id=${clientId ?? '-'} set inactive (client_active=0, Self patient_active=0, user_active=0)`);
    res.json({ success: true, message: 'Account deleted' });
  } catch (err) {
    console.error('deleteAccount error:', err);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};
