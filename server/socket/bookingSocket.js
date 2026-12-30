



// socket/bookingSocket.js
//
// Handles two booking domains on one socket server:
//   LAB       – technician visits patient to collect samples
//   TRANSPORT – driver picks up patient and drives to hospital
//
// Dispatch algorithm (lab and transport):
//   • Build sorted queue of nearest available actors (isOnline && isAvailable)
//   • Send to one actor at a time — up to MAX_ATTEMPTS silent retries per actor
//   • Active decline/reject → skip to next actor immediately
//   • Silent timeout       → retry same actor (up to MAX_ATTEMPTS); dismiss
//                            actor overlay after all attempts exhausted
//   • Queue exhausted      → extend with buildFullQueue (no size cap);
//                            emit booking_timeout if still nobody
//   • Race-condition guard → acceptedBookings Set blocks duplicate acceptances
//   • Newly-online inject  → on technician_online / driver_online, insert into
//                            active dispatch queues at correct sorted position
//                            (uncontacted slots only — current actor never displaced)
//   • Disconnect mid-job   → the job stays assigned; the technician reconnects
//                            and carries on (see the 'disconnect' handler)

'use strict';
const db              = require('../config/db');
const { branchCodeKey } = require('../services/branchCodes');
const { messaging }   = require('../config/firebase');
const { sendToBookingOwner, refLabelOf } = require('../services/customerPush');
const { syncVisitCompletionToClient } = require('../services/clientSync');
const { moveBookingToSlot } = require('../services/slotChange');
const { slotAtBranchSql, slotAtBranchParams } = require('../services/slotBranches');
const dispatchDistance = require('../services/dispatchDistance');
const userSessions = require('../services/userSessions');
const serviceCharge = require('../services/serviceCharge');
const assignHistory = require('../services/assignHistory');
const {
  findEligibleBranches,
  technicianActiveSlots,
  _hasSlotConflict,
} = require('../services/branchEligibility');
const fs              = require('fs');
const path            = require('path');
const dbLogger        = require('../utils/dbLogger');

const COLLECTION_LOG = path.join(__dirname, '..', 'logs', 'collection.log');
function clog(msg) {
  const ist = new Date().toLocaleString('en-IN', { timeZone: 'Asia/Kolkata', hour12: false }).replace(',', '') + ' IST';
  const line = `[${ist}] ${msg}\n`;
  process.stdout.write(line);
  fs.appendFileSync(COLLECTION_LOG, line, 'utf8');
  dbLogger.logCollectionEvent(msg);
}

const DISPATCH_LOG = path.join(__dirname, '..', 'logs', 'dispatch.log');
// Column-aligned dispatch trace: "HH:MM:SS | #bookingId | TAG | details".
// Fixed-width columns keep this scannable even when multiple bookings'
// dispatch attempts interleave in a live system.
function dlog(bookingId, tag, details = '') {
  const ts     = new Date().toLocaleTimeString('en-IN', { timeZone: 'Asia/Kolkata', hour12: false });
  const idCol  = String(bookingId != null ? `#${bookingId}` : '-').padEnd(6);
  const tagCol = String(tag).padEnd(15);
  const line   = `${ts} | ${idCol} | ${tagCol} | ${details}\n`;
  process.stdout.write(line);
  fs.appendFileSync(DISPATCH_LOG, line, 'utf8');
  dbLogger.logDispatchEvent(bookingId, tag, details);
}

// ── Who started a search, and how it ended (ip_dispatch_logs) ──────────────
// Every dispatch call is recorded with its trigger and caller:
//   DISPATCH_START   trigger=<what> by=<role:id>   — a search really began
//   DISPATCH_END     outcome=<how>                 — that search finished
//   DISPATCH_SKIPPED trigger=<what> by=<role:id> reason=<why> — call refused
// trigger: customer_app | scheduled | app_did_not_start | admin_create |
//   admin_dispatch | technician_cancel | customer_reschedule |
//   member_cancelled | server_restart
// by: customer:<user_id> | technician:<technician_id> | admin[:<id>] | system
// Restart recovery resumes a booking only when its latest START/END row is a
// START (the search was really running when the server stopped).
const openRuns = new Map(); // bookingId → "trigger=… by=…" of the running search

function _who(socket, data = {}) {
  let by = data.triggeredBy;
  if (!by) {
    if (socket?.isVirtual) by = 'system';
    else {
      const u = socket?.data?.user;
      const id = u ? (u.user_id ?? u.userId) : null;
      by = u?.role === 'technician' ? `technician:${u.id ?? id ?? '-'}` : `customer:${id ?? '-'}`;
    }
  }
  const trigger = data.trigger ?? (socket?.isVirtual ? 'server' : 'customer_app');
  return `trigger=${trigger} by=${by}`;
}

function _runSkipped(bookingId, who, reason) {
  if (bookingId != null) dlog(bookingId, 'DISPATCH_SKIPPED', `${who} reason=${reason}`);
}

function _runStart(bookingId, who) {
  if (bookingId == null || openRuns.has(bookingId)) return;
  openRuns.set(bookingId, who);
  dlog(bookingId, 'DISPATCH_START', who);
}

// Logged once per search. force: write it even when this process did not start
// the search (e.g. an accept arriving after a restart).
function _runEnd(bookingId, outcome, { force = false } = {}) {
  if (bookingId == null) return;
  if (!openRuns.has(bookingId) && !force) return;
  openRuns.delete(bookingId);
  dlog(bookingId, 'DISPATCH_END', `outcome=${outcome}`);
}

// "06:30:00" → "6:30 AM"
function _fmtTimeLabel(timeStr) {
  const [h, m] = timeStr.split(':').map(Number);
  const period = h < 12 ? 'AM' : 'PM';
  const h12 = h % 12 || 12;
  return `${h12}:${String(m).padStart(2, '0')} ${period}`;
}

// Send FCM push to one device — fire-and-forget, never blocks dispatch.
async function sendFcmPush(fcmToken, bookingData) {
  if (!messaging || !fcmToken) return;
  try {
    // DATA-ONLY — no notification field so firebaseMessagingBackgroundHandler
    // fires (killed/backgrounded app) and shows our custom notification with
    // Accept + Decline buttons and the 40-second timeoutAfter.
    const msgId = await messaging.send({
      token: fcmToken,
      data: {
        type:           'booking_request',
        bookingId:      String(bookingData.bookingId      ?? ''),
        patientId:      String(bookingData.patientId      ?? ''),
        patientName:    String(bookingData.patientName    ?? ''),
        patientMobile:  String(bookingData.patientMobile  ?? ''),
        patientAddress: String(bookingData.patientAddress ?? ''),
        patientLat:     String(bookingData.patientLat     ?? ''),
        patientLng:     String(bookingData.patientLng     ?? ''),
        hospital:       String(bookingData.hospital       ?? ''),
        bookingType:    String(bookingData.bookingType    ?? 'lab'),
        docRequired:    String(bookingData.docRequired    ?? false),
        branchId:       String(bookingData.branchId       ?? ''),
        branchName:     String(bookingData.branchName     ?? ''),
        slotId:          String(bookingData.slotId          ?? ''),
        slotLabel:       String(bookingData.slotLabel       ?? ''),
        appointmentTime: String(bookingData.appointmentTime ?? ''),
        notes:          String(bookingData.notes          ?? ''),
        // Shown in the notification: Ref No. (lab), or Admin No. before sync.
        referenceNo:    String(bookingData.referenceNo    ?? ''),
        bookingRef:     String(bookingData.bookingRef     ?? ''),
        createdAt:      String(bookingData.createdAt      ?? new Date().toISOString()),
      },
      android: {
        priority: 'high',
      },
      // iOS only (Android ignores this block): a data-only message is silent
      // on iPhone when the app is backgrounded or killed, so give APNs a
      // visible alert. No content-available, so the Dart background handler
      // does not also show a second notification.
      apns: {
        headers: {
          'apns-priority':   '10',
          'apns-push-type':  'alert',
          // Don't deliver after 40 s — same window as the Android timeoutAfter.
          'apns-expiration': String(Math.floor(Date.now() / 1000) + 40),
        },
        payload: {
          aps: {
            alert: {
              title: 'New Booking Request',
              body:  [bookingData.patientName || 'Patient',
                      refLabelOf({ reference_no: bookingData.referenceNo, booking_ref: bookingData.bookingRef })]
                       .filter(Boolean).join(' · '),
            },
            sound: 'default',
            // Shows the Accept / Decline buttons the app registers for this
            // category (NotificationService.initialize, iOS).
            category: 'BOOKING_REQUEST',
          },
        },
      },
    });
    console.log(`   ✅ [FCM] push sent  booking=${bookingData.bookingId} msgId=${msgId}`);
  } catch (e) {
    console.error(`   ❌ [FCM] push failed  booking=${bookingData.bookingId}: ${e.message}`);
  }
}

// ── Dispatch config ────────────────────────────────────────────────────────────
const MAX_DRIVERS              = 3;       // initial queue cap (nearest N actors)
const MAX_ATTEMPTS             = 3;       // silent-timeout retries before skipping an actor
const TIMEOUT_MS               = 40_000;  // 40 s per attempt
const RETRY_GAP_MS             = 3_000;   // 3 s gap before retrying the same actor
// Extra minutes added to a slot's end time when checking overlaps in Phase 1+.
// Absorbs collection variance and minimal travel time between appointments.
// Override via APPOINTMENT_BUFFER_MINUTES env var without redeploying.
const APPOINTMENT_BUFFER_MINUTES = parseInt(process.env.APPOINTMENT_BUFFER_MINUTES, 10) || 10;

// ── In-memory actor maps ───────────────────────────────────────────────────────
// Entry shape: { socketId, lat, lng, name, sessionId?, isOnline, isAvailable }
const onlineTechnicians = new Map();
const onlineDrivers     = new Map();

// ── Booking state ──────────────────────────────────────────────────────────────
const patientSockets   = new Map(); // patientId  → socketId
const userSockets      = new Map(); // userId     → socket  (for force_logout)
const bookingRooms     = new Map(); // bookingId  → patientId
const dispatchQueues   = new Map(); // bookingId  → dispatch-state object
const lastTechLocation = new Map(); // trackingId → { ...data, _cachedAt }

// Captured on first socket connection; used by triggerScheduledDispatch
let _io = null;

// ── Race-condition protection ──────────────────────────────────────────────────
const acceptedBookings = new Set(); // bookingIds already accepted (blocks duplicates)
const ACCEPTABLE_BOOKING_STATUSES = ['pending', 'confirmed'];

// ── Reconnect grace period ─────────────────────────────────────────────────────
// When a technician's socket disconnects (app killed / network drop), we null
// their socketId in onlineTechnicians for GRACE_MS so socket.io emits are
// skipped but FCM still fires.  After GRACE_MS with no reconnect, the in-memory
// entry is evicted.  DB online_status is NOT touched here — only a manual
// technician_offline event changes it (so the tech stays in the dispatch pool).
const graceTimers = new Map(); // technicianId → setTimeout handle
const GRACE_MS    = 45_000;    // 45 s — matches one full server dispatch attempt

// ── Lane 2 — FCM-reachable technician pool ─────────────────────────────────────
// Populated on technician_online; cleared ONLY on technician_offline or logout.
// Survives socket disconnects so techs stay reachable via FCM even when the app
// is killed.  DB online_status is the canonical source of truth.
const fcmOnlineTechnicians = new Map(); // technicianId → { fcmToken, lat, lng, name, branchId }

// ── Active-booking tracking (for disconnect cleanup) ───────────────────────────
const technicianActiveBookings = new Map(); // technicianId → bookingId
const driverActiveBookings     = new Map(); // driverId     → bookingId

// technicianActiveSlots is imported from ../services/branchEligibility —
// moved there so branch-eligibility checks can share the exact same
// committed-window data dispatch uses, instead of a second copy. See that
// file for the full comment/lifecycle notes.

// ═══════════════════════════════════════════════════════════════════════════════
//  LOGGING
// ═══════════════════════════════════════════════════════════════════════════════

function log(emoji, label, bookingId, details = '') {
  const ts = new Date().toISOString().slice(11, 23);
  console.log(
    `${ts} ${emoji}  [${String(label).padEnd(24)}] booking=${bookingId}` +
    (details ? ` | ${details}` : '')
  );
  // log() is also used for non-booking technician-connectivity events
  // (TECH_OFFLINE, GRACE_EXPIRED, etc.) with bookingId='-' — only the
  // booking-scoped ones (duplicate-request, timeout/retry, skip,
  // accept/reject, ...) belong in the dispatch event history.
  if (bookingId != null && bookingId !== '-') {
    dbLogger.logDispatchEvent(bookingId, label, details);
  }
}

function logBlock(emoji, title, lines = []) {
  const ts  = new Date().toISOString().slice(11, 23);
  const bar = '═'.repeat(56);
  console.log(`\n${bar}`);
  console.log(`${ts} ${emoji}  ${title}`);
  if (lines.length > 0) {
    console.log('');
    lines.forEach(l => console.log(`   ${l}`));
  }
  console.log(`${bar}\n`);
}

// Fire-and-forget DB write — logs the table, action, params, and any errors
function dbRun(sql, params) {
  const action = sql.trim().slice(0, 6).toUpperCase();
  const tableMatch = sql.match(/(?:INTO|UPDATE|FROM)\s+`?(\w+)`?/i);
  const table = tableMatch ? tableMatch[1] : '?';
  console.log(`   💾 [DB] ${action} ${table} | values: ${JSON.stringify(params)}`);
  db.execute(sql, params)
    .then(() => console.log(`   ✅ [DB] ${action} ${table} — OK`))
    .catch(e  => console.error(`   ❌ [DB] ${action} ${table} FAILED: ${e.message} | params: ${JSON.stringify(params)}`));
}

// Haversine great-circle distance (km)
function haversine(lat1, lon1, lat2, lon2) {
  const R = 6371;
  const dLat = (lat2 - lat1) * Math.PI / 180;
  const dLon = (lon2 - lon1) * Math.PI / 180;
  const a =
    Math.sin(dLat / 2) ** 2 +
    Math.cos(lat1 * Math.PI / 180) *
    Math.cos(lat2 * Math.PI / 180) *
    Math.sin(dLon / 2) ** 2;
  return R * 2 * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a));
}

// Notify patient via room broadcast + direct-socket fallback
function _notifyPatient(io, bookingId, event, payload) {
  io.to(String(bookingId)).emit(event, payload);
  const patientId = bookingRooms.get(bookingId);
  if (patientId) {
    const sid = patientSockets.get(patientId);
    if (sid) io.to(sid).emit(event, payload);
  }
}

// The booking may hold a time on a different technician's schedule (another
// technician, or another branch after the cross-branch fallback). It moves to
// the accepting technician's own row for that time and the old one is released.
// Nothing to do when that row is already the booking's: it isn't free.
async function _keepTimeWithAcceptor(bookingId, technicianId, bookingDate, appointmentTime) {
  try {
    const [[free]] = await db.execute(
      `SELECT ias.available_slot_id, ias.technician_slot_id
       FROM ip_available_slots ias
       JOIN ip_technician_slots ts ON ts.tech_slot_id = ias.technician_slot_id
       WHERE ts.technician_id = ? AND ts.slot_date = ? AND ias.slot_time = ? AND ias.is_available = 1
       LIMIT 1`,
      [technicianId, bookingDate, `${appointmentTime}:00`]
    );
    if (free && await moveBookingToSlot(bookingId, free)) {
      log('💾', 'APPT_SLOT_MOVED', bookingId, `tech=${technicianId} date=${bookingDate} time=${appointmentTime}`);
    }
  } catch (e) {
    console.error(`❌ [_keepTimeWithAcceptor] booking=${bookingId}: ${e.message}`);
  }
}

// The customer picked another slot or time after no technician was found. It is
// saved on the booking, so the customer's record, the technician and the
// reminders all show the same time. Returns "HH:MM" of the time now held, or null.
async function _saveChosenTime(bookingId, { branchId, slotId, appointmentTime }) {
  const [[booking]] = await db.execute(
    'SELECT booking_date FROM ip_bookings WHERE booking_id = ? LIMIT 1',
    [bookingId]
  );
  if (!booking?.booking_date) return null;

  // Times of slots offered at the branch (services/slotBranches.js).
  const [[free]] = await db.execute(
    `SELECT ias.available_slot_id, ias.technician_slot_id, ias.slot_time
     FROM ip_available_slots ias
     JOIN ip_technician_slots ts ON ts.tech_slot_id = ias.technician_slot_id
     WHERE ${slotAtBranchSql('ts')} AND ts.slot_id = ? AND ts.slot_date = ? AND ias.is_available = 1
       ${appointmentTime ? 'AND ias.slot_time = ?' : ''}
     ORDER BY ias.slot_time ASC
     LIMIT 1`,
    [...slotAtBranchParams(branchId), slotId, String(booking.booking_date).split('T')[0],
     ...(appointmentTime ? [`${appointmentTime}:00`] : [])]
  );
  if (!free || !(await moveBookingToSlot(bookingId, free))) return null;
  return String(free.slot_time).slice(0, 5);
}

// Stops a running search and dismisses the offer on the technician holding it.
// Returns whether a search was actually running.
// keepRoom: the booking goes on (e.g. admin assigned a technician), so the
// customer's room — tracking and notifications — stays.
function _stopDispatch(io, bookingId, { keepRoom = false, outcome = 'stopped' } = {}) {
  _runEnd(bookingId, outcome);
  const dispatch = dispatchQueues.get(bookingId);
  if (dispatch) {
    clearTimeout(dispatch.handle); // stop the 40s retry timer immediately
    const actor = dispatch.queue[dispatch.techIdx];
    if (actor) {
      const actorMap  = dispatch.bookingType === 'transport' ? onlineDrivers : onlineTechnicians;
      const techEntry = actorMap.get(actor.id);
      if (techEntry?.socketId) {
        io.to(techEntry.socketId).emit('booking_cancelled', { bookingId });
        log('📢', 'CANCEL_OVERLAY_DISMISSED', bookingId,
          `tech=${actor.name} (id=${actor.id})`);
      }
    }
  }
  dispatchQueues.delete(bookingId);
  if (!keepRoom) bookingRooms.delete(bookingId);
  return !!dispatch;
}

// Return a technician to the available pool after a job completes
function _freeTechnician(technicianId, bookingId) {
  const t = onlineTechnicians.get(technicianId);
  if (t) onlineTechnicians.set(technicianId, { ...t, isAvailable: true });
  acceptedBookings.delete(bookingId);
  technicianActiveBookings.delete(technicianId);
  // Phase 1: release the appointment-slot window for this booking
  const slots = technicianActiveSlots.get(technicianId);
  if (slots) {
    slots.delete(bookingId);
    if (slots.size === 0) technicianActiveSlots.delete(technicianId);
  }
  dbRun(
    `UPDATE ip_technician_live_location
     SET booking_id   = NULL,
         task_status  = 'idle',
         online_status= 'online',
         updated_at   = NOW()
     WHERE technician_id = ?`,
    [technicianId]
  );
}

// A job survives a dropped connection (see the 'disconnect' handler), so one
// that ended while the technician was away is cleared when they come back.
async function _clearFinishedJob(technicianId) {
  const bookingId = technicianActiveBookings.get(technicianId);
  if (!bookingId) return;
  try {
    const [[job]] = await db.execute(
      'SELECT collection_status FROM ip_technician_collection WHERE booking_id = ? AND technician_id = ? LIMIT 1',
      [bookingId, technicianId]
    );
    if (!job || ['completed', 'cancelled', 'handed_to_lab'].includes(job.collection_status)) {
      _freeTechnician(technicianId, bookingId);
    }
  } catch (e) {
    console.error(`❌ [_clearFinishedJob] tech=${technicianId}: ${e.message}`);
  }
}

// Force a technician fully offline — same effect as the explicit
// technician_offline socket event, but callable without a live socket. Used
// by the REST logout endpoint so a technician is guaranteed to leave the
// dispatch pool even if their socket was already disconnected at logout time
// (the plain socket 'disconnect' handler treats that as accidental and keeps
// them dispatch-eligible for a 45s grace period, never touching DB status).
function _forceTechnicianOffline(technicianId) {
  if (!technicianId) return;

  onlineTechnicians.delete(technicianId);
  fcmOnlineTechnicians.delete(technicianId);

  const pendingGrace = graceTimers.get(technicianId);
  if (pendingGrace) { clearTimeout(pendingGrace); graceTimers.delete(technicianId); }

  dbRun(
    `UPDATE ip_technician_live_location
     SET online_status = 'offline',
         socket_id     = NULL,
         booking_id    = NULL,
         task_status   = 'idle',
         updated_at    = NOW()
     WHERE technician_id = ?`,
    [technicianId]
  );

  log('🔴', 'TECH_OFFLINE', '-', `id=${technicianId}`);
}

// Lightweight variant used ONLY by the heartbeat staleness sweep
// (scheduler/technicianOfflineSweep.js). Unlike _forceTechnicianOffline,
// this deliberately leaves booking_id/task_status untouched — a technician
// who's gone quiet for the sweep's timeout may still be legitimately mid-job
// (e.g. no signal inside a building), so their active-job tracking must
// survive this, unlike an explicit logout/technician_offline signal which
// really does mean "I'm done." Still removes them from the in-memory
// socket dispatch pool and clears any pending grace timer. The push pool
// (fcmOnlineTechnicians) is kept: a technician whose app was closed is still
// on duty and reachable by push until they go offline or log out.
function _markTechnicianOfflineStale(technicianId) {
  if (!technicianId) return;

  onlineTechnicians.delete(technicianId);

  const pendingGrace = graceTimers.get(technicianId);
  if (pendingGrace) { clearTimeout(pendingGrace); graceTimers.delete(technicianId); }

  dbRun(
    `UPDATE ip_technician_live_location
     SET online_status = 'offline',
         socket_id     = NULL,
         updated_at    = NOW()
     WHERE technician_id = ?`,
    [technicianId]
  );

  log('🔴', 'TECH_OFFLINE_STALE', '-', `id=${technicianId} — no heartbeat within timeout`);
}

// Cascade a technician-collection status to all sibling bookings sharing the
// same visit_group_id. No-op when visit_group_id IS NULL (normal bookings).
async function _cascadeTcStatus(bookingId, status, timestampCol) {
  try {
    const [[row]] = await db.execute(
      'SELECT visit_group_id FROM ip_bookings WHERE booking_id = ? LIMIT 1',
      [bookingId]
    );
    if (!row?.visit_group_id) return;
    const vgId = row.visit_group_id;
    dbRun(
      `UPDATE ip_technician_collection tc
       JOIN ip_bookings b ON b.booking_id = tc.booking_id
       SET tc.collection_status = ?, tc.${timestampCol} = NOW(), tc.updated_at = NOW()
       WHERE b.visit_group_id = ? AND b.booking_id != ? AND b.deleted_at IS NULL`,
      [status, vgId, bookingId]
    );
    // Mirror the same status into ip_patient_bookings for sibling bookings —
    // keeps the patient-link table's collection_status consistent with
    // ip_technician_collection for every booking sharing this visit group.
    dbRun(
      `UPDATE ip_patient_bookings pb
       JOIN ip_bookings b ON b.booking_id = pb.booking_id
       SET pb.collection_status = ?
       WHERE b.visit_group_id = ? AND b.booking_id != ? AND b.deleted_at IS NULL`,
      [status, vgId, bookingId]
    );
  } catch (e) {
    console.error(`❌ [_cascadeTcStatus] booking=${bookingId} status=${status}: ${e.message}`);
  }
}

// ip_bookings.status follows each journey step, for the booking and every
// member of its family visit:
//   en_route → arrived → collection_started → sample_collected → otp_verified
// (handed_to_lab_pending is set by the handed_to_lab handler). Never touches
// a cancelled booking, and never moves a finished one (handed over /
// completed) back.
const VISIT_STATUS_LOCKED = ['cancelled', 'handed_to_lab_pending', 'handed_to_lab', 'completed'];
function _setVisitBookingStatus(bookingId, status) {
  dbRun(
    `UPDATE ip_bookings b
     JOIN ip_bookings p ON p.booking_id = ?
     SET b.status = ?, b.updated_at = NOW()
     WHERE (b.booking_id = p.booking_id
            OR (p.visit_group_id IS NOT NULL AND b.visit_group_id = p.visit_group_id))
       AND b.deleted_at IS NULL
       AND b.status NOT IN (${VISIT_STATUS_LOCKED.map(() => '?').join(', ')})`,
    [bookingId, status, ...VISIT_STATUS_LOCKED]
  );
}
module.exports._setVisitBookingStatus = _setVisitBookingStatus;

// Tests on this visit (the booking and its family members) that are neither
// collected nor left pending with a reason — Sample Collected must wait for
// these. Returns [] (nothing to block on) before the pending_reason migration
// is run, so the old flow keeps working until then.
async function _uncheckedVisitItems(bookingId) {
  const [rows] = await userSessions.withSchemaFallback(db, 'execute',
    `SELECT bi.booking_item_id, b.booking_id,
            COALESCE(bi.product_name_snapshot, 'Test') AS name
     FROM ip_booking_items bi
     JOIN ip_bookings b ON b.booking_id = bi.booking_id
     JOIN ip_bookings p ON p.booking_id = ?
     WHERE (b.booking_id = p.booking_id
            OR (p.visit_group_id IS NOT NULL AND b.visit_group_id = p.visit_group_id))
       AND b.deleted_at IS NULL
       AND b.status <> 'cancelled'
       AND bi.removed_at IS NULL
       AND COALESCE(bi.item_status, 'pending') NOT IN ('collected', 'completed')
       AND (bi.pending_reason IS NULL OR TRIM(bi.pending_reason) = '')
     ORDER BY b.booking_id, bi.booking_item_id`,
    [bookingId],
    'SELECT 1 FROM DUAL WHERE 1 = 0',
    []
  );
  return rows;
}
module.exports._uncheckedVisitItems = _uncheckedVisitItems;

