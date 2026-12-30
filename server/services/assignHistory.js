'use strict';

// ip_booking_assign_history — one row per booking each time it is created or
// given to a technician from the app side. The admin panel writes its own rows
// (manual_assign / manual_reassign); this covers the rest:
//
//   source      when                              to_technician  booking_status       changed_by_role
//   created     customer creates the booking      NULL           pending              customer
//   preferred   customer picked the technician    that tech      technician_assigned  customer
//   accept      technician accepted the offer     that tech      technician_assigned  technician
//
// ('booking' is not used for created rows: the admin panel already uses it for
// "technician chosen while booking".)
//
// changed_by is an ip_users.user_id (the customer's, or the technician's login
// user — looked up from ip_technicians); changed_by_role says which of the two
// it acted as (migrations/add_assign_history_changed_by_role.sql). Until that
// migration has run, rows are written without the role. History never blocks
// a booking or an accept: a failed write is only logged.

const db = require('../config/db');

const SOURCES = Object.freeze({ CREATED: 'created', PREFERRED: 'preferred', ACCEPT: 'accept' });

// Readable text for the 'reason' column (the admin panel shows it); a family
// visit member gets ' (family visit)' added.
const REASONS = Object.freeze({
  created:   'Booking created from customer mobile app',
  preferred: 'Preferred technician chosen by customer (mobile app)',
  accept:    'Accepted via dispatch (technician mobile app)',
});
const ROLES = Object.freeze({ created: 'customer', preferred: 'customer', accept: 'technician' });
const FAMILY_SUFFIX_SQL = `IF(b.visit_group_id IS NOT NULL, ' (family visit)', '')`;

// Whether changed_by_role exists; set to false at the first "unknown column".
let _roleColumn = true;

/** Customer created these bookings (no technician yet). */
async function logCreated(bookingIds, customerUserId) {
  const ids = _ids(bookingIds);
  if (!ids.length) return 0;
  const source = SOURCES.CREATED;
  return _write(source, ids, (withRole) => [
    `INSERT INTO ip_booking_assign_history
       (booking_id, reason, source, booking_status, changed_by${withRole ? ', changed_by_role' : ''}, changed_at)
     SELECT b.booking_id, CONCAT(?, ${FAMILY_SUFFIX_SQL}), ?, 'pending', ?${withRole ? ', ?' : ''}, NOW()
     FROM ip_bookings b
     WHERE b.booking_id IN (${ids.map(() => '?').join(',')})`,
    [REASONS[source], source, _int(customerUserId), ...(withRole ? [ROLES[source]] : []), ...ids],
  ]);
}

/**
 * Bookings given to a technician (source 'preferred' or 'accept').
 * changedByUserId: the user who did it; when null, the technician's own login
 * user. A booking whose latest history row already names this technician is
 * skipped, so a repeated accept does not add a second row.
 */
async function logAssigned(bookingIds, { technicianId, technicianName = null, source, changedByUserId = null }) {
  const ids = _ids(bookingIds);
  const techId = _int(technicianId);
  if (!ids.length || !techId) return 0;
  return _write(source, ids, (withRole) => [
    `INSERT INTO ip_booking_assign_history
       (booking_id, to_technician_id, to_technician_name, reason, source, booking_status,
        changed_by${withRole ? ', changed_by_role' : ''}, changed_at)
     SELECT b.booking_id, ?, ?, CONCAT(?, ${FAMILY_SUFFIX_SQL}), ?, 'technician_assigned',
            COALESCE(?, (SELECT t.user_id FROM ip_technicians t WHERE t.technician_id = ? LIMIT 1)),
            ${withRole ? '?, ' : ''}NOW()
     FROM ip_bookings b
     WHERE b.booking_id IN (${ids.map(() => '?').join(',')})
       AND NOT EXISTS (
         SELECT 1 FROM ip_booking_assign_history h
         WHERE h.booking_id = b.booking_id
           AND h.to_technician_id = ?
           AND h.id = (SELECT MAX(h2.id) FROM ip_booking_assign_history h2
                       WHERE h2.booking_id = b.booking_id))`,
    [techId, technicianName || null, REASONS[source] ?? source, source, _int(changedByUserId), techId,
     ...(withRole ? [ROLES[source] ?? null] : []), ...ids, techId],
  ]);
}

// Runs the insert with the role column; if the migration has not run yet,
// once without it (and without it from then on).
async function _write(source, ids, build) {
  try {
    try {
      const [r] = await db.execute(...build(_roleColumn));
      return r.affectedRows;
    } catch (e) {
      if (!_roleColumn || e.code !== 'ER_BAD_FIELD_ERROR' || !/changed_by_role/.test(e.message)) throw e;
      _roleColumn = false;
      console.warn('⚠️  [assign-history] changed_by_role column missing — run migrations/add_assign_history_changed_by_role.sql; writing rows without it');
      const [r] = await db.execute(...build(false));
      return r.affectedRows;
    }
  } catch (e) {
    console.error(`❌ [assign-history] ${source} bookings=${ids.join(',')}: ${e.message}`);
    return 0;
  }
}

function _int(v) {
  const n = parseInt(v, 10);
  return Number.isInteger(n) && n > 0 ? n : null;
}

function _ids(list) {
  return [...new Set((Array.isArray(list) ? list : [list]).map(_int).filter(Boolean))];
}

module.exports = { logCreated, logAssigned, SOURCES, REASONS, ROLES, _resetForTests: () => { _roleColumn = true; } };
