const db = require('../config/db');

// ── POST /api/prescription-requests ──────────────────────────────────────────
// Patient submits prescription image URLs + optional note.
// Files are already uploaded via POST /api/upload before calling this.
exports.submit = async (req, res) => {
  const clientId  = req.user.client_id;
  const { file_paths, notes, patient_id } = req.body;

  // Use the specific family member's patient_id if provided, else fall back to logged-in user
  const patientId = patient_id ?? req.user.id;

  if (!Array.isArray(file_paths) || file_paths.length === 0) {
    return res.status(400).json({ success: false, message: 'file_paths array is required' });
  }

  try {
    const [result] = await db.execute(
      `INSERT INTO ip_prescription_requests
         (patient_id, client_id, file_paths, notes, status, created_at)
       VALUES (?, ?, ?, ?, 'pending', NOW())`,
      [patientId, clientId, JSON.stringify(file_paths), notes ?? null]
    );
    res.status(201).json({ success: true, request_id: result.insertId });
  } catch (err) {
    console.error('❌ prescriptionRequest.submit FAILED:', err.message);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

// ── GET /api/prescription-requests/mine ──────────────────────────────────────
// Returns all prescription requests for the logged-in account (all family members).
exports.getMine = async (req, res) => {
  const clientId  = req.user.client_id;
  const patientId = req.query.patient_id ? Number(req.query.patient_id) : null;
  try {
    const whereExtra = patientId ? ' AND r.patient_id = ?' : '';
    const params     = patientId ? [clientId, patientId] : [clientId];
    const [rows] = await db.execute(
      `SELECT r.request_id, r.file_paths, r.notes, r.status, r.admin_notes,
              r.converted_booking_id, r.created_at,
              p.patient_name
       FROM ip_prescription_requests r
       LEFT JOIN ip_patients p ON p.patient_id = r.patient_id
       WHERE r.client_id = ?${whereExtra}
       ORDER BY r.created_at DESC
       LIMIT 20`,
      params
    );

    const requests = rows.map(r => ({
      ...r,
      file_paths: typeof r.file_paths === 'string' ? JSON.parse(r.file_paths) : r.file_paths,
    }));

    res.json({ success: true, requests });
  } catch (err) {
    console.error('❌ prescriptionRequest.getMine FAILED:', err.message);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

// ── Technician: doctor prescriptions on a visit ──────────────────────────────
// A doctor prescription (ip_prescription_requests) is uploaded from the
// customer dashboard without a booking. When a technician opens a booking,
// the visit's patients' still-pending requests — plus any already reviewed
// against this visit — are shown so the technician can review them on the
// spot. Reviewing never blocks Sample Collected (only test/package
// prescriptions in ip_booking_documents do).

// The bookings (and their patients) on the same visit as bookingId.
async function _visitBookings(bookingId) {
  const [rows] = await db.execute(
    `SELECT b.booking_id, b.patient_id
     FROM ip_bookings b
     JOIN ip_bookings p ON p.booking_id = ?
     WHERE (b.booking_id = p.booking_id
            OR (p.visit_group_id IS NOT NULL AND b.visit_group_id = p.visit_group_id))
       AND b.deleted_at IS NULL`,
    [bookingId]
  );
  return rows;
}

const _isMissingTable = (err) => err && (err.code === 'ER_NO_SUCH_TABLE' || err.errno === 1146);

// The live status column follows the admin panel's workflow (pending → called
// → booking_pending → converted) and has no 'reviewed' value, so a
// technician's review never changes status: it is recorded in reviewed_by /
// reviewed_at / converted_booking_id only. These statuses are still open.
const OPEN_STATUSES = ['pending', 'called', 'booking_pending'];
const OPEN_IN = OPEN_STATUSES.map((v) => `'${v}'`).join(', ');

// ── GET /api/prescription-requests/booking/:bookingId ────────────────────────
exports.getForBooking = async (req, res) => {
  const bookingId = Number(req.params.bookingId);
  try {
    const visit = await _visitBookings(bookingId);
    const patientIds = [...new Set(visit.map((r) => Number(r.patient_id)).filter(Boolean))];
    const bookingIds = visit.map((r) => Number(r.booking_id));
    if (patientIds.length === 0) return res.json({ success: true, requests: [] });

    const pIn = patientIds.map(() => '?').join(', ');
    const bIn = bookingIds.map(() => '?').join(', ');
    const [rows] = await db.execute(
      `SELECT r.request_id, r.patient_id, r.file_paths, r.notes, r.status,
              r.admin_notes, r.converted_booking_id, r.reviewed_at, r.created_at,
              p.patient_name
       FROM ip_prescription_requests r
       LEFT JOIN ip_patients p ON p.patient_id = r.patient_id
       WHERE r.patient_id IN (${pIn})
         AND ((r.status IN (${OPEN_IN}) AND r.reviewed_at IS NULL)
              OR r.converted_booking_id IN (${bIn}))
       ORDER BY r.created_at DESC
       LIMIT 20`,
      [...patientIds, ...bookingIds]
    );
    // The app reads status 'pending' as "still to review"; the admin panel's
    // own value is kept in lab_status.
    const requests = rows.map((r) => ({
      ...r,
      lab_status: r.status,
      status: r.reviewed_at != null || !OPEN_STATUSES.includes(r.status) ? 'reviewed' : 'pending',
      file_paths: typeof r.file_paths === 'string' ? JSON.parse(r.file_paths) : (r.file_paths ?? []),
    }));
    res.json({ success: true, requests });
  } catch (err) {
    if (_isMissingTable(err)) return res.json({ success: true, requests: [] });
    console.error('❌ prescriptionRequest.getForBooking FAILED:', err.message);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

// ── PATCH /api/prescription-requests/booking/:bookingId/:requestId/review ────
// Records this technician's review of a test prescription and links it to the
// patient's booking on this visit; status is left to the admin panel (see
// OPEN_STATUSES). Optional body.notes (max 500) goes to admin_notes. Safe to repeat.
exports.reviewForBooking = async (req, res) => {
  const bookingId = Number(req.params.bookingId);
  const requestId = Number(req.params.requestId);
  const notes = typeof req.body?.notes === 'string' && req.body.notes.trim()
    ? req.body.notes.trim().slice(0, 500) : null;
  try {
    const visit = await _visitBookings(bookingId);
    const [found] = await db.execute(
      `SELECT request_id, patient_id, status, converted_booking_id, reviewed_at
       FROM ip_prescription_requests WHERE request_id = ? LIMIT 1`,
      [requestId]
    );
    const reqRow = found[0];
    // Only a request of a patient on this visit; 404 so ids can't be probed.
    const visitRow = reqRow && visit.find((v) => Number(v.patient_id) === Number(reqRow.patient_id));
    const linkedHere = reqRow && visit.some((v) => Number(v.booking_id) === Number(reqRow.converted_booking_id));
    const open = reqRow && OPEN_STATUSES.includes(reqRow.status) && reqRow.reviewed_at == null;
    if (!visitRow || (!open && !linkedHere)) {
      return res.status(404).json({ success: false, message: 'Prescription not found' });
    }
    const bookingIdForPatient = Number(visitRow.booking_id);
    // Already reviewed (or converted by the admin team) for this visit: done.
    if (!open) {
      return res.json({ success: true, requestId, status: 'reviewed', bookingId: Number(reqRow.converted_booking_id) });
    }

    await db.execute(
      `UPDATE ip_prescription_requests
         SET reviewed_by = ?, reviewed_at = NOW(),
             converted_booking_id = ?, admin_notes = COALESCE(?, admin_notes)
       WHERE request_id = ?`,
      [req.user?.userId ?? req.user?.user_id ?? null, bookingIdForPatient, notes, requestId]
    );
    res.json({ success: true, requestId, status: 'reviewed', bookingId: bookingIdForPatient });
  } catch (err) {
    console.error('❌ prescriptionRequest.reviewForBooking FAILED:', err.message);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};