// Test/package prescriptions on this visit (ip_booking_documents) that the
// technician has not verified yet — Sample Collected must wait for these.
// Doctor prescriptions (ip_prescription_requests) are only reviewed, never
// blocking, so they are not checked here. Returns [] (nothing to block on)
// if the doc_status column is missing, so an older database keeps working.
async function _unverifiedVisitPrescriptions(bookingId) {
  const [rows] = await userSessions.withSchemaFallback(db, 'execute',
    `SELECT bd.doc_id, b.booking_id, bd.patient_id,
            COALESCE(pt.patient_name, 'Patient') AS patient_name
     FROM ip_booking_documents bd
     JOIN ip_bookings b ON b.booking_id = bd.booking_id
     JOIN ip_bookings p ON p.booking_id = ?
     LEFT JOIN ip_patients pt ON pt.patient_id = bd.patient_id
     WHERE (b.booking_id = p.booking_id
            OR (p.visit_group_id IS NOT NULL AND b.visit_group_id = p.visit_group_id))
       AND b.deleted_at IS NULL
       AND b.status <> 'cancelled'
       AND bd.file_description = 'prescription'
       AND COALESCE(bd.doc_status, 'pending_review') <> 'verified'
     ORDER BY b.booking_id, bd.doc_id`,
    [bookingId],
    'SELECT 1 FROM DUAL WHERE 1 = 0',
    []
  );
  return rows;
}
module.exports._unverifiedVisitPrescriptions = _unverifiedVisitPrescriptions;

// ═══════════════════════════════════════════════════════════════════════════════
//  QUEUE BUILDERS
// ═══════════════════════════════════════════════════════════════════════════════

// apptCtx = { bookingDate: 'YYYY-MM-DD', requestedStart: minutesSinceMidnight } | null
// Built for ANY slot-based booking (exact appointmentTime, or a broad slotId with
// an acceptance-time fallback — see apptCtx construction in _handleBookingRequest).
// When present, this is the ONLY basis for excluding a tech: a genuine overlapping
// committed window. One accepted slot never blocks a tech's other, non-overlapping
// slots for the rest of the day — isAvailable is not consulted at all in this
// branch, since that flag is a blunt all-day switch and would defeat the entire
// point of per-slot dispatch. apptCtx is null only for bookings with no slot
// context whatsoever (rare/legacy path) — there we fall back to the plain global
// isAvailable flag, since there is no time window to check against.
// ── Branch eligibility: default branch + assigned branches ──────────────────
// A technician is allowed at a booking's branch when it is the branch the app
// sent in technician_online (actor.branchId) or one of their matched branches
// (actor.branchIds — a Set of branch_ids whose ip_branches.branch_code matches
// ip_technicians.default_branch_id / branch_ids, see _loadTechnicianBranchIds).
// Everyone allowed at the branch is then ranked together by distance — the
// default branch gets no priority over an assigned one.
//   • branches loaded, nothing matched, no app branch → excluded from
//     branch-specific offers (still reachable via the any-branch fallback,
//     which passes no branch)
//   • branches not loaded yet (the moment after going online) and no app
//     branch → eligible, as before
//   • booking with no branch → everyone, as before
// Compared as numbers, so 7 and "7" are the same branch.
function _toBranchNum(v) {
  if (v === null || v === undefined || v === '') return null;
  const n = Number(v);
  return Number.isInteger(n) ? n : null;
}

function _isAllowedAtBranch(actor, branchId) {
  const target = _toBranchNum(branchId);
  if (target == null) return true;
  const own   = _toBranchNum(actor?.branchId);
  const extra = actor?.branchIds instanceof Set ? actor.branchIds : null;
  if (own === target) return true;
  if (extra != null) return extra.has(target); // loaded: only matched branches
  return own == null;                          // not loaded yet: no branch info → eligible
}

// Sends the visit to the ASMX at the Handed to Lab step (see the
// 'handed_to_lab' handler). Once per visit: skipped only when a successful
// TechnicianVisitCompleted call is already logged in ip_asmx_logs for any
// booking in the visit, so a repeated handover never creates duplicate bills
// on the ASMX side. client_sync_status is NOT used for this — the booking-time
// sync (new_booking) also sets it to 'synced', which would wrongly skip the
// visit. A failed or never-sent visit is sent normally. Never throws.
async function _syncVisitAtHandover(bookingId, technicianId, handoverBranchId, receivedByName, visitGroupId) {
  try {
    let visitBookingIds = [Number(bookingId)];
    if (visitGroupId) {
      const [rows] = await db.execute(
        `SELECT booking_id FROM ip_bookings WHERE visit_group_id = ? AND deleted_at IS NULL`,
        [visitGroupId]
      );
      if (rows.length) visitBookingIds = rows.map(r => Number(r.booking_id));
    }
    const [[already]] = await db.execute(
      `SELECT log_id FROM ip_asmx_logs
       WHERE endpoint = 'TechnicianVisitCompleted' AND success = 1
         AND booking_id IN (${visitBookingIds.map(() => '?').join(',')})
       ORDER BY log_id DESC LIMIT 1`,
      visitBookingIds
    );
    if (already) {
      clog(`[handed_to_lab] ASMX visit sync skipped — booking_id=${bookingId} visit already completed on ASMX (ip_asmx_logs log_id=${already.log_id})`);
      return;
    }

    const [[techUser]] = await db.execute(
      `SELECT u.user_mobile_no FROM ip_technicians t
       JOIN ip_users u ON u.user_id = t.user_id
       WHERE t.technician_id = ? LIMIT 1`,
      [technicianId]
    );

    clog(`[handed_to_lab] ASMX visit sync — booking_id=${bookingId} handover_branch_id=${handoverBranchId ?? '—'} received_by=${receivedByName ?? '—'}`);
    await syncVisitCompletionToClient(Number(bookingId), {
      mobile:       techUser?.user_mobile_no ?? null,
      type:         'technician',
      technicianId: Number(technicianId),
      handover:     { branchId: handoverBranchId ?? null, receivedByName: receivedByName ?? null },
    });
  } catch (e) {
    clog(`[handed_to_lab] ASMX visit sync ERROR — booking_id=${bookingId} error="${e.message}"`);
  }
}

// Technician branch-matching results → logs/technician.log + ip_technician_logs
// (event = the [TAG], technician_id parsed from the message by dbLogger).
const TECH_LOG = path.join(__dirname, '..', 'logs', 'technician.log');
function _techBranchLog(msg) {
  try {
    const ist = new Date().toLocaleString('en-IN', { timeZone: 'Asia/Kolkata', hour12: false }).replace(',', '') + ' IST';
    fs.appendFileSync(TECH_LOG, `[${ist}] ${msg}\n`, 'utf8');
  } catch (_) {}
  dbLogger.logTechnicianEvent(msg);
}

// Reads a technician's branches from ip_technicians and returns them as a Set
// of our branch_ids (may be empty). Only the ASMX codes are used, each
// matched against ip_branches.branch_code:
//   • default_branch_id — the ASMX default branch CODE ("07")
//   • branch_ids        — every ASMX branch CODE (["03","04","07"])
// ip_technicians.branch_id is NOT used here. Only non-deleted branches count;
// codes with no match are ignored and logged. An empty result means the
// technician has no matched branch (see _isAllowedAtBranch).
async function _loadTechnicianBranchIds(technicianId) {
  const [[row]] = await db.execute(
    'SELECT branch_ids, default_branch_id FROM ip_technicians WHERE technician_id = ? LIMIT 1',
    [technicianId]
  );
  if (!row) return new Set();

  let codes = row.branch_ids;
  if (typeof codes === 'string') {
    try { codes = JSON.parse(codes); } catch { codes = []; }
  }
  codes = (Array.isArray(codes) ? codes : []).map(c => String(c ?? '').trim()).filter(Boolean);
  const defaultCode = row.default_branch_id != null ? String(row.default_branch_id).trim() : '';
  if (defaultCode !== '') codes.unshift(defaultCode);
  if (codes.length === 0) return new Set();

  const [branches] = await db.execute(
    'SELECT branch_id, branch_code FROM ip_branches WHERE deleted_at IS NULL'
  );
  const idByCode = new Map();
  for (const b of branches) {
    const key = branchCodeKey(b.branch_code);
    if (key != null && !idByCode.has(key)) idByCode.set(key, Number(b.branch_id));
  }

  const allowed = new Set();
  const dropped = new Set();
  for (const code of codes) {
    const id = idByCode.get(branchCodeKey(code));
    if (id != null) allowed.add(id);
    else dropped.add(code);
  }
  if (dropped.size > 0) {
    log('⚠️', 'TECH_BRANCH_IGNORED', '-',
      `tech_id=${technicianId} no active ip_branches.branch_code match for: ${[...dropped].join(', ')}`);
    _techBranchLog(`[TECH_BRANCH_IGNORED] ⚠️ technician_id=${technicianId} no active ip_branches.branch_code match for: ${[...dropped].join(', ')}`);
  }
  _techBranchLog(
    `[TECH_BRANCHES] technician_id=${technicianId} default_branch_id=${defaultCode || 'none'} ` +
    `branch_ids=[${codes.slice(defaultCode !== '' ? 1 : 0).join(',')}] allowed_branch_ids=[${[...allowed].join(',')}]`
  );
  return allowed;
}

// One-line report of every technician currently in the online pool and
// whether they are eligible for this booking's branch — and why not when
// they aren't. Mirrors the checks in _sortedAvailableActors exactly, so the
// log explains the queue that follows. Written to dispatch.log and
// ip_dispatch_logs (tag SHORTLIST) once per dispatch.
//   ✔ eligible (via app-branch | assigned | no-branch-info)
//   ✘ offline | not-at-branch(allowed=[…]) | busy
function _shortlistReport(actorMap, branchId, apptCtx, patientLat, patientLng) {
  const target = _toBranchNum(branchId);
  const parts  = [];
  let eligible = 0;
  actorMap.forEach((actor, id) => {
    const label   = `${actor.name ?? '?'}(${id})`;
    const allowed = actor.branchIds instanceof Set ? `[${[...actor.branchIds].join(',')}]` : 'not-loaded';
    if (!actor.isOnline) { parts.push(`✘${label}:offline`); return; }
    if (!_isAllowedAtBranch(actor, branchId)) {
      parts.push(`✘${label}:not-at-branch(app=${actor.branchId ?? '-'},allowed=${allowed})`);
      return;
    }
    if (!apptCtx && !actor.isAvailable) { parts.push(`✘${label}:busy`); return; }
    const own = _toBranchNum(actor.branchId);
    const via = target == null ? 'any-branch'
      : own === target ? 'app-branch'
      : (actor.branchIds instanceof Set && actor.branchIds.has(target)) ? 'assigned'
      : 'no-branch-info';
    const dist = actor.lat != null && actor.lng != null && patientLat != null && patientLng != null
      ? `${haversine(patientLat, patientLng, actor.lat, actor.lng).toFixed(1)}km` : 'noGPS';
    parts.push(`✔${label}:${via},${dist}`);
    eligible++;
  });
  return `branch=${branchId ?? 'none'} online=${actorMap.size} eligible=${eligible} | ${parts.join(' ') || 'nobody online'}`;
}

function _sortedAvailableActors(patientLat, patientLng, actorMap, branchId = null, apptCtx = null) {
  const withGps = [];
  const noGps   = [];

  actorMap.forEach((actor, id) => {
    if (!actor.isOnline) return;
    if (!_isAllowedAtBranch(actor, branchId)) return;

    // Business-rule change: an overlapping committed appointment window no
    // longer excludes a technician from receiving this offer — they decide
    // via accept/reject. _hasSlotConflict() itself, technicianActiveSlots,
    // and window recording are unchanged; this is only about whether a
    // conflict disqualifies a candidate here. isAvailable still applies
    // when there's no slot context at all (apptCtx null) — untouched.
    if (!apptCtx && !actor.isAvailable) {
      return; // no slot context at all — fall back to the global flag
    }

    if (
      actor.lat  != null && actor.lng  != null &&
      patientLat != null && patientLng != null
    ) {
      withGps.push({
        id, ...actor,
        dist: haversine(patientLat, patientLng, actor.lat, actor.lng),
      });
    } else {
      noGps.push({ id, ...actor, dist: Infinity });
    }
  });

  withGps.sort((a, b) => a.dist - b.dist);
  return [...withGps, ...noGps];
}

function buildQueue(patientLat, patientLng, actorMap, branchId = null, apptCtx = null) {
  return _sortedAvailableActors(patientLat, patientLng, actorMap, branchId, apptCtx)
    .slice(0, MAX_DRIVERS);
}

function buildFullQueue(patientLat, patientLng, actorMap, branchId = null, apptCtx = null) {
  return _sortedAvailableActors(patientLat, patientLng, actorMap, branchId, apptCtx);
}

// Build a dispatch queue from Lane 2 (FCM-only techs that went online but whose
// socket later died without a technician_offline).  Excludes techs already tracked
// in onlineTechnicians (Lane 1 handles them via FCM when socketId is null).
function buildFcmQueue(patientLat, patientLng, branchId = null) {
  const entries = [];
  fcmOnlineTechnicians.forEach((tech, id) => {
    if (onlineTechnicians.has(id)) return; // Lane 1 already covers them
    if (!_isAllowedAtBranch(tech, branchId)) return;
    const dist =
      tech.lat != null && patientLat != null
        ? haversine(patientLat, patientLng, tech.lat, tech.lng)
        : Infinity;
    entries.push({ id, ...tech, socketId: null, isOnline: true, isAvailable: true, dist });
  });
  entries.sort((a, b) => a.dist - b.dist);
  return entries;
}

// _hasSlotConflict is imported from ../services/branchEligibility — see
// that file for the implementation (moved verbatim, unchanged).

// Temporarily register Lane 2 techs into onlineTechnicians so dispatchAttempt can
// find and track them.  Their real entry replaces this when they reconnect.
function _registerFcmTechs(fcmQueue) {
  for (const tech of fcmQueue) {
    if (!onlineTechnicians.has(tech.id)) {
      onlineTechnicians.set(tech.id, {
        socketId:    null,
        fcmToken:    tech.fcmToken ?? null,
        lat:         tech.lat     ?? null,
        lng:         tech.lng     ?? null,
        name:        tech.name,
        sessionId:   null,
        branchId:    tech.branchId ?? null,
        branchIds:   tech.branchIds ?? null,
        isOnline:    true,
        isAvailable: true,
      });
    }
  }
}

// ═══════════════════════════════════════════════════════════════════════════════
//  CORE DISPATCH
// ═══════════════════════════════════════════════════════════════════════════════

// Returns a compact queue snapshot — used inside every logBlock so each log
// entry is self-contained and readable without cross-referencing earlier lines.
function _queueStatus(dispatch, actorMap) {
  const q   = dispatch.queue;
  const idx = dispatch.techIdx;
  const remaining = Math.max(0, q.length - idx);
  const lines = [
    `Queue Status : ${q.length} total  |  tried: ${dispatch.triedIds.size}  |  remaining: ${remaining}`,
  ];
  q.forEach((a, i) => {
    const marker = i < idx ? '✓' : i === idx ? '▶' : '○';
    const dist   = a.dist === Infinity ? 'no GPS' : `${a.dist.toFixed(1)} km`;
    const live   = actorMap.get(a.id);
    const state  = !live
      ? 'offline'
      : !live.isOnline
        ? 'went offline'
        : !live.isAvailable
          ? 'busy'
          : 'available';
    lines.push(`  ${marker} ${i + 1}. ${a.name} (ID: ${a.id})  ${dist}  [${state}]`);
  });
  return lines;
}

// Runs from timers and socket events, where an uncaught error would otherwise
// stop the whole server.
// Whether this booking belongs to the technician's own customer account: the
// same number logged in to the customer app (ip_users.client_id = the
// booking's client). Covers family members booked on that account too.
// A failed lookup is treated as "not own", so dispatch never stalls on it.
async function _isOwnBooking(technicianId, bookingId) {
  if (technicianId == null || bookingId == null) return false;
  try {
    const [rows] = await db.execute(
      `SELECT 1 AS own
       FROM ip_bookings b
       JOIN ip_technicians t ON t.technician_id = ?
       JOIN ip_users u       ON u.user_id = t.user_id
       WHERE b.booking_id = ? AND b.client_id IS NOT NULL AND u.client_id = b.client_id
       LIMIT 1`,
      [technicianId, bookingId]
    );
    return Array.isArray(rows) && rows[0]?.own === 1;
  } catch (err) {
    console.error(`[ownBooking] check failed technician=${technicianId} booking=${bookingId}: ${err.message}`);
    return false;
  }
}

// The technician who already holds this booking: its ip_technician_collection
// row, unless cancelled. Admin assignments write that row without passing
// through dispatch, and a restart empties acceptedBookings, so this is the
// check that survives both. Null when nobody holds it, or the lookup failed
// (a failed lookup never stalls dispatch).
async function _bookingHolder(bookingId) {
  if (bookingId == null) return null;
  try {
    const [rows] = await db.execute(
      `SELECT technician_id, technician_name FROM ip_technician_collection
       WHERE booking_id = ? AND collection_status <> 'cancelled' LIMIT 1`,
      [bookingId]
    );
    const row = Array.isArray(rows) ? rows[0] : null;
    if (!row || row.technician_id == null) return null;
    return { technicianId: Number(row.technician_id), technicianName: row.technician_name ?? '' };
  } catch (err) {
    console.error(`[bookingHolder] check failed booking=${bookingId}: ${err.message}`);
    return null;
  }
}

// Checked from the DB before EVERY offer of a running search (not memory):
// the admin panel assigns or cancels by writing the DB directly, which the
// in-memory search never hears about. Returns
//   { held: { technicianId, technicianName } } — a technician holds it
//   { cancelled: true }                         — cancelled or deleted
//   null — free to offer, booking not found, or the lookup failed (a DB
//          problem never stalls dispatch).
async function _dispatchDbState(bookingId) {
  try {
    const [rows] = await db.execute(
      `SELECT b.status, b.deleted_at, tc.technician_id, tc.technician_name,
              DATE_FORMAT(b.booking_date, '%Y-%m-%d') AS slot_date,
              TIME_FORMAT(ias.slot_time, '%H:%i')     AS slot_hm
       FROM ip_bookings b
       LEFT JOIN ip_technician_collection tc
              ON tc.booking_id = b.booking_id AND tc.collection_status <> 'cancelled'
       LEFT JOIN ip_available_slots ias ON ias.available_slot_id = b.available_slot_id
       WHERE b.booking_id = ? LIMIT 1`,
      [bookingId]
    );
    const row = Array.isArray(rows) ? rows[0] : null;
    if (!row) return null;
    if (row.status === 'cancelled' || row.deleted_at != null) return { cancelled: true };
    if (row.technician_id != null) {
      return { held: { technicianId: Number(row.technician_id), technicianName: row.technician_name ?? '' } };
    }
    if (_isSlotExpired(row.slot_date, row.slot_hm)) {
      return { expired: { date: row.slot_date, time: row.slot_hm } };
    }
    return null;
  } catch (err) {
    console.error(`[dispatchDbState] check failed booking=${bookingId}: ${err.message} — offering anyway`);
    return null;
  }
}

// Booking requests go only to technicians with technician_active = 1 (the
// admin panel's Deactivate sets it to 0). A technician with no row, or a
// failed lookup, is not blocked — dispatch carries on as before.
async function _isInactiveTechnician(technicianId) {
  if (technicianId == null) return false;
  try {
    const [rows] = await db.execute(
      'SELECT technician_active FROM ip_technicians WHERE technician_id = ? LIMIT 1',
      [technicianId]
    );
    const row = Array.isArray(rows) ? rows[0] : null;
    if (!row || row.technician_active === undefined) return false;
    return Number(row.technician_active) !== 1;
  } catch (err) {
    console.error(`[inactiveTech] check failed technician=${technicianId}: ${err.message}`);
    return false;
  }
}

// A technician declines the offer — from the app (socket booking_rejected) or
// from the notification's Decline button without opening the app (REST
// POST /api/technicians/bookings/:bookingId/decline). Marks their request row
// rejected; when they hold the current offer, the search moves straight on to
// the next technician. A Decline tapped late, on an offer that already moved
// on, must not skip the next person. Returns:
//   { found }  — they had a request row for this booking
//   { moved }  — the search moved on because of this decline
async function _declineOffer(io, bookingId, technicianId, { fromNotification = false } = {}) {
  const [res] = await db.execute(
    `UPDATE ip_booking_requests
     SET request_status = 'rejected',
         responded_at   = NOW(),
         updated_at     = NOW()
     WHERE booking_id = ? AND technician_id = ?`,
    [bookingId, technicianId]
  );
  const found = Number(res?.affectedRows ?? 0) > 0;

  // Declined from the notification while the app is still running in the
  // background: the app wasn't told, so its request popup would stay up.
  // booking_cancelled closes it and clears the pending request. (An in-app
  // Decline closes its own popup — no echo there.)
  if (found && fromNotification) {
    const entry = onlineTechnicians.get(Number(technicianId)) ?? onlineTechnicians.get(String(technicianId));
    if (entry?.socketId) {
      io.to(entry.socketId).emit('booking_cancelled', { bookingId: Number(bookingId) });
      dlog(bookingId, 'CANCEL_SENT', `-> tech ${technicianId} (declined from notification)`);
    }
  }

  // Socket ids arrive as numbers, REST ones as strings.
  const key = dispatchQueues.has(bookingId) ? bookingId : Number(bookingId);
  const dispatch = dispatchQueues.get(key);
  const holdsOffer = dispatch && !dispatch._claiming
    && Number(dispatch.queue[dispatch.techIdx]?.id) === Number(technicianId);
  if (!holdsOffer) return { found, moved: false };

  if (dispatch.handle) { clearTimeout(dispatch.handle); dispatch.handle = null; }
  const rejectedName = dispatch.queue[dispatch.techIdx]?.name ?? `ID: ${technicianId}`;
  dispatch.techIdx++;
  dispatch.attemptNum = 1;
  const nextAfterReject = dispatch.queue[dispatch.techIdx];
  dlog(key, 'DECLINED', `${rejectedName}(${technicianId}) -> next: ${nextAfterReject ? `${nextAfterReject.name}(${nextAfterReject.id})` : 'queue exhausted -- expanding'}`);
  log('❌', 'TECH_REJECTED', key,
    `${rejectedName} (ID: ${technicianId}) declined → next: ${
      nextAfterReject ? `${nextAfterReject.name} (ID: ${nextAfterReject.id})` : 'expanding queue'
    }`);
  dispatchAttempt(io, key);
  return { found: true, moved: true };
}

function dispatchAttempt(io, bookingId) {
  return _dispatchAttempt(io, bookingId).catch((e) => {
    console.error(`❌ [dispatchAttempt] booking=${bookingId}: ${e.message}`);
  });
}

