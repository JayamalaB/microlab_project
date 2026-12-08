const db            = require('../config/db');
const { messaging } = require('../config/firebase');
const fs            = require('fs');
const path          = require('path');
const dbLogger      = require('../utils/dbLogger');
const userSessions  = require('./userSessions');

const CHANNEL_ID = 'booking_updates';
const LOG_FILE   = path.join(__dirname, '..', 'logs', 'customer_push.log');

function writeLog(msg) {
  const ist  = new Date().toLocaleString('en-IN', { timeZone: 'Asia/Kolkata', hour12: false }).replace(',', '') + ' IST';
  const line = `[${ist}] ${msg}\n`;
  process.stdout.write(line);
  fs.appendFileSync(LOG_FILE, line, 'utf8');
  dbLogger.logCustomerPushEvent(msg);
}

/**
 * The booking number shown in push notifications: the lab's reference_no
 * ("Ref No. 183114"); before the booking has synced to the lab, our Admin
 * No. (booking_ref). null when neither is known.
 */
function refLabelOf(row) {
  const ref = String(row?.reference_no ?? '').trim();
  if (ref) return `Ref No. ${ref}`;
  const admin = String(row?.booking_ref ?? '').trim();
  return admin ? `Admin No. ${admin}` : null;
}

// Same, looked up by booking id ('' on any error — never blocks a push).
async function refLabel(bookingId) {
  try {
    const [[row]] = await db.execute(
      'SELECT reference_no, booking_ref FROM ip_bookings WHERE booking_id = ? LIMIT 1', [bookingId]);
    return refLabelOf(row) ?? '';
  } catch (_) {
    return '';
  }
}

// "<body> · Ref No. 183114" — unless the body already names the booking.
function withRef(body, row) {
  const label = refLabelOf(row);
  if (!label) return body;
  const ref = String(row?.reference_no ?? '').trim();
  const admin = String(row?.booking_ref ?? '').trim();
  if ((ref && body.includes(ref)) || (admin && body.includes(admin))) return body;
  return `${body.replace(/\s+$/, '')} ${label}`;
}

/**
 * Sends a push notification to the app user who owns the booking.
 * Looks up the FCM token via ip_bookings.client_id → ip_users.
 * Silent no-op if Firebase is not initialised or no token is found.
 * The booking's number (Ref No. / Admin No.) is added to the end of the
 * message unless it already names the booking.
 *
 * @param {number} bookingId
 * @param {string} title
 * @param {string} body
 * @param {Object} extraData   — extra key/value pairs for message.data (strings only)
 */
async function sendToBookingOwner(bookingId, title, body, extraData = {}) {
  writeLog(`[customerPush] called — booking_id=${bookingId} title="${title}"`);

  if (!messaging) {
    writeLog(`[customerPush] skipped — Firebase not initialised`);
    return;
  }

  try {
    // The customer app's own push token. Not limited to
    // user_microlab_type = 'patient_user' any more: a technician can also book
    // as a customer on the same number (services/userSessions.js).
    const [[row]] = await userSessions.withSchemaFallback(db, 'execute',
      `SELECT ${userSessions.CUSTOMER_PUSH_TOKEN} AS user_notification_token,
              u.user_mobile_no, u.client_id, b.reference_no, b.booking_ref
       FROM ip_bookings b
       JOIN ip_users u ON u.client_id = b.client_id${userSessions.PUSH_TOKEN_JOINS}
       WHERE b.booking_id = ?
       ORDER BY (u.user_microlab_type = 'patient_user') DESC
       LIMIT 1`,
      [bookingId],
      `SELECT u.user_notification_token, u.user_mobile_no, u.client_id, b.reference_no, b.booking_ref
       FROM ip_bookings b
       JOIN ip_users u ON u.client_id = b.client_id
       WHERE b.booking_id = ? AND u.user_microlab_type = 'patient_user'
       LIMIT 1`
    );

    writeLog(`[customerPush] db row — mobile=${row?.user_mobile_no ?? 'NULL'} client_id=${row?.client_id ?? 'NULL'} has_token=${!!row?.user_notification_token}`);

    const token = row?.user_notification_token;
    if (!token) {
      writeLog(`[customerPush] skipped — no FCM token for booking_id=${bookingId} mobile=${row?.user_mobile_no ?? 'unknown'}`);
      return;
    }

    writeLog(`[customerPush] sending FCM — token=...${token.slice(-10)}`);

    await messaging.send({
      token,
      notification: { title, body: withRef(body, row) },
      data: { booking_id: String(bookingId), ...extraData },
      android: {
        priority: 'high',
        notification: { channelId: CHANNEL_ID },
      },
      apns: { payload: { aps: { sound: 'default' } } }, // iOS sound; Android ignores
    });

    writeLog(`[customerPush] ✅ sent — booking_id=${bookingId} mobile=${row.user_mobile_no}`);
  } catch (err) {
    writeLog(`[customerPush] ❌ failed — booking_id=${bookingId}: ${err.message}`);
  }
}

module.exports = { sendToBookingOwner, refLabel, refLabelOf, withRef };
