// Push notifications to a technician (phlebotomist) app, by technician id.
// Uses the technician app's own push token (services/userSessions.js), with
// the live-location token as a fallback — the same lookup as the reminder
// scheduler and the unassign notice. Never throws: returns { sent, reason }.
const db            = require('../config/db');
const { messaging } = require('../config/firebase');
const userSessions  = require('./userSessions');

const TOKEN_SQL =
  `SELECT ${userSessions.TECHNICIAN_PUSH_TOKEN} AS user_notification_token,
          tll.fcm_token AS live_fcm_token
   FROM ip_technicians t
   JOIN ip_users u ON u.user_id = t.user_id${userSessions.PUSH_TOKEN_JOINS}
   LEFT JOIN ip_technician_live_location tll ON tll.technician_id = t.technician_id
   WHERE t.technician_id = ? LIMIT 1`;
const TOKEN_SQL_FALLBACK =
  `SELECT u.user_notification_token, tll.fcm_token AS live_fcm_token
   FROM ip_technicians t
   JOIN ip_users u ON u.user_id = t.user_id
   LEFT JOIN ip_technician_live_location tll ON tll.technician_id = t.technician_id
   WHERE t.technician_id = ? LIMIT 1`;

/**
 * @param {number} technicianId
 * @param {{title: string, body: string, data?: Object}} msg  data values are sent as strings
 */
async function sendToTechnician(technicianId, { title, body, data = {} }) {
  if (!messaging) return { sent: false, reason: 'messaging not initialised' };
  try {
    const [[row]] = await userSessions.withSchemaFallback(db, 'execute',
      TOKEN_SQL, [technicianId], TOKEN_SQL_FALLBACK);
    const token = row?.user_notification_token || row?.live_fcm_token;
    if (!token) return { sent: false, reason: 'no FCM token' };
    await messaging.send({
      token,
      notification: { title, body },
      data: Object.fromEntries(Object.entries(data).map(([k, v]) => [k, String(v ?? '')])),
      android: { priority: 'high', notification: { channelId: 'booking_updates' } },
      apns: { payload: { aps: { sound: 'default' } } }, // iOS sound; Android ignores
    });
    return { sent: true };
  } catch (err) {
    return { sent: false, reason: err.message };
  }
}

module.exports = { sendToTechnician };