async function _dispatchAttempt(io, bookingId) {
  // Every offer and retry comes through here: ask the DB first whether the
  // booking is still free. Once per attempt — the loop below only skips
  // actors it can't offer to, within the same moment.
  if (!bookingRooms.has(bookingId)) return;
  const running = dispatchQueues.get(bookingId);
  if (!running || running._claiming) return;
  const dbState = await _dispatchDbState(bookingId);
  // The search may have ended or been claimed during the query.
  if (dispatchQueues.get(bookingId) !== running || running._claiming) return;
  if (dbState?.held) {
    const h = dbState.held;
    // Quiet stop: no "no technician" to the customer, the request row is
    // left as written (e.g. the admin's "accepted"), and the customer's room
    // stays for tracking.
    _stopDispatch(io, bookingId, { keepRoom: true, outcome: `stopped_held tech=${h.technicianId}` });
    dlog(bookingId, 'ALREADY_HELD',
      `tech ${h.technicianId}${h.technicianName ? ` (${h.technicianName})` : ''} holds this booking -> search stopped`);
    return;
  }
  if (dbState?.cancelled) {
    _stopDispatch(io, bookingId, { outcome: 'cancelled' });
    dlog(bookingId, 'SEARCH_STOPPED', 'booking cancelled/deleted in DB -> search stopped');
    return;
  }
  // Slot start time reached while searching (e.g. after a decline): no more
  // offers. The booking stays pending for the admin.
  if (dbState?.expired) {
    _notifyPatient(io, bookingId, 'booking_timeout', { bookingId, reason: 'slot_passed' }); // needs the room
    _stopDispatch(io, bookingId, { outcome: 'slot_passed' });
    _logSlotPassed(bookingId, dbState.expired, 'search stopped');
    return;
  }

  while (true) {
    if (!bookingRooms.has(bookingId)) return; // patient cancelled
    const dispatch = dispatchQueues.get(bookingId);
    if (!dispatch || dispatch._claiming) return;

    const { queue, bookingData, bookingType = 'lab' } = dispatch;
    const actorMap = bookingType === 'transport' ? onlineDrivers : onlineTechnicians;

    // Appointment context — built whenever this dispatch has a slotId, not only
    // when an exact appointmentTime was chosen (mirrors the construction in
    // _handleBookingRequest). Used uniformly below: to filter the expansion pool,
    // and further down as the actual call-time eligibility check (Checkpoint B) —
    // so a tech legitimately queued for a non-overlapping slot is not silently
    // skipped right before the call goes out.
    const apptCtxD = (dispatch.slotId != null)
      ? (() => {
          let requestedStart;
          if (dispatch.appointmentTime) {
            const [h, m] = dispatch.appointmentTime.split(':').map(Number);
            requestedStart = h * 60 + m;
          } else {
            const istNow = new Date(Date.now() + (5 * 60 + 30) * 60 * 1000);
            requestedStart = istNow.getUTCHours() * 60 + istNow.getUTCMinutes();
          }
          return { bookingDate: dispatch.bookingDate, requestedStart };
        })()
      : null;

    if (dispatch.techIdx >= queue.length) {
      // Use the persistent triedIds set — tracks techs that were actually dispatched to,
      // not just queued. This prevents re-dispatching skipped techs and is immune to
      // queue mutations (inject, expansion pushes) that would corrupt a recomputed set.
      const triedIds = dispatch.triedIds;

      // Build expansion pool; apply slot hard-filter when this is a slot booking.
      let fresh = buildFullQueue(
        bookingData.patientLat ?? null,
        bookingData.patientLng ?? null,
        actorMap,
        bookingData.branchId   ?? null,
        apptCtxD
      ).filter(a => !triedIds.has(a.id));

      if (dispatch.slotTechIds && dispatch.slotTechIds.size > 0) {
        fresh = fresh.filter(a => dispatch.slotTechIds.has(a.id));
      }
      // Business-rule change: expanded candidates with a conflicting window
      // are no longer removed here either — same reasoning as
      // _sortedAvailableActors above.

      if (fresh.length > 0) {
        dispatch.queue.push(...fresh);
        logBlock('🔄', `Queue Expanded  booking=${bookingId}`,
          fresh.map((a, i) =>
            `+${i + 1}. ${a.name} (ID: ${a.id}) — ${
              a.dist === Infinity ? 'no GPS' : `${a.dist.toFixed(1)} km`
            }`
          )
        );
      } else {
        // Lane 2: FCM-online techs (socket dead but DB-online — never sent technician_offline)
        if (bookingType !== 'transport') {
          let fcmQueue = buildFcmQueue(
            bookingData.patientLat ?? null,
            bookingData.patientLng ?? null,
            bookingData.branchId   ?? null
          ).filter(a => !triedIds.has(a.id));

          if (dispatch.slotTechIds && dispatch.slotTechIds.size > 0) {
            fcmQueue = fcmQueue.filter(a => dispatch.slotTechIds.has(a.id));
          }

          if (fcmQueue.length > 0) {
            _registerFcmTechs(fcmQueue);
            dispatch.queue.push(...fcmQueue);
            logBlock('📡', `Lane 2 FCM Expansion  booking=${bookingId}`,
              fcmQueue.map((a, i) =>
                `+${i + 1}. ${a.name} (ID: ${a.id}) — FCM-only (socket disconnected)`
              )
            );
            continue; // restart loop: queue now has entries, dispatch next tech
          }
        }

        // Lane 2.5: slot-matched techs fully exhausted — lift the slot constraint
        // and try any available technician so the booking doesn't silently time out
        // when a non-slot tech could still reach the patient.
        if (dispatch.slotTechIds && dispatch.slotTechIds.size > 0) {
          let fallbackFresh = buildFullQueue(
            bookingData.patientLat ?? null,
            bookingData.patientLng ?? null,
            actorMap,
            bookingData.branchId   ?? null,
            apptCtxD // Phase 3: allow non-overlapping appointment-busy techs
          ).filter(a => !triedIds.has(a.id)); // no slotTechIds filter
          // Business-rule change: no overlap filter here either — same
          // reasoning as _sortedAvailableActors above.

          if (fallbackFresh.length === 0 && bookingType !== 'transport') {
            // Also check FCM-only techs without slot constraint
            const fallbackFcm = buildFcmQueue(
              bookingData.patientLat ?? null,
              bookingData.patientLng ?? null,
              bookingData.branchId   ?? null
            ).filter(a => !triedIds.has(a.id));
            if (fallbackFcm.length > 0) {
              _registerFcmTechs(fallbackFcm);
              fallbackFresh = fallbackFcm;
            }
          }

          if (fallbackFresh.length > 0) {
            dispatch.slotTechIds = null; // lift constraint for remaining dispatch
            dispatch.queue.push(...fallbackFresh);
            dlog(bookingId, 'SLOT_FALLBACK', `slot=${dispatch.slotId} techs exhausted, lifting constraint -> ${fallbackFresh.length} any-available tech(s) added`);
            logBlock('🔓', `Slot Fallback  booking=${bookingId}`, [
              'All slot-matched techs exhausted — lifting slot constraint.',
              ...fallbackFresh.map((a, i) =>
                `+${i + 1}. ${a.name} (ID: ${a.id}) — ${
                  a.dist === Infinity ? 'no GPS' : `${a.dist.toFixed(1)} km`
                }`
              ),
            ]);
            continue; // restart loop: dispatch next available tech
          }
        }

        // ── Cross-branch fallback ──────────────────────────────────────────
        // This branch's technicians are now genuinely exhausted — same-branch
        // expansion, the FCM lane, and the slot-constraint-lift lane above all
        // came up empty. Before giving up on the whole booking, check whether
        // another eligible branch (same rules used at branch-selection time:
        // an online technician + an available slot for this date) still has
        // capacity. If so, switch this dispatch cycle to that branch and let
        // it run through the exact same exhaustion sequence again — this is
        // pure state mutation (queue reset to empty, branch swapped), not a
        // second dispatch implementation: `continue` re-enters this same
        // while-loop, which re-does lane 1/2/2.5 above, now scoped to the new
        // branch. Only when every eligible branch has been tried does this
        // fall through to the unchanged ALL_EXHAUSTED/booking_timeout below.
        //
        // Defensive design, not an assumption that every dispatch-state
        // object was created with these fields: `triedBranchIds` lazily
        // initializes if missing (e.g. a dispatch cycle started via the Lane
        // 3 slot-based path, which doesn't set it), and `originalSlotTechIds`
        // being absent just means this particular dispatch cycle skips
        // resetting the slot constraint on branch-switch rather than
        // crashing. A missing/absent field here must never break dispatch.
        if (bookingType !== 'transport'
            && bookingData.patientLat != null && bookingData.patientLng != null) {
          if (!dispatch.triedBranchIds) {
            dispatch.triedBranchIds = new Set(bookingData.branchId != null ? [bookingData.branchId] : []);
          }
          if (dispatch.branchCandidates === null || dispatch.branchCandidates === undefined) {
            const fallbackDate = dispatch.bookingDate
              || new Date().toLocaleDateString('en-CA', { timeZone: 'Asia/Kolkata' });
            dispatch.branchCandidates = await findEligibleBranches(
              bookingData.patientLat, bookingData.patientLng, fallbackDate,
              apptCtxD?.requestedStart ?? null
            );
            dlog(bookingId, 'BRANCH_CANDIDATES',
              dispatch.branchCandidates.length > 0
                ? `${dispatch.branchCandidates.length} eligible branch(es): ` +
                  dispatch.branchCandidates.map(c => `${c.name}(${c.branchId},${c.distKm.toFixed(1)}km)`).join(', ')
                : 'no eligible branches found');
          }

          const nextBranch = dispatch.branchCandidates.find(c => !dispatch.triedBranchIds.has(c.branchId));
          if (nextBranch) {
            dlog(bookingId, 'BRANCH_EXHAUSTED',
              `branch=${bookingData.branchId ?? 'none'} ${bookingData.branchName ?? ''} exhausted -> trying next branch`);
            dispatch.triedBranchIds.add(nextBranch.branchId);
            // nextBranch.distKm is customer → branch (findEligibleBranches).
            _setDispatchBranch(bookingId, bookingData, nextBranch.branchId, nextBranch.name, nextBranch.distKm, 'NEXT_BRANCH');
            dispatch.queue         = [];
            dispatch.techIdx       = 0;
            dispatch.attemptNum    = 1;
            if (dispatch.originalSlotTechIds !== undefined) {
              dispatch.slotTechIds = dispatch.originalSlotTechIds ? new Set(dispatch.originalSlotTechIds) : null;
            }
            dlog(bookingId, 'NEXT_BRANCH',
              `branch=${nextBranch.branchId} ${nextBranch.name} (${nextBranch.distKm.toFixed(2)}km)`);
            continue; // restart loop: re-enters lane 1/2/2.5 above, scoped to the new branch
          }
        }

        // All slot-matched techs exhausted → tell patient to choose another slot.
        // Generic exhaustion → booking_timeout.
        dlog(bookingId, 'ALL_EXHAUSTED', `tried=[${[...dispatch.triedIds].join(',')}] slot=${dispatch.slotId ?? 'none'}`);
        _runEnd(bookingId, `exhausted tried=[${[...dispatch.triedIds].join(',')}]`);
        dispatchQueues.delete(bookingId);
        if (dispatch.slotId != null) {
          dlog(bookingId, 'SLOT_EXHAUSTED', `slot=${dispatch.slotId} -> emitting slot_no_availability`);
          await _notifySlotNoAvailability(
            io, bookingId, dispatch.slotId, bookingData.branchId, dispatch.bookingDate, dispatch.appointmentTime
          );
          // Keep bookingRooms alive so the patient can re-select a slot and re-dispatch.
          log('🕐', 'SLOT_EXHAUSTED', bookingId,
            `slot=${dispatch.slotId} — all matched techs rejected/timed out → slot_no_availability sent`);
        } else {
          dlog(bookingId, 'BOOKING_TIMEOUT', 'no techs responded -> emitting booking_timeout');
          _notifyPatient(io, bookingId, 'booking_timeout', { bookingId });
          bookingRooms.delete(bookingId);
          logBlock('⏰', `Booking Timeout  booking=${bookingId}`, [
            'All available actors exhausted — no one responded.',
            'Patient notified.',
          ]);
        }
        // Deliberately NOT marking ip_booking_requests as 'expired' here — the
        // booking stays pending indefinitely for manual admin assignment (see
        // updateAdminStatus), which already expires every other technician's
        // pending row once someone is actually assigned. See
        // check_pending_booking below for why leaving these rows pending is
        // safe: it now checks the booking's real assignment state rather than
        // trusting this per-technician row alone.
        return;
      }
    }

    const actor  = dispatch.queue[dispatch.techIdx];
    const online = actorMap.get(actor.id);

    // Checkpoint B — the actual call-time gate. Business-rule change: a
    // conflicting committed window no longer disqualifies a technician here
    // either (apptCtxD branch always true now) — only genuinely being
    // offline still skips them. isAvailable is still consulted when there's
    // no slot context at all — unrelated to this change, untouched.
    const stillFree = !online ? false
      : apptCtxD ? true
      : online.isAvailable;

    if (!online || !online.isOnline || !stillFree) {
      const why = !online ? 'disconnected' : !online.isOnline ? 'went offline' : 'busy';
      dispatch.techIdx++;
      dispatch.attemptNum = 1;
      const nextAfterSkip = dispatch.queue[dispatch.techIdx];
      log('⚠️', 'ACTOR_SKIPPED', bookingId,
        `${actor.name} (ID: ${actor.id}) [${why}] skipped → next: ${
          nextAfterSkip ? `${nextAfterSkip.name} (ID: ${nextAfterSkip.id})` : 'none — expanding queue'
        }`);
      continue;
    }

    // Deactivated technician (technician_active = 0): never sent a request.
    // Looked up once per technician per dispatch, like the own-booking check.
    const inactive = dispatch.inactiveTechs ?? (dispatch.inactiveTechs = new Map());
    if (!inactive.has(actor.id)) {
      inactive.set(actor.id, await _isInactiveTechnician(actor.id));
      continue;
    }
    if (inactive.get(actor.id)) {
      dispatch.triedIds.add(actor.id);
      dispatch.techIdx++;
      dispatch.attemptNum = 1;
      log('⚠️', 'ACTOR_SKIPPED', bookingId,
        `${actor.name} (ID: ${actor.id}) [inactive — technician_active != 1] skipped`);
      continue;
    }

    // Self-booking rule: a technician who also uses the customer app is never
    // offered their own booking (or their family's — same customer account).
    // Looked up once per technician per dispatch; after the lookup the loop
    // starts over, so a booking cancelled or claimed meanwhile is seen.
    if (bookingType !== 'transport') {
      const own = dispatch.ownBookingTechs ?? (dispatch.ownBookingTechs = new Map());
      if (!own.has(actor.id)) {
        own.set(actor.id, await _isOwnBooking(actor.id, bookingId));
        continue;
      }
      if (own.get(actor.id)) {
        dispatch.triedIds.add(actor.id);
        dispatch.techIdx++;
        dispatch.attemptNum = 1;
        log('⚠️', 'ACTOR_SKIPPED', bookingId,
          `${actor.name} (ID: ${actor.id}) [own booking — same customer account] skipped`);
        continue;
      }
    }

    // Accepted while this loop was waiting (the accept handler is between its
    // own checks and stopping this search): send nothing more. Checked again
    // shortly — the accept removes this search; if that accept is refused
    // (e.g. own booking) the search simply carries on.
    if (acceptedBookings.has(bookingId)) {
      dlog(bookingId, 'SEND_SKIPPED', `booking accepted -> no request to ${actor.name}(${actor.id})`);
      dispatch.handle = setTimeout(() => dispatchAttempt(io, bookingId), RETRY_GAP_MS);
      return;
    }

    // Record this tech as attempted before sending — persisted across expansions.
    dispatch.triedIds.add(actor.id);

    // Socket.IO — only when the tech has an active connection.
    // Skipped for offline/FCM-only dispatch entries (socketId is null).
    if (online.socketId) {
      io.to(online.socketId).emit('booking_request', bookingData);
    }

    // FCM push — delivers even when the tech is offline / app is killed.
    sendFcmPush(online.fcmToken, bookingData);

    const channel = online.socketId ? 'socket+FCM' : 'FCM only';
    dlog(bookingId, `ATTEMPT ${dispatch.attemptNum}/${MAX_ATTEMPTS}`, `-> ${actor.name}(${actor.id}) via ${channel}`);

    const distLabel   = actor.dist === Infinity ? 'no GPS' : `${actor.dist.toFixed(1)} km`;
    const nextInQueue = dispatch.queue[dispatch.techIdx + 1] ?? null;
    const nextLabel   = nextInQueue
      ? `${nextInQueue.name} (ID: ${nextInQueue.id})  ${nextInQueue.dist === Infinity ? 'no GPS' : nextInQueue.dist.toFixed(1) + ' km'}`
      : 'none — queue will expand on exhaustion';

    logBlock('📤', `Dispatch Attempt  booking=${bookingId}`, [
      `▶ Current  : ${actor.name} (ID: ${actor.id})  ${distLabel}`,
      `  Attempt  : ${dispatch.attemptNum} / ${MAX_ATTEMPTS}  (${TIMEOUT_MS / 1000}s timeout each)`,
      `  Channel  : ${online.socketId ? 'Socket.IO + FCM' : 'FCM only (no active socket)'}`,
      '',
      `⬇ Next     : ${nextLabel}`,
      '',
      ..._queueStatus(dispatch, actorMap),
    ]);

    if (bookingType !== 'transport') {
      // total_attempts is persisted directly from dispatch.attemptNum — the
      // in-memory counter that's already correct (resets to 1 on every
      // genuine technician change, increments only on a same-technician
      // timeout retry — see its own reset/increment sites elsewhere in this
      // file). Previously this was recomputed independently in SQL via
      // IF(technician_id = VALUES(technician_id), total_attempts + 1, 1) —
      // which looked right but had a real MySQL bug: ON DUPLICATE KEY
      // UPDATE's SET-clause assignments run left to right, and
      // technician_id = VALUES(technician_id) (the line right above) had
      // already overwritten technician_id by the time that IF evaluated, so
      // the comparison was trivially true on every call and total_attempts
      // never actually reset — it silently became a whole-booking total
      // instead of a per-technician one. Passing attemptNum straight
      // through removes that redundant (and buggy) recomputation entirely.
      dbRun(
        `INSERT INTO ip_booking_requests
           (booking_id, technician_id, technician_name, request_status,
            total_attempts, max_attempts, last_sent_at)
         VALUES (?, ?, ?, 'pending', ?, ?, NOW())
         ON DUPLICATE KEY UPDATE
           technician_id   = VALUES(technician_id),
           technician_name = VALUES(technician_name),
           request_status  = 'pending',
           total_attempts  = VALUES(total_attempts),
           max_attempts    = VALUES(max_attempts),
           last_sent_at    = NOW(),
           updated_at      = NOW()`,
        [bookingId, actor.id, actor.name || '', dispatch.attemptNum, MAX_ATTEMPTS]
      );
    }

    dispatch.handle = setTimeout(() => {
      dispatch.handle = null;

      if (dispatch.attemptNum < MAX_ATTEMPTS) {
        dispatch.attemptNum++;
        dlog(bookingId, 'TIMEOUT', `${actor.name}(${actor.id}) retry ${dispatch.attemptNum}/${MAX_ATTEMPTS} in ${RETRY_GAP_MS / 1000}s`);
        log('🔁', 'TECH_TIMEOUT_RETRY', bookingId,
          `tech=${actor.name} retry=${dispatch.attemptNum}/${MAX_ATTEMPTS} ` +
          `gap=${RETRY_GAP_MS}ms`
        );
        dispatch.handle = setTimeout(() => dispatchAttempt(io, bookingId), RETRY_GAP_MS);
      } else {
        dlog(bookingId, 'TIMEOUT_EXHAUSTED', `${actor.name}(${actor.id}) all ${MAX_ATTEMPTS} attempts failed -> moving to next tech`);
        const actorEntry = actorMap.get(actor.id);
        if (actorEntry?.socketId) {
          io.to(actorEntry.socketId).emit('booking_cancelled', { bookingId });
          log('📢', 'OVERLAY_DISMISSED', bookingId,
            `tech=${actor.name} — overlay cleared after ${MAX_ATTEMPTS} timeouts`);
        } else if (actorEntry && !actorEntry.socketId) {
          // Temporary FCM-only entry — remove it so future dispatches are not confused.
          actorMap.delete(actor.id);
          log('🧹', 'FCM_TEMP_CLEANED', bookingId,
            `tech=${actor.name} — FCM-only entry removed after ${MAX_ATTEMPTS} timeouts`);
        }

        dispatch.techIdx++;
        dispatch.attemptNum = 1;
        const nextAfterTimeout = dispatch.queue[dispatch.techIdx];
        dlog(bookingId, 'TIMEOUT_MOVE', `${actor.name}(${actor.id}) exhausted -> next: ${nextAfterTimeout ? `${nextAfterTimeout.name}(${nextAfterTimeout.id})` : 'queue exhausted -- expanding'}`);
        log('⏭️', 'TECH_TIMEOUT_SKIP', bookingId,
          `${actor.name} exhausted ${MAX_ATTEMPTS}×${TIMEOUT_MS / 1000}s → next: ${
            nextAfterTimeout ? `${nextAfterTimeout.name} (ID: ${nextAfterTimeout.id})` : 'expanding queue'
          }`);
        dispatchAttempt(io, bookingId);
      }
    }, TIMEOUT_MS);

    break;
  }
}

// ═══════════════════════════════════════════════════════════════════════════════
//  SLOT-BASED FALLBACK ASSIGNMENT
//  Used when no technician is online in real-time.
//  Looks up ip_technician_slots for the booking's branch + collection date,
//  auto-confirms the booking, and notifies the patient immediately.
// ═══════════════════════════════════════════════════════════════════════════════

async function _trySlotBasedAssign(io, socket, { bookingId, branchId, branchName = null, patientId, patientAddress, patientLat, patientLng, bookingData, slotId, appointmentTime, excludeTechnicianId = null }) {
  try {
    // The slot owners found below work at this branch, so whoever accepts
    // through this fallback serves from it — even when the request-time
    // branch fallback had moved the dispatch to another branch.
    if (bookingData && branchId != null && bookingData.branchId !== branchId) {
      const km = branchId === bookingData.originalBranchId
        ? bookingData.originalDistanceKm
        : await dispatchDistance.customerToBranchKm(branchId, patientLat, patientLng);
      _setDispatchBranch(bookingId, bookingData, branchId, branchName, km, 'SLOT_FALLBACK');
    }

    // Get collection date from the booking record
    const [[booking]] = await db.execute(
      'SELECT booking_date FROM ip_bookings WHERE booking_id = ?',
      [bookingId]
    );
    if (!booking) return false;

    const raw            = booking.booking_date;
    const collectionDate = raw
      ? (raw instanceof Date ? raw.toISOString() : String(raw)).split('T')[0]
      : new Date().toISOString().split('T')[0];

    // Build query — filter by patient's chosen slotId when provided.
    // Slots offered at the booking's branch (services/slotBranches.js).
    const slotFilter = slotId != null ? 'AND ts.slot_id = ?' : '';
    const slotParams = slotId != null
      ? [...slotAtBranchParams(branchId), collectionDate, slotId]
      : [...slotAtBranchParams(branchId), collectionDate];

    const [slotRows] = await db.execute(
      `SELECT ts.technician_id, u.user_name
       FROM ip_technician_slots ts
       JOIN ip_technicians t ON t.technician_id = ts.technician_id
       JOIN ip_users u       ON u.user_id        = t.user_id
       WHERE ${slotAtBranchSql('ts')}
         AND ts.slot_date    = ?
         AND ts.is_available = 1
         AND ts.booked_count < ts.max_bookings
         ${slotFilter}
       ORDER BY ts.booked_count ASC`,
      slotParams
    );

    // The technician who just gave this job up is not offered it again.
    const candidates = slotRows.filter(r => r.technician_id !== excludeTechnicianId);

    if (candidates.length === 0) {
      log('⚠️', 'SLOT_FALLBACK_MISS', bookingId,
        `no slot entry for branch=${branchId} date=${collectionDate} slot=${slotId ?? 'any'}`);
      if (slotId != null) {
        // Patient chose a specific slot — no tech available for it.
        // Notify with available alternates; caller must NOT emit booking_timeout.
        await _notifySlotNoAvailability(io, bookingId, slotId, branchId, collectionDate, appointmentTime);
        return true; // handled — caller skips its own event emit
      }
      return false;
    }

    // All eligible slot techs — used as slotTechIds so expansion can route to any of them.
    const allSlotTechIds = slotId != null
      ? new Set(candidates.map(r => r.technician_id))
      : null;
    const triedIds = () => new Set(excludeTechnicianId != null ? [excludeTechnicianId] : []);

    // ── If a slot technician is connected, use the normal dispatch flow — send
    //    them a booking_request and wait for their acceptance. With a chosen
    //    slot a busy technician still gets the offer and decides (same rule as
    //    _sortedAvailableActors); with no slot context they are skipped.
    const liveRow = candidates.find((r) => {
      const t = onlineTechnicians.get(r.technician_id);
      return t?.isOnline && t?.socketId && (slotId != null || t?.isAvailable);
    });
    if (liveRow) {
      const techId     = liveRow.technician_id;
      const techName   = liveRow.user_name;
      const onlineTech = onlineTechnicians.get(techId);
      const dist =
        patientLat != null && onlineTech.lat != null
          ? haversine(patientLat, patientLng, onlineTech.lat, onlineTech.lng)
          : Infinity;

      dispatchQueues.set(bookingId, {
        bookingData,
        queue: [{
          id:          techId,
          socketId:    onlineTech.socketId,
          lat:         onlineTech.lat,
          lng:         onlineTech.lng,
          name:        techName,
          isOnline:    true,
          isAvailable: true,
          dist,
        }],
        techIdx:      0,
        attemptNum:   1,
        handle:       null,
        triedIds:     triedIds(),
        bookingType:     'lab',
        slotId:          slotId ?? null,
        slotTechIds:     allSlotTechIds,
        bookingDate:     collectionDate,
        appointmentTime: appointmentTime ?? null,
      });

      dispatchAttempt(io, bookingId);

      logBlock('📤', `Slot→Dispatch  booking=${bookingId}`, [
        `Technician : ${techName} (ID: ${techId})`,
        `Date       : ${collectionDate}  Branch : ${branchId}`,
        `Slot       : ${slotId ?? 'any'}`,
        `Status     : ONLINE — dispatching normally (waiting for acceptance)`,
      ]);

      return true;
    }

    // ── Nobody connected — send an FCM booking request to the first offline
    //    technician with a token and wait for their response. A connected
    //    technician reaching this point is busy with no slot context: skipped,
    //    and their live entry is left alone.
    let techId = null, techName = null, fcmToken = null;
    for (const row of candidates) {
      if (onlineTechnicians.get(row.technician_id)?.socketId) continue;
      const [[techLoc]] = await db.execute(
        'SELECT fcm_token FROM ip_technician_live_location WHERE technician_id = ?',
        [row.technician_id]
      );
      if (techLoc?.fcm_token) {
        techId   = row.technician_id;
        techName = row.user_name;
        fcmToken = techLoc.fcm_token;
        break;
      }
    }

    if (fcmToken) {
      // Register a temporary onlineTechnicians entry with socketId: null so
      // dispatchAttempt can find the tech and track retries.  The real entry
      // will replace this one when the tech's app opens and emits technician_online.
      if (!onlineTechnicians.has(techId)) {
        onlineTechnicians.set(techId, {
          socketId:    null,
          fcmToken,
          lat:         null,
          lng:         null,
          name:        techName,
          sessionId:   null,
          branchId:    branchId ?? null,
          isOnline:    true,
          isAvailable: true,
        });
      }

      // slotInfo is carried through so booking_accepted can increment booked_count.
      dispatchQueues.set(bookingId, {
        bookingData,
        queue: [{
          id:          techId,
          socketId:    null,
          fcmToken,
          lat:         null,
          lng:         null,
          name:        techName,
          isOnline:    true,
          isAvailable: true,
          dist:        Infinity,
        }],
        techIdx:      0,
        attemptNum:   1,
        handle:       null,
        triedIds:     triedIds(),
        bookingType:     'lab',
        slotInfo:        { techId, collectionDate, branchId },
        slotId:          slotId ?? null,
        slotTechIds:     allSlotTechIds,
        bookingDate:     collectionDate,
        appointmentTime: appointmentTime ?? null,
      });

      dispatchAttempt(io, bookingId);

      logBlock('📲', `Slot→FCM Dispatch  booking=${bookingId}`, [
        `Technician : ${techName} (ID: ${techId})`,
        `Date       : ${collectionDate}  Branch : ${branchId}`,
        `Status     : OFFLINE — FCM request sent, waiting ${TIMEOUT_MS / 1000}s for response`,
      ]);

      return true;
    }

    // No FCM token — cannot dispatch.  Return false so the caller can emit booking_timeout.
    log('⚠️', 'SLOT_NO_FCM_TOKEN', bookingId,
      `${candidates.length} slot technician(s), none reachable — cannot dispatch for date=${collectionDate}`);
    return false;
  } catch (e) {
    console.error('[_trySlotBasedAssign]', e.message);
    return false;
  }
}

// ═══════════════════════════════════════════════════════════════════════════════
//  SLOT NO-AVAILABILITY NOTIFIER
//  Queries alternate available slots for the same branch + date, then emits
//  slot_no_availability to the patient so they can re-select and re-dispatch.
//  bookingRooms entry is intentionally kept alive for the re-dispatch cycle.
// ═══════════════════════════════════════════════════════════════════════════════

async function _notifySlotNoAvailability(io, bookingId, failedSlotId, branchId, collectionDate, appointmentTime = null) {
  let alternateSlots = [];
  let timeIntervals  = [];
  try {
    // Times of slots offered at the branch (services/slotBranches.js).
    const atBranch = slotAtBranchSql('ts');
    // When appointmentTime set, return other available times in the same slot first
    if (appointmentTime && failedSlotId != null) {
      const [timeRows] = await db.execute(
        `SELECT DISTINCT ias.slot_time
         FROM ip_available_slots ias
         JOIN ip_technician_slots ts ON ts.tech_slot_id = ias.technician_slot_id
         WHERE ${atBranch}
           AND ts.slot_id       = ?
           AND ts.slot_date     = ?
           AND ias.is_available = 1
           AND ias.slot_time   != ?
         ORDER BY ias.slot_time ASC`,
        [...slotAtBranchParams(branchId), failedSlotId, collectionDate, `${appointmentTime}:00`]
      );
      timeIntervals = timeRows.map(r => ({
        time:  r.slot_time.slice(0, 5),
        label: _fmtTimeLabel(r.slot_time),
      }));
    }

    const [rows] = await db.execute(
      `SELECT DISTINCT s.slot_id, s.slot_label
       FROM ip_technician_slots ts
       JOIN ip_slots s ON s.slot_id = ts.slot_id
       WHERE ${atBranch}
         AND ts.slot_date    = ?
         AND ts.is_available = 1
         AND ts.booked_count < ts.max_bookings
         AND s.slot_active   = 1
         AND ts.slot_id     != ?
       ORDER BY s.slot_start ASC`,
      [...slotAtBranchParams(branchId), collectionDate, failedSlotId]
    );
    alternateSlots = rows.map(r => ({ slotId: r.slot_id, label: r.slot_label }));
  } catch (e) {
    log('⚠️', 'SLOT_AVAIL_QUERY_ERR', bookingId, e.message);
  }

  _notifyPatient(io, bookingId, 'slot_no_availability', {
    bookingId,
    message: timeIntervals.length > 0
      ? 'No technicians available for this time. Choose another time or slot.'
      : 'No technicians are available for your selected time slot. Please choose another available slot.',
    timeIntervals,
    slots: alternateSlots,
  });

  log('📢', 'SLOT_NO_AVAILABILITY', bookingId,
    `branch=${branchId} date=${collectionDate} failedSlot=${failedSlotId} ` +
    `time=${appointmentTime ?? 'none'} — ${timeIntervals.length} alt-times, ${alternateSlots.length} alt-slots`);
}

// ═══════════════════════════════════════════════════════════════════════════════
//  CORE DISPATCH LOGIC  (called by socket handler + cron scheduler)
// ═══════════════════════════════════════════════════════════════════════════════

// ip_bookings.status values that mean a technician already has the job (or
// it is over). 'collected' = older value of sample_collected.
const TAKEN_BOOKING_STATUSES = [
  'assigned', 'en_route', 'arrived', 'collection_started', 'sample_collected', 'collected',
  'otp_verified', 'handed_to_lab_pending', 'handed_to_lab', 'completed', 'cancelled',
];

// True when the booking must not be dispatched again: accepted in this
// process, a technician job row exists, or its status is past dispatch.
// A failed lookup never blocks dispatch (only the in-memory check applies).
async function _bookingAlreadyTaken(bookingId) {
  if (acceptedBookings.has(bookingId)) return true;
  try {
    const [[row]] = await db.execute(
      `SELECT b.status,
              (SELECT COUNT(*) FROM ip_technician_collection tc
                WHERE tc.booking_id = b.booking_id AND tc.collection_status <> 'cancelled') AS tech_rows
       FROM ip_bookings b WHERE b.booking_id = ? LIMIT 1`,
      [bookingId]
    );
    if (!row) return false;
    return Number(row.tech_rows ?? 0) > 0 || TAKEN_BOOKING_STATUSES.includes(row.status);
  } catch (e) {
    console.error(`❌ [_bookingAlreadyTaken] booking=${bookingId}: ${e.message}`);
    return false;
  }
}

// ── Slot expiry (strict, 0 minutes) ─────────────────────────────────────────
// A booking is never dispatched once its slot start time is reached (IST), or
// when its date is already past. The booking itself is left as it is (pending)
// for the admin to reschedule or assign.
function _istNow() {
  const d = new Date(Date.now() + (5 * 60 + 30) * 60 * 1000);
  return { date: d.toISOString().slice(0, 10), minutes: d.getUTCHours() * 60 + d.getUTCMinutes() };
}

function _isSlotExpired(bookingDate, slotTime, now = _istNow()) {
  if (!bookingDate) return false;
  const date = String(bookingDate).slice(0, 10);
  if (date < now.date) return true;
  if (date > now.date || !slotTime) return false;
  const [h, m] = String(slotTime).split(':').map(Number);
  if (Number.isNaN(h)) return false;
  return now.minutes >= h * 60 + (Number.isNaN(m) ? 0 : m);
}

// { expired, date, time } from the booking's own row — the slot as saved now.
async function _bookingSlotExpiry(bookingId) {
  try {
    const [rows] = await db.execute(
      `SELECT DATE_FORMAT(b.booking_date, '%Y-%m-%d') AS slot_date,
              TIME_FORMAT(ias.slot_time, '%H:%i')     AS slot_hm
       FROM ip_bookings b
       LEFT JOIN ip_available_slots ias ON ias.available_slot_id = b.available_slot_id
       WHERE b.booking_id = ? LIMIT 1`,
      [bookingId]
    );
    const row = Array.isArray(rows) ? rows[0] : null;
    if (!row) return { expired: false };
    return { expired: _isSlotExpired(row.slot_date, row.slot_hm), date: row.slot_date, time: row.slot_hm };
  } catch (err) {
    console.error(`[slotExpiry] check failed booking=${bookingId}: ${err.message} — dispatch allowed`);
    return { expired: false };
  }
}

function _logSlotPassed(bookingId, s, where) {
  const now = _istNow();
  const hm = `${String(Math.floor(now.minutes / 60)).padStart(2, '0')}:${String(now.minutes % 60).padStart(2, '0')}`;
  dlog(bookingId, 'SLOT_PASSED', `slot=${s.date ?? '?'} ${s.time ?? '--:--'} now=${now.date} ${hm} -> ${where} (left pending for admin)`);
  log('⏰', 'SLOT_PASSED', bookingId, `slot ${s.date ?? '?'} ${s.time ?? ''} already started — ${where}`);
}

async function _handleBookingRequest(io, socket, data = {}) {
  const who = _who(socket, data);
  data = { ...data, _who: who };
  try {
    // An accepted booking is never moved to another time from here.
    if (acceptedBookings.has(data.bookingId)) {
      dlog(data.bookingId, 'ALREADY_ASSIGNED', 'booking already accepted -> request ignored');
      _runSkipped(data.bookingId, who, 'already_accepted');
      return;
    }
    // Same, from the DB: assigned by admin, or accepted before a restart.
    const holder = await _bookingHolder(data.bookingId);
    if (holder) {
      dlog(data.bookingId, 'ALREADY_HELD',
        `tech ${holder.technicianId}${holder.technicianName ? ` (${holder.technicianName})` : ''} holds this booking -> dispatch not started`);
      _runSkipped(data.bookingId, who, `held tech=${holder.technicianId}`);
      return;
    }
    if (data.slotChanged && data.slotId != null && !dispatchQueues.has(data.bookingId)) {
      const savedTime = await _saveChosenTime(data.bookingId, data);
      if (savedTime) data = { ...data, appointmentTime: savedTime };
    }
    // Every dispatch trigger (app, scheduler, restart recovery, redispatch,
    // admin) comes through here: nothing goes out once the slot has started.
    if (data.bookingId && !dispatchQueues.has(data.bookingId)) {
      const slot = await _bookingSlotExpiry(data.bookingId);
      if (slot.expired) {
        _logSlotPassed(data.bookingId, slot, 'dispatch not started');
        _runSkipped(data.bookingId, who, 'slot_passed');
        socket.emit('booking_timeout', { bookingId: data.bookingId, reason: 'slot_passed' });
        return;
      }
    }
    await _runBookingRequest(io, socket, data);
  } catch (e) {
    // A leaked claim would block every later dispatch of this booking.
    if (dispatchQueues.get(data.bookingId)?._claiming) {
      dispatchQueues.delete(data.bookingId);
      _runEnd(data.bookingId, 'error');
    }
    throw e;
  }
}

// ── Branch distance (customer → branch) for dispatch ────────────────────────
// bookingData carries, for the whole dispatch: originalBranchId /
// originalDistanceKm (where the booking started) and branchDistanceKm (the
// branch now being offered). Every distance is customer location → branch
// location (services/dispatchDistance.js) — never technician GPS. Technician
// GPS still orders technicians WITHIN a branch.
const _km = (n) => (n == null ? null : Math.round(Number(n) * 100) / 100);
const _fmtKm = (n) => (n == null ? 'unknown' : `${Number(n).toFixed(2)} km`);

// Moves the dispatch to another branch and logs that branch's distance
// against the original branch's.
function _setDispatchBranch(bookingId, bookingData, branchId, branchName, distanceKm, why) {
  bookingData.branchId         = branchId;
  bookingData.branchName       = branchName ?? null;
  bookingData.branchDistanceKm = _km(distanceKm);
  const { differenceKm } = dispatchDistance.distanceDifference(bookingData.branchDistanceKm, bookingData.originalDistanceKm);
  dlog(bookingId, 'BRANCH_DISTANCE',
    `${why}: branch=${branchId} ${branchName ?? ''} ${_fmtKm(bookingData.branchDistanceKm)}` +
    ` | original branch=${bookingData.originalBranchId ?? '-'} ${_fmtKm(bookingData.originalDistanceKm)}` +
    ` | difference ${dispatchDistance.formatDifference(differenceKm)}`);
}

// One dispatch-log line per service-charge step (services/serviceCharge.js).
function _logServiceCharge(bookingId, r) {
  if (r.skipped) {
    dlog(bookingId, 'SERVICE_CHARGE', `skipped — ${r.skipped}`);
  } else if (r.status === 'no_product') {
    dlog(bookingId, 'SERVICE_CHARGE',
      `NO PRODUCT for ${_fmtKm(r.roundTripKm)} up & down (${_fmtKm(r.oneWayKm)} × 2) — no charge; technician to add a charge package`);
  } else if (r.fare != null) {
    dlog(bookingId, 'SERVICE_CHARGE',
      `applied on arrival — ₹${r.fare} added | total ₹${r.totalAmount} | due ₹${r.amountDue} (booking ${r.carrierId})`);
  } else {
    dlog(bookingId, 'SERVICE_CHARGE',
      `${r.status} — ${r.productName} ₹${r.price} for ${_fmtKm(r.roundTripKm)} up & down (${_fmtKm(r.oneWayKm)} × 2)` +
      (r.difference != null ? ` | difference ₹${r.difference}, due ₹${r.amountDue}${r.overpaid > 0 ? `, OVERPAID ₹${r.overpaid} — refund manually` : ''}` : ' | added to the bill on arrival') +
      ` (booking ${r.carrierId})`);
  }
}

// Request-time branch fallback: nobody at the booking's branch can take the
// job right now. Other branches are tried nearest to the CUSTOMER first, from
// the same list (and rules) as the cross-branch fallback in dispatchAttempt:
// findEligibleBranches — customer → branch distance, branch must have bookable
// slot capacity. Within a branch: its online technicians in live GPS order,
// then its push-only ones. Returns { queue, candidates }; queue [] = nobody.
async function _requestTimeBranchFallback(bookingId, bookingData, actorMap, apptCtx, date) {
  const { patientLat, patientLng } = bookingData;
  const candidates = await findEligibleBranches(patientLat, patientLng, date, apptCtx?.requestedStart ?? null);
  for (const cand of candidates) {
    if (cand.branchId === bookingData.branchId) continue;
    let queue = buildQueue(patientLat, patientLng, actorMap, cand.branchId, apptCtx);
    if (queue.length === 0) {
      const fcmQueue = buildFcmQueue(patientLat, patientLng, cand.branchId);
      if (fcmQueue.length > 0) {
        _registerFcmTechs(fcmQueue);
        queue = buildQueue(patientLat, patientLng, actorMap, cand.branchId, apptCtx);
      }
    }
    if (queue.length > 0) {
      log('⚠️', 'BRANCH_FALLBACK', bookingId,
        `no available tech for branch=${bookingData.branchId} — next branch by customer distance: ` +
        `${cand.name} (${cand.branchId}) ${_fmtKm(cand.distKm)}, ${queue.length} tech(s)`);
      _setDispatchBranch(bookingId, bookingData, cand.branchId, cand.name, cand.distKm, 'REQUEST_FALLBACK');
      return { queue, candidates };
    }
  }
  dlog(bookingId, 'BRANCH_FALLBACK_NONE',
    `${candidates.length} eligible branch(es) by customer distance — none has an available technician now`);
  return { queue: [], candidates };
}

async function _runBookingRequest(io, socket, data = {}) {
  const {
    bookingId, patientId, patientName,
    patientMobile = '', patientAddress = '',
    patientLat, patientLng, hospital,
    bookingType     = 'lab',
    branchId:   requestedBranchId   = null,
    branchName: requestedBranchName = null,
    slotId          = null,
    slotLabel       = null,
    appointmentTime = null, // "HH:MM" — exact time within slot
    _who: who = 'trigger=? by=?',
    excludeTechnicianId = null, // set when re-dispatching after a technician-initiated cancel — that technician just said they can't do this job, so this one dispatch cycle must not re-offer it straight back to them
  } = data;
  // The branch this dispatch starts from. A redispatch is moved back to the
  // booking's ORIGINAL branch below (branch_id holds the last serving branch).
  let branchId   = requestedBranchId;
  let branchName = requestedBranchName;

  dlog(bookingId, 'REQUEST', `${who} | patient=${patientName} branch=${branchId} slot=${slotId ?? 'none'}${appointmentTime ? '@' + appointmentTime : ''} type=${bookingType}`);

  if (!bookingId || !patientId) {
    dlog(bookingId, 'GUARD_FAILED', `missing bookingId or patientId (patientId=${patientId})`);
    _runSkipped(bookingId, who, 'missing_patient');
    console.warn('booking_request: missing bookingId or patientId',
      { bookingId, patientId });
    return;
  }

  // Safety gate: future-date bookings must go through the cron scheduler,
  // not real-time socket dispatch. Catch old app versions that emit early.
  const [[bRowDate]] = await db.execute(
    'SELECT booking_date FROM ip_bookings WHERE booking_id = ? LIMIT 1',
    [bookingId]
  );
  // earlyBookingDate: used below for appointment-aware queue building (apptCtx)
  // so we don't need a second DB query in the slot-filter section.
  let earlyBookingDate = new Date().toLocaleDateString('en-CA', { timeZone: 'Asia/Kolkata' });
  if (bRowDate?.booking_date) {
    const bDate    = (bRowDate.booking_date instanceof Date
      ? bRowDate.booking_date.toISOString()
      : String(bRowDate.booking_date)).split('T')[0];
    const todayIST = new Date().toLocaleDateString('en-CA', { timeZone: 'Asia/Kolkata' });
    if (bDate > todayIST) {
      dlog(bookingId, 'DEFERRED', `booking_date=${bDate} is future (today=${todayIST}) -> cron scheduler`);
      log('📅', 'SCHEDULED_DEFER', bookingId,
        `booking_date=${bDate} is future — dispatch deferred to cron`);
      _runSkipped(bookingId, who, `future_date ${bDate}`);
      socket.emit('booking_scheduled', { bookingId });
      return;
    }
    earlyBookingDate = bDate;
  }

  // Never dispatch a booking that already has its technician. Every trigger
  // (customer app, admin create, admin /dispatch, scheduler, redispatch) comes
  // through here; without this, a trigger arriving after an accept started a
  // fresh search that offered the job straight back to the technician who
  // already had it — repeated requests + beeps that couldn't be accepted.
  // (A release / reschedule deletes the technician's row and resets the
  // status before re-dispatching, so it still goes through.)
  if (await _bookingAlreadyTaken(bookingId)) {
    dlog(bookingId, 'ALREADY_ASSIGNED', 'booking already has a technician -> dispatch not started');
    log('🛑', 'DISPATCH_SKIPPED_ASSIGNED', bookingId, 'already accepted / assigned — no new search');
    _runSkipped(bookingId, who, 'already_assigned');
    return;
  }

  // Appointment context for per-slot-aware queue building. Built whenever the
  // booking has a slotId — not only when an exact appointmentTime was chosen —
  // so a broad-slot booking (no specific time picked, dispatched immediately) is
  // also evaluated against its own real time window instead of falling back to
  // the blunt isAvailable flag:
  //   - exact appointmentTime chosen → that slot_time is requestedStart
  //   - broad slotId, no exact time  → "now" (matches how the acceptance-side
  //     window recording in booking_accepted treats the same case)
  const apptCtx = (slotId != null)
    ? (() => {
        let requestedStart;
        if (appointmentTime) {
          const [h, m] = appointmentTime.split(':').map(Number);
          requestedStart = h * 60 + m;
        } else {
          const istNow = new Date(Date.now() + (5 * 60 + 30) * 60 * 1000);
          requestedStart = istNow.getUTCHours() * 60 + istNow.getUTCMinutes();
        }
        return { bookingDate: earlyBookingDate, requestedStart };
      })()
    : null;

  dlog(bookingId, 'DATE_OK', 'proceeding with live dispatch');
  socket.patientId = patientId;
  // Virtual sockets (cron/admin dispatch) must not overwrite a real patient socket ID.
  if (!socket.isVirtual) {
    patientSockets.set(patientId, socket.id);
  }
  bookingRooms.set(bookingId, patientId);

  if (dispatchQueues.has(bookingId)) {
    log('⚠️', 'DUPLICATE_REQUEST', bookingId,
      `patient=${patientId} — dispatch already running`);
    _runSkipped(bookingId, who, 'already_running');
    return;
  }

  // Claim this bookingId SYNCHRONOUSLY, right here — before anything below
  // that awaits (the slot hard-filter section a bit further down runs real
  // db.execute() calls). Without this, a second booking_request for the
  // same bookingId arriving while this invocation is mid-await would also
  // see dispatchQueues.has(bookingId) as false above (this invocation
  // hasn't reached its own real .set() yet) and start a second, competing
  // dispatch cycle — two technicians offered the same job independently,
  // each INSERT/UPDATE into ip_booking_requests overwriting the other's
  // (confirmed root cause of a real duplicate-dispatch incident, booking
  // #1226 — see this file's own dispatch log for that booking: a slot-based
  // booking, which is exactly the case with an await gap here). This
  // placeholder is immediately overwritten by the real dispatch state at
  // whichever of this function's own dispatchQueues.set() calls is
  // actually reached (line ~1377 below, or inside _trySlotBasedAssign) —
  // normal Map.set() semantics, no special handling needed there. The ONLY
  // extra care needed is releasing this claim on every path that returns
  // WITHOUT ever reaching a real .set() (nobody available at all) — see the
  // dispatchQueues.delete(bookingId) calls added at each such early return
  // below; a leaked claim here would permanently block all future dispatch
  // for this booking, which would be worse than the bug this fixes.
  dispatchQueues.set(bookingId, {
    bookingData: null, queue: [], techIdx: 0, attemptNum: 1, handle: null,
    triedIds: new Set(), bookingType, _claiming: true,
  });
  _runStart(bookingId, who);

  // Customer → branch distances: the original branch (saved on first
  // dispatch, kept through every redispatch) and its distance. Every dispatch
  // — first or redispatch (reassignment, reschedule, scheduler pickup, server
  // restart) — starts from that original branch. Logging only if it fails.
  let distanceBase = null;
  if (bookingType !== 'transport') {
    try {
      distanceBase = await dispatchDistance.loadOriginalBaseline(bookingId, branchId, patientLat, patientLng);
      if (distanceBase.originalBranchId != null && distanceBase.originalBranchId !== branchId) {
        dlog(bookingId, 'START_AT_ORIGINAL',
          `booking's branch is now ${branchId ?? '-'} (last serving branch) — dispatch starts at the original branch ${distanceBase.originalBranchId}`);
        branchId   = distanceBase.originalBranchId;
        branchName = await dispatchDistance.branchNameOf(branchId);
      }
      dlog(bookingId, 'DISTANCE_BASELINE',
        `original branch=${distanceBase.originalBranchId ?? '-'} ${_fmtKm(distanceBase.originalDistanceKm)}` +
        (distanceBase.saved ? '' : ' | not saved — run migrations/add_dispatch_distance_columns.sql'));
    } catch (e) {
      dlog(bookingId, 'DISTANCE_ERR', `baseline not worked out: ${e.message}`);
    }
  }

  const actorMap    = bookingType === 'transport' ? onlineDrivers : onlineTechnicians;
  const totalOnline = actorMap.size;
  const available   = [...actorMap.values()].filter(a => a.isAvailable).length;

  if (bookingType !== 'transport') {
    dbRun(
      `INSERT INTO ip_patient_tracking_metadata
         (booking_id, patient_id, latitude, longitude, source, created_at, updated_at)
       VALUES (?, ?, ?, ?, 'socket', NOW(), NOW())
       ON DUPLICATE KEY UPDATE
         latitude   = VALUES(latitude),
         longitude  = VALUES(longitude),
         updated_at = NOW()`,
      [bookingId, patientId, patientLat ?? null, patientLng ?? null]
    );
  }

  // Whether any item on this booking needs a prescription — the technician
  // app seeds its local booking object from this payload (see SocketBooking),
  // so a stale/missing value here means the Manage Booking screen never finds
  // out the requirement until it independently re-fetches items.
  // The customer's booking notes (ip_bookings.notes) are read in the same
  // query, so the request popup can highlight them before the technician
  // accepts.
  const [[docReqRow]] = await db.execute(
    `SELECT EXISTS(
       SELECT 1 FROM ip_booking_items bi
       JOIN ip_products pr ON pr.product_id = bi.product_id
       WHERE bi.booking_id = ? AND bi.removed_at IS NULL AND pr.document_required IN (1, '1', 'yes')
     ) AS doc_required,
     (SELECT b.notes        FROM ip_bookings b WHERE b.booking_id = ?) AS notes,
     (SELECT b.reference_no FROM ip_bookings b WHERE b.booking_id = ?) AS reference_no,
     (SELECT b.booking_ref  FROM ip_bookings b WHERE b.booking_id = ?) AS booking_ref`,
    [bookingId, bookingId, bookingId, bookingId]
  );
  const docRequired = !!docReqRow?.doc_required;
  const notes       = String(docReqRow?.notes ?? '').trim() || null;
  const referenceNo = docReqRow?.reference_no ?? null;
  const bookingRef  = docReqRow?.booking_ref ?? null;   // Admin No. — push fallback

  // Build the full booking payload now — needed by both normal dispatch
  // and the slot-based fallback (which sends the complete data to the tech).
  const bookingData = {
    bookingId, patientId, patientName, patientMobile,
    patientAddress, patientLat, patientLng, hospital, bookingType,
    branchId, branchName, docRequired,
    ...(slotId          != null && { slotId }),
    ...(slotLabel       != null && { slotLabel }),
    ...(appointmentTime != null && { appointmentTime }),
    ...(notes           != null && { notes }),
    ...(referenceNo     != null && { referenceNo }),
    ...(bookingRef      != null && { bookingRef }),
    createdAt: new Date().toISOString(),
  };

  if (distanceBase) {
    bookingData.originalBranchId   = distanceBase.originalBranchId;
    bookingData.originalDistanceKm = distanceBase.originalDistanceKm;
    // The dispatch starts at the original branch, so its distance is the original's.
    bookingData.branchDistanceKm   = distanceBase.originalBranchId === branchId ? distanceBase.originalDistanceKm : null;
  }

  const slotCtx = { bookingId, branchId, branchName, patientId, patientAddress, patientLat, patientLng, bookingData, slotId, appointmentTime, excludeTechnicianId };

  if (actorMap.size === 0) {
    // Lane 2: try FCM-online techs (socket dead, DB-online, technician_offline not sent)
    if (bookingType !== 'transport') {
      const fcmQueue = buildFcmQueue(patientLat, patientLng, branchId);
      if (fcmQueue.length > 0) {
        _registerFcmTechs(fcmQueue); // injects into actorMap (onlineTechnicians)
        log('📡', 'LANE2_INJECT', bookingId,
          `no socket-online techs — injected ${fcmQueue.length} FCM-only tech(s) into dispatch`);
        // Fall through — actorMap now has entries; buildQueue below will find them
      } else {
        // Lane 3: slot-based scheduled tech
        log('⚠️', 'NO_ACTORS_ONLINE', bookingId, `trying slot-based fallback branch=${branchId}`);
        const assigned = await _trySlotBasedAssign(io, socket, slotCtx);
        if (!assigned) {
          dispatchQueues.delete(bookingId); // release the synchronous claim above — nobody was ever actually dispatched to
          _runEnd(bookingId, 'no_technician_online');
          socket.emit('booking_timeout', { bookingId });
          log('⏰', 'BOOKING_TIMEOUT', bookingId, 'no actors online & no slot match');
        }
        return;
      }
    } else {
      // Transport has no FCM or slot fallback
      dispatchQueues.delete(bookingId); // release the synchronous claim above
      _runEnd(bookingId, 'no_driver_online');
      socket.emit('booking_timeout', { bookingId });
      log('⏰', 'BOOKING_TIMEOUT', bookingId, 'no drivers online');
      return;
    }
  }

  // Priority 1: technicians at the booking's branch (online, then push-only).
  // Priority 2: the next branches, nearest to the CUSTOMER first (customer →
  //             branch distance), each with its own technicians — see
  //             _requestTimeBranchFallback. Without a customer location (no
  //             distance to compare), the old any-branch fallback is kept.
  // Priority 3: slot-based fallback (tech offline / all busy).
  // apptCtx passed so _sortedAvailableActors can include appointment-busy techs
  // who have no overlapping window for this booking's appointment time.
  dlog(bookingId, 'SHORTLIST', _shortlistReport(actorMap, branchId, apptCtx, patientLat, patientLng));
  let queue = buildQueue(patientLat, patientLng, actorMap, branchId, apptCtx);
  let requestBranchCandidates = null; // reused by the cross-branch fallback

  const ranksBranchesByDistance = bookingType !== 'transport' && branchId != null
    && patientLat != null && patientLng != null;

  if (queue.length === 0 && ranksBranchesByDistance) {
    // The booking's own branch first: its push-only technicians.
    const fcmHere = buildFcmQueue(patientLat, patientLng, branchId);
    if (fcmHere.length > 0) {
      _registerFcmTechs(fcmHere);
      queue = buildQueue(patientLat, patientLng, actorMap, branchId, apptCtx);
      log('📡', 'LANE2_INJECT', bookingId,
        `socket techs at branch=${branchId} busy — injected ${fcmHere.length} FCM-only tech(s) of this branch`);
    }
    if (queue.length === 0) {
      try {
        const fb = await _requestTimeBranchFallback(bookingId, bookingData, actorMap, apptCtx, earlyBookingDate);
        queue = fb.queue;
        requestBranchCandidates = fb.candidates;
      } catch (e) {
        dlog(bookingId, 'BRANCH_FALLBACK_ERR', e.message);
      }
    }
  } else if (queue.length === 0 && branchId != null) {
    // No customer location: no distance to rank branches by — nearest
    // technician from any branch, as before.
    const anyBranchQueue = buildQueue(patientLat, patientLng, actorMap, null, apptCtx);
    if (anyBranchQueue.length > 0) {
      queue = anyBranchQueue;
      log('⚠️', 'BRANCH_FALLBACK', bookingId,
        `no available tech for branch=${branchId} and no customer location — using nearest from any branch (${queue.length} found)`);
    }
  }

  if (queue.length === 0) {
    // Lane 2: all socket-online techs are busy — try FCM-online pool. With a
    // customer location the branches were already walked above (each with
    // its push-only technicians), so this any-branch pool is only the
    // no-location case.
    if (bookingType !== 'transport' && !ranksBranchesByDistance) {
      const fcmQueue = buildFcmQueue(patientLat, patientLng, null); // no branch filter
      if (fcmQueue.length > 0) {
        _registerFcmTechs(fcmQueue);
        queue = buildQueue(patientLat, patientLng, actorMap, null, apptCtx);
        log('📡', 'LANE2_INJECT', bookingId,
          `all socket techs busy — injected ${fcmQueue.length} FCM-only tech(s)`);
      }
    }
    if (queue.length === 0) {
      // Lane 3: slot-based scheduled tech
      log('⚠️', 'ALL_ACTORS_BUSY', bookingId, `trying slot-based fallback branch=${branchId}`);
      const assigned = await _trySlotBasedAssign(io, socket, slotCtx);
      if (!assigned) {
        dispatchQueues.delete(bookingId); // release the synchronous claim above
        _runEnd(bookingId, 'all_busy');
        socket.emit('booking_timeout', { bookingId });
        log('⏰', 'BOOKING_TIMEOUT', bookingId, 'all actors busy & no slot match');
      }
      return;
    }
  }

  // ── Slot hard-filter ──────────────────────────────────────────────────────
  // When the patient picked a specific slot, restrict dispatch to ONLY techs
  // who declared that slot for the booking date.  Non-slot techs are excluded
  // entirely — they will never receive this request even if closer.
  let slotTechIds   = null; // Set<technicianId> | null
  let bookingDate   = null; // 'YYYY-MM-DD' | null

  if (slotId != null && bookingType !== 'transport') {
    try {
      // Resolve booking date from the DB record (patient chose a future date).
      const [[brow]] = await db.execute(
        'SELECT booking_date FROM ip_bookings WHERE booking_id = ?',
        [bookingId]
      );
      if (brow) {
        const rawDate = brow.booking_date;
        bookingDate   = rawDate
          ? (rawDate instanceof Date ? rawDate.toISOString() : String(rawDate)).split('T')[0]
          : new Date().toISOString().split('T')[0];
      } else {
        bookingDate = new Date().toISOString().split('T')[0];
      }

      const [techRows] = await db.execute(
        `SELECT technician_id FROM ip_technician_slots
         WHERE slot_id      = ?
           AND slot_date    = ?
           AND is_available = 1
           AND booked_count < max_bookings`,
        [slotId, bookingDate]
      );

      slotTechIds = new Set(techRows.map(r => r.technician_id));

      // When the patient chose a specific appointment time, further restrict to
      // techs who declared that time in their schedule.  We intentionally do NOT
      // check is_available here — it was already set to 0 at booking creation
      // time.  The question is ownership (which tech declared this time slot?),
      // not real-time availability, which is handled separately via
      // technicianActiveSlots in Phase 1+.
      if (appointmentTime && slotTechIds.size > 0) {
        const [availRows] = await db.execute(
          `SELECT DISTINCT ts.technician_id
           FROM ip_available_slots ias
           JOIN ip_technician_slots ts ON ts.tech_slot_id = ias.technician_slot_id
           WHERE ts.slot_id    = ?
             AND ts.slot_date  = ?
             AND ias.slot_time = ?`,
          [slotId, bookingDate, `${appointmentTime}:00`]
        );
        
        const timeTechIds = new Set(availRows.map(r => r.technician_id));
        slotTechIds = new Set([...slotTechIds].filter(id => timeTechIds.has(id)));
        log('🕐', 'APPT_TIME_FILTER', bookingId,
          `time=${appointmentTime} → ${slotTechIds.size} tech(s) own this appointment time`);
      }

      if (slotTechIds.size === 0) {
        // No slot config for this booking date — fall back to any available branch tech
        // rather than failing immediately (handles case where ip_technician_slots has no
        // entries for the chosen date yet).
        log('⚠️', 'SLOT_ZERO_TECHS', bookingId,
          `slot=${slotId} date=${bookingDate} time=${appointmentTime ?? 'any'} — no slot config found, dispatching to any available branch tech`);
        slotTechIds = null; // disable hard-filter below
      }

      if (slotTechIds !== null) {
        // Hard-filter: keep only slot-matched techs in the queue.
        const before = queue.length;
        queue = queue.filter(a => slotTechIds.has(a.id));
        log('🕐', 'SLOT_FILTER', bookingId,
          `slot=${slotId} (${slotLabel ?? '?'}) date=${bookingDate} — ${queue.length}/${before} techs match`);

        // If all online slot-matched techs are already in the queue but NONE are
        // currently available (busy), fall through to Lane 2 / Lane 3.
        if (queue.length === 0) {
          // Lane 2 FCM-only techs with this slot
          let fcmSlotQueue = buildFcmQueue(patientLat, patientLng, branchId)
            .filter(a => slotTechIds.has(a.id));
          if (fcmSlotQueue.length > 0) {
            _registerFcmTechs(fcmSlotQueue);
            queue = buildQueue(patientLat, patientLng, actorMap, branchId, apptCtx)
              .filter(a => slotTechIds.has(a.id));
            log('📡', 'SLOT_LANE2_INJECT', bookingId,
              `injected ${fcmSlotQueue.length} FCM-only slot-matched tech(s)`);
          }
          if (queue.length === 0) {
            // Lane 3 — offline tech with this slot
            log('⚠️', 'SLOT_ALL_BUSY', bookingId,
              `all slot-matched techs busy — trying Lane 3`);
            const assigned = await _trySlotBasedAssign(io, socket, slotCtx);
            if (!assigned) {
              dispatchQueues.delete(bookingId); // release the synchronous claim above
              _runEnd(bookingId, 'slot_all_busy');
              // _trySlotBasedAssign found nothing and didn't emit; we notify here.
              await _notifySlotNoAvailability(io, bookingId, slotId, branchId, bookingDate, appointmentTime);
            }
            // If assigned=true, _trySlotBasedAssign already set dispatchQueues — don't touch it.
            return;
          }
        }
      }
    } catch (err) {
      log('⚠️', 'SLOT_FILTER_ERR', bookingId, err.message);
      // On DB error fall through with unfiltered queue so dispatch isn't blocked.
      slotTechIds = null;
    }
  }

  // Business-rule change: this final appointment-overlap pass over the
  // initial queue has been removed — a technician with a conflicting
  // committed window is no longer dropped here either. See
  // _sortedAvailableActors (above, earlier in this file) for the full
  // reasoning; buildQueue already builds this queue via that same function,
  // so this was a redundant second pass applying the same now-removed rule.

  logBlock('📋', `Booking Created  #${bookingId}`, [
    `Patient    : ${patientName} (ID: ${patientId})`,
    `Type       : ${bookingType}`,
    `Branch     : ${branchId ?? 'unassigned'}`,
    `Slot       : ${slotId != null ? `${slotId} (${slotLabel ?? '?'}) date=${bookingDate} time=${appointmentTime ?? 'any'}` : 'none (no slot filter)'}`,
    `Location   : ${
      patientLat != null
        ? `${Number(patientLat).toFixed(4)}, ${Number(patientLng).toFixed(4)}`
        : 'unknown'
    }`,
    '',
    'Dispatch Queue (slot-filtered, sorted by distance):',
    ...queue.map((a, i) =>
      `  ${i + 1}. ${a.name} (ID: ${a.id}) — ${
        a.dist === Infinity ? 'no GPS' : `${a.dist.toFixed(1)} km`
      }`
    ),
    '',
    `Online: ${totalOnline}   Available: ${available}   Queued: ${queue.length}`,
  ]);

  if (excludeTechnicianId != null) {
    const before = queue.length;
    queue = queue.filter(a => a.id !== excludeTechnicianId);
    if (queue.length < before) {
      dlog(bookingId, 'EXCLUDE_SELF', `technician_id=${excludeTechnicianId} removed from its own re-dispatch queue`);
    }
  }

  dlog(bookingId, 'QUEUE_BUILT', `${totalOnline} online, ${available} avail -> ${queue.map(t => `${t.name}(${t.id},${t.dist === Infinity ? 'noGPS' : t.dist.toFixed(1) + 'km'})`).join(' ')}`);

  // Cancelled while the checks above were waiting on the database.
  if (!dispatchQueues.has(bookingId)) {
    dlog(bookingId, 'CANCELLED', 'search stopped before dispatch began');
    return;
  }

  dispatchQueues.set(bookingId, {
    bookingData,
    queue,
    techIdx:         0,
    attemptNum:      1,
    handle:          null,
    // Pre-seeded with the excluded technician (if any) so later queue
    // expansion rounds — which filter against triedIds — don't re-add them.
    triedIds:        new Set(excludeTechnicianId != null ? [excludeTechnicianId] : []),
    bookingType,
    slotId:          slotId ?? null,
    slotTechIds:     slotTechIds,
    // slotTechIds gets mutated in place (set to null) by the Lane 2.5
    // constraint-lift below. Keep an untouched copy so that if cross-branch
    // fallback switches to a different branch, that branch gets its own full
    // slot -> FCM -> lift sequence, instead of inheriting a constraint that
    // was already lifted for the PREVIOUS branch.
    originalSlotTechIds: slotTechIds ? new Set(slotTechIds) : null,
    // bookingDate stays null when this booking has no slotId (see `let
    // bookingDate = null` above) — but the cross-branch fallback below needs
    // a real date to check candidate branches' slot availability, so fall
    // back to earlyBookingDate (already resolved to a real date earlier in
    // this function) rather than leaving it null.
    bookingDate:     bookingDate ?? earlyBookingDate,
    appointmentTime: appointmentTime ?? null,
    // Cross-branch dispatch fallback state (see the exhaustion block in
    // dispatchAttempt). triedBranchIds seeds with the originally-requested
    // branch — and the request-time fallback branch, if one was taken — so
    // neither is re-tried; branchCandidates is reused from the request-time
    // fallback, else computed lazily on first exhaustion, to avoid an extra
    // DB round-trip on the common case where the first technician accepts.
    triedBranchIds:  new Set([branchId, bookingData.branchId].filter(b => b != null)),
    branchCandidates: requestBranchCandidates,
  });

  dispatchAttempt(io, bookingId);
}

// ═══════════════════════════════════════════════════════════════════════════════
//  SOCKET EVENT HANDLERS
// ═══════════════════════════════════════════════════════════════════════════════

module.exports = function bookingSocket(io, socket) {
  _io = io; // capture for triggerScheduledDispatch

  // Track userId → socket so authController can push force_logout immediately
  // when a new login on another device overwrites this session's token.
  // Registered via explicit event (not handshake query) so it also fires on reconnect.
  // Kept per app (customer / technician): one number can be logged in to both
  // apps, and a new customer login must only log out the old customer app.
  // The role comes from the socket's login token; an older app without one
  // sends it in the event, and failing both it is filed under '?'.
  socket.on('register_user_socket', (data = {}) => {
    const uid = parseInt(data.userId, 10);
    if (!uid) return;
    const tokenUser = socket.data?.user;
    const role = tokenUser ? userSessions.roleOfToken(tokenUser)
      : (data.role ? userSessions.roleOf(data.role) : '?');
    const key = _userSocketKey(uid, role);
    userSockets.set(key, socket);
    clog(`[register_user_socket] userId=${uid} role=${role} socketId=${socket.id}`);
    socket.once('disconnect', () => {
      if (userSockets.get(key) === socket) userSockets.delete(key);
    });
  });

  // ════════════════════════════════════════════════════════════════════════════
  //  LAB — Technician events
  // ════════════════════════════════════════════════════════════════════════════

  socket.on('technician_online', (data = {}) => {
    const { technicianId, technicianName, sessionId, lat, lng, branchId, fcmToken } = data;
    if (!technicianId) {
      console.warn('technician_online: missing technicianId');
      return;
    }

    // Cancel the grace-period offline timer if the tech reconnects in time.
    const pendingGrace = graceTimers.get(technicianId);
    if (pendingGrace) {
      clearTimeout(pendingGrace);
      graceTimers.delete(technicianId);
      log('✅', 'GRACE_CANCELLED', '-',
        `tech=${technicianName} (ID: ${technicianId}) reconnected within ${GRACE_MS / 1000}s`);
    }

    socket.technicianId   = technicianId;
    socket.technicianName = technicianName;

    // Phase 3: if the tech has an active appointment window today (recorded in
    // technicianActiveSlots by Phase 1), keep isAvailable=false so the overlap
    // check in _sortedAvailableActors governs dispatch instead of the global flag.
    // Without this, a reconnect would incorrectly mark the tech as free and they
    // could receive a same-time booking while still mid-collection.
    const reconnectActiveSlots = technicianActiveSlots.get(technicianId);
    const hasActiveApptToday   = (() => {
      if (technicianActiveBookings.has(technicianId)) return true;
      if (!reconnectActiveSlots || reconnectActiveSlots.size === 0) return false;
      const today = new Date().toLocaleDateString('en-CA', { timeZone: 'Asia/Kolkata' });
      for (const [, win] of reconnectActiveSlots) {
        if (win.slotDate === today) return true;
      }
      return false;
    })();

    // Assigned branches already known from an earlier connection are kept, so a
    // reconnect is immediately eligible for them; the fresh list is loaded
    // from ip_technicians below (_loadTechnicianBranchIds).
    const cachedBranchIds =
      fcmOnlineTechnicians.get(technicianId)?.branchIds ??
      onlineTechnicians.get(technicianId)?.branchIds ?? null;

    onlineTechnicians.set(technicianId, {
      socketId:    socket.id,
      lat:         lat       ?? null,
      lng:         lng       ?? null,
      name:        technicianName,
      sessionId:   sessionId ?? null,
      branchId:    branchId  ?? null,
      branchIds:   cachedBranchIds,
      fcmToken:    fcmToken  ?? null,
      isOnline:    true,
      isAvailable: !hasActiveApptToday,
    });

    _clearFinishedJob(technicianId);

    // Lane 2 pool — survives socket disconnects; cleared only on technician_offline.
    fcmOnlineTechnicians.set(technicianId, {
      fcmToken:  fcmToken  ?? null,
      lat:       lat       ?? null,
      lng:       lng       ?? null,
      name:      technicianName,
      branchId:  branchId  ?? null,
      branchIds: cachedBranchIds,
    });

    // Persist FCM token so it survives server restarts (next dispatchAttempt reads from Map).
    if (fcmToken) {
      dbRun(
        `UPDATE ip_technician_live_location SET fcm_token = ? WHERE technician_id = ?`,
        [fcmToken, technicianId]
      );
    }

    // Phase 3: when reconnecting mid-appointment, only refresh socket/GPS — do NOT
    // reset task_status to 'idle' or clear booking_id, as the tech is still active.
    // online_status is still always set to 'online' here — appointment/slot state
    // must never gate the online flag itself, only dispatch eligibility
    // (isAvailable above already encodes that via hasActiveApptToday).
    if (hasActiveApptToday) {
      dbRun(
        `UPDATE ip_technician_live_location
         SET socket_id = ?, latitude = ?, longitude = ?, online_status = 'online', last_ping_at = NOW(), updated_at = NOW()
         WHERE technician_id = ?`,
        [socket.id, lat ?? null, lng ?? null, technicianId]
      );
    } else {
      dbRun(
        `INSERT INTO ip_technician_live_location
           (technician_id, socket_id, session_id, latitude, longitude,
            online_status, task_status, last_ping_at, updated_at)
         VALUES (?, ?, ?, ?, ?, 'online', 'idle', NOW(), NOW())
         ON DUPLICATE KEY UPDATE
           socket_id     = VALUES(socket_id),
           session_id    = VALUES(session_id),
           latitude      = VALUES(latitude),
           longitude     = VALUES(longitude),
           online_status = 'online',
           task_status   = 'idle',
           booking_id    = NULL,
           last_ping_at  = NOW(),
           updated_at    = NOW()`,
        [technicianId, socket.id, sessionId ?? null, lat ?? null, lng ?? null]
      );
    }

    logBlock('🟢', `Technician Online`, [
      `Technician : ${technicianName} (ID: ${technicianId})`,
      `Branch     : ${branchId ?? 'unassigned'}`,
      `GPS        : ${Number.isFinite(lat) && Number.isFinite(lng) ? `${lat.toFixed(5)}, ${lng.toFixed(5)}` : 'no GPS'}`,
      `Socket     : ${socket.id}`,
    ]);

    db.execute(
      `INSERT INTO ip_technician_sessions
         (technician_id, total_pings, total_bookings_assigned,
          total_bookings_completed, started_at, created_at, updated_at)
       VALUES (?, 0, 0, 0, NOW(), NOW(), NOW())`,
      [technicianId]
    ).then(([result]) => {
      const newSessionId = result.insertId;
      const t = onlineTechnicians.get(technicianId);
      if (t) onlineTechnicians.set(technicianId, { ...t, sessionId: newSessionId });
      dbRun(
        `UPDATE ip_technician_live_location
         SET session_id = ?, updated_at = NOW()
         WHERE technician_id = ?`,
        [newSessionId, technicianId]
      );
      socket.emit('session_started', { sessionId: newSessionId });
      log('📋', 'SESSION_CREATED', '-',
        `tech=${technicianName} (ID: ${technicianId}) session=${newSessionId}`);
    }).catch(e =>
      console.error(`❌ [SESSION INSERT FAILED] tech=${technicianId}: ${e.message}`)
    );

    // Inject this technician into running dispatches for branches they are
    // allowed at. Runs now with what is already known (default branch +
    // cached list), then once more after the fresh list is loaded — for
    // newly-allowed branches only, so nothing is injected twice.
    const knownBranches = { branchId, branchIds: cachedBranchIds };
    _injectIntoRunningDispatches(b => _isAllowedAtBranch(knownBranches, b));

    _loadTechnicianBranchIds(technicianId).then((branchIds) => {
      for (const map of [onlineTechnicians, fcmOnlineTechnicians]) {
        const entry = map.get(technicianId);
        if (entry) map.set(technicianId, { ...entry, branchIds });
      }
      log('🏢', 'TECH_BRANCHES', '-',
        `tech=${technicianName} (ID: ${technicianId}) default=${branchId ?? 'none'} allowed=[${[...branchIds].join(',')}]`);
      if (!onlineTechnicians.has(technicianId)) return; // went offline meanwhile
      const freshBranches = { branchId, branchIds };
      _injectIntoRunningDispatches(b =>
        !_isAllowedAtBranch(knownBranches, b) && _isAllowedAtBranch(freshBranches, b));
    }).catch(e =>
      console.error(`❌ [TECH_BRANCHES] load failed tech=${technicianId}: ${e.message}`)
    );

    function _injectIntoRunningDispatches(isAllowedAtBookingBranch) {
      dispatchQueues.forEach((dispatch, bookingId) => {
        if (dispatch.bookingType !== 'lab' || dispatch._claiming) return;
        const bookingBranchId = dispatch.bookingData.branchId ?? null;
        if (!isAllowedAtBookingBranch(bookingBranchId)) return;

        const existingIdx = dispatch.queue.findIndex(q => q.id === technicianId);
        if (existingIdx !== -1) {
          const prev = dispatch.queue[existingIdx];
          dispatch.queue[existingIdx] = {
            ...prev,
            socketId: socket.id,
            lat: lat ?? prev.lat,
            lng: lng ?? prev.lng,
          };
          log('🔄', 'QUEUE_ENTRY_REFRESHED', bookingId,
            `tech=${technicianName} (ID: ${technicianId}) socketId+GPS updated`);
          return;
        }

        // Slot-aware guard: if this booking is slot-filtered, only inject techs who
        // declared that slot. A tech from the right branch but wrong slot must not
        // receive this booking request.
        if (dispatch.slotTechIds != null && !dispatch.slotTechIds.has(technicianId)) {
          log('🚫', 'INJECT_SLOT_MISMATCH', bookingId,
            `tech=${technicianName} (ID: ${technicianId}) — not in slot set, skipping inject`);
          return;
        }

        const { patientLat, patientLng } = dispatch.bookingData;
        const dist =
          lat != null && patientLat != null
            ? haversine(patientLat, patientLng, lat, lng)
            : Infinity;

        const futureStart = dispatch.techIdx + 1;
        let insertAt = dispatch.queue.length;
        for (let i = futureStart; i < dispatch.queue.length; i++) {
          if (dist < (dispatch.queue[i].dist ?? Infinity)) { insertAt = i; break; }
        }

        dispatch.queue.splice(insertAt, 0, {
          id: technicianId, socketId: socket.id,
          lat: lat ?? null, lng: lng ?? null,
          name: technicianName,
          isOnline: true, isAvailable: true,
          dist,
        });

        logBlock('🆕', `Queue Injection  booking=${bookingId}`, [
          `Technician : ${technicianName} (ID: ${technicianId})`,
          `Distance   : ${dist === Infinity ? 'no GPS' : `${dist.toFixed(1)} km`}`,
          `Slot       : #${insertAt + 1} of ${dispatch.queue.length}`,
        ]);
      });
    }
  });

  // Heartbeat sent every 20 s by the client while online.
  // Cancels any grace timer (tech is alive), refreshes socketId + GPS, updates last_ping_at.
  socket.on('technician_heartbeat', (data = {}) => {
    const { technicianId, lat, lng } = data;
    if (!technicianId) return;

    const t = onlineTechnicians.get(technicianId);
    if (t) {
      onlineTechnicians.set(technicianId, {
        ...t,
        socketId: socket.id,        // refresh in case this is a reconnected socket
        lat:      lat ?? t.lat,
        lng:      lng ?? t.lng,
      });
    } else if (fcmOnlineTechnicians.has(technicianId)) {
      // The sweep took them out while heartbeats had stopped (a phone asleep).
      // Their app is back and still thinks it's online, so bring them back too.
      const entry = fcmOnlineTechnicians.get(technicianId);
      socket.technicianId   = technicianId;
      socket.technicianName = entry.name;
      onlineTechnicians.set(technicianId, {
        ...entry,
        socketId:    socket.id,
        lat:         lat ?? entry.lat,
        lng:         lng ?? entry.lng,
        sessionId:   null,
        isOnline:    true,
        isAvailable: !technicianActiveBookings.has(technicianId),
      });
      log('💓', 'TECH_BACK_ONLINE', '-', `id=${technicianId} — heartbeat resumed after the sweep`);
    }

    // If a grace timer is running (e.g. brief reconnect race), cancel it.
    const timer = graceTimers.get(technicianId);
    if (timer) {
      clearTimeout(timer);
      graceTimers.delete(technicianId);
      log('💓', 'HEARTBEAT_GRACE_CANCEL', '-', `tech id=${technicianId} — grace cleared`);
    }

    // A technician still on duty is online again, whatever the sweep last wrote.
    const onDuty = fcmOnlineTechnicians.has(technicianId) ? 'online' : null;
    dbRun(
      `UPDATE ip_technician_live_location
       SET last_ping_at = NOW(), online_status = COALESCE(?, online_status), updated_at = NOW()
       WHERE technician_id = ?`,
      [onDuty, technicianId]
    );
  });

  socket.on('technician_offline', (data = {}) => {
    _forceTechnicianOffline(data.technicianId);
  });

  socket.on('update_technician_location', (data = {}) => {
    const {
      technicianId, lat, lng,
      accuracy, speed, bearing, batteryLevel, networkType,
    } = data;
    if (!technicianId || lat == null || lng == null) return;

    const t = onlineTechnicians.get(technicianId);
    if (t) onlineTechnicians.set(technicianId, { ...t, lat, lng });

    dbRun(
      `UPDATE ip_technician_live_location
       SET latitude        = ?,
           longitude       = ?,
           accuracy_meters = ?,
           speed_kmph      = ?,
           bearing_degrees = ?,
           battery_level   = ?,
           network_type    = ?,
           last_ping_at    = NOW(),
           updated_at      = NOW()
       WHERE technician_id = ?`,
      [lat, lng, accuracy ?? null, speed ?? null, bearing ?? null,
       batteryLevel ?? null, networkType ?? null, technicianId]
    );
  });

  // ── Accept (technician OR driver) ───────────────────────────────────────────
  socket.on('booking_accepted', async (data = {}) => {
    const {
      bookingId, technicianId, technicianName,
      driverId,  driverName,  sessionId,
    } = data;

    dlog(bookingId, 'ACCEPT_RECV', `techId=${technicianId ?? 'none'} driverId=${driverId ?? 'none'} name=${technicianName ?? driverName ?? ''}`);

    if (!bookingId) { console.warn('booking_accepted: missing bookingId'); return; }

    if (acceptedBookings.has(bookingId)) {
      const who = driverName ?? technicianName ??
                  String(driverId ?? technicianId ?? '?');
      dlog(bookingId, 'DUPLICATE_BLOCKED', `actor=${who} -- already claimed`);
      log('🚫', 'DUPLICATE_BLOCKED', bookingId,
        `actor=${who} — booking already claimed by another`);
      // The technician who already HOLDS this job accepting again means a
      // repeated request reached them. Instead of ignoring it (which left a
      // search retrying and beeping at them): stop any search still running
      // for it, and close the repeated popup / notification on their phone
      // (booking_cancelled only dismisses the offer UI — their job stays).
      if (technicianId && !driverId) {
        try {
          const [[holder]] = await db.execute(
            `SELECT technician_id FROM ip_technician_collection
             WHERE booking_id = ? AND collection_status <> 'cancelled' LIMIT 1`,
            [bookingId]
          );
          if (holder && Number(holder.technician_id) === Number(technicianId)) {
            const running = dispatchQueues.get(bookingId);
            if (running && !running._claiming) {
              if (running.handle) clearTimeout(running.handle);
              dispatchQueues.delete(bookingId);
              _runEnd(bookingId, `accepted_again tech=${technicianId}`);
              dlog(bookingId, 'REPEAT_SEARCH_STOPPED', `holder ${who} accepted again -> search stopped`);
            }
            socket.emit('booking_cancelled', { bookingId });
            dbRun(
              `UPDATE ip_booking_requests
               SET request_status = 'accepted', updated_at = NOW()
               WHERE booking_id = ? AND technician_id = ? AND request_status = 'pending'`,
              [bookingId, technicianId]
            );
          }
        } catch (e) {
          console.error(`❌ [booking_accepted] repeat-accept check failed booking=${bookingId}: ${e.message}`);
        }
      }
      return;
    }
    acceptedBookings.add(bookingId);

    const actorId   = driverId   ?? technicianId;
    const actorName = driverName ?? technicianName ?? '';
    if (!actorId) {
      log('⚠️', 'ACCEPT_NO_ACTOR_ID', bookingId);
      acceptedBookings.delete(bookingId);
      return;
    }

    // A push notification can be tapped long after the offer ended. That must
    // not bring back a booking that was cancelled or taken in the meantime.
    try {
      const [[current]] = await db.execute(
        'SELECT status FROM ip_bookings WHERE booking_id = ? LIMIT 1',
        [bookingId]
      );
      if (current && !ACCEPTABLE_BOOKING_STATUSES.includes(current.status)) {
        acceptedBookings.delete(bookingId);
        dlog(bookingId, 'ACCEPT_REFUSED', `${actorName}(${actorId}) -- booking is ${current.status}`);
        socket.emit('booking_cancelled', { bookingId });
        return;
      }
    } catch (e) {
      console.error(`❌ [booking_accepted] status check failed booking=${bookingId}: ${e.message}`);
    }

    // Strict slot expiry (0 minutes): an offer still open on a phone when the
    // slot starts can no longer be accepted. The popup closes, the request is
    // expired, any search still running stops, and the booking stays pending
    // for the admin. A failed lookup never blocks the accept. Admin manual
    // assignment does not come through here, so it is not affected.
    if (technicianId && !driverId) {
      const slot = await _bookingSlotExpiry(bookingId);
      if (slot.expired) {
        acceptedBookings.delete(bookingId);
        dlog(bookingId, 'ACCEPT_REFUSED', `${actorName}(${actorId}) -- slot ${slot.date ?? '?'} ${slot.time ?? ''} already started`);
        socket.emit('booking_cancelled', { bookingId });
        dbRun(
          `UPDATE ip_booking_requests SET request_status = 'expired', updated_at = NOW()
           WHERE booking_id = ? AND technician_id = ? AND request_status = 'pending'`,
          [bookingId, technicianId]
        );
        const running = dispatchQueues.get(bookingId);
        if (running && !running._claiming) {
          _notifyPatient(io, bookingId, 'booking_timeout', { bookingId, reason: 'slot_passed' });
          _stopDispatch(io, bookingId, { outcome: 'slot_passed' });
        }
        _logSlotPassed(bookingId, slot, 'accept refused');
        return;
      }
    }

    // Self-booking rule (see _dispatchAttempt): refuse a technician accepting
    // a booking made on their own customer account, e.g. from an old push.
    if (technicianId && !driverId && await _isOwnBooking(technicianId, bookingId)) {
      acceptedBookings.delete(bookingId);
      dlog(bookingId, 'ACCEPT_REFUSED', `${actorName}(${actorId}) -- own booking (same customer account)`);
      socket.emit('booking_cancelled', { bookingId });
      return;
    }

    // Deactivated after the offer reached their phone (technician_active != 1):
    // refuse the accept, close the offer on their phone, and move the search
    // straight on to the next technician instead of retrying this one.
    if (technicianId && !driverId && await _isInactiveTechnician(technicianId)) {
      acceptedBookings.delete(bookingId);
      dlog(bookingId, 'ACCEPT_REFUSED', `${actorName}(${actorId}) -- technician inactive (technician_active != 1)`);
      socket.emit('booking_cancelled', { bookingId });
      const running = dispatchQueues.get(bookingId);
      if (running && !running._claiming) {
        (running.inactiveTechs ?? (running.inactiveTechs = new Map())).set(technicianId, true);
        running.triedIds.add(technicianId);
        if (Number(running.queue[running.techIdx]?.id) === Number(technicianId)) {
          if (running.handle) { clearTimeout(running.handle); running.handle = null; }
          running.techIdx++;
          running.attemptNum = 1;
          dispatchAttempt(io, bookingId);
        }
      }
      return;
    }

    // Another technician already holds it (assigned by admin, or accepted
    // before a restart): refuse instead of overwriting their job, close the
    // offer on this phone, and stop any search still running for it. The
    // holder accepting again goes through as before.
    if (technicianId && !driverId) {
      const holder = await _bookingHolder(bookingId);
      if (holder && holder.technicianId !== Number(technicianId)) {
        acceptedBookings.delete(bookingId);
        dlog(bookingId, 'ACCEPT_REFUSED', `${actorName}(${actorId}) -- held by tech ${holder.technicianId}`);
        socket.emit('booking_cancelled', { bookingId });
        const running = dispatchQueues.get(bookingId);
        if (running && !running._claiming) {
          if (running.handle) clearTimeout(running.handle);
          dispatchQueues.delete(bookingId);
          _runEnd(bookingId, `stopped_held tech=${holder.technicianId}`);
          dlog(bookingId, 'SEARCH_STOPPED', `held by tech ${holder.technicianId}`);
        }
        dbRun(
          `UPDATE ip_booking_requests SET request_status = 'expired', updated_at = NOW()
           WHERE booking_id = ? AND technician_id = ? AND request_status = 'pending'`,
          [bookingId, technicianId]
        );
        return;
      }
    }

    const dispatch        = dispatchQueues.get(bookingId);
    const queuedActors    = dispatch?.queue          ?? [];
    if (dispatch?.handle) clearTimeout(dispatch.handle);
    const bookingType     = dispatch?.bookingType    ?? 'lab';
    const slotInfo        = dispatch?.slotInfo       ?? null;
    const bookingDate     = dispatch?.bookingDate    ?? null;
    const appointmentTime = dispatch?.appointmentTime ?? null;
    const dispatchSlotId  = dispatch?.slotId         ?? null; // needed by Phase 1 slot recording
    dispatchQueues.delete(bookingId);
    _runEnd(bookingId, `accepted tech=${actorId}`, { force: true });

    const actorMap   = bookingType === 'transport' ? onlineDrivers : onlineTechnicians;
    const actorEntry = actorMap.get(actorId);
    if (actorEntry) {
      actorMap.set(actorId, { ...actorEntry, isAvailable: false });
    }

    if (bookingType === 'transport') {
      driverActiveBookings.set(actorId, bookingId);
    } else {
      technicianActiveBookings.set(actorId, bookingId);
    }

    logBlock('✅', `Booking Assigned  booking=${bookingId}`, [
      `Technician : ${actorName} (ID: ${actorId})`,
      `Type       : ${bookingType}`,
      `Dispatch   : Stopped`,
      `Queue      : Cleared`,
    ]);

    if (bookingType !== 'transport') {
      dbRun(
        `UPDATE ip_booking_requests
         SET request_status = 'accepted',
             responded_at   = NOW(),
             updated_at     = NOW()
         WHERE booking_id = ? AND technician_id = ? AND request_status = 'pending'`,
        [bookingId, actorId]
      );

      const bd = dispatch?.bookingData ?? {};
      db.execute(
        `INSERT INTO ip_technician_collection
           (booking_id, technician_id, technician_name, collection_status, collection_date,
            collection_address, collection_latitude, collection_longitude,
            patient_id, slot_id, assigned_at, created_at, updated_at)
         VALUES (?, ?, ?, 'assigned', CURDATE(), ?, ?, ?, ?, ?, NOW(), NOW(), NOW())
         ON DUPLICATE KEY UPDATE
           technician_id     = VALUES(technician_id),
           technician_name   = VALUES(technician_name),
           collection_status = 'assigned',
           assigned_at       = NOW(),
           updated_at        = NOW()`,
        [bookingId, actorId, actorName || null,
         bd.patientAddress ?? null, bd.patientLat ?? null, bd.patientLng ?? null,
         bd.patientId ? Number(bd.patientId) : null,
         bd.slotId   ? Number(bd.slotId)   : null]
      ).then(([r]) => {
        log('💾', 'TCB_CREATED', bookingId,
          `tech=${actorName} rows=${r.affectedRows}`);
        // Assignment history: 'accept', by the technician (their login user).
        assignHistory.logAssigned([bookingId], {
          technicianId: actorId, technicianName: actorName, source: assignHistory.SOURCES.ACCEPT,
        });
        // Mirror the technician-side status into ip_patient_bookings for
        // this booking (see plan: technician collection_status sync).
        dbRun(
          `UPDATE ip_patient_bookings SET collection_status = 'assigned' WHERE booking_id = ?`,
          [bookingId]
        );
        // Cascade assignment to sibling bookings in the same visit group
        ;(async () => {
          try {
            const [[parentRow]] = await db.execute(
              'SELECT visit_group_id FROM ip_bookings WHERE booking_id = ? LIMIT 1',
              [bookingId]
            );
            if (!parentRow?.visit_group_id) return;
            const vgId = parentRow.visit_group_id;
            await db.execute(
              `INSERT INTO ip_technician_collection
                 (booking_id, technician_id, technician_name, collection_status, collection_date,
                  collection_address, collection_latitude, collection_longitude,
                  patient_id, slot_id, assigned_at, created_at, updated_at)
               SELECT b.booking_id, ?, ?, 'assigned', CURDATE(), ?, ?, ?, pb.patient_id, ?, NOW(), NOW(), NOW()
               FROM ip_bookings b
               LEFT JOIN ip_patient_bookings pb ON pb.booking_id = b.booking_id
               WHERE b.visit_group_id = ? AND b.booking_id != ?
                 AND b.deleted_at IS NULL AND b.status != 'cancelled'
                 -- a member another technician holds stays theirs
                 AND NOT EXISTS (SELECT 1 FROM ip_technician_collection held
                                 WHERE held.booking_id = b.booking_id
                                   AND held.technician_id <> ?
                                   AND held.collection_status <> 'cancelled')
               ON DUPLICATE KEY UPDATE
                 technician_id     = VALUES(technician_id),
                 technician_name   = VALUES(technician_name),
                 collection_status = 'assigned',
                 assigned_at       = NOW(),
                 updated_at        = NOW()`,
              [actorId, actorName || null,
               bd.patientAddress ?? null, bd.patientLat ?? null, bd.patientLng ?? null,
               bd.slotId ? Number(bd.slotId) : null,
               vgId, bookingId, actorId]
            );
            // Same branch as the main booking (set below): the branch whose
            // technician accepted. COALESCE keeps the existing branch when the
            // dispatch state is gone (late accept).
            dbRun(
              `UPDATE ip_bookings
               SET status = 'assigned', technician_id = ?, technician_name = ?,
                   branch_id = COALESCE(?, branch_id), updated_at = NOW()
               WHERE visit_group_id = ? AND booking_id != ?
                 AND deleted_at IS NULL AND status != 'cancelled'`,
              [actorId, actorName || null, bd.branchId ?? null, vgId, bookingId]
            );
            dbRun(
              `UPDATE ip_patient_bookings pb
               JOIN ip_bookings b ON b.booking_id = pb.booking_id
               SET pb.collection_status = 'assigned'
               WHERE b.visit_group_id = ? AND b.booking_id != ?
                 AND b.deleted_at IS NULL AND b.status != 'cancelled'`,
              [vgId, bookingId]
            );
            log('💾', 'TCB_SIBLING_CASCADE', bookingId,
              `visit_group=${vgId} tech=${actorName}`);
            // History for the other members this technician now holds.
            const [held] = await db.execute(
              `SELECT tc.booking_id FROM ip_technician_collection tc
               JOIN ip_bookings b ON b.booking_id = tc.booking_id
               WHERE b.visit_group_id = ? AND tc.booking_id != ? AND tc.technician_id = ?
                 AND tc.collection_status <> 'cancelled'`,
              [vgId, bookingId, actorId]
            );
            assignHistory.logAssigned((held ?? []).map((h) => h.booking_id), {
              technicianId: actorId, technicianName: actorName, source: assignHistory.SOURCES.ACCEPT,
            });
          } catch (e) {
            console.error(`❌ [TCB SIBLING CASCADE FAILED] booking=${bookingId}: ${e.message}`);
          }
        })();
      }).catch(e => {
        console.error(
          `❌ [TCB INSERT FAILED] booking=${bookingId} tech=${actorId}: ${e.message}`
        );
      });

      // branch_id is written here (not left as whatever it was at booking
      // creation) because cross-branch dispatch fallback may have switched
      // bd.branchId to a different branch than the one originally requested,
      // if the original branch's technicians were all exhausted first — this
      // makes the final DB record reflect the branch whose technician
      // actually accepted, not the one the patient was first shown.
      // COALESCE guards against bd.branchId ever being null/undefined here
      // (e.g. dispatch state missing at accept time) silently wiping out an
      // already-correct branch_id — same safety pattern already used
      // elsewhere in this codebase (authController.js's ip_technicians
      // refresh) for exactly this "don't let a missing value blank out
      // existing data" reason.
      dbRun(
        `UPDATE ip_bookings
         SET status = 'assigned', technician_id = ?, technician_name = ?,
             branch_id = COALESCE(?, branch_id), updated_at = NOW()
         WHERE booking_id = ?`,
        [actorId, actorName || null, bd.branchId ?? null, bookingId]
      );

      // The branch being offered when this technician accepted, and its
      // customer → branch distance against the original branch — saved for
      // the booking and its whole visit. Background, never blocks the accept.
      dispatchDistance.recordServingBranch(bookingId, {
        servedBranchId:     bd.branchId ?? null,
        servedDistanceKm:   bd.branchDistanceKm ?? null,
        originalBranchId:   bd.originalBranchId ?? null,
        originalDistanceKm: bd.originalDistanceKm ?? null,
      }).then(async (r) => {
        dlog(bookingId, 'SERVED_DISTANCE', r.skipped
          ? `not saved — ${r.skipped}`
          : `tech=${actorName}(${actorId}) served branch=${r.servedBranchId ?? '-'} ${_fmtKm(r.servedDistanceKm)}` +
            ` | original branch=${r.originalBranchId ?? '-'} ${_fmtKm(r.originalDistanceKm)}` +
            ` | difference ${dispatchDistance.formatDifference(r.differenceKm)} | extra ${_fmtKm(r.extraKm)}`);
        // Service charge from this branch's distance, up and down; added to
        // the bill when the technician arrives (services/serviceCharge.js).
        const servedKm = r.servedDistanceKm ?? bd.branchDistanceKm
          ?? await dispatchDistance.customerToBranchKm(bd.branchId, bd.patientLat, bd.patientLng);
        _logServiceCharge(bookingId, await serviceCharge.calculateOnAccept(bookingId, { servedDistanceKm: servedKm }));
      }).catch(e => dlog(bookingId, 'SERVICE_CHARGE_ERR', e.message));

      // online_status is intentionally left untouched here — it reflects
      // connectivity, not job state. task_status (and booking_id, used by
      // dispatch's in-memory isAvailable flag set just above) already fully
      // capture "this technician is busy on a job"; online_status must stay
      // 'online' through the whole job so admin views (getStats/getLive/getAll)
      // and branch.log's technician summary keep showing this technician as
      // online while they work, instead of them vanishing from the live map.
      dbRun(
        `UPDATE ip_technician_live_location
         SET booking_id    = ?,
             task_status   = 'assigned',
             updated_at    = NOW()
         WHERE technician_id = ?`,
        [bookingId, actorId]
      );

      const tech = onlineTechnicians.get(actorId);
      if (tech?.sessionId) {
        dbRun(
          `UPDATE ip_technician_sessions
           SET total_bookings_assigned = total_bookings_assigned + 1,
               updated_at              = NOW()
           WHERE session_id = ?`,
          [tech.sessionId]
        );
      }

      // If this acceptance came from a slot-based FCM dispatch, increment the
      // slot's booked_count (normally done in the auto-confirm path).
      // Only the booked slot, and not when creating the booking already
      // counted it on this technician's row.
      if (slotInfo && slotInfo.techId === actorId && dispatchSlotId && !appointmentTime) {
        dbRun(
          `UPDATE ip_technician_slots
           SET booked_count = booked_count + 1
           WHERE technician_id = ? AND slot_date = ? AND slot_id = ?
             AND tech_slot_id != COALESCE((
               SELECT ias.technician_slot_id
               FROM ip_bookings b
               JOIN ip_available_slots ias ON ias.available_slot_id = b.available_slot_id
               WHERE b.booking_id = ?), 0)`,
          [slotInfo.techId, slotInfo.collectionDate, dispatchSlotId, bookingId]
        );
      }

      // Mark the exact appointment time as taken so no other booking can claim it.
      if (appointmentTime && bookingDate) {
        _keepTimeWithAcceptor(bookingId, actorId, bookingDate, appointmentTime);
      }

      // Record a committed window in technicianActiveSlots for ANY slot-based
      // acceptance — not just ones with an exact appointmentTime. A booking with
      // only a broad slotId (no specific time chosen) still has a real duration
      // configured per technician/slot/date in ip_technician_slots; using
      // acceptance time as the window start means every accepted slot booking
      // produces a real interval, so the per-slot eligibility check always has
      // data to work with (no more "no window recorded" gap for these bookings).
      if (bookingDate && dispatchSlotId) {
        ;(async () => {
          try {
            const [[slotDef]] = await db.execute(
              `SELECT duration_minutes FROM ip_technician_slots
               WHERE technician_id = ? AND slot_id = ? AND slot_date = ? LIMIT 1`,
              [actorId, dispatchSlotId, bookingDate]
            );
            if (!slotDef?.duration_minutes) {
              dlog(bookingId, 'SLOT_RECORD', `tech=${actorId} slot=${dispatchSlotId} date=${bookingDate} -- no duration_minutes, skipped`);
              return;
            }

            let startMinutes;
            if (appointmentTime) {
              const [startH, startM] = appointmentTime.split(':').map(Number);
              startMinutes = startH * 60 + startM;
            } else {
              // No specific time chosen (broad-slot booking) — use acceptance
              // time (IST) as the window start; we don't know which exact
              // interval inside the bucket the tech will actually work.
              const istNow = new Date(Date.now() + (5 * 60 + 30) * 60 * 1000);
              startMinutes = istNow.getUTCHours() * 60 + istNow.getUTCMinutes();
            }
            const endMinutes = startMinutes + Number(slotDef.duration_minutes) + APPOINTMENT_BUFFER_MINUTES;

            if (!technicianActiveSlots.has(actorId)) {
              technicianActiveSlots.set(actorId, new Map());
            }
            technicianActiveSlots.get(actorId).set(bookingId, {
              slotDate:     bookingDate,
              startMinutes,
              endMinutes,
              slotId:       dispatchSlotId,
            });

            log('🗓️', 'APPT_SLOT_RECORDED', bookingId,
              `tech=${actorId} window=${String(Math.floor(startMinutes / 60)).padStart(2, '0')}:${String(startMinutes % 60).padStart(2, '0')}–` +
              `${String(Math.floor(endMinutes / 60)).padStart(2, '0')}:${String(endMinutes % 60).padStart(2, '0')} ` +
              `(+${APPOINTMENT_BUFFER_MINUTES}min buffer)${appointmentTime ? '' : ' [acceptance-time start, no explicit appointmentTime]'} stored`);
          } catch (e) {
            console.error(`❌ [SLOT_RECORD] booking=${bookingId}: ${e.message}`);
          }
        })();
      }
    }

    _notifyPatient(io, bookingId, 'booking_accepted', {
      bookingId,
      technicianId: actorId, technicianName: actorName,
      driverId:     actorId, driverName:     actorName,
      trackingId:   String(bookingId),
    });

    dlog(bookingId, 'ACCEPTED', `${actorName}(${actorId}) -- dispatch stopped, patient notified`);
    log('👤', 'PATIENT_NOTIFIED', bookingId, 'booking_accepted sent');

    sendToBookingOwner(
      bookingId,
      'Phlebotomist Assigned 🧑‍⚕️',
      `${actorName} has been assigned to your booking. They will be on their way soon.`,
      { type: 'technician_assigned', booking_id: String(bookingId) }
    );

    queuedActors.forEach(qa => {
      if (qa.id === actorId) return;
      const entry = actorMap.get(qa.id);
      if (entry?.socketId) {
        io.to(entry.socketId).emit('booking_cancelled', { bookingId });
        dlog(bookingId, 'CANCEL_SENT', `-> ${qa.name}(${qa.id}) (not the acceptor)`);
      }
    });
  });

  // ── Technician rejects (active decline) ─────────────────────────────────────
  socket.on('booking_rejected', (data = {}) => {
    const { bookingId, technicianId } = data;
    dlog(bookingId, 'REJECT_RECV', `techId=${technicianId} -> moving to next`);
    if (!bookingId || !technicianId) return;
    _declineOffer(io, bookingId, technicianId).catch((e) =>
      console.error(`❌ [booking_rejected] booking=${bookingId}: ${e.message}`));
  });

  // ── Journey milestones (lab) ─────────────────────────────────────────────────

  socket.on('technician_en_route', (data = {}) => {
    const { bookingId, technicianId } = data;
    if (!bookingId || !technicianId) return;
    log('🚴', 'TECH_EN_ROUTE', bookingId, `tech_id=${technicianId}`);
    dbRun(
      `UPDATE ip_technician_collection
       SET collection_status = 'en_route', en_route_at = NOW(), updated_at = NOW()
       WHERE booking_id = ?`,
      [bookingId]
    );
    dbRun(
      `UPDATE ip_patient_bookings SET collection_status = 'en_route' WHERE booking_id = ?`,
      [bookingId]
    );
    _cascadeTcStatus(bookingId, 'en_route', 'en_route_at');
    _setVisitBookingStatus(bookingId, 'en_route');
    dbRun(
      `UPDATE ip_technician_live_location
       SET task_status = 'en_route', updated_at = NOW()
       WHERE technician_id = ?`,
      [technicianId]
    );
    _notifyPatient(io, bookingId, 'technician_en_route', { bookingId });
    sendToBookingOwner(
      bookingId,
      'Phlebotomist On the Way 🚴',
      'Your phlebotomist is on the way to your location.',
      { type: 'technician_en_route', booking_id: String(bookingId) }
    );
  });

  socket.on('technician_arrived', (data = {}) => {
    const { bookingId, technicianId } = data;
    if (!bookingId || !technicianId) return;
    log('📍', 'TECH_ARRIVED', bookingId, `tech_id=${technicianId}`);
    dbRun(
      `UPDATE ip_technician_collection
       SET collection_status = 'arrived', arrived_at = NOW(), updated_at = NOW()
       WHERE booking_id = ?`,
      [bookingId]
    );
    dbRun(
      `UPDATE ip_patient_bookings SET collection_status = 'arrived' WHERE booking_id = ?`,
      [bookingId]
    );
    _cascadeTcStatus(bookingId, 'arrived', 'arrived_at');
    _setVisitBookingStatus(bookingId, 'arrived');
    dbRun(
      `UPDATE ip_technician_live_location
       SET task_status = 'arrived', updated_at = NOW()
       WHERE technician_id = ?`,
      [technicianId]
    );
    _notifyPatient(io, bookingId, 'technician_arrived', { bookingId });
    // The service charge worked out at accept now goes into the bill.
    serviceCharge.applyOnArrival(bookingId).then(r => _logServiceCharge(bookingId, r));
    sendToBookingOwner(
      bookingId,
      'Phlebotomist Arrived 📍',
      'Your phlebotomist has arrived at your location.',
      { type: 'technician_arrived', booking_id: String(bookingId) }
    );
  });

  socket.on('collection_completed', (data = {}) => {
    const { bookingId, technicianId } = data;
    if (!bookingId || !technicianId) return;

    log('🏁', 'BOOKING_COMPLETED', bookingId, `tech_id=${technicianId}`);

    _freeTechnician(technicianId, bookingId);

    dbRun(
      `UPDATE ip_technician_collection
       SET collection_status = 'all_collected', collected_at = NOW(), updated_at = NOW()
       WHERE booking_id = ?`,
      [bookingId]
    );
    dbRun(
      `UPDATE ip_patient_bookings SET collection_status = 'all_collected' WHERE booking_id = ?`,
      [bookingId]
    );
    _cascadeTcStatus(bookingId, 'all_collected', 'collected_at');
    dbRun(
      `UPDATE ip_bookings
       SET status = 'collected', updated_at = NOW()
       WHERE booking_id = ?`,
      [bookingId]
    );

    const tech = onlineTechnicians.get(technicianId);
    if (tech?.sessionId) {
      dbRun(
        `UPDATE ip_technician_sessions
         SET total_bookings_completed = total_bookings_completed + 1,
             updated_at               = NOW()
         WHERE session_id = ?`,
        [tech.sessionId]
      );
    }

    _notifyPatient(io, bookingId, 'collection_completed', { bookingId });
    bookingRooms.delete(bookingId);
    lastTechLocation.delete(String(bookingId));
  });

  // ── New 7-step technician flow ───────────────────────────────────────────────

  socket.on('collection_started', (data = {}) => {
    clog(`[collection_started] RAW event received | data=${JSON.stringify(data)}`);
    const { bookingId, technicianId } = data;
    clog(`[collection_started] parsed bookingId=${bookingId} (type=${typeof bookingId})  technicianId=${technicianId} (type=${typeof technicianId})`);
    if (!bookingId || !technicianId) {
      clog(`[collection_started] GUARD FAILED — dropped. bookingId falsy=${!bookingId}  technicianId falsy=${!technicianId}`);
      return;
    }
    log('🧪', 'COLLECTION_STARTED', bookingId, `tech_id=${technicianId}`);
    clog(`[collection_started] running UPDATE for booking_id=${bookingId}`);
    db.execute(
      `UPDATE ip_technician_collection
       SET collection_status = 'collection_started', collection_started_at = NOW(), updated_at = NOW()
       WHERE booking_id = ?`,
      [bookingId]
    )
    .then(([result]) => {
      clog(`[collection_started] DB OK — affectedRows=${result.affectedRows}  changedRows=${result.changedRows}  booking_id=${bookingId}`);
      if (result.affectedRows === 0) {
        clog(`[collection_started] WARNING: 0 rows affected — no row with booking_id=${bookingId} in ip_technician_collection`);
      }
    })
    .catch(e => {
      clog(`[collection_started] DB ERROR — booking_id=${bookingId}  error="${e.message}"  code=${e.code}`);
    });
    dbRun(
      `UPDATE ip_patient_bookings SET collection_status = 'collection_started' WHERE booking_id = ?`,
      [bookingId]
    );
    _cascadeTcStatus(bookingId, 'collection_started', 'collection_started_at');
    _setVisitBookingStatus(bookingId, 'collection_started');
    _notifyPatient(io, bookingId, 'collection_started', { bookingId });
  });

  // Sample Collected. A current app sends checklist: true and waits for
  // 'sample_collected_ack': every test on the visit must be collected or left
  // pending with a reason first (see _uncheckedVisitItems), and every test/
  // package prescription verified (see _unverifiedVisitPrescriptions), else
  // the step is refused with what is still open. Older builds send no checklist and
  // don't wait — they are handled as before so they keep working.
  socket.on('sample_collected', async (data = {}) => {
    clog(`[sample_collected] RAW event received | data=${JSON.stringify(data)}`);
    const { bookingId, technicianId, checklist = false } = data;
    const ack = (payload) => socket.emit('sample_collected_ack', { bookingId: bookingId ?? null, ...payload });
    clog(`[sample_collected] parsed bookingId=${bookingId}  technicianId=${technicianId}  checklist=${checklist}`);
    if (!bookingId || !technicianId) {
      clog(`[sample_collected] GUARD FAILED — dropped. bookingId falsy=${!bookingId}  technicianId falsy=${!technicianId}`);
      ack({ success: false, message: !bookingId ? 'Missing booking — please retry.' : 'Session expired — please log in again.' });
      return;
    }

    if (checklist) {
      try {
        const open = await _uncheckedVisitItems(bookingId);
        if (open.length > 0) {
          const names = open.map((r) => r.name).join(', ');
          clog(`[sample_collected] REFUSED — ${open.length} test(s) neither collected nor given a reason: ${names}`);
          ack({
            success: false,
            code: 'ITEMS_UNCHECKED',
            message: `Mark each test as collected, or give a reason it wasn't: ${names}`,
            items: open.map((r) => ({ bookingItemId: Number(r.booking_item_id), bookingId: Number(r.booking_id), name: r.name })),
          });
          return;
        }
        const unverified = await _unverifiedVisitPrescriptions(bookingId);
        if (unverified.length > 0) {
          const names = [...new Set(unverified.map((r) => r.patient_name))].join(', ');
          clog(`[sample_collected] REFUSED — ${unverified.length} prescription(s) not verified for: ${names}`);
          ack({
            success: false,
            code: 'PRESCRIPTION_UNVERIFIED',
            message: `Verify the prescription first: ${names}`,
            docs: unverified.map((r) => ({ docId: Number(r.doc_id), bookingId: Number(r.booking_id), patientId: Number(r.patient_id), patientName: r.patient_name })),
          });
          return;
        }
      } catch (e) {
        clog(`[sample_collected] checklist check FAILED — ${e.message}`);
        ack({ success: false, message: 'Couldn\'t check the tests — please retry.' });
        return;
      }
    }

    log('🧫', 'SAMPLE_COLLECTED', bookingId, `tech_id=${technicianId}`);
    clog(`[sample_collected] running UPDATE for booking_id=${bookingId}`);
    try {
      const [result] = await db.execute(
        `UPDATE ip_technician_collection
         SET collection_status = 'sample_collected', collected_at = NOW(), updated_at = NOW()
         WHERE booking_id = ?`,
        [bookingId]
      );
      clog(`[sample_collected] DB OK — affectedRows=${result.affectedRows}  changedRows=${result.changedRows}  booking_id=${bookingId}`);
      if (result.affectedRows === 0) {
        clog(`[sample_collected] WARNING: 0 rows affected — no row with booking_id=${bookingId}`);
      }
    } catch (e) {
      clog(`[sample_collected] DB ERROR — booking_id=${bookingId}  error="${e.message}"  code=${e.code}`);
      // A waiting app is told and can retry; an older one carries on as before.
      if (checklist) {
        ack({ success: false, message: 'We couldn\'t record Sample Collected. Please try again.' });
        return;
      }
    }

    dbRun(
      `UPDATE ip_patient_bookings SET collection_status = 'sample_collected' WHERE booking_id = ?`,
      [bookingId]
    );

    // ip_bookings.status = 'sample_collected' for the booking and its family
    // visit (was 'collected' before; old rows keep 'collected' and every
    // reader accepts both).
    _setVisitBookingStatus(bookingId, 'sample_collected');

    _cascadeTcStatus(bookingId, 'sample_collected', 'collected_at');
    _notifyPatient(io, bookingId, 'sample_collected', { bookingId });
    ack({ success: true });
  });

  // Final technician step — stores completed_at timestamp, frees the technician
  socket.on('handed_to_lab', async (data = {}) => {
    clog(`[handed_to_lab] RAW event received | data=${JSON.stringify(data)}`);
    const { bookingId, technicianId, receivedByName = null, handoverBranchId = null } = data;
    clog(`[handed_to_lab] parsed bookingId=${bookingId}  technicianId=${technicianId}` +
         `  receivedByName=${receivedByName ?? '—'}  handoverBranchId=${handoverBranchId ?? '—'}`);

    // Acknowledgement — previously this handler was fire-and-forget from the
    // client's perspective (plain socket.emit with no reply), so a dropped
    // guard, a disconnected socket, or a DB error all looked identical to
    // "succeeded" on the technician's screen: the UI flipped to "Handed to
    // Lab" locally regardless of whether anything was actually persisted.
    // Every exit path below now replies with 'handed_to_lab_ack' so the
    // client only shows success once the primary DB write is confirmed.
    if (!bookingId || !technicianId) {
      clog(`[handed_to_lab] GUARD FAILED — dropped. bookingId falsy=${!bookingId}  technicianId falsy=${!technicianId}`);
      socket.emit('handed_to_lab_ack', {
        bookingId: bookingId ?? null,
        success: false,
        message: !bookingId ? 'Missing booking — please retry.' : 'Session expired — please log in again.',
      });
      return;
    }
    log('🏥', 'HANDED_TO_LAB', bookingId, `tech_id=${technicianId}`);

    // Primary status write — awaited (not the fire-and-forget dbRun used
    // elsewhere in this handler) specifically so its real success/failure
    // can be acknowledged back to the submitting technician before anything
    // else runs. Technician submission only ever reaches
    // 'handed_to_lab_pending' — only an admin verifying the submitted
    // handover details (via updateAdminStatus, action 'submitted_to_lab')
    // advances this to the final 'handed_to_lab'.
    let primaryResult;
    try {
      [primaryResult] = await db.execute(
        `UPDATE ip_technician_collection
         SET collection_status = 'handed_to_lab_pending', completed_at = NOW(), updated_at = NOW()
         WHERE booking_id = ?`,
        [bookingId]
      );
    } catch (e) {
      console.error(`❌ [handed_to_lab] primary status UPDATE failed: ${e.message}`);
      clog(`[handed_to_lab] primary status UPDATE ERROR — booking_id=${bookingId} error="${e.message}"`);
      socket.emit('handed_to_lab_ack', { bookingId, success: false, message: 'Server error — please retry.' });
      return;
    }

    if (primaryResult.affectedRows === 0) {
      clog(`[handed_to_lab] WARNING — 0 rows affected, no ip_technician_collection row for booking_id=${bookingId}`);
      socket.emit('handed_to_lab_ack', { bookingId, success: false, message: 'Booking not found — please retry.' });
      return;
    }

    // Primary write confirmed — acknowledge success now. Everything below
    // (secondary tables, sibling cascade, notifications, cleanup) proceeds
    // exactly as before; none of it blocks the technician's confirmation.
    socket.emit('handed_to_lab_ack', { bookingId, success: true, status: 'handed_to_lab_pending' });

    _freeTechnician(technicianId, bookingId);

    // ip_bookings.status now mirrors the pending/verified distinction too —
    // the admin dropdown (external panel) reads this column directly and
    // needs it to be granular enough to show "Handed to Lab - Pending"
    // rather than staying at 'collected'. Only an admin verifying via
    // updateAdminStatus (action 'submitted_to_lab') advances this further
    // to 'handed_to_lab'.
    dbRun(
      `UPDATE ip_bookings
       SET status = 'handed_to_lab_pending', updated_at = NOW()
       WHERE booking_id = ?`,
      [bookingId]
    );
    dbRun(
      `UPDATE ip_patient_bookings SET collection_status = 'handed_to_lab_pending' WHERE booking_id = ?`,
      [bookingId]
    );

    // Handover tracking + sibling cascade in one pass — fetches the
    // booking's own branch_id (used as the handover branch unless the
    // client explicitly overrides it) and visit_group_id together, since
    // both are needed here and neither was fetched above.
    // submitted_to_branch_id/submitted_at are pre-existing columns on this
    // table (never previously wired to any code) that already mean exactly
    // "which branch this was submitted to, and when" — reused here instead
    // of adding new columns. No separate handover-status column needed
    // either: collection_status='handed_to_lab' (set above) already is
    // that signal.
    ;(async () => {
      try {
        const [[parentRow]] = await db.execute(
          'SELECT branch_id, visit_group_id FROM ip_bookings WHERE booking_id = ? LIMIT 1',
          [bookingId]
        );
        const resolvedBranchId = handoverBranchId ?? parentRow?.branch_id ?? null;

        dbRun(
          `UPDATE ip_technician_collection
           SET submitted_to_branch_id = ?, submitted_at = NOW(), received_by_name = ?
           WHERE booking_id = ?`,
          [resolvedBranchId, receivedByName, bookingId]
        );

        if (parentRow?.visit_group_id) {
          const vgId = parentRow.visit_group_id;
          dbRun(
            `UPDATE ip_technician_collection tc
             JOIN ip_bookings b ON b.booking_id = tc.booking_id
             SET tc.collection_status = 'handed_to_lab_pending', tc.completed_at = NOW(), tc.updated_at = NOW(),
                 tc.submitted_to_branch_id = ?, tc.submitted_at = NOW(), tc.received_by_name = ?
             WHERE b.visit_group_id = ? AND b.booking_id != ?`,
            [resolvedBranchId, receivedByName, vgId, bookingId]
          );
          dbRun(
            `UPDATE ip_bookings
             SET status = 'handed_to_lab_pending', updated_at = NOW()
             WHERE visit_group_id = ? AND booking_id != ?`,
            [vgId, bookingId]
          );
          dbRun(
            `UPDATE ip_patient_bookings pb
             JOIN ip_bookings b ON b.booking_id = pb.booking_id
             SET pb.collection_status = 'handed_to_lab_pending'
             WHERE b.visit_group_id = ? AND b.booking_id != ? AND b.deleted_at IS NULL`,
            [vgId, bookingId]
          );
          clog(`[handed_to_lab] sibling cascade — visit_group=${vgId} booking=${bookingId}`);
        }

        // ASMX visit sync (TechnicianVisitCompleted) — sent here, at Handed
        // to Lab, with the handover branch + received-by name (moved from
        // OTP verification). Never affects the handover itself.
        await _syncVisitAtHandover(bookingId, technicianId, resolvedBranchId, receivedByName, parentRow?.visit_group_id ?? null);
      } catch (e) {
        console.error(`[handed_to_lab] sibling cascade / handover-tracking error: ${e.message}`);
      }
    })();

    const tech = onlineTechnicians.get(technicianId);
    if (tech?.sessionId) {
      dbRun(
        `UPDATE ip_technician_sessions
         SET total_bookings_completed = total_bookings_completed + 1,
             updated_at               = NOW()
         WHERE session_id = ?`,
        [tech.sessionId]
      );
    }

    _notifyPatient(io, bookingId, 'handed_to_lab', { bookingId });
    sendToBookingOwner(
      bookingId,
      'Sample Reached Lab 🧪',
      'Your sample has been received at the lab.',
      { type: 'sample_received_at_lab', booking_id: String(bookingId) }
    );
    bookingRooms.delete(bookingId);
    lastTechLocation.delete(String(bookingId));
  });

  // ── Lab pipeline stages ──────────────────────────────────────────────────────

  socket.on('sample_received_at_lab', (data = {}) => {
    const { bookingId } = data;
    if (!bookingId) return;
    dbRun(
      `UPDATE ip_technician_collection
       SET collection_status = 'sample_received', sample_received_at = NOW(), updated_at = NOW()
       WHERE booking_id = ?`,
      [bookingId]
    );
    _notifyPatient(io, bookingId, 'sample_received_at_lab', { bookingId });
    log('🧪', 'SAMPLE_RECEIVED', bookingId);
  });

  socket.on('test_in_progress', (data = {}) => {
    const { bookingId } = data;
    if (!bookingId) return;
    dbRun(
      `UPDATE ip_technician_collection
       SET collection_status = 'test_in_progress', test_in_progress_at = NOW(), updated_at = NOW()
       WHERE booking_id = ?`,
      [bookingId]
    );
    _notifyPatient(io, bookingId, 'test_in_progress', { bookingId });
    log('⚗️', 'TEST_IN_PROGRESS', bookingId);
  });

  socket.on('report_ready', (data = {}) => {
    const { bookingId, reportUrl, reportId } = data;
    if (!bookingId) return;
    dbRun(
      `UPDATE ip_technician_collection
       SET collection_status = 'report_ready', report_ready_at = NOW(), updated_at = NOW()
       WHERE booking_id = ?`,
      [bookingId]
    );
    _notifyPatient(io, bookingId, 'report_ready', {
      bookingId,
      reportUrl: reportUrl ?? null,
      reportId:  reportId  ?? null,
    });
    log('📄', 'REPORT_READY', bookingId);
  });

  // ════════════════════════════════════════════════════════════════════════════
  //  TRANSPORT — Driver events
  // ════════════════════════════════════════════════════════════════════════════

  socket.on('driver_online', (data = {}) => {
    const { driverId, driverName, lat, lng } = data;
    if (!driverId) { console.warn('driver_online: missing driverId'); return; }

    socket.driverId   = driverId;
    socket.driverName = driverName;

    onlineDrivers.set(driverId, {
      socketId:    socket.id,
      lat:         lat  ?? null,
      lng:         lng  ?? null,
      name:        driverName,
      isOnline:    true,
      isAvailable: true,
    });

    logBlock('🚗', `Driver Online`, [
      `Driver : ${driverName} (ID: ${driverId})`,
      `GPS    : ${lat != null ? `${lat.toFixed(5)}, ${lng.toFixed(5)}` : 'no GPS'}`,
    ]);

    dispatchQueues.forEach((dispatch, bookingId) => {
      if (dispatch.bookingType !== 'transport') return;
      if (dispatch.queue.some(q => q.id === driverId)) return;

      const { patientLat, patientLng } = dispatch.bookingData;
      const dist =
        lat != null && patientLat != null
          ? haversine(patientLat, patientLng, lat, lng)
          : Infinity;

      const futureStart = dispatch.techIdx + 1;
      let insertAt = dispatch.queue.length;
      for (let i = futureStart; i < dispatch.queue.length; i++) {
        if (dist < (dispatch.queue[i].dist ?? Infinity)) { insertAt = i; break; }
      }

      dispatch.queue.splice(insertAt, 0, {
        id: driverId, socketId: socket.id,
        lat: lat ?? null, lng: lng ?? null,
        name: driverName,
        isOnline: true, isAvailable: true,
        dist,
      });

      logBlock('🆕', `Queue Injection (transport)  booking=${bookingId}`, [
        `Driver   : ${driverName} (ID: ${driverId})`,
        `Distance : ${dist === Infinity ? 'no GPS' : `${dist.toFixed(1)} km`}`,
        `Slot     : #${insertAt + 1} of ${dispatch.queue.length}`,
      ]);
    });
  });

  socket.on('driver_offline', (data = {}) => {
    const { driverId } = data;
    if (!driverId) return;
    onlineDrivers.delete(driverId);
    log('🔴', 'DRIVER_OFFLINE', '-', `id=${driverId}`);
  });

  socket.on('update_driver_location', (data = {}) => {
    const { driverId, lat, lng } = data;
    if (!driverId || lat == null || lng == null) return;
    const d = onlineDrivers.get(driverId);
    if (d) onlineDrivers.set(driverId, { ...d, lat, lng });
  });

  socket.on('booking_declined', (data = {}) => {
    const { bookingId, driverId } = data;
    if (!bookingId) return;
    log('❌', 'DRIVER_DECLINED', bookingId, `driver_id=${driverId} → next actor`);
    const dispatch = dispatchQueues.get(bookingId);
    if (dispatch) {
      if (dispatch.handle) { clearTimeout(dispatch.handle); dispatch.handle = null; }
      dispatch.techIdx++;
      dispatch.attemptNum = 1;
      dispatchAttempt(io, bookingId);
    }
  });

  socket.on('driver_arrived', (data = {}) => {
    const { bookingId, driverId } = data;
    if (!bookingId) return;
    _notifyPatient(io, bookingId, 'driver_arrived', { bookingId });
    log('📍', 'DRIVER_ARRIVED', bookingId, `driver_id=${driverId}`);
  });

  socket.on('trip_completed', (data = {}) => {
    const { bookingId, driverId } = data;
    if (!bookingId) return;

    log('🏁', 'TRIP_COMPLETED', bookingId, `driver_id=${driverId}`);

    if (driverId) {
      const d = onlineDrivers.get(driverId);
      if (d) onlineDrivers.set(driverId, { ...d, isAvailable: true });
      driverActiveBookings.delete(driverId);
    }
    acceptedBookings.delete(bookingId);

    _notifyPatient(io, bookingId, 'trip_completed', { bookingId });
    bookingRooms.delete(bookingId);
    lastTechLocation.delete(String(bookingId));
  });

  // ════════════════════════════════════════════════════════════════════════════
  //  SHARED — Patient registration + tracking + booking dispatch
  // ════════════════════════════════════════════════════════════════════════════

  socket.on('register_patient_socket', (data = {}) => {
    const { patientId, bookingId } = data;
    if (!patientId || !bookingId) return;
    socket.patientId = patientId;
    patientSockets.set(patientId, socket.id);
    bookingRooms.set(bookingId, patientId);
    log('👤', 'PATIENT_REGISTERED', bookingId, `patient=${patientId}`);

    // Catch-up: patient may be reconnecting after a technician was already assigned
    // (admin booking, or patient lost connection mid-journey).
    // Query once and push the current state so they don't have to wait for the next event.
    db.execute(
      `SELECT technician_id, technician_name, collection_status
       FROM ip_technician_collection
       WHERE booking_id = ?
         AND collection_status NOT IN ('handed_to_lab', 'completed')
       LIMIT 1`,
      [bookingId]
    ).then(([[row]]) => {
      if (!row) return; // no assignment yet — normal patient flow, nothing to send

      // Tell the patient a technician is already assigned
      socket.emit('booking_accepted', {
        bookingId,
        technicianId:   row.technician_id,
        technicianName: row.technician_name,
        driverId:       row.technician_id,
        driverName:     row.technician_name,
        trackingId:     String(bookingId),
      });

      // Re-send last known location if cached within the last 5 minutes
      const lastLoc = lastTechLocation.get(String(bookingId));
      if (lastLoc && Date.now() - lastLoc._cachedAt < 300_000) {
        socket.emit('location_update', lastLoc);
      }

      // Re-send the current journey stage so UI moves to the right screen
      const s = row.collection_status;
      if      (s === 'en_route')          socket.emit('technician_en_route',  { bookingId });
      else if (s === 'arrived')           socket.emit('technician_arrived',   { bookingId });
      else if (s === 'collection_started') socket.emit('collection_started',  { bookingId });
      else if (s === 'sample_collected')  socket.emit('sample_collected',     { bookingId });

      log('📡', 'PATIENT_CATCHUP', bookingId,
        `status=${s} tech=${row.technician_id} (${row.technician_name})`);
    }).catch(e =>
      console.error(`[register_patient_socket] catch-up query failed booking=${bookingId}: ${e.message}`)
    );
  });

  socket.on('join_tracking', (payload) => {
    const room = String(
      payload && payload.trackingId ? payload.trackingId : payload || ''
    );
    if (!room) return;
    socket.join(room);
    const last = lastTechLocation.get(room);
    if (last && Date.now() - last._cachedAt < 300_000)
      socket.emit('location_update', last);
    log('🚪', 'JOIN_TRACKING', room);
  });

  // Live location relay: tech/driver → patient room + DB
  socket.on('send_location', (data) => {
    if (!data) return;
    const {
      trackingId, technicianId, driverId, sessionId, bookingId,
      lat: dataLat, lng: dataLng, latitude, longitude,
      accuracy, speed, bearing, batteryLevel, networkType,
      addressLabel, isPatient, name,
    } = data;

    const lat = dataLat ?? latitude;
    const lng = dataLng ?? longitude;
    if (!trackingId || lat == null || lng == null) return;

    if (technicianId) {
      const t = onlineTechnicians.get(technicianId);
      if (t) onlineTechnicians.set(technicianId, { ...t, lat, lng });
    }

    const out = { trackingId, lat, lng, speed, bearing, addressLabel, isPatient, name };
    lastTechLocation.set(String(trackingId), { ...out, _cachedAt: Date.now() });

    io.to(String(trackingId)).emit('location_update', out);

    const bId   = parseInt(trackingId, 10);
    const patId = isNaN(bId)
      ? bookingRooms.get(trackingId)
      : (bookingRooms.get(bId) ?? bookingRooms.get(String(bId)));
    if (patId) {
      const patSid = patientSockets.get(patId);
      if (patSid) io.to(patSid).emit('location_update', out);
    }

    if (technicianId) {
      dbRun(
        `UPDATE ip_technician_live_location
         SET latitude        = ?,
             longitude       = ?,
             accuracy_meters = ?,
             speed_kmph      = ?,
             bearing_degrees = ?,
             battery_level   = ?,
             network_type    = ?,
             address_label   = ?,
             last_ping_at    = NOW(),
             updated_at      = NOW()
         WHERE technician_id = ?`,
        [lat, lng, accuracy ?? null, speed ?? null, bearing ?? null,
         batteryLevel ?? null, networkType ?? null, addressLabel ?? null, technicianId]
      );
      dbRun(
        `INSERT INTO ip_technician_location_log
           (technician_id, session_id, booking_id, latitude, longitude,
            accuracy_meters, speed_kmph, bearing_degrees,
            battery_level, network_type, source, device_timestamp, created_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'app', NOW(), NOW())`,
        [technicianId, sessionId ?? null, bookingId ?? null,
         lat, lng, accuracy ?? null, speed ?? null, bearing ?? null,
         batteryLevel ?? null, networkType ?? null]
      );
      if (bookingId) {
        dbRun(
          `INSERT INTO ip_patient_tracking_data
             (booking_id, tracked_entity_id, latitude, longitude,
              accuracy_meters, address_label, source, device_timestamp, created_at)
           VALUES (?, ?, ?, ?, ?, ?, 'technician_app', NOW(), NOW())`,
          [bookingId, technicianId, lat, lng, accuracy ?? null, addressLabel ?? null]
        );
      }
      if (sessionId) {
        dbRun(
          `UPDATE ip_technician_sessions
           SET total_pings = total_pings + 1, updated_at = NOW()
           WHERE session_id = ?`,
          [sessionId]
        );
      }
    }
  });

  // ── Patient-initiated booking request ─────────────────────────────────────────
  socket.on('booking_request', (data) => {
    _handleBookingRequest(io, socket, data).catch((e) => {
      console.error(`❌ [booking_request] booking=${data?.bookingId}: ${e.message}`);
    });
  });

  // ── Patient cancels pending search ───────────────────────────────────────────
  socket.on('patient_cancel_search', (data = {}) => {
    const bookingId = data.bookingId;
    if (!bookingId) return;

    log('🚫', 'PATIENT_CANCEL_SEARCH', bookingId);
    _stopDispatch(io, bookingId, { outcome: 'customer_cancelled_search' });
  });

  // ── Stale-notification guard ──────────────────────────────────────────────────
  // A technician's app may have received an FCM booking_request while fully
  // killed/backgrounded and never received the later booking_cancelled (that
  // event is only ever emitted via Socket.IO — TIMEOUT_EXHAUSTED and the
  // accept-side cancel-others loop both skip any actor with no live socketId).
  // On resume, the client asks here before resurfacing a locally-cached
  // pending request, so an already timed-out or already-accepted-by-someone-
  // else booking is never re-shown.
  //
  // A dispatch-exhausted booking is now deliberately left at
  // ip_booking_requests.request_status = 'pending' indefinitely (see the
  // ALL_EXHAUSTED branch above) so it stays available for manual admin
  // assignment — which means this technician's own row alone can no longer
  // answer "is this still genuinely up for grabs". It's only reliably
  // superseded once someone is actually assigned (updateAdminStatus expires
  // every other pending row at that point) — but checking
  // ip_technician_collection directly, rather than trusting that row's
  // bookkeeping to always be in sync, is the actual ground truth: if nobody
  // is assigned yet, a late technician resurfacing this is legitimately still
  // eligible to accept it.
  socket.on('check_pending_booking', async (data = {}) => {
    const { bookingId, technicianId } = data;
    if (!bookingId || !technicianId) return;
    let stillPending = false;
    try {
      const [[row]] = await db.execute(
        `SELECT br.request_status,
                (SELECT COUNT(*) FROM ip_technician_collection tc WHERE tc.booking_id = br.booking_id) AS assigned_count,
                (SELECT b.status FROM ip_bookings b WHERE b.booking_id = br.booking_id) AS booking_status
         FROM ip_booking_requests br
         WHERE br.booking_id = ? AND br.technician_id = ? LIMIT 1`,
        [bookingId, technicianId]
      );
      stillPending = row?.request_status === 'pending' && Number(row?.assigned_count ?? 0) === 0
        && (row?.booking_status == null || ACCEPTABLE_BOOKING_STATUSES.includes(row.booking_status));
    } catch (e) {
      console.error(`[check_pending_booking] booking=${bookingId} tech=${technicianId}: ${e.message}`);
      stillPending = false; // fail-safe: don't resurface a stale request on error
    }
    socket.emit('pending_booking_status', { bookingId, stillPending });
    log('🔍', 'CHECK_PENDING', bookingId, `tech=${technicianId} -> stillPending=${stillPending}`);
  });

  // ── Debug dump (dev/staging only) ────────────────────────────────────────────
  if (process.env.NODE_ENV !== 'production') {
    socket.on('debug_dump_slots', () => {
      const dump = {};
      technicianActiveSlots.forEach((slots, techId) => {
        dump[techId] = Object.fromEntries(slots);
      });
      log('🔍', 'DEBUG_DUMP_SLOTS', '-', JSON.stringify(dump, null, 2));
      socket.emit('debug_dump_slots_result', dump);
    });
  }

  // ── Disconnect cleanup ────────────────────────────────────────────────────────
  socket.on('disconnect', () => {

    // The app may already be back on a new socket when the old one's disconnect
    // arrives; then there is nothing to clean up.
    const liveTech = onlineTechnicians.get(socket.technicianId);
    if (socket.technicianId && (!liveTech?.socketId || liveTech.socketId === socket.id)) {
      const tid = socket.technicianId;

      // An active job is deliberately left alone: technicians lose signal all
      // the time mid-job and carry on. It ends through collection_completed,
      // handed_to_lab, a cancel or a reassign, never through a dropped connection.

      // Null socketId so dispatch skips socket.io and falls through to FCM.
      // The entry stays in onlineTechnicians so the tech is still reachable
      // for the grace period — the 45 s window lets them reconnect seamlessly.
      const techEntry = onlineTechnicians.get(tid);
      if (techEntry) {
        onlineTechnicians.set(tid, { ...techEntry, socketId: null });
      }

      // Cancel any prior grace timer before starting a fresh one.
      const existingGrace = graceTimers.get(tid);
      if (existingGrace) clearTimeout(existingGrace);

      graceTimers.set(tid, setTimeout(() => {
        graceTimers.delete(tid);
        onlineTechnicians.delete(tid);
        // DB online_status stays 'online' — only an explicit technician_offline event
        // changes it.  Just null the now-stale socket_id.
        dbRun(
          `UPDATE ip_technician_live_location
           SET socket_id = NULL, updated_at = NOW()
           WHERE technician_id = ?`,
          [tid]
        );
        log('⏰', 'GRACE_EXPIRED', '-',
          `tech=${socket.technicianName ?? '?'} id=${tid} — evicted from memory after ${GRACE_MS / 1000}s (DB stays online)`);
      }, GRACE_MS));

      log('⏳', 'TECH_DISCONNECT', '-',
        `id=${tid} name=${socket.technicianName ?? '?'} — grace period started (${GRACE_MS / 1000}s)`);
    }

    if (socket.driverId) {
      const did = socket.driverId;

      const activeBookingId = driverActiveBookings.get(did);
      if (activeBookingId) {
        _notifyPatient(io, activeBookingId, 'booking_cancelled', {
          bookingId: activeBookingId,
          reason:    'driver_disconnected',
        });
        driverActiveBookings.delete(did);
        acceptedBookings.delete(activeBookingId);
        log('⚠️', 'DRIVER_DISCONNECT_BOOKING', activeBookingId,
          `driver=${socket.driverName ?? '?'} id=${did} — patient notified`);
      }

      onlineDrivers.delete(did);
      log('🔌', 'DRIVER_DISCONNECT', '-', `id=${did}`);
    }

    if (socket.patientId) patientSockets.delete(socket.patientId);
  });
};

// Exposed so REST-side cancellation (bookingController.cancelBooking) can
// reconcile the live dispatch engine's in-memory state — without this, a
// technician stays marked busy/occupied for a cancelled appointment's slot
// window until an unrelated event (disconnect, next status change) clears it.
function _userSocketKey(userId, role) {
  return `${Number(userId)}:${role}`;
}

// Logs out the app of [role] (customer / technician) for this user. A socket
// whose role isn't known ('?', an old app with no login token) is only
// logged out while each number has a single session (no ip_user_sessions
// yet) — otherwise it could be the other app.
module.exports.emitForceLogout = function(userId, role) {
  const keys = [];
  if (role) keys.push(_userSocketKey(userId, userSessions.roleOf(role)));
  if (!role || !userSessions.dualRoleEnabled()) {
    keys.push(_userSocketKey(userId, '?'));
    if (!role) keys.push(..._userSocketKeysOf(userId));
  }
  let sent = 0;
  for (const key of new Set(keys)) {
    const sock = userSockets.get(key);
    userSockets.delete(key); // session is now invalid — remove unconditionally
    if (sock && sock.connected) {
      sock.emit('force_logout');
      sent++;
      clog(`[emitForceLogout] userId=${userId} key=${key} — force_logout emitted to socketId=${sock.id}`);
    }
  }
  if (sent === 0) {
    clog(`[emitForceLogout] userId=${userId} role=${role ?? 'any'} — no active socket found (device offline or not yet registered)`);
  }
};

function _userSocketKeysOf(userId) {
  return userSessions.ROLES.map(r => _userSocketKey(userId, r));
}
// Exported again here: `module.exports = function bookingSocket` above
// replaces the export object, so the earlier assignment (next to the
// function) is lost. Without this, the OTP verify never moved
// ip_bookings.status to otp_verified.
module.exports._setVisitBookingStatus = _setVisitBookingStatus;
module.exports._isSlotExpired = _isSlotExpired;

// Collection OTP verified (by the technician app or the admin portal):
// tells the assigned technician's app and the customer (booking room), so
// the technician's screen moves on without a refresh.
module.exports.emitCollectionOtpVerified = function (bookingId, technicianId, verifiedBy) {
  if (!_io) return;
  const payload = { bookingId: Number(bookingId), verifiedBy: String(verifiedBy ?? '').startsWith('admin') ? 'admin' : 'technician' };
  const tech = onlineTechnicians.get(Number(technicianId)) ?? onlineTechnicians.get(String(technicianId));
  if (tech?.socketId) _io.to(tech.socketId).emit('collection_otp_verified', payload);
  _io.to(String(bookingId)).emit('collection_otp_verified', payload);
  clog(`[collection_otp_verified] booking=${bookingId} technician=${technicianId} by=${payload.verifiedBy} techSocket=${tech?.socketId ? 'yes' : 'offline'}`);
};

// The technician changed their branches on the profile (technicianController
// _saveProfile): reload their allowed branches and default branch into the
// online pools, so the next booking search uses them without a re-login.
module.exports.refreshTechnicianBranches = async function (technicianId, defaultBranchId = null) {
  const branchIds = await _loadTechnicianBranchIds(technicianId);
  for (const map of [onlineTechnicians, fcmOnlineTechnicians]) {
    for (const key of [Number(technicianId), String(technicianId)]) {
      const entry = map.get(key);
      if (entry) {
        map.set(key, { ...entry, branchIds, ...(defaultBranchId != null ? { branchId: defaultBranchId } : {}) });
      }
    }
  }
  log('🏢', 'TECH_BRANCHES_EDITED', '-',
    `tech_id=${technicianId} default=${defaultBranchId ?? '-'} allowed=[${[...branchIds].join(',')}]`);
};

module.exports.freeTechnician = _freeTechnician;
module.exports.stopDispatch =(bookingId, outcome = 'stopped') => (_io ? _stopDispatch(_io, bookingId, { outcome }) : false);
// Ends a running search because a technician now holds the booking (admin
// assign). The customer's room stays: the booking goes on.
module.exports.endSearch = (bookingId, outcome = 'admin_assigned') => (_io ? _stopDispatch(_io, bookingId, { keepRoom: true, outcome }) : false);
// Decline from the notification without opening the app (REST).
module.exports.declineOffer = (bookingId, technicianId, opts) =>
  (_io ? _declineOffer(_io, bookingId, technicianId, opts) : Promise.resolve({ found: false, moved: false }));
module.exports.forceTechnicianOffline = _forceTechnicianOffline;
module.exports.markTechnicianOfflineStale = _markTechnicianOfflineStale;

// ── Scheduled dispatch entry point (called by dispatchScheduler cron) ─────────
// Creates a virtual socket that routes patient-facing events to the booking room
// so they're delivered if the patient reconnects; otherwise silently dropped.
module.exports.triggerScheduledDispatch = async function(bookingData, io) {
  const ioRef = io ?? _io;
  if (!ioRef) {
    console.error('[Scheduler] triggerScheduledDispatch: io not available yet');
    return;
  }
  const { bookingId } = bookingData;
  const virtualSocket = {
    id:        `sched_${bookingId}_${Date.now()}`,
    isVirtual: true, // prevents _handleBookingRequest from clobbering a real patient socket
    patientId: null,
    emit(event, payload) {
      ioRef.to(String(bookingId)).emit(event, payload);
      log('📅', 'SCHED_EMIT', bookingId, event);
    },
  };
  await _handleBookingRequest(ioRef, virtualSocket, bookingData);
};

// ── Shared: release a technician's assignment + re-dispatch for the same slot ──
// Used by both patient-initiated reschedule (bookingController.rescheduleBooking)
// and technician-initiated cancel (technicianController.cancelAssignedBooking).
// This is a REASSIGNMENT, not a cancellation — the booking stays alive (status
// reset to 'pending' so it re-enters the normal dispatch queue) and the same
// nearest-available-technician search a brand-new booking uses decides who
// picks it up next — possibly the same technician, possibly someone else.
//
// excludeFromRedispatch: pass true when the outgoing technician themselves
// chose to drop the job (technician-cancel) — they must not be immediately
// re-offered the exact booking they just said they can't do. Reschedule
// deliberately does NOT set this — there, the same technician winning again
// (because they're genuinely still nearest/free) is the desired outcome.
module.exports.unassignAndRedispatch = async function({
  bookingId, allIds, technicianId, notifyTitle, notifyBody, notifyType,
  excludeFromRedispatch = false,
  // Only set by technician-initiated cancel (cancelAssignedBooking) — reschedule
  // leaves these null. ip_technician_collection can't hold this itself: it's
  // one-row-per-booking and gets deleted/overwritten the moment someone else
  // accepts, so this is recorded on ip_bookings instead, which survives
  // reassignment untouched.
  technicianCancelReason = null,
  technicianCancelNote = null,
  trigger = null,      // e.g. technician_cancel / customer_reschedule
  triggeredBy = null,  // e.g. technician:6 / customer:231
}) {
  try {
    // The technician app's own push token (services/userSessions.js).
    const [[techUser]] = await userSessions.withSchemaFallback(db, 'execute',
      `SELECT ${userSessions.TECHNICIAN_PUSH_TOKEN} AS user_notification_token,
              u.user_name, u.user_mobile_no, tll.fcm_token AS live_fcm_token
       FROM ip_technicians t
       JOIN ip_users u ON u.user_id = t.user_id${userSessions.PUSH_TOKEN_JOINS}
       LEFT JOIN ip_technician_live_location tll ON tll.technician_id = t.technician_id
       WHERE t.technician_id = ? LIMIT 1`,
      [technicianId],
      `SELECT u.user_notification_token, u.user_name, u.user_mobile_no, tll.fcm_token AS live_fcm_token
       FROM ip_technicians t
       JOIN ip_users u ON u.user_id = t.user_id
       LEFT JOIN ip_technician_live_location tll ON tll.technician_id = t.technician_id
       WHERE t.technician_id = ? LIMIT 1`
    );
    const fcmToken = techUser?.user_notification_token || techUser?.live_fcm_token;
    if (fcmToken && messaging) {
      await messaging.send({
        token: fcmToken,
        notification: { title: notifyTitle, body: notifyBody },
        data: { type: notifyType, booking_id: String(bookingId) },
        android: { priority: 'high', notification: { channelId: 'booking_updates' } },
        apns: { payload: { aps: { sound: 'default' } } }, // iOS sound; Android ignores
      });
      log('📤', 'UNASSIGN_NOTIFY', bookingId, `technician_id=${technicianId} type=${notifyType} sent`);
    } else {
      log('⚠️', 'UNASSIGN_NOTIFY_SKIPPED', bookingId,
        `technician_id=${technicianId} reason=${!fcmToken ? 'no FCM token' : 'messaging not initialised'}`);
    }
  } catch (notifyErr) {
    log('❌', 'UNASSIGN_NOTIFY_ERROR', bookingId, notifyErr.message);
  }

  const idPlaceholders = allIds.map(() => '?').join(',');
  await db.execute(`DELETE FROM ip_technician_collection WHERE booking_id IN (${idPlaceholders})`, allIds);
  // A future-date booking goes back to 'scheduled': dispatch defers it to the
  // cron scheduler, which only picks that status. A family member who has
  // cancelled stays cancelled.
  const todayIST = new Date().toLocaleDateString('en-CA', { timeZone: 'Asia/Kolkata' });
  await db.execute(
    `UPDATE ip_bookings
     SET status = IF(booking_date > ?, 'scheduled', 'pending'), updated_at = NOW()
     WHERE booking_id IN (${idPlaceholders}) AND status != 'cancelled'`,
    [todayIST, ...allIds]
  );

  if (technicianCancelReason != null) {
    await db.execute(
      `UPDATE ip_bookings
       SET technician_cancelled_by  = ?,
           technician_cancel_reason = ?,
           technician_cancel_note   = ?,
           technician_cancelled_at  = NOW()
       WHERE booking_id IN (${idPlaceholders})`,
      [technicianId, technicianCancelReason, technicianCancelNote, ...allIds]
    );
  }

  // Which sibling's booking_id is the actual key inside technicianActiveSlots/
  // technicianActiveBookings depends on which one originally triggered
  // dispatch — clearing every member's id is a harmless no-op for the rest.
  for (const bId of allIds) {
    _freeTechnician(technicianId, bId);
  }

  await module.exports.redispatchBooking(bookingId, {
    excludeTechnicianId: excludeFromRedispatch ? technicianId : null,
    reason: trigger ?? notifyType,
    triggeredBy,
  });
};

// redispatchBooking reason → the trigger recorded in DISPATCH_START.
const _REDISPATCH_TRIGGERS = Object.freeze({
  app_did_not_start_dispatch: 'app_did_not_start',
  booking_unassigned:         'unassigned',
});

// Starts dispatch for a booking again, loading everything it needs from the DB.
module.exports.redispatchBooking = async function(bookingId, { excludeTechnicianId = null, reason = 'redispatch', triggeredBy = 'system' } = {}) {
  if (!_io) {
    log('⚠️', 'REDISPATCH_SKIPPED', bookingId, 'io not available');
    return;
  }
  try {
    const [[dispRow]] = await db.execute(
      `SELECT b.booking_id, b.patient_id, b.branch_id, b.booking_type,
              b.collection_address,
              b.collection_latitude  AS patient_lat,
              b.collection_longitude AS patient_lng,
              p.patient_name, p.patient_mobile,
              COALESCE(ts.slot_id, ls.slot_id) AS slot_id,
              ias.slot_time
       FROM ip_bookings b
       JOIN ip_patients p ON p.patient_id = b.patient_id
       LEFT JOIN ip_available_slots  ias ON ias.available_slot_id = b.available_slot_id
       LEFT JOIN ip_technician_slots ts  ON ts.tech_slot_id       = ias.technician_slot_id
       LEFT JOIN ip_lab_slots        ls  ON ls.lab_slot_id        = ias.lab_slot_id
       WHERE b.booking_id = ? LIMIT 1`,
      [bookingId]
    );
    if (dispRow) {
      const dispSlotTime = dispRow.slot_time ? String(dispRow.slot_time).substring(0, 5) : null;
      const dispatchType = dispRow.booking_type === 'home_collection' ? 'lab' : (dispRow.booking_type ?? 'lab');
      await module.exports.triggerScheduledDispatch({
        bookingId:       dispRow.booking_id,
        patientId:       dispRow.patient_id,
        patientName:     dispRow.patient_name   ?? 'Patient',
        patientMobile:   dispRow.patient_mobile ?? '',
        patientAddress:  dispRow.collection_address ?? 'Home Collection',
        patientLat:      dispRow.patient_lat ?? null,
        patientLng:      dispRow.patient_lng ?? null,
        hospital:        'MicroLab Home Collection',
        bookingType:     dispatchType,
        branchId:        dispRow.branch_id ?? null,
        slotId:          dispRow.slot_id   ?? null,
        slotLabel:       null,
        appointmentTime: dispSlotTime,
        excludeTechnicianId,
        trigger:         _REDISPATCH_TRIGGERS[reason] ?? reason,
        triggeredBy:     triggeredBy ?? 'system',
      });
      log('📡', 'REDISPATCH_FIRED', bookingId, `reason=${reason}`);
    }
  } catch (dispErr) {
    log('❌', 'REDISPATCH_ERROR', bookingId, dispErr.message);
  }
};

// Latest DISPATCH_START / DISPATCH_END row per booking (ip_dispatch_logs):
// bookingId → { tag, details }. Empty on error, so recovery then behaves as
// before (resumes).
async function _lastRunMarks(bookingIds) {
  const marks = new Map();
  const ids = [...new Set(bookingIds.map(Number).filter(Boolean))];
  if (!ids.length) return marks;
  try {
    const ph = ids.map(() => '?').join(',');
    const [rows] = await db.execute(
      `SELECT l.booking_id, l.tag, l.details
       FROM ip_dispatch_logs l
       JOIN (SELECT booking_id, MAX(id) AS max_id FROM ip_dispatch_logs
             WHERE booking_id IN (${ph}) AND tag IN ('DISPATCH_START', 'DISPATCH_END')
             GROUP BY booking_id) last ON last.max_id = l.id`,
      ids
    );
    for (const r of rows ?? []) marks.set(Number(r.booking_id), { tag: r.tag, details: r.details });
  } catch (e) {
    console.error(`[STARTUP] dispatch run lookup failed — resuming as before: ${e.message}`);
  }
  return marks;
}

// ── Restart recovery for searches ───────────────────────────────────────────────
// A running search lives only in memory, so a restart ends it. Called from
// server.js shortly after start, once technicians have had time to reconnect:
// every home collection due today that still has no technician goes through
// dispatch again. One per family visit.
module.exports.recoverPendingDispatches = async function () {
  const today = new Date().toLocaleDateString('en-CA', { timeZone: 'Asia/Kolkata' });
  const [rows] = await db.execute(
    `SELECT b.booking_id
     FROM ip_bookings b
     WHERE b.status IN ('pending', 'confirmed')
       AND b.booking_type = 'home_collection'
       AND b.booking_date = ?
       AND b.deleted_at IS NULL
       AND NOT EXISTS (SELECT 1 FROM ip_technician_collection tc WHERE tc.booking_id = b.booking_id)
       AND (b.visit_group_id IS NULL OR b.booking_id = (
             SELECT MIN(b2.booking_id) FROM ip_bookings b2
             WHERE b2.visit_group_id = b.visit_group_id
               AND b2.status IN ('pending', 'confirmed') AND b2.deleted_at IS NULL))`,
    [today]
  );
  const lastRun = await _lastRunMarks(rows.map((r) => r.booking_id));
  let skipped = 0;
  let ended = 0;
  const due = [];
  for (const { booking_id: bookingId } of rows) {
    // A search that had already finished (no technician — the customer was
    // told — or stopped) is not brought back: only one still running when
    // the server stopped is. No START/END rows yet (older bookings) → resumed
    // as before.
    const mark = lastRun.get(Number(bookingId));
    if (mark?.tag === 'DISPATCH_END') {
      ended++;
      dlog(bookingId, 'NOT_RESUMED', `search had ended (${mark.details ?? 'outcome ?'}) -> not restarted after server restart`);
      continue;
    }
    const slot = await _bookingSlotExpiry(bookingId);
    if (slot.expired) {
      skipped++;
      _logSlotPassed(bookingId, slot, 'not restarted after server restart');
    } else {
      due.push(bookingId);
    }
  }
  console.log(`[STARTUP] ${rows.length} booking(s) still need a technician — ${ended} skipped (search had ended), ${skipped} skipped (slot passed), restarting ${due.length}`);
  for (const bookingId of due) {
    await module.exports.redispatchBooking(bookingId, { reason: 'server_restart' });
  }
};

// ── Technician-initiated reschedule: move the job's busy window ───────────────
// The technician keeps the job (unlike unassignAndRedispatch), so dispatch must
// see them busy at the NEW time instead of the old one. Windows are keyed by
// booking_id; every member id of a family visit is cleared and one window is
// recorded under the visit's main booking. A job moved to another day also
// stops counting as "busy right now" today.
module.exports.moveTechnicianWindow = function ({
  technicianId, bookingId, allIds, slotDate, slotTime, durationMinutes, slotId = null,
}) {
  const slots = technicianActiveSlots.get(technicianId);
  if (slots) for (const id of allIds) slots.delete(id);

  if (slotTime && durationMinutes) {
    const [h, m] = String(slotTime).split(':').map(Number);
    const startMinutes = h * 60 + m;
    if (!technicianActiveSlots.has(technicianId)) technicianActiveSlots.set(technicianId, new Map());
    technicianActiveSlots.get(technicianId).set(bookingId, {
      slotDate,
      startMinutes,
      endMinutes: startMinutes + Number(durationMinutes) + APPOINTMENT_BUFFER_MINUTES,
      slotId,
    });
  } else if (slots && slots.size === 0) {
    technicianActiveSlots.delete(technicianId);
  }

  const todayIST = new Date().toLocaleDateString('en-CA', { timeZone: 'Asia/Kolkata' });
  if (slotDate !== todayIST && allIds.includes(technicianActiveBookings.get(technicianId))) {
    technicianActiveBookings.delete(technicianId);
    const stillBusyToday = [...(technicianActiveSlots.get(technicianId)?.values() ?? [])]
      .some(w => w.slotDate === todayIST);
    const t = onlineTechnicians.get(technicianId);
    if (t && !stillBusyToday) onlineTechnicians.set(technicianId, { ...t, isAvailable: true });
    dbRun(
      `UPDATE ip_technician_live_location
       SET booking_id = NULL, task_status = 'idle', updated_at = NOW()
       WHERE technician_id = ? AND booking_id IN (${allIds.map(() => '?').join(',')})`,
      [technicianId, ...allIds]
    );
  }
  log('🗓️', 'TECH_RESCHEDULE_WINDOW', bookingId,
    `tech=${technicianId} → ${slotDate} ${slotTime ?? '(no time)'}${durationMinutes ? ` ${durationMinutes}min` : ''}`);
};

// ── Startup recovery ────────────────────────────────────────────────────────────
// Called once from server.js after the DB is ready.  Queries today's assigned
// bookings and re-populates technicianActiveSlots so dispatch does not treat a
// technician as free after a server restart.
//
// Bookings with appointment-time context (slot_time + duration_minutes both set)
// are loaded into technicianActiveSlots with their window (startMinutes →
// endMinutes+buffer).  Bookings without appointment context mark the tech
// globally busy via onlineTechnicians.isAvailable=false (old model; Phase 1+
// will phase this out once the Flutter app signals technician_online on start).
// ip_bookings.status of a job the technician still has in hand (accepted, not
// yet handed to the lab) — 'collected' is the pre-sample_collected value.
const ACTIVE_JOB_STATUSES_SQL =
  ['assigned', 'en_route', 'arrived', 'collection_started', 'sample_collected', 'collected', 'otp_verified']
    .map(s => `'${s}'`).join(', ');

module.exports.initDispatchState = async function () {
  try {
    const [rows] = await db.execute(
      `SELECT b.booking_id,
              b.technician_id,
              ias.slot_time,
              ts.duration_minutes,
              ts.slot_id,
              DATE_FORMAT(b.booking_date, '%Y-%m-%d') AS booking_date
       FROM   ip_bookings b
       LEFT JOIN ip_available_slots  ias ON ias.available_slot_id  = b.available_slot_id
       LEFT JOIN ip_technician_slots ts  ON ts.tech_slot_id        = ias.technician_slot_id
       WHERE  b.status        IN (${ACTIVE_JOB_STATUSES_SQL})
         AND  b.booking_date  = CURDATE()
         AND  b.technician_id IS NOT NULL
         AND  b.deleted_at    IS NULL
         -- a family visit is one job: every member has the same status
         AND  (b.visit_group_id IS NULL OR b.booking_id = (
                SELECT MIN(b2.booking_id) FROM ip_bookings b2
                WHERE b2.visit_group_id = b.visit_group_id
                  AND b2.status IN (${ACTIVE_JOB_STATUSES_SQL}) AND b2.deleted_at IS NULL))`
    );

    let slotRecovered = 0;
    let globalRecovered = 0;

    for (const row of rows) {
      const techId    = row.technician_id;
      const bookingId = row.booking_id;
      // slot_time comes back as a MySQL TIME string "HH:MM:SS"
      const slotTime  = row.slot_time ? String(row.slot_time).substring(0, 5) : null;
      const duration  = row.duration_minutes != null ? Number(row.duration_minutes) : null;

      if (!slotTime || !duration) {
        // No appointment context — fall back to global busy flag (old model)
        const t = onlineTechnicians.get(techId);
        if (t) onlineTechnicians.set(techId, { ...t, isAvailable: false });
        globalRecovered++;
        dlog(bookingId, 'STARTUP', `tech=${techId} -- no slot/duration, marked globally busy`);
        continue;
      }

      const [startH, startM] = slotTime.split(':').map(Number);
      const startMinutes = startH * 60 + startM;
      const endMinutes   = startMinutes + duration + APPOINTMENT_BUFFER_MINUTES;

      if (!technicianActiveSlots.has(techId)) {
        technicianActiveSlots.set(techId, new Map());
      }
      technicianActiveSlots.get(techId).set(bookingId, {
        slotDate:     row.booking_date,
        startMinutes,
        endMinutes,
        slotId:       row.slot_id ?? null,
      });
      slotRecovered++;
      dlog(bookingId, 'STARTUP', `tech=${techId} -- slot ${slotTime}-${String(Math.floor(endMinutes / 60)).padStart(2, '0')}:${String(endMinutes % 60).padStart(2, '0')} recovered`);
    }

    console.log(
      `\n✅ [STARTUP] Dispatch state recovered — ` +
      `${rows.length} assigned booking(s) today: ` +
      `${slotRecovered} with appointment slot, ${globalRecovered} global-busy`
    );
  } catch (e) {
    console.error(`❌ [STARTUP] initDispatchState failed: ${e.message}`);
  }
};