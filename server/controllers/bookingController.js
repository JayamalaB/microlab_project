const crypto = require('crypto');
const db       = require('../config/db');
const settings = require('../config/settings');
const { calculateHomeCollectionProduct, FareCalculationError, resolveMainBranchId } = require('../services/fareCalculator');
const { syncBookingToClient } = require('../services/clientSync');
const { sendToBookingOwner, refLabelOf, refLabel } = require('../services/customerPush');
const { messaging } = require('../config/firebase');
const userSessions = require('../services/userSessions');
const { getSecret, refreshSecret } = require('../services/secretCache');
const { logAsmx } = require('../services/asmxLogger');
const fs    = require('fs');
const path  = require('path');
const https = require('https');

// ── Reports-screen debug log ──────────────────────────────────────────────────
const REPORTS_LOG = path.join(__dirname, '..', 'logs', 'reports_debug.log');
function logReports(msg) {
  const ist = new Date().toLocaleString('en-IN', { timeZone: 'Asia/Kolkata' });
  fs.appendFileSync(REPORTS_LOG, `[${ist}] ${msg}\n`, 'utf8');
}

// ── Refund log ────────────────────────────────────────────────────────────────
const REFUND_LOG = path.join(__dirname, '..', 'logs', 'refund.log');
function logRefund(msg) {
  const ist = new Date().toLocaleString('en-IN', { timeZone: 'Asia/Kolkata' });
  const line = `[${ist}] ${msg}\n`;
  process.stdout.write(line);
  fs.appendFileSync(REFUND_LOG, line, 'utf8');

}

// ── Notification log ──────────────────────────────────────────────────────────
const NOTIFY_LOG = path.join(__dirname, '..', 'logs', 'notify.log');
function logNotify(msg) {
  const ist = new Date().toLocaleString('en-IN', { timeZone: 'Asia/Kolkata' });
  const line = `[${ist}] ${msg}\n`;
  process.stdout.write(line);
  fs.appendFileSync(NOTIFY_LOG, line, 'utf8');
}

// ── Preferred technician log ──────────────────────────────────────────────────
const PREFERRED_LOG = path.join(__dirname, '..', 'logs', 'preferred.log');
function logPreferred(msg) {
  const ist = new Date().toLocaleString('en-IN', { timeZone: 'Asia/Kolkata' });
  const line = `[${ist}] ${msg}\n`;
  process.stdout.write(line);
  fs.appendFileSync(PREFERRED_LOG, line, 'utf8');
}

// ── Booking log ───────────────────────────────────────────────────────────────
const BOOKING_LOG = path.join(__dirname, '..', 'logs', 'booking.log');
function blog(msg) {
  const ist = new Date().toLocaleString('en-IN', { timeZone: 'Asia/Kolkata' });
  const line = `[${ist}] ${msg}\n`;
  process.stdout.write(line);
  fs.appendFileSync(BOOKING_LOG, line, 'utf8');
}
const { triggerScheduledDispatch, freeTechnician, unassignAndRedispatch, stopDispatch, endSearch, redispatchBooking } = require('../socket/bookingSocket');
const { recordServingBranch, technicianBranchId, formatDifference } = require('../services/dispatchDistance');
const serviceCharge = require('../services/serviceCharge');
const { checkItemPrices } = require('../services/itemPrices');
const { verifyRazorpayPayment } = require('../services/razorpayVerify');
const { captureRazorpayPayment } = require('../services/razorpayCapture');
const { releaseSlotIfUnused, moveBookingToSlot } = require('../services/slotChange');
const assignHistory = require('../services/assignHistory');

// ── Razorpay capture (web checkout.js leaves payments as "Authorized") ─────────
// Fire-and-forget: never blocks the booking flow. Mobile SDK auto-captures,
// but checkout.js on web requires an explicit server-side capture call.

let _io = null;
exports.setIo = (io) => { _io = io; };

const SLOT_TAKEN_MESSAGE = 'This time was just booked by someone else. Please choose another time.';

// GET /api/bookings/slot-status/:availableSlotId — asked just before opening
// Razorpay, so a customer isn't sent to pay for a time that has gone.
exports.getSlotStatus = async (req, res) => {
  try {
    const [[slot]] = await db.execute(
      'SELECT is_available FROM ip_available_slots WHERE available_slot_id = ?',
      [req.params.availableSlotId]
    );
    res.json({ success: true, available: Number(slot?.is_available) === 1 });
  } catch (err) {
    console.error('❌ getSlotStatus FAILED:', err.message);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

function _pushToPatient(bookingId, event, payload) {
  if (!_io) return;
  _io.to(String(bookingId)).emit(event, payload);
}

// ── POST /api/bookings ─────────────────────────────────────────────────────────
exports.createBooking = async (req, res) => {
  blog('\n🔵 [CREATE BOOKING] ─────────────────────────────');
  blog('📥 Request body: ' + JSON.stringify(req.body));

  const clientId = req.user.client_id;
  const userId   = req.user.user_id;

  const {
    patientId,
    patientIdRef      = null,
    bookingType       = 'home_collection',
    discountAmount    = 0,
    sourceChannel     = 'mobile_app',
    notes             = null,
    items             = [],
    branchId          = null,
    collectionDate    = null,
    availableSlotId   = null,
    collectionAddress = null,
    collectionPincode = null,
    collectionCity      = null,
    collectionLatitude  = null,
    collectionLongitude = null,
    paymentType       = 'pay_later',
    razorpayPaymentId = null,
    razorpayOrderId          = null,
    doctorName               = null,
    preferredTechnicianId    = null,
  } = req.body;
  // Recomputed server-side below from the checked item prices and the
  // authoritative fare, never trusted as sent.
  let totalAmount = 0;

  if (!patientId) {
    return res.status(400).json({ success: false, message: 'patientId is required' });
  }

  // Pickup coordinates are required to price a Home Collection booking
  // (Branch → Customer distance) — checked before any DB work starts, same
  // as the patientId check above.
  if (bookingType === 'home_collection' && (collectionLatitude == null || collectionLongitude == null)) {
    return res.status(422).json({ success: false, message: 'Collection location is required for Home Collection bookings' });
  }

  const isPaid     = paymentType === 'full' && razorpayPaymentId;
  const txPaymentType = isPaid ? 'RAZORPAY' : 'PAY_LATER';

  // Future-date bookings are held until the cron scheduler fires dispatch
  const todayIST      = new Date().toLocaleDateString('en-CA', { timeZone: 'Asia/Kolkata' });
  const bookingStatus = (collectionDate && collectionDate > todayIST) ? 'scheduled' : 'pending';

  blog(`👤 client_id=${clientId} | patient_id=${patientId} | type=${bookingType} | total=₹${totalAmount} | payment=${paymentType} | status=${bookingStatus}`);
  if (bookingType === 'home_collection' && !branchId) {
    blog('⚠️  [CREATE BOOKING] home_collection booking received with NO branchId — branch auto-detection may not have completed before checkout');
  } else if (bookingType === 'home_collection') {
    blog(`🏥 [CREATE BOOKING] branchId=${branchId} (home collection)`);
  }

  const conn = await db.getConnection();
  try {
    await conn.beginTransaction();

    const prices = await checkItemPrices(conn, items);
    if (!prices.ok) {
      await conn.rollback();
      return res.status(409).json({ success: false, message: prices.message });
    }

    // Calculate Home Collection service charge at booking time:
    // resolve nearest branch → its main branch → distance round trip → ip_products lookup.
    let homeCollectionFare = null;
    if (bookingType === 'home_collection' && branchId) {
      try {
        const mainBranchId = await resolveMainBranchId(branchId, conn);
        homeCollectionFare = await calculateHomeCollectionProduct({
          branchId: mainBranchId,
          pickupLat: collectionLatitude,
          pickupLng: collectionLongitude,
          dbConn: conn,
        });
        blog(`💰 [CREATE BOOKING] fare calculated: branchId=${branchId}→mainBranchId=${mainBranchId} distanceKm=${homeCollectionFare.distanceKm} fare=₹${homeCollectionFare.finalFare}`);
      } catch (err) {
        if (err instanceof FareCalculationError) {
          blog(`⚠️  [CREATE BOOKING] fare calculation failed: ${err.code} — ${err.message}`);
        } else {
          throw err;
        }
      }
    }

    const itemsTotal = items.reduce((sum, item) => sum + (Number(item.finalPrice) || 0), 0);
    totalAmount = Number((itemsTotal + (homeCollectionFare?.finalFare ?? 0)).toFixed(2));

    // Pay-now: the customer authorised this payment before this request was
    // sent. It is only taken (captured) after the booking is saved, so if
    // anything here disagrees nothing is charged and Razorpay releases it.
    let verifiedPayment = null;
    if (isPaid) {
      verifiedPayment = await verifyRazorpayPayment(razorpayPaymentId, { amount: totalAmount, checkReuse: true });
      if (!verifiedPayment.ok) {
        await conn.rollback();
        return res.status(402).json({ success: false, message: verifiedPayment.message });
      }
    }

    const amountPaid = isPaid ? totalAmount : 0;
    const amountDue  = isPaid ? 0 : totalAmount;

    // Resolve patient_id_ref from ip_patients
    let resolvedPatientIdRef = patientIdRef ?? null;
    const [[patientRow]] = await conn.execute(
      `SELECT patient_id_ref, client_id FROM ip_patients WHERE patient_id = ? LIMIT 1`,
      [patientId]
    );
    if (patientRow?.client_id != null && patientRow.client_id !== clientId) {
      await conn.rollback();
      return res.status(403).json({ success: false, message: 'This patient is not on your account' });
    }
    if (patientRow?.patient_id_ref) resolvedPatientIdRef = patientRow.patient_id_ref;
    blog(`👤 patientId=${patientId} → patient_id_ref=${resolvedPatientIdRef}`);

    // Resolve slot → get lab_slot_id / technician_slot_id from ip_available_slots
    let labSlotId  = null;
    let techSlotId = null;
    if (availableSlotId) {
      const [[avSlot]] = await conn.execute(
        `SELECT lab_slot_id, technician_slot_id, booking_type
         FROM ip_available_slots WHERE available_slot_id = ?`,
        [availableSlotId]
      );
      if (avSlot) {
        labSlotId  = avSlot.lab_slot_id  ?? null;
        techSlotId = avSlot.technician_slot_id ?? null;
      }
      blog(`🗓  available_slot_id=${availableSlotId} → lab_slot_id=${labSlotId} tech_slot_id=${techSlotId}`);
    }

    // 1. Master booking record (product_id updated after items loop). The
    // reference is derived from the row's own auto-increment id (assigned
    // atomically by the database — two concurrent inserts can never receive
    // the same one) instead of Date.now(), which two requests landing in
    // the same millisecond could collide on. See the load-testing report's
    // LT-002 finding for the real, reproduced defect this replaces.
    const [bResult] = await conn.execute(
      `INSERT INTO ip_bookings
         (booking_ref, client_id, branch_id, booking_date, lab_slot_id, available_slot_id,
          booking_type, status, total_amount, discount_amount,
          amount_paid, amount_due,
          source_channel, notes, referring_doctor, collection_address, postal_code, city,
          collection_latitude, collection_longitude,
          home_collection_fare, home_collection_distance_km, service_charge_product_id,
          patient_id, patient_id_ref, product_id,
          payment_status, start_datetime, end_datetime, created_by, created_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, NOW(), NOW(), ?, NOW())`,
      [null, clientId, branchId ?? null, collectionDate ?? null, labSlotId ?? null, availableSlotId ?? null,
       bookingType, bookingStatus, totalAmount, discountAmount ?? 0, amountPaid, amountDue,
       sourceChannel, notes ?? null, doctorName ?? null,
       collectionAddress ?? null, collectionPincode ?? null, collectionCity ?? null,
       collectionLatitude ?? null, collectionLongitude ?? null,
       homeCollectionFare?.finalFare ?? null, homeCollectionFare?.distanceKm ?? null, homeCollectionFare?.product?.product_id ?? null,
       patientId, resolvedPatientIdRef,
       isPaid ? 'paid' : 'unpaid',
       userId ?? null]
    );
    const bookingId  = bResult.insertId;
    // booking_ref = booking_id + a fixed offset (ip_settings key
    // 'booking_ref_offset', set once by change_booking_ref_to_sequential.sql
    // so the earliest existing booking landed on exactly 100000001) — a
    // plain sequential number, not the old BK-XXXXXX format. Still derived
    // from booking_id's own AUTO_INCREMENT, so it keeps the exact same
    // atomicity/uniqueness guarantee that format already relied on (see the
    // LT-002 comment history on why deriving from a real DB auto-increment,
    // rather than e.g. Date.now(), matters here).
    const bookingRef = String(bookingId + parseInt(settings.get('booking_ref_offset', '0'), 10));
    await conn.execute('UPDATE ip_bookings SET booking_ref = ? WHERE booking_id = ?', [bookingRef, bookingId]);
    blog(`✅ ip_bookings inserted → booking_id=${bookingId} ref=${bookingRef} branch_id=${branchId ?? 'NULL'}`);
    if (bookingType === 'home_collection' && !homeCollectionFare) {
      // Fare calculation failed at booking time — fall back to on-the-spot collection.
      const sc = await serviceCharge.markPending(conn, bookingId);
      blog(`💰 [CREATE BOOKING] fare unavailable at booking — ${sc.skipped ? `not marked: ${sc.skipped}` : 'pending until a technician accepts'}`);
    }

    // 2. Patient → booking link
    await conn.execute(
      `INSERT INTO ip_patient_bookings (booking_id, patient_id, patient_ref, created_at)
       VALUES (?, ?, ?, NOW())`,
      [bookingId, patientId, resolvedPatientIdRef]
    );

    // 3. Line items (tests / packages)
    const bookingItemsInserted = [];
    for (const item of items) {
      const rawId = item.packageId ? Number(item.packageId) : null;

      let validProductId = 0;
      let productName    = null;
      let docRequired    = false;
      if (rawId) {
        const [pkgCheck] = await conn.execute(
          'SELECT product_id, product_name, document_required FROM ip_products WHERE product_id = ? LIMIT 1',
          [rawId]
        );
        if (pkgCheck.length > 0) {
          validProductId = rawId;
          productName    = pkgCheck[0].product_name ?? null;
          const rawDocReq = pkgCheck[0].document_required;
          docRequired    = rawDocReq === 1 || rawDocReq === '1' || rawDocReq === 'yes';
        } else {
          console.log(`⚠️  product_id=${rawId} not found in ip_products — storing 0`);
        }
      }

      const unitPrice  = item.originalPrice ?? item.finalPrice ?? 0;
      const finalPrice = item.finalPrice ?? 0;
      const [biResult] = await conn.execute(
        `INSERT INTO ip_booking_items
           (booking_id, product_id, product_name_snapshot, patient_id, unit_price, final_price, added_by_role, added_by_user_id, created_at)
         VALUES (?, ?, ?, ?, ?, ?, 'customer', ?, NOW())`,
        [bookingId, validProductId, productName, patientId, unitPrice, finalPrice, req.user.user_id]
      );
      bookingItemsInserted.push({ bookingItemId: biResult.insertId, productId: validProductId, docRequired, finalPrice });
      console.log(`✅ ip_booking_items inserted → id=${biResult.insertId} product_id=${validProductId} unit=₹${unitPrice} final=₹${finalPrice}`);
    }

    // Update product_id in ip_bookings — use single item's id, 0 for multi-product
    const singleItem = bookingItemsInserted.length === 1 ? bookingItemsInserted[0] : null;
    if (singleItem && singleItem.productId) {
      await conn.execute(
        'UPDATE ip_bookings SET product_id = ? WHERE booking_id = ?',
        [singleItem.productId, bookingId]
      );
    }

    // 4. Mark this slot row as booked + increment booked count
    if (availableSlotId) {
      // The is_available check is what stops two customers booking one time:
      // only one of these updates can change the row.
      const [claimed] = await conn.execute(
        'UPDATE ip_available_slots SET is_available = 0, updated_at = NOW() WHERE available_slot_id = ? AND is_available = 1',
        [availableSlotId]
      );
      if (claimed.affectedRows === 0) {
        await conn.rollback();
        return res.status(409).json({ success: false, code: 'SLOT_TAKEN', message: SLOT_TAKEN_MESSAGE });
      }
      console.log(`🔒 available_slot_id=${availableSlotId} marked unavailable`);
    }
    if (labSlotId) {
      await conn.execute(
        'UPDATE ip_lab_slots SET booked_count = booked_count + 1 WHERE lab_slot_id = ?',
        [labSlotId]
      );
    } else if (techSlotId) {
      await conn.execute(
        'UPDATE ip_technician_slots SET booked_count = booked_count + 1 WHERE tech_slot_id = ?',
        [techSlotId]
      );
    }

    // 5. Payment transaction record
    const txnRef = `TXN${Date.now()}`;
    await conn.execute(
      `INSERT INTO ip_payment_transactions
         (transaction_ref, booking_id, patient_id, payment_type,
          gross_amount, discount_amount, net_amount, amount_paid, amount_due,
          currency, payment_status, transaction_status, is_refund,
          gateway_transaction_id, gateway_order_id, gateway_status, paid_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'INR', ?, ?, 0, ?, ?, ?, ?)`,
      [txnRef, bookingId, patientId, txPaymentType,
       totalAmount, discountAmount ?? 0, totalAmount - (discountAmount ?? 0),
       amountPaid, amountDue,
       isPaid ? 'paid'      : 'pending',
       isPaid ? 'completed' : 'pending',
       razorpayPaymentId ?? null,
       razorpayOrderId   ?? null,
       isPaid ? 'success' : null,
       isPaid ? new Date() : null]
    );
    console.log(`✅ ip_payment_transactions inserted — ref=${txnRef}`);

    // 6. Confirm booking immediately for paid same-day orders only.
    //    Scheduled (future-date) bookings stay 'scheduled' until the cron dispatches them.
    if (isPaid && bookingStatus !== 'scheduled') {
      await conn.execute(
        `UPDATE ip_bookings SET status = 'confirmed', updated_at = NOW() WHERE booking_id = ?`,
        [bookingId]
      );
    }

    await conn.commit();
    blog(`🎉 Booking created — booking_id=${bookingId} ref=${bookingRef}`);
    blog('─────────────────────────────────────────────────');

    if (isPaid && razorpayPaymentId) captureRazorpayPayment(razorpayPaymentId, verifiedPayment.amount);

    // Assignment history: the booking exists, no technician yet.
    await assignHistory.logCreated([bookingId], userId);

    // If customer chose a preferred technician: assign directly, skip dispatch.
    let preferredAssigned = false;
    logPreferred(`─── booking_id=${bookingId} ref=${bookingRef} preferredTechnicianId=${preferredTechnicianId} bookingType=${bookingType}`);
    if (preferredTechnicianId && bookingType === 'home_collection') {
      logPreferred(`Step 1 — entering preferred assignment block`);
      try {
        const techId = parseInt(preferredTechnicianId, 10);
        logPreferred(`Step 2 — parsed techId=${techId} isInt=${Number.isInteger(techId)}`);
        if (Number.isInteger(techId) && techId > 0) {
          // Log technician name at selection time
          try {
            const [[techRow]] = await db.execute(
              `SELECT u.user_name FROM ip_technicians t LEFT JOIN ip_users u ON u.user_id = t.user_id WHERE t.technician_id = ? LIMIT 1`,
              [techId]
            );
            const techName = techRow?.user_name || '(name not found)';
            logPreferred(`Customer selected technician — id=${techId} name="${techName}" booking_id=${bookingId} ref=${bookingRef}`);
            console.log(`[PREFERRED_TECH] Customer selected technician id=${techId} name="${techName}" for booking_id=${bookingId}`);
          } catch (nameErr) {
            logPreferred(`Name lookup failed — ${nameErr.message}`);
          }
          logPreferred(`Step 3 — assigning (same records as a technician accept)`);
          await _assignPreferredTechnician([bookingId], techId, { changedBy: userId });
          preferredAssigned = true;
          blog(`👷 Preferred technician assigned — booking_id=${bookingId} technician_id=${techId}`);

          // Tell the technician (fire-and-forget) — technician app's own token.
          _notifyPreferredAssignment(techId, bookingId)
            .then((r) => {
              logPreferred(`Step 6 — push ${r.sent ? 'sent ✅' : `skipped (${r.reason})`}`);
              if (r.sent) blog(`📲 Push sent to preferred technician — technician_id=${techId} booking_id=${bookingId}`);
            })
            .catch((e) => logPreferred(`Step 6 — push error — ${e.message}`));
        } else {
          logPreferred(`Step 2b — invalid techId, skipping`);
        }
      } catch (assignErr) {
        logPreferred(`Assignment error — ${assignErr.message}\n${assignErr.stack}`);
        blog(`⚠️  Preferred technician assign failed — ${assignErr.message}`);
      }
    } else {
      logPreferred(`Skipped — preferredTechnicianId=${preferredTechnicianId} bookingType=${bookingType}`);
    }

    // Sync all bookings to client server regardless of payment status (fire-and-forget)
    syncBookingToClient(bookingId, {
      mobile: req.user.mobile,
      type:   req.user.user_type ?? 'customer',
      action: 'new_booking',
    }).catch(err => console.error('[clientSync] unhandled:', err.message));

    res.status(201).json({
      success:          true,
      bookingId,
      bookingRef,
      isScheduled:      bookingStatus === 'scheduled',
      preferredAssigned,
      bookingItems: bookingItemsInserted.map(i => ({
        bookingItemId: i.bookingItemId,
        productId:     i.productId,
        docRequired:   i.docRequired,
      })),
    });
  } catch (err) {
    await conn.rollback();
    if (err instanceof FareCalculationError) {
      // PRODUCT_NOT_FOUND means the fare system isn't configured for this distance (503).
      // Everything else (missing/invalid coordinates, branch location unavailable) is a
      // request-level problem (422).
      const status = err.code === 'PRODUCT_NOT_FOUND' ? 503 : 422;
      blog(`❌ [CREATE BOOKING] fare calculation failed — code=${err.code} ${err.message}`);
      res.status(status).json({ success: false, code: err.code, message: err.message });
    } else {
      blog(`❌ createBooking FAILED — ${err.message}`);
      res.status(500).json({
        success: false,
        message: 'Server error',
        detail:   err.message,
        sqlState: err.sqlState,
        code:     err.code,
      });
    }
  } finally {
    conn.release();
  }
};

// ── GET /api/bookings/fare-quote ────────────────────────────────────────────────
// Pre-confirm Home Collection fare display — checkout_screen.dart calls this
// once branchId + pickup coordinates are known (same inputs createBooking
// itself independently recomputes at confirmation time — see that function's
// own fare-calculation block for why it isn't simply trusted from here).
exports.getHomeCollectionFareQuote = async (req, res) => {
  const branchId  = req.query.branchId ? Number(req.query.branchId) : null;
  const pickupLat = req.query.lat != null ? Number(req.query.lat) : null;
  const pickupLng = req.query.lng != null ? Number(req.query.lng) : null;

  if (!branchId) {
    return res.status(422).json({ success: false, message: 'branchId is required' });
  }

  try {
    const mainBranchId = await resolveMainBranchId(branchId);
    const result = await calculateHomeCollectionProduct({ branchId: mainBranchId, pickupLat, pickupLng });
    res.json({
      success: true,
      fare: {
        distanceKm:  result.distanceKm,
        doubledKm:   result.doubledKm,
        finalFare:   result.finalFare,
        productName: result.product.product_name,
        testCode:    result.product.test_code,
        productId:   result.product.product_id,
      },
    });
  } catch (err) {
    if (err instanceof FareCalculationError) {
      const status = err.code === 'PRODUCT_NOT_FOUND' ? 503 : 422;
      return res.status(status).json({ success: false, code: err.code, message: err.message });
    }
    console.error('❌ [FARE QUOTE] failed:', err.message);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

// ── GET /api/bookings/mine ─────────────────────────────────────────────────────
exports.getMyBookings = async (req, res) => {
  const clientId  = req.user.client_id;
  const patientId = req.user.id;
  console.log(`\n🔍 [GET MY BOOKINGS] client_id=${clientId} patient_id=${patientId}`);
  try {
    const [rows] = await db.execute(
      `SELECT
         b.booking_id              AS booking_id_num,
         b.booking_ref,
         b.reference_no,
         b.visit_group_id,
         b.reschedule_count,
         b.status                  AS booking_status,
         b.booking_type,
         b.booking_date            AS collection_date,
         b.total_amount,
         b.additional_charge_amount,
         b.additional_charge_reason,
         b.discount_amount,
         b.technician_discount_amount,
         b.technician_discount_reason,
         b.refund_amount,
         b.refund_status,
         (SELECT COALESCE(SUM(pt.amount_paid), 0)
          FROM ip_payment_transactions pt
          WHERE pt.booking_id = b.booking_id
            AND pt.is_refund = 1
            AND (pt.gateway_status = 'refunded' OR pt.transaction_status = 'completed')
         ) AS actual_refund_amount,
         b.created_at,
         b.branch_id,
         b.patient_id,
         b.collection_address,
         b.postal_code             AS collection_pincode,
         b.city                    AS collection_city,
         b.notes                   AS collection_notes,
         b.referring_doctor        AS doctor_name,
         -- Service charge collected on the spot: shown once it is in the bill
         -- (technician arrived, status 'applied'); bookings from before this
         -- change (status NULL) show their booking-time charge as before.
         CASE WHEN b.service_charge_status IS NULL OR b.service_charge_status = 'applied'
              THEN sc_p.product_name END AS service_charge_product_name,
         b.service_charge_status,
         b.service_charge_km,
         b.home_collection_distance_km,
         br.branch_name            AS branch_name,
         br.branch_address         AS branch_address,
         br.branch_city            AS branch_location,
         br.branch_pincode         AS branch_pincode,
         pat.patient_name          AS patient_name,
         pat.patient_mobile        AS patient_mobile,
         TIME_FORMAT(av.slot_time, '%h:%i %p') AS slot_time_formatted,
         COALESCE(bpt.payment_status,
           IF(bpt.transaction_status='completed','paid','pending')) AS payment_status,
         bpt.payment_mode,
         b.amount_paid,
         b.amount_due,
         (SELECT bd.doc_status
          FROM ip_booking_documents bd
          WHERE bd.booking_id = b.booking_id AND bd.file_description = 'prescription'
          ORDER BY bd.created_at DESC LIMIT 1) AS prescription_status,
         (SELECT JSON_ARRAYAGG(bd.file_path)
          FROM ip_booking_documents bd
          WHERE bd.booking_id = b.booking_id AND bd.file_description = 'prescription') AS presc_image_url,
         GROUP_CONCAT(
           CASE WHEN bi.booking_item_id IS NOT NULL
           THEN CONCAT(
             IFNULL(bi.product_id, '0'),                                          ':::',
             IFNULL(bi.product_name_snapshot, IFNULL(pkg.product_name, 'Test')), ':::',
             IFNULL(bi.final_price, '0'),                                         ':::',
             'test',                                                               ':::',
             IFNULL(pkg.pre_instructions, '')
           ) END
           ORDER BY bi.booking_item_id SEPARATOR '|||'
         ) AS test_items,
         SUM(bi.final_price) AS items_total,
         tc.technician_id,
         tc.collection_status,
         tc.collection_latitude,
         tc.collection_longitude,
         tc.assigned_at,
         tc.en_route_at,
         tc.arrived_at,
         tc.collected_at,
         tc.completed_at,
         u.user_name        AS tech_name,
         u.user_mobile_no   AS tech_mobile,
         tech.tech_photo    AS tech_photo,
         f.overall_rating,
         f.feedback_comments,
         (SELECT tr.report_url
          FROM ip_test_results tr
          WHERE tr.booking_id = b.booking_id
            AND tr.result_status = 'released'
            AND tr.report_url IS NOT NULL
          LIMIT 1) AS report_url,
         (SELECT COUNT(*)
          FROM ip_test_results tr
          WHERE tr.booking_id = b.booking_id
            AND tr.result_status = 'released') AS released_results_count,
         (SELECT COUNT(*)
          FROM ip_booking_test_status bts
          WHERE bts.booking_id = b.booking_id
            AND bts.report_status = 'report_ready') AS asmx_report_count
       FROM (
         -- Candidate booking_ids this account is allowed to see, computed
         -- FIRST and cheaply — client_id=? and patient_id=? are each a
         -- single indexable condition on their own table (idx_bookings_client,
         -- idx_pb_patient), UNIONed (deduping any booking that matches both,
         -- e.g. the account holder viewing their own "self" patient record)
         -- into a small candidate set before any of the heavy joins below
         -- ever run. Same two ownership rules as before (own account's
         -- bookings, or any booking this specific patient is linked to via
         -- ip_patient_bookings — the family/sibling-booking case), just
         -- computed separately instead of as one OR across two tables.
         --
         -- Why this replaces the old 'client_id = ? OR booking_id IN
         -- (subquery on a different table)' form: that shape is a real,
         -- confirmed MariaDB planner limitation — real EXPLAIN showed it
         -- scanning every row of ip_bookings (type: index, rows: 5574,
         -- Using temporary; Using filesort) even with idx_bookings_client
         -- listed as a possible key, because the optimizer can't combine an
         -- OR across two different tables into a single indexed access path.
         -- This form lets each branch use its own index directly, and the
         -- outer join below only ever touches this account's own candidate
         -- rows via ip_bookings' PRIMARY KEY — cost scales with how many
         -- bookings THIS account has, never with the whole table. Verified
         -- byte-for-byte equivalent output (same rows, same field values,
         -- no duplicates) against the original query across a heavy
         -- customer (94 bookings), a sparse one (1 booking), a family-
         -- booking customer, and a nonexistent/empty one before this change
         -- was made.
         SELECT bb.booking_id FROM ip_bookings bb WHERE bb.client_id = ?
         UNION
         SELECT pb.booking_id FROM ip_patient_bookings pb WHERE pb.patient_id = ?
       ) AS my_booking_ids
       INNER JOIN ip_bookings b ON b.booking_id = my_booking_ids.booking_id
       LEFT JOIN ip_patients pat       ON pat.patient_id  = b.patient_id
       LEFT JOIN ip_branches br        ON br.branch_id    = b.branch_id
       LEFT JOIN ip_available_slots av   ON av.available_slot_id = b.available_slot_id
       LEFT JOIN ip_booking_items bi   ON bi.booking_id   = b.booking_id AND bi.removed_at IS NULL
       LEFT JOIN ip_products pkg       ON pkg.product_id  = bi.product_id
       LEFT JOIN ip_payment_transactions bpt
         ON bpt.transaction_id = (
           SELECT t2.transaction_id FROM ip_payment_transactions t2
           WHERE t2.booking_id = b.booking_id AND (t2.is_refund = 0 OR t2.is_refund IS NULL)
           ORDER BY t2.created_at DESC LIMIT 1
         )
       LEFT JOIN ip_technician_collection tc ON tc.booking_id = b.booking_id
       LEFT JOIN ip_technicians tech ON tech.technician_id = tc.technician_id
       LEFT JOIN ip_users u          ON u.user_id = tech.user_id
       LEFT JOIN ip_feedback f        ON f.booking_id = b.booking_id
       LEFT JOIN ip_products sc_p    ON sc_p.product_id = b.service_charge_product_id
       WHERE b.deleted_at IS NULL
       GROUP BY b.booking_id
       ORDER BY b.created_at DESC
       LIMIT 50`,
      [clientId, patientId]
    );
    console.log(`✅ Found ${rows.length} booking(s) for client ${clientId}`);

    // ── Reports-screen debug ─────────────────────────────────────────────────
    const reportableRows = rows.filter(r => r.report_url || parseInt(r.released_results_count || 0) > 0);
    logReports(`━━━ getMyBookings  client=${clientId} patient=${patientId} ━━━`);
    logReports(`  Total bookings returned : ${rows.length}`);
    logReports(`  With results (→ Reports): ${reportableRows.length}`);
    logReports(`  All statuses            : ${[...new Set(rows.map(r => r.booking_status))].join(', ') || '(none)'}`);

    rows.forEach((r, i) => {
      const serviceCharge = parseFloat(r.total_amount || 0) - parseFloat(r.items_total || 0);
      const hasReportUrl  = !!r.report_url;
      const releasedCount = parseInt(r.released_results_count || 0);
      const goesToReports = hasReportUrl || releasedCount > 0;
      const reason = goesToReports
        ? (hasReportUrl ? 'has report_url' : `${releasedCount} released result(s)`)
        : 'no report_url, no released results';
      logReports(
        `  [${i + 1}] ${r.booking_ref || r.booking_id_num}` +
        `  status=${r.booking_status}` +
        `  type=${r.booking_type}` +
        `  → reports=${goesToReports ? `YES ✅ (${reason})` : `NO  ❌  (${reason})`}`
      );
      logReports(
        `       total=${r.total_amount}  items_total=${r.items_total}` +
        `  service_charge=${serviceCharge.toFixed(2)}` +
        `  payment_status=${r.payment_status || '(none)'}`
      );
      logReports(
        `       report_url=${r.report_url ? `PRESENT → ${r.report_url}` : 'NULL'}` +
        `  released_results=${releasedCount}` +
        `  collection_status=${r.collection_status || '(none)'}`
      );
      const testSummary = (r.test_items || '')
        .split('|||')
        .filter(Boolean)
        .map(t => { const p = t.split(':::'); return p[1] || p[0]; })
        .join(', ');
      logReports(`       tests=[${testSummary || '(none)'}]`);
    });

    if (reportableRows.length === 0) {
      logReports(`  ⚠️  No bookings with released results — reports screen will show empty state`);
    }
    logReports('');
    // ── end reports debug ────────────────────────────────────────────────────

    const maxHome = parseInt(settings.get('reschedule_max_count_home', '2'), 10);
    const maxLab  = parseInt(settings.get('reschedule_max_count_lab',  '2'), 10);
    rows.forEach(r => {
      const max = r.booking_type === 'home_collection' ? maxHome : maxLab;
      r.can_reschedule = (r.reschedule_count ?? 0) < max;
    });

    res.json({ success: true, bookings: rows });
  } catch (err) {
    console.error('❌ getMyBookings FAILED:', err.message);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

// Once the technician has started the journey the customer can't cancel —
// checked on both ip_bookings.status and the technician's step.
// 'collected' = the older value of sample_collected.
const CANCEL_BLOCKED_FROM_EN_ROUTE = [
  'en_route', 'arrived', 'collection_started', 'sample_collected', 'collected', 'otp_verified',
  'all_collected', 'handed_to_lab_pending', 'handed_to_lab', 'completed',
];

// ── POST /api/bookings/:bookingId/cancel ──────────────────────────────────────
exports.cancelBooking = async (req, res) => {
  const clientId  = req.user.client_id;
  const patientId = req.user.id;
  const bookingId = parseInt(req.params.bookingId, 10);
  const { reason } = req.body;

  try {
    const allowedBookingStatuses    = settings.getList('cancel_allowed_booking_statuses',    ['pending', 'scheduled', 'confirmed', 'assigned']);
    const allowedCollectionStatuses = settings.getList('cancel_allowed_collection_statuses', ['assigned']);
    const chargeStatuses            = settings.getList('cancel_charge_trigger_statuses',     ['arrived']);
    const serviceCharge             = parseFloat(settings.get('cancel_service_charge_amount', '0')) || 0;
    const cutoffMinutes             = parseInt(settings.get('cancel_cutoff_minutes', '0'), 10) || 0;

    // Verify booking ownership
    const [[booking]] = await db.execute(
      `SELECT b.booking_id, b.booking_ref, b.status, b.booking_type, b.total_amount, b.available_slot_id, b.booking_date,
              b.patient_id, b.visit_group_id,
              COALESCE(b.amount_paid, 0) AS amount_paid,
              COALESCE((SELECT SUM(bi.final_price) FROM ip_booking_items bi WHERE bi.booking_id = b.booking_id AND bi.removed_at IS NULL), 0) AS items_total
       FROM ip_bookings b
       WHERE b.booking_id = ?
         AND (b.client_id = ? OR b.patient_id = ?)
         AND b.deleted_at IS NULL
       LIMIT 1`,
      [bookingId, clientId, patientId]
    );

    if (!booking) {
      return res.status(404).json({ success: false, message: 'Booking not found' });
    }

    // Fixed rule (not a setting): once the technician is on the way, the
    // customer can't cancel.
    if (CANCEL_BLOCKED_FROM_EN_ROUTE.includes(booking.status)) {
      return res.status(400).json({ success: false, code: 'TECHNICIAN_ON_THE_WAY', message: 'Your phlebotomist is already on the way, so this booking can\'t be cancelled now.' });
    }

    if (!allowedBookingStatuses.includes(booking.status)) {
      return res.status(400).json({ success: false, message: `Cannot cancel a booking with status: ${booking.status}` });
    }

    // Enforce slot cutoff if configured
    if (cutoffMinutes > 0 && booking.available_slot_id) {
      const [[slot]] = await db.execute(
        `SELECT slot_time FROM ip_available_slots WHERE available_slot_id = ?`,
        [booking.available_slot_id]
      );
      if (slot) {
        const slotDate         = new Date(booking.booking_date);
        const [h, m]           = slot.slot_time.split(':');
        slotDate.setUTCHours(parseInt(h, 10) - 5, parseInt(m, 10) - 30, 0, 0); // IST → real instant
        const minutesUntilSlot = (slotDate - Date.now()) / 60000;
        if (minutesUntilSlot < cutoffMinutes) {
          return res.status(400).json({
            success: false,
            message: `Cancellation is not allowed within ${cutoffMinutes} minutes of the slot time`,
          });
        }
      }
    }

    // Technician collection checks only apply to home collection
    const isHomeCollection = booking.booking_type === 'home_collection';
    let tc = null;
    if (isHomeCollection) {
      const [[row]] = await db.execute(
        `SELECT collection_status, arrived_at, technician_id FROM ip_technician_collection WHERE booking_id = ? LIMIT 1`,
        [bookingId]
      );
      tc = row ?? null;
      if (tc && CANCEL_BLOCKED_FROM_EN_ROUTE.includes(tc.collection_status)) {
        return res.status(400).json({ success: false, code: 'TECHNICIAN_ON_THE_WAY', message: 'Your phlebotomist is already on the way, so this booking can\'t be cancelled now.' });
      }
      if (tc && !allowedCollectionStatuses.includes(tc.collection_status)) {
        return res.status(400).json({ success: false, message: 'Cannot cancel — sample collection has already started' });
      }
    }

    // Calculate refund
    const amountPaid           = parseFloat(booking.amount_paid) || 0;
    const techHasArrived       = isHomeCollection && tc && chargeStatuses.includes(tc.collection_status);
    const bookingServiceCharge = Math.max(0, parseFloat(booking.total_amount) - parseFloat(booking.items_total));

    // For family bookings: if this booking carries the service charge and a sibling
    // is still active, retain the charge and transfer it to the sibling's total —
    // the technician is still visiting for them. Last member to cancel gets a full refund.
    logRefund(`[transfer-check] booking_id=${bookingId} visit_group_id=${booking.visit_group_id ?? 'NULL'} bookingServiceCharge=₹${bookingServiceCharge}`);
    let siblingToTransfer = null;
    let inheritedChargeOriginalPayer = null;
    if (booking.visit_group_id && bookingServiceCharge > 0) {
      const [siblings] = await db.execute(
        `SELECT booking_id, booking_ref FROM ip_bookings
         WHERE visit_group_id = ? AND booking_id != ? AND status NOT IN ('cancelled') AND deleted_at IS NULL
         ORDER BY booking_id ASC LIMIT 1`,
        [booking.visit_group_id, bookingId]
      );
      siblingToTransfer = siblings[0] ?? null;
      logRefund(`[transfer-check] sibling_query ran — found=${siblingToTransfer ? `booking_id=${siblingToTransfer.booking_id} ref=${siblingToTransfer.booking_ref}` : 'NONE'}`);

      if (!siblingToTransfer) {
        // Last sibling cancelling — find the cancelled booking that originally paid the
        // service charge so we can refund the retained ₹79 back to their Razorpay payment.
        const [[originalPayer]] = await db.execute(
          `SELECT b.booking_id, b.booking_ref, b.patient_id, pt.gateway_transaction_id
           FROM ip_bookings b
           LEFT JOIN ip_payment_transactions pt
             ON pt.booking_id = b.booking_id AND (pt.is_refund = 0 OR pt.is_refund IS NULL)
           WHERE b.visit_group_id = ?
             AND b.booking_id != ?
             AND b.status = 'cancelled'
             AND b.deleted_at IS NULL
             AND pt.gateway_transaction_id IS NOT NULL
           ORDER BY b.booking_id ASC LIMIT 1`,
          [booking.visit_group_id, bookingId]
        );
        inheritedChargeOriginalPayer = originalPayer ?? null;
        logRefund(`[inherited-charge] last sibling — original payer=${inheritedChargeOriginalPayer ? `booking_id=${inheritedChargeOriginalPayer.booking_id} gateway=${inheritedChargeOriginalPayer.gateway_transaction_id}` : 'NOT FOUND'}`);
      }
    } else {
      logRefund(`[transfer-check] skipped — ${!booking.visit_group_id ? 'visit_group_id is NULL' : 'bookingServiceCharge is 0'}`);
    }

    const chargeApplied = (techHasArrived || siblingToTransfer) && bookingServiceCharge > 0
      ? bookingServiceCharge
      : 0;
    const refundAmount         = Math.max(0, amountPaid - chargeApplied);
    const refundStatus         = amountPaid > 0 ? 'pending' : 'none';

    await db.execute(
      `UPDATE ip_bookings
       SET status = 'cancelled',
           cancelled_at = NOW(),
           cancelled_by = 'customer',
           cancellation_reason = ?,
           refund_amount = ?,
           refund_status = ?
       WHERE booking_id = ?`,
      [reason ?? null, refundAmount, refundStatus, bookingId]
    );

    // A search still running for this booking stops here, or a technician could
    // accept a cancelled booking. If the family's search was on this member,
    // the rest of the visit still needs a technician.
    const wasSearching = stopDispatch(bookingId);
    try {
      await releaseSlotIfUnused(booking.available_slot_id);
      if (wasSearching && booking.visit_group_id) {
        const [[nextMember]] = await db.execute(
          `SELECT booking_id FROM ip_bookings
           WHERE visit_group_id = ? AND status IN ('pending', 'confirmed') AND deleted_at IS NULL
           ORDER BY booking_id ASC LIMIT 1`,
          [booking.visit_group_id]
        );
        if (nextMember) await redispatchBooking(nextMember.booking_id, { reason: 'member_cancelled', triggeredBy: `customer:${req.user?.user_id ?? '-'}` });
      }
    } catch (slotErr) {
      console.error(`❌ cancelBooking cleanup failed booking_id=${bookingId}: ${slotErr.message}`);
    }

    // Transfer service charge to the next active sibling so they carry it going forward
    if (siblingToTransfer && bookingServiceCharge > 0) {
      await db.execute(
        `UPDATE ip_bookings
         SET total_amount = total_amount + ?,
             amount_due   = amount_due + ?
         WHERE booking_id = ?`,
        [bookingServiceCharge, bookingServiceCharge, siblingToTransfer.booking_id]
      );
      logRefund(`[transfer] ₹${bookingServiceCharge} added to booking_id=${siblingToTransfer.booking_id} ref=${siblingToTransfer.booking_ref} (total_amount + amount_due)`);
    }

    // Cascade to ip_technician_collection so the technician's dashboard list
    // (which filters on collection_status) stops showing this booking as an
    // active job. Mirrors what the admin cancellation path (updateAdminStatus)
    // already does — this customer-facing path previously only updated
    // ip_bookings, leaving the technician's card visible and fully actionable
    // indefinitely even after the patient cancelled.
    if (tc) {
      await db.execute(
        `UPDATE ip_technician_collection
         SET collection_status = 'cancelled', updated_at = NOW()
         WHERE booking_id = ?`,
        [bookingId]
      );
      // Reconcile the live dispatch engine's in-memory state — otherwise the
      // technician stays marked busy for this appointment's slot window until
      // an unrelated event (disconnect, next job) clears it, wrongly blocking
      // other appointment-slot bookings from reaching them in the meantime.
      if (tc.technician_id) {
        freeTechnician(tc.technician_id, bookingId);
      }
    }

    // ── Razorpay refund (fire if paid online) ──────────────────────────────────
    // Loop all non-refund paid transactions LIFO so that top-up payments are
    // refunded first (newest → oldest) and the total refundAmount is covered
    // across multiple Razorpay payment IDs when the customer had edited packages.
    let finalRefundStatus = refundStatus;
    if (refundAmount > 0) {
      const rzpKeyId     = process.env.RAZORPAY_KEY_ID;
      const rzpKeySecret = process.env.RAZORPAY_KEY_SECRET;
      const authHeader   = 'Basic ' + Buffer.from(`${rzpKeyId}:${rzpKeySecret}`).toString('base64');
      const [txns] = await db.execute(
        `SELECT gateway_transaction_id, amount_paid AS captured_amount
         FROM ip_payment_transactions
         WHERE booking_id = ? AND (is_refund = 0 OR is_refund IS NULL)
           AND gateway_transaction_id IS NOT NULL
         ORDER BY created_at DESC`,
        [bookingId]
      );
      let remaining = refundAmount;
      for (const txn of txns) {
        if (remaining <= 0) break;
        const toRefund = Math.min(remaining, txn.captured_amount);
        try {
          const rzpRes = await fetch(
            `https://api.razorpay.com/v1/payments/${txn.gateway_transaction_id}/refund`,
            {
              method:  'POST',
              headers: { 'Authorization': authHeader, 'Content-Type': 'application/json' },
              body:    JSON.stringify({ amount: Math.round(toRefund * 100) }),
            }
          );
          const rzpBody = await rzpRes.json();
          if (rzpRes.ok && rzpBody.id) {
            await db.execute(
              `INSERT INTO ip_payment_transactions
                 (transaction_ref, booking_id, patient_id, payment_type,
                  gross_amount, net_amount, amount_paid, amount_due,
                  currency, payment_status, transaction_status, is_refund,
                  gateway_transaction_id, gateway_status, paid_at)
               VALUES (?, ?, ?, 'RAZORPAY', ?, ?, ?, 0, 'INR', 'refunded', 'pending', 1, ?, 'refunded', NULL)`,
              [`RFN${Date.now()}`, bookingId, booking.patient_id ?? null,
               toRefund, toRefund, toRefund,
               rzpBody.id]
            );
            remaining -= toRefund;
            if (finalRefundStatus !== 'initiated') {
              await db.execute(
                `UPDATE ip_bookings SET refund_status = 'initiated' WHERE booking_id = ?`,
                [bookingId]
              );
              finalRefundStatus = 'initiated';
            }
            logRefund(`✅ SUCCESS — booking_id=${bookingId} payment_id=${txn.gateway_transaction_id} refund_id=${rzpBody.id} amount=₹${toRefund}`);
          } else {
            logRefund(`❌ FAILED — booking_id=${bookingId} payment_id=${txn.gateway_transaction_id} amount=₹${toRefund} response=${JSON.stringify(rzpBody)}`);
          }
        } catch (rzpErr) {
          logRefund(`❌ ERROR — booking_id=${bookingId} payment_id=${txn.gateway_transaction_id} error=${rzpErr.message}`);
        }
      }
    }

    // Last sibling cancelled — refund the retained service charge from the original payer's payment
    if (inheritedChargeOriginalPayer && bookingServiceCharge > 0) {
      try {
        const rzpKeyId     = process.env.RAZORPAY_KEY_ID;
        const rzpKeySecret = process.env.RAZORPAY_KEY_SECRET;
        const authHeader   = 'Basic ' + Buffer.from(`${rzpKeyId}:${rzpKeySecret}`).toString('base64');
        const rzpRes = await fetch(
          `https://api.razorpay.com/v1/payments/${inheritedChargeOriginalPayer.gateway_transaction_id}/refund`,
          {
            method:  'POST',
            headers: { 'Authorization': authHeader, 'Content-Type': 'application/json' },
            body:    JSON.stringify({ amount: Math.round(bookingServiceCharge * 100) }),
          }
        );
        const rzpBody = await rzpRes.json();
        if (rzpRes.ok && rzpBody.id) {
          const scRefundRef = `RFN${Date.now()}SC`;
          await db.execute(
            `INSERT INTO ip_payment_transactions
               (transaction_ref, booking_id, patient_id, payment_type,
                gross_amount, net_amount, amount_paid, amount_due,
                currency, payment_status, transaction_status, is_refund,
                gateway_transaction_id, gateway_status, paid_at)
             VALUES (?, ?, ?, 'RAZORPAY', ?, ?, ?, 0, 'INR', 'refunded', 'pending', 1, ?, 'refunded', NULL)`,
            [scRefundRef, inheritedChargeOriginalPayer.booking_id, inheritedChargeOriginalPayer.patient_id ?? null,
             bookingServiceCharge, bookingServiceCharge, bookingServiceCharge, rzpBody.id]
          );
          await db.execute(
            `UPDATE ip_bookings SET refund_amount = refund_amount + ?, refund_status = 'initiated' WHERE booking_id = ?`,
            [bookingServiceCharge, inheritedChargeOriginalPayer.booking_id]
          );
          logRefund(`✅ SC-REFUND SUCCESS — original_booking_id=${inheritedChargeOriginalPayer.booking_id} refund_id=${rzpBody.id} amount=₹${bookingServiceCharge}`);
        } else {
          // Razorpay failed — still update DB so UI shows the correct total refund amount.
          // The pending ₹ will be processed manually or retried later.
          await db.execute(
            `UPDATE ip_bookings SET refund_amount = refund_amount + ? WHERE booking_id = ?`,
            [bookingServiceCharge, inheritedChargeOriginalPayer.booking_id]
          );
          logRefund(`❌ SC-REFUND FAILED — original_booking_id=${inheritedChargeOriginalPayer.booking_id} amount=₹${bookingServiceCharge} response=${JSON.stringify(rzpBody)}`);
        }
      } catch (scErr) {
        await db.execute(
          `UPDATE ip_bookings SET refund_amount = refund_amount + ? WHERE booking_id = ?`,
          [bookingServiceCharge, inheritedChargeOriginalPayer.booking_id]
        );
        logRefund(`❌ SC-REFUND ERROR — original_booking_id=${inheritedChargeOriginalPayer.booking_id} error=${scErr.message}`);
      }
    }

    syncBookingToClient(bookingId, {
      mobile: req.user.mobile,
      type:   req.user.user_type ?? 'customer',
      action: 'cancel',
    }).catch(err => console.error('[clientSync] cancel sync failed:', err.message));

    // ── Notify assigned technician ─────────────────────────────────────────────
    if (isHomeCollection && tc?.technician_id) {
      logNotify(`[cancel] booking_id=${bookingId} booking_ref=${booking.booking_ref} technician_id=${tc.technician_id} collection_status=${tc.collection_status}`);
      try {
        // The technician app's own push token — not the customer app's, when
        // this number uses both (services/userSessions.js).
        const [[techUser]] = await userSessions.withSchemaFallback(db, 'execute',
          `SELECT ${userSessions.TECHNICIAN_PUSH_TOKEN} AS user_notification_token,
                  u.user_name, u.user_mobile_no, tll.fcm_token AS live_fcm_token
           FROM ip_technicians t
           JOIN ip_users u ON u.user_id = t.user_id${userSessions.PUSH_TOKEN_JOINS}
           LEFT JOIN ip_technician_live_location tll ON tll.technician_id = t.technician_id
           WHERE t.technician_id = ? LIMIT 1`,
          [tc.technician_id],
          `SELECT u.user_notification_token, u.user_name, u.user_mobile_no, tll.fcm_token AS live_fcm_token
           FROM ip_technicians t
           JOIN ip_users u ON u.user_id = t.user_id
           LEFT JOIN ip_technician_live_location tll ON tll.technician_id = t.technician_id
           WHERE t.technician_id = ? LIMIT 1`
        );
        const fcmToken = techUser?.user_notification_token || techUser?.live_fcm_token;
        const tokenSource = techUser?.user_notification_token ? 'ip_users' : (techUser?.live_fcm_token ? 'ip_technician_live_location' : 'MISSING');
        logNotify(`[cancel] technician_name=${techUser?.user_name ?? 'unknown'} mobile=${techUser?.user_mobile_no ?? 'unknown'} fcm_token=${fcmToken ? fcmToken.slice(0, 20) + '…' : 'MISSING'} source=${tokenSource}`);
        if (fcmToken && messaging) {
          await messaging.send({
            token: fcmToken,
            notification: {
              title: 'Booking Cancelled ❌',
              body:  `Booking ${refLabelOf(booking) ?? ''} has been cancelled by the customer. Do not travel to the location.`,
            },
            data: {
              type:        'booking_cancelled',
              booking_id:  String(bookingId),
              booking_ref: booking.booking_ref ?? '',
            },
            android: {
              priority: 'high',
              notification: { channelId: 'booking_updates' },
            },
            apns: { payload: { aps: { sound: 'default' } } }, // iOS sound; Android ignores
          });
          logNotify(`✅ FCM sent — booking_id=${bookingId} booking_ref=${booking.booking_ref} technician_id=${tc.technician_id} mobile=${techUser?.user_mobile_no ?? 'unknown'}`);
        } else {
          logNotify(`⚠️  FCM skipped — booking_id=${bookingId} reason=${!fcmToken ? 'no FCM token' : 'messaging not initialised'} technician_id=${tc.technician_id}`);
        }
      } catch (notifyErr) {
        logNotify(`❌ FCM error — booking_id=${bookingId} technician_id=${tc.technician_id} error=${notifyErr.message}`);
      }
    } else if (isHomeCollection) {
      logNotify(`[cancel] booking_id=${bookingId} no technician assigned — FCM skipped`);
    }

    logRefund(`[cancel] booking_id=${bookingId} refund=₹${refundAmount} status=${finalRefundStatus} charge=₹${chargeApplied} transferred_to=${siblingToTransfer?.booking_id ?? 'none'}`);
    res.json({ success: true, refund_amount: refundAmount, refund_status: finalRefundStatus, service_charge_applied: chargeApplied, service_charge_transferred: !!siblingToTransfer });
  } catch (err) {
    console.error('❌ cancelBooking FAILED:', err.message);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

// ── POST /api/bookings/:bookingId/pay ─────────────────────────────────────────
exports.payBooking = async (req, res) => {
  const { bookingId } = req.params;
  const { razorpayPaymentId, razorpayOrderId, amount } = req.body;
  const clientId = req.user.client_id;

  if (!razorpayPaymentId || !amount) {
    return res.status(400).json({ success: false, message: 'razorpayPaymentId and amount are required' });
  }

  const conn = await db.getConnection();
  try {
    await conn.beginTransaction();

    const [[booking]] = await conn.execute(
      `SELECT booking_id, patient_id, total_amount, amount_paid, status
       FROM ip_bookings
       WHERE booking_id = ? AND client_id = ? AND deleted_at IS NULL`,
      [bookingId, clientId]
    );
    if (!booking) {
      await conn.rollback();
      return res.status(404).json({ success: false, message: 'Booking not found' });
    }

    // This clears the whole balance below, so the payment has to cover it.
    const amountOwed = (Number(booking.total_amount) || 0) - (Number(booking.amount_paid) || 0);
    if (Number(amount) < amountOwed - 0.01) {
      await conn.rollback();
      return res.status(400).json({ success: false, message: 'Payment does not cover the amount due' });
    }
    const payment = await verifyRazorpayPayment(razorpayPaymentId, { amount, checkReuse: true });
    if (!payment.ok) {
      await conn.rollback();
      return res.status(402).json({ success: false, message: payment.message });
    }

    const txnRef = `TXN${Date.now()}`;
    await conn.execute(
      `INSERT INTO ip_payment_transactions
         (transaction_ref, booking_id, patient_id, payment_type, payment_mode,
          gross_amount, net_amount, amount_paid, amount_due,
          currency, payment_status, transaction_status, is_refund, is_partial,
          gateway_transaction_id, gateway_order_id, gateway_status, paid_at)
       VALUES (?, ?, ?, 'RAZORPAY', 'RAZORPAY', ?, ?, ?, 0, 'INR', 'paid', 'completed', 0, 0, ?, ?, 'success', NOW())`,
      [txnRef, bookingId, booking.patient_id, amount, amount, amount, razorpayPaymentId, razorpayOrderId ?? null]
    );

    // Only advance status to 'confirmed' if still pending — never overwrite a field status
    const advanceStatus = booking.status === 'pending';
    await conn.execute(
      `UPDATE ip_bookings
       SET ${advanceStatus ? "status = 'confirmed'," : ''} payment_status = 'paid',
           amount_paid = amount_paid + ?, amount_due = 0, updated_at = NOW()
       WHERE booking_id = ?`,
      [amount, bookingId]
    );
    
    await conn.commit();
    console.log(`✅ payBooking → booking_id=${bookingId} paid ₹${amount}`);

    captureRazorpayPayment(razorpayPaymentId, amount);

    // Sync to client server now that payment is confirmed (fire-and-forget)
    syncBookingToClient(Number(bookingId), {
      mobile: req.user.mobile,
      type:   req.user.user_type ?? 'customer',
      action: 'payment_update',
    }).catch(err => console.error('[clientSync] unhandled:', err.message));

    res.json({ success: true });
  } catch (err) {
    await conn.rollback();
    console.error('❌ payBooking FAILED:', err.message);
    res.status(500).json({ success: false, message: 'Server error' });
  } finally {
    conn.release();
  }
};

// ── Proxy report log (written alongside client_sync.log) ─────────────────────
const REPORT_LOG = path.join(__dirname, '..', 'logs', 'client_sync.log');
function _logReport(msg) {
  const ist = new Date().toLocaleString('en-IN', { timeZone: 'Asia/Kolkata', hour12: false }).replace(',', '') + ' IST';
  const line = `[${ist}] [proxyReport] ${msg}\n`;
  process.stdout.write(line);
  try { fs.appendFileSync(REPORT_LOG, line, 'utf8'); } catch (_) {}
}

function _isGetReportSignatureError(parsed) {
  const msg = (parsed?.msg ?? parsed?.message ?? parsed?.error ?? '').toLowerCase();
  return msg.includes('sign') || msg.includes('secret') ||
         msg.includes('unauthor') || msg.includes('invalid') || msg.includes('auth');
}

async function _callGetReport(getReportUrl, billId, secret) {
  const timestamp = Math.floor(Date.now() / 1000);
  const secure_id = crypto.createHmac('sha256', secret).update(`${billId}|${timestamp}`).digest('hex');
  const upstream  = await fetch(getReportUrl, {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({ billId, timestamp: String(timestamp), secure_id }).toString(),
  });
  return { upstream, timestamp };
}

// ── GET /api/bookings/:bookingId/results/:resultId/proxy ─────────────────────
exports.proxyReport = async (req, res) => {
  const bookingId = parseInt(req.params.bookingId, 10);
  const resultId  = parseInt(req.params.resultId,  10);
  const { client_id, id: patientId } = req.user;
  try {
    const [[booking]] = await db.execute(
      `SELECT booking_id FROM ip_bookings
       WHERE booking_id = ? AND (client_id = ? OR patient_id = ?) AND deleted_at IS NULL LIMIT 1`,
      [bookingId, client_id, patientId]
    );
    if (!booking) return res.status(404).json({ success: false, message: 'Booking not found' });

    // Check ASMX report first (ip_booking_test_status)
    const [[asmxRow]] = await db.execute(
      `SELECT bill_id FROM ip_booking_test_status
       WHERE id = ? AND booking_id = ? AND report_status = 'report_ready' LIMIT 1`,
      [resultId, bookingId]
    );
    if (asmxRow?.bill_id) {
      const getReportUrl = process.env.NEURALARC_GET_REPORT_URL;
      if (!getReportUrl) {
        _logReport(`bill_id=${asmxRow.bill_id} ERROR: NEURALARC_GET_REPORT_URL not set`);
        return res.status(503).json({ success: false, message: 'GetReport URL not configured' });
      }
      let secret = await getSecret();
      _logReport(`bill_id=${asmxRow.bill_id} → calling ASMX GetReport`);
      let { upstream, timestamp } = await _callGetReport(getReportUrl, asmxRow.bill_id, secret);
      const contentType = upstream.headers.get('content-type') ?? '';
      _logReport(`bill_id=${asmxRow.bill_id} ASMX response: status=${upstream.status} content-type=${contentType}`);
      if (!upstream.ok) {
        const errText = await upstream.text();
        _logReport(`bill_id=${asmxRow.bill_id} ASMX error body: ${errText.slice(0, 300)}`);
        await logAsmx('GetReport', {
          bookingId,
          mobileNo: null,
          request:  { billId: asmxRow.bill_id, timestamp },
          response: { body: errText.slice(0, 300) },
          httpStatus: upstream.status,
          success: false,
          errorMessage: `HTTP ${upstream.status}`,
        });
        return res.status(502).json({ success: false, message: `ASMX GetReport error: ${upstream.status}` });
      }

      let buffer;
      if (contentType.includes('xml')) {
        // ASMX wraps the response in XML: <string>{"fileName":"...","pdfData":"<base64>"}</string>
        const xmlText = await upstream.text();
        const match = xmlText.match(/<string[^>]*>([\s\S]*?)<\/string>/);
        if (!match) {
          _logReport(`bill_id=${asmxRow.bill_id} ERROR: could not parse XML wrapper. body=${xmlText.slice(0, 300)}`);
          await logAsmx('GetReport', { bookingId, mobileNo: null, request: { billId: asmxRow.bill_id, timestamp }, response: { raw: xmlText.slice(0, 300) }, httpStatus: upstream.status, success: false, errorMessage: 'XML parse failed' });
          return res.status(502).json({ success: false, message: 'ASMX response parse failed' });
        }
        let parsed;
        try { parsed = JSON.parse(match[1]); } catch (e) {
          _logReport(`bill_id=${asmxRow.bill_id} ERROR: JSON parse failed inside XML. content=${match[1].slice(0, 200)}`);
          await logAsmx('GetReport', { bookingId, mobileNo: null, request: { billId: asmxRow.bill_id, timestamp }, response: { raw: match[1].slice(0, 200) }, httpStatus: upstream.status, success: false, errorMessage: 'JSON parse failed' });
          return res.status(502).json({ success: false, message: 'ASMX JSON parse failed' });
        }
        if (!parsed.pdfData) {
          if (_isGetReportSignatureError(parsed)) {
            _logReport(`bill_id=${asmxRow.bill_id} signature error — refreshing secret and retrying`);
            secret = await refreshSecret();
            const retry = await _callGetReport(getReportUrl, asmxRow.bill_id, secret);
            const retryText = await retry.upstream.text();
            const retryMatch = retryText.match(/<string[^>]*>([\s\S]*?)<\/string>/);
            let retryParsed = {};
            try { retryParsed = retryMatch ? JSON.parse(retryMatch[1]) : {}; } catch (_) {}
            if (retryParsed.pdfData) {
              _logReport(`bill_id=${asmxRow.bill_id} ✅ retry succeeded`);
              parsed = retryParsed;
              timestamp = retry.timestamp;
            } else {
              _logReport(`bill_id=${asmxRow.bill_id} retry also failed: ${JSON.stringify(retryParsed).slice(0, 200)}`);
              await logAsmx('GetReport', { bookingId, mobileNo: null, request: { billId: asmxRow.bill_id, timestamp: retry.timestamp }, response: retryParsed, httpStatus: retry.upstream.status, success: false, errorMessage: 'signature error after retry' });
              return res.status(502).json({ success: false, message: 'ASMX signature error' });
            }
          } else {
            _logReport(`bill_id=${asmxRow.bill_id} ERROR: no pdfData in response. keys=${Object.keys(parsed).join(',')}`);
            await logAsmx('GetReport', { bookingId, mobileNo: null, request: { billId: asmxRow.bill_id, timestamp }, response: { keys: Object.keys(parsed) }, httpStatus: upstream.status, success: false, errorMessage: 'missing pdfData' });
            return res.status(502).json({ success: false, message: 'ASMX response missing pdfData' });
          }
        }
        buffer = Buffer.from(parsed.pdfData, 'base64');
        _logReport(`bill_id=${asmxRow.bill_id} ✅ decoded base64 PDF bytes=${buffer.length} file=${parsed.fileName ?? ''}`);
        await logAsmx('GetReport', {
          bookingId,
          mobileNo: null,
          request:  { billId: asmxRow.bill_id, timestamp },
          response: { fileName: parsed.fileName, pdfData: '<binary omitted>' },
          httpStatus: upstream.status,
          success: true,
        });
      } else {
        buffer = Buffer.from(await upstream.arrayBuffer());
        _logReport(`bill_id=${asmxRow.bill_id} ✅ binary PDF bytes=${buffer.length}`);
        await logAsmx('GetReport', {
          bookingId,
          mobileNo: null,
          request:  { billId: asmxRow.bill_id, timestamp },
          response: { bytes: buffer.length },
          httpStatus: upstream.status,
          success: true,
        });
      }

      res.setHeader('Content-Type', 'application/pdf');
      res.setHeader('Content-Disposition', `attachment; filename="report_${asmxRow.bill_id}.pdf"`);
      return res.send(buffer);
    }

    // Fall back to legacy ip_test_results
    _logReport(`resultId=${resultId} bookingId=${bookingId} — no ASMX row, trying legacy ip_test_results`);
    const [[result]] = await db.execute(
      `SELECT report_url FROM ip_test_results
       WHERE result_id = ? AND booking_id = ? AND result_status = 'released' LIMIT 1`,
      [resultId, bookingId]
    );
    if (!result?.report_url) {
      _logReport(`resultId=${resultId} bookingId=${bookingId} ERROR: not found in ip_test_results`);
      return res.status(404).json({ success: false, message: 'Report not found' });
    }
    const upstream = await fetch(result.report_url);
    _logReport(`resultId=${resultId} legacy fetch status=${upstream.status} url=${result.report_url}`);
    if (!upstream.ok) {
      return res.status(502).json({ success: false, message: `Upstream error: ${upstream.status}` });
    }
    const buffer = Buffer.from(await upstream.arrayBuffer());
    _logReport(`resultId=${resultId} ✅ legacy PDF received bytes=${buffer.length}`);
    res.setHeader('Content-Type', 'application/pdf');
    res.setHeader('Content-Disposition', `attachment; filename="report_${resultId}.pdf"`);
    res.send(buffer);
  } catch (err) {
    _logReport(`ERROR bookingId=${bookingId} resultId=${resultId}: ${err.message}`);
    console.error('proxyReport error:', err.message);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

// ── GET /api/bookings/:bookingId/results ─────────────────────────────────────
exports.getBookingResults = async (req, res) => {
  const bookingId = parseInt(req.params.bookingId, 10);
  const clientId  = req.user.client_id;
  const patientId = req.user.id;
  try {
    // Verify booking belongs to this account
    const [[booking]] = await db.execute(
      `SELECT booking_id FROM ip_bookings
       WHERE booking_id = ? AND (client_id = ? OR patient_id = ?) AND deleted_at IS NULL LIMIT 1`,
      [bookingId, clientId, patientId]
    );
    if (!booking) return res.status(404).json({ success: false, message: 'Booking not found' });

    const [oldRows] = await db.execute(
      `SELECT result_id, test_name, test_code, result_value, result_unit,
              reference_range, result_flag, result_remarks, report_url,
              result_file_path, released_at, 'legacy' AS source
       FROM ip_test_results
       WHERE booking_id = ? AND result_status = 'released'
       ORDER BY result_id ASC`,
      [bookingId]
    );
    const [asmxRows] = await db.execute(
      `SELECT id AS result_id,
              CONCAT('Report (', bill_id, ')') AS test_name,
              test_code, bill_id, updated_at AS released_at,
              'asmx' AS source
       FROM ip_booking_test_status
       WHERE booking_id = ? AND report_status = 'report_ready'
       ORDER BY id ASC`,
      [bookingId]
    );
    res.json({ success: true, results: [...oldRows, ...asmxRows] });
  } catch (err) {
    console.error('❌ getBookingResults FAILED:', err.message);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

async function _logReportStatusCall(bill_id, report_status, ip, authResult, httpStatus) {
  try {
    await db.execute(
      `INSERT INTO ip_report_status_log
         (bill_id, report_status, ip_address, auth_result, http_status)
       VALUES (?, ?, ?, ?, ?)`,
      [bill_id ?? null, report_status ?? null, ip ?? null, authResult, httpStatus]
    );
  } catch (e) {
    console.error('[reportStatusWebhook] log insert failed:', e.message);
  }
}

// ── POST /api/bookings/report-status (webhook — ASMX client posts when report ready) ──
exports.reportStatusWebhook = async (req, res) => {
  const { bill_id, report_status } = req.body ?? {};
  const ip = req.ip ?? null;
  if (!bill_id || !report_status) {
    await _logReportStatusCall(bill_id, report_status, ip, 'ok', 400);
    return res.status(400).json({ success: false, message: 'bill_id and report_status are required' });
  }
  try {
    const [upd] = await db.execute(
      `UPDATE ip_booking_test_status
          SET report_status = ?, updated_at = NOW()
        WHERE bill_id = ?`,
      [report_status, String(bill_id)]
    );
    if (upd.affectedRows === 0) {
      await _logReportStatusCall(bill_id, report_status, ip, 'ok', 404);
      return res.status(404).json({ success: false, message: 'bill_id not found' });
    }

    // Fire FCM push to patient if report is now ready
    if (report_status === 'report_ready') {
      const [[row]] = await db.execute(
        `SELECT bts.booking_id, b.patient_id
           FROM ip_booking_test_status bts
           JOIN ip_bookings b ON b.booking_id = bts.booking_id
          WHERE bts.bill_id = ? LIMIT 1`,
        [String(bill_id)]
      );
      if (row) {
        sendToBookingOwner(
          row.booking_id,
          'Report Ready',
          'Your lab report is ready. Tap to view.',
          { type: 'report_ready' }
        ).catch(err => console.error('[reportStatusWebhook] FCM failed:', err.message));
        _pushToPatient(row.booking_id, 'report_ready', { bookingId: row.booking_id });
      }
    }

    await _logReportStatusCall(bill_id, report_status, ip, 'ok', 200);
    res.json({ success: true, affected: upd.affectedRows });
  } catch (err) {
    console.error('❌ reportStatusWebhook FAILED:', err.message);
    await _logReportStatusCall(bill_id, report_status, ip, 'ok', 500);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

// ── GET /api/bookings/patient/:patientId ───────────────────────────────────────
exports.getPatientBookings = async (req, res) => {
  const { patientId } = req.params;
  try {
    const [rows] = await db.execute(
      `SELECT b.*,
              tc.collection_id, tc.technician_id,
              tc.collection_status, tc.collection_date,
              tc.assigned_at, tc.en_route_at, tc.arrived_at, tc.collected_at,
              tc.collection_address, tc.collection_latitude, tc.collection_longitude,
              u.user_name        AS tech_name,
              u.user_mobile_no   AS tech_mobile,
              tech.tech_photo    AS tech_photo,
              GROUP_CONCAT(DISTINCT pkg.product_name ORDER BY pkg.product_name SEPARATOR ', ') AS test_names,
              SUM(bi.final_price) AS items_total
       FROM ip_bookings b
       JOIN ip_patient_bookings pb ON pb.booking_id = b.booking_id
       LEFT JOIN ip_technician_collection tc ON tc.booking_id = b.booking_id
       LEFT JOIN ip_technicians tech ON tech.technician_id = tc.technician_id
       LEFT JOIN ip_users u          ON u.user_id = tech.user_id
       LEFT JOIN ip_booking_items bi ON bi.booking_id = b.booking_id AND bi.removed_at IS NULL
       LEFT JOIN ip_products pkg ON pkg.product_id = bi.product_id
       WHERE pb.patient_id = ?
         AND b.deleted_at IS NULL
       GROUP BY b.booking_id
       ORDER BY b.created_at DESC
       LIMIT 50`,
      [patientId]
    );
    res.json({ success: true, bookings: rows });
  } catch (err) {
    console.error('❌ getPatientBookings FAILED:', err.message);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

// ── GET /api/bookings/:bookingId ───────────────────────────────────────────────
exports.getBooking = async (req, res) => {
  const { bookingId } = req.params;
  try {
    const [rows] = await db.execute(
      `SELECT b.*,
              tc.collection_id, tc.technician_id, tc.slot_id,
              tc.collection_status, tc.collection_date,
              tc.assigned_at, tc.en_route_at, tc.arrived_at,
              tc.collected_at, tc.completed_at,
              tc.collection_address, tc.collection_latitude, tc.collection_longitude,
              u.user_name        AS tech_name,
              u.user_mobile_no   AS tech_mobile,
              tech.tech_photo    AS tech_photo,
              GROUP_CONCAT(DISTINCT pkg.product_name ORDER BY pkg.product_name SEPARATOR ', ') AS test_names,
              GROUP_CONCAT(DISTINCT bi.product_id ORDER BY bi.product_id SEPARATOR ',') AS package_ids,
              SUM(bi.final_price) AS items_total,
              (SELECT COUNT(*) FROM ip_booking_test_status bts
               WHERE bts.booking_id = b.booking_id
                 AND bts.report_status = 'report_ready') AS asmx_report_count
       FROM ip_bookings b
       LEFT JOIN ip_technician_collection tc ON tc.booking_id = b.booking_id
       LEFT JOIN ip_technicians tech ON tech.technician_id = tc.technician_id
       LEFT JOIN ip_users u          ON u.user_id = tech.user_id
       LEFT JOIN ip_booking_items bi ON bi.booking_id = b.booking_id AND bi.removed_at IS NULL
       LEFT JOIN ip_products pkg ON pkg.product_id = bi.product_id
       WHERE b.booking_id = ?
         AND b.deleted_at IS NULL
       GROUP BY b.booking_id`,
      [bookingId]
    );
    if (!rows.length) {
      return res.status(404).json({ success: false, message: 'Booking not found' });
    }
    const b = rows[0];
    // [PHLEBO-DEBUG] log whenever tech_name is missing but a technician appears assigned
    if (!b.tech_name) {
      console.warn(
        `[PHLEBO] bookingId=${bookingId} status="${b.status}" tech_name=NULL` +
        ` | tc.technician_id=${b.technician_id ?? 'NULL'}` +
        ` | tc.collection_status="${b.collection_status ?? 'NULL'}"` +
        ` | tc row exists=${b.collection_id != null}` +
        ` | tech.user_id via JOIN=${b.technician_id != null ? 'has technician_id but no user_name' : 'no tc row'}`
      );
    } else {
      console.log(
        `[PHLEBO] bookingId=${bookingId} status="${b.status}"` +
        ` tech_name="${b.tech_name}" technician_id=${b.technician_id}` +
        ` collection_status="${b.collection_status}"`
      );
    }
    res.json({ success: true, booking: b });
  } catch (err) {
    console.error('❌ getBooking FAILED:', err.message);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

// ── GET /api/bookings/:bookingId/tech-location ────────────────────────────────
// Last known position of the booking's technician, so the tracking map can
// place them straight away instead of waiting for the next live update.
exports.getTechLocation = async (req, res) => {
  try {
    const [[row]] = await db.execute(
      `SELECT ll.latitude AS lat, ll.longitude AS lng
       FROM ip_technician_collection tc
       JOIN ip_technician_live_location ll ON ll.technician_id = tc.technician_id
       WHERE tc.booking_id = ? AND tc.collection_status != 'cancelled'
       LIMIT 1`,
      [req.params.bookingId]
    );
    if (row?.lat == null || row?.lng == null) {
      return res.status(404).json({ success: false, message: 'Location not available' });
    }
    res.json({ success: true, lat: Number(row.lat), lng: Number(row.lng) });
  } catch (err) {
    console.error('❌ getTechLocation FAILED:', err.message);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

// ── GET /api/bookings/:bookingId/items ────────────────────────────────────────
exports.getItems = async (req, res) => {
  const { bookingId } = req.params;
  // pending_reason: why a test was left uncollected (migrations/
  // add_booking_item_pending_reason.sql) — NULL until that is run.
  const itemsSql = (reasonSql) => `SELECT bi.booking_item_id,
              bi.product_id,
              COALESCE(bi.product_name_snapshot, p.product_name) AS name,
              COALESCE(p.product_category, 'General')            AS category,
              bi.final_price                                      AS price,
              CASE WHEN p.document_required IN (1, '1', 'yes') THEN 1 ELSE 0 END AS doc_required,
              bi.item_status,
              bi.collected_at                                     AS collected_at,
              ${reasonSql}                                        AS pending_reason,
              CASE WHEN p.offer IN ('yes', '1')
                        AND (p.offer_start_date IS NULL OR p.offer_start_date <= CURDATE())
                        AND (p.offer_end_date   IS NULL OR p.offer_end_date   >= CURDATE())
                   THEN 'yes' ELSE 'no' END                      AS offer,
              p.product_price                                     AS original_price,
              p.discount_percent                                  AS offer_pct
       FROM ip_booking_items bi
       LEFT JOIN ip_products p ON p.product_id = bi.product_id
       WHERE bi.booking_id = ?
         AND bi.removed_at IS NULL
       ORDER BY bi.booking_item_id ASC`;
  try {
    const [rows] = await userSessions.withSchemaFallback(db, 'execute',
      itemsSql('bi.pending_reason'), [bookingId],
      itemsSql('NULL'));
    res.json({ success: true, items: rows });
  } catch (err) {
    console.error('❌ getItems FAILED:', err.message);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

// ── PATCH /api/bookings/:bookingId/items/:bookingItemId/collected ─────────────
// Technician checklist toggle: marks (or unmarks) one test/package as
// physically collected. Purely a per-item tracking flag — does not read or
// write ip_bookings.status, ip_technician_collection.collection_status, or
// anything else in the existing booking/collection status flow.
//
// Saved in the pre-existing item_status column (varchar, default 'pending'):
// a ticked test is 'collected' (with collected_at = now), an unticked one
// 'pending'. Rows ticked before this change hold 'completed' — readers treat
// 'completed' and 'collected' alike. Admin/report queries that filter on
// item_status = 'completed' must also match 'collected'.
//
// body.reason (optional, with 'pending'): why the test was not collected —
// "Patient refused", "Sample not collected", or the technician's own words.
// Saved in pending_reason; ticking the test clears it. Before the
// pending_reason migration is run the reason is not stored (logged only).
const PENDING_REASON_MAX = 255;
exports.setItemCollected = async (req, res) => {
  const { bookingId, bookingItemId } = req.params;
  // A ticked test is saved as 'collected'. Older app builds send 'completed'
  // for the same tick — stored as 'collected' too, so new rows use one word.
  const asked = req.body?.status;
  if (asked !== 'collected' && asked !== 'completed' && asked !== 'pending') {
    return res.status(400).json({ success: false, message: "status must be 'collected' or 'pending'" });
  }
  const status = asked === 'pending' ? 'pending' : 'collected';
  const reason = status === 'pending'
    ? (String(req.body?.reason ?? '').trim().slice(0, PENDING_REASON_MAX) || null)
    : null;
  const at = status === 'collected' ? 'NOW()' : 'NULL';
  try {
    const [result] = await userSessions.withSchemaFallback(db, 'execute',
      `UPDATE ip_booking_items
       SET item_status = ?, collected_at = ${at}, pending_reason = ?
       WHERE booking_item_id = ? AND booking_id = ?`,
      [status, reason, bookingItemId, bookingId],
      `UPDATE ip_booking_items
       SET item_status = ?, collected_at = ${at}
       WHERE booking_item_id = ? AND booking_id = ?`,
      [status, bookingItemId, bookingId]
    );
    if (result.affectedRows === 0) {
      return res.status(404).json({ success: false, message: 'Booking item not found' });
    }
    if (reason) console.log(`[setItemCollected] booking=${bookingId} item=${bookingItemId} pending — reason: ${reason}`);
    res.json({ success: true, bookingItemId: Number(bookingItemId), status, reason });
  } catch (err) {
    console.error('❌ setItemCollected FAILED:', err.message);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

// ── POST /api/bookings/:bookingId/collection-photo ────────────────────────────
// Sample-collection proof photo. Reuses the existing generic /api/upload
// pipeline (client uploads the camera image there first and gets a URL back)
// and the existing ip_booking_documents table (already booking_id-scoped),
// the same way prescriptions are stored — but tagged with
// file_description='collection_proof' instead of 'prescription' so it is a
// distinct record type in the same table, not mixed into prescription data.
// getByBooking (prescriptionController.js) is filtered to file_description=
// 'prescription' so these rows never leak into the existing prescription
// list UI — that filter is the only other change this feature required.
exports.saveCollectionProofPhoto = async (req, res) => {
  const { bookingId } = req.params;
  const { imageUrl } = req.body;
  if (!imageUrl) {
    return res.status(400).json({ success: false, message: 'imageUrl is required' });
  }
  try {
    const [[booking]] = await db.execute(
      `SELECT patient_id FROM ip_bookings WHERE booking_id = ? AND deleted_at IS NULL LIMIT 1`,
      [bookingId]



      
    );
    if (!booking) {
      return res.status(404).json({ success: false, message: 'Booking not found' });
    }
    const uploadedBy = req.user.user_id ?? req.user.userId ?? null;
    const fileName = imageUrl.split('/').pop().split('?')[0] || 'collection_proof.jpg';
    // Same role rule as savePrescription: technician tokens carry userId.
    const uploadedByRole = req.user.userId != null ? 'technician' : 'customer';
    const params = [bookingId, booking.patient_id, imageUrl, fileName, uploadedBy];
    // Old INSERT until the uploaded_by_role column (create_user_sessions.sql) exists.
    const [result] = await userSessions.withSchemaFallback(db, 'execute',
      `INSERT INTO ip_booking_documents
         (booking_id, booking_item_id, patient_id, file_path, file_name,
          file_description, uploaded_by, uploaded_by_role, doc_status, created_at)
       VALUES (?, NULL, ?, ?, ?, 'collection_proof', ?, ?, 'pending_review', NOW())`,
      [...params, uploadedByRole],
      `INSERT INTO ip_booking_documents
         (booking_id, booking_item_id, patient_id, file_path, file_name,
          file_description, uploaded_by, doc_status, created_at)
       VALUES (?, NULL, ?, ?, ?, 'collection_proof', ?, 'pending_review', NOW())`,
      params
    );

    // No individual Jayamala sync here — the collection photo now reaches
    // the client server only once, in the consolidated visit_completed
    // request fired from verifyBookingOtp, which reads the most recent
    // collection_proof row for each booking directly from the DB. This
    // photo is still saved to ip_booking_documents above exactly as before;
    // only the immediate per-action sync was removed.

    res.status(201).json({ success: true, docId: result.insertId });
  } catch (err) {
    console.error('❌ saveCollectionProofPhoto FAILED:', err.message);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

// ── GET /api/bookings/:bookingId/collection-photo ─────────────────────────────
// Returns the current sample-collection proof photo for this booking, if any
// — lets the Manage Booking screen show "Added"/"Not Added" and the thumbnail
// on load, and after a retake (a retake simply inserts a new row via the POST
// above; this always returns the most recent one, so old retaken photos are
// kept in ip_booking_documents as history rather than deleted).
exports.getCollectionProofPhoto = async (req, res) => {
  const { bookingId } = req.params;
  try {
    const [[doc]] = await db.execute(
      `SELECT doc_id, file_path, file_name, created_at
       FROM ip_booking_documents
       WHERE booking_id = ? AND file_description = 'collection_proof'
       ORDER BY created_at DESC
       LIMIT 1`,
      [bookingId]
    );
    res.json({ success: true, doc: doc ?? null });
  } catch (err) {
    console.error('❌ getCollectionProofPhoto FAILED:', err.message);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

// ── DELETE /api/bookings/:bookingId/collection-photo ──────────────────────────
// Technician removes the sample-collection proof photo (e.g. wrong picture).
// Every current collection_proof row for the booking is retired — not just
// the newest — otherwise an earlier retake would reappear as "the" photo.
// Rows are kept for audit: file_description becomes 'collection_proof_removed',
// which neither getCollectionProofPhoto nor the visit_completed sync
// (clientSync.js) reads. Not allowed once the visit is OTP-verified or handed
// over, because by then the photo belongs to the completed visit.
const PHOTO_LOCKED_STATUSES = new Set(['otp_verified', 'handed_to_lab_pending', 'handed_to_lab']);
exports.removeCollectionProofPhoto = async (req, res) => {
  const { bookingId } = req.params;
  try {
    const [[booking]] = await db.execute(
      `SELECT b.booking_id, tc.collection_status
       FROM ip_bookings b
       LEFT JOIN ip_technician_collection tc ON tc.booking_id = b.booking_id
       WHERE b.booking_id = ? AND b.deleted_at IS NULL
       LIMIT 1`,
      [bookingId]
    );
    if (!booking) {
      return res.status(404).json({ success: false, message: 'Booking not found' });
    }
    if (PHOTO_LOCKED_STATUSES.has(booking.collection_status)) {
      return res.status(409).json({
        success: false,
        message: 'This visit is already verified, so its collection photo can’t be removed.',
      });
    }
    const [result] = await db.execute(
      `UPDATE ip_booking_documents
          SET file_description = 'collection_proof_removed', doc_status = 'removed'
        WHERE booking_id = ? AND file_description = 'collection_proof'`,
      [bookingId]
    );
    console.log(`🗑️  [collection-photo] removed booking_id=${bookingId} rows=${result.affectedRows} by user=${req.user.user_id ?? req.user.userId ?? '?'}`);
    res.json({ success: true, removed: result.affectedRows });
  } catch (err) {
    console.error('❌ removeCollectionProofPhoto FAILED:', err.message);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

// ── POST /api/bookings/:bookingId/items ───────────────────────────────────────
exports.addItem = async (req, res) => {
  const { bookingId } = req.params;
  const { productId }  = req.body;
  if (!productId) {
    return res.status(400).json({ success: false, message: 'productId is required' });
  }
  try {
    // Get product details
    const [[product]] = await db.execute(
      `SELECT product_id, product_name, product_category, product_price, document_required,
              offer, offer_start_date, offer_end_date, discount_percent
       FROM ip_products WHERE product_id = ? AND product_active = 1 AND deleted_at IS NULL LIMIT 1`,
      [productId]
    );
    if (!product) {
      return res.status(404).json({ success: false, message: 'Product not found' });
    }
    // Get patient_id from the booking
    const [[booking]] = await db.execute(
      `SELECT patient_id FROM ip_bookings WHERE booking_id = ? LIMIT 1`,
      [bookingId]
    );
    if (!booking) {
      return res.status(404).json({ success: false, message: 'Booking not found' });
    }
    const unitPrice   = parseFloat(product.product_price ?? 0) || 0;
    const today       = new Date().toISOString().slice(0, 10);
    const flaggedOff  = product.offer === 'yes' || product.offer === '1' || product.offer == 1;
    const afterStart  = !product.offer_start_date || product.offer_start_date <= today;
    const beforeEnd   = !product.offer_end_date   || product.offer_end_date   >= today;
    const hasOffer    = flaggedOff && afterStart && beforeEnd;
    const discountPct = hasOffer ? (parseFloat(product.discount_percent) || 0) : 0;
    const finalPrice  = hasOffer && discountPct > 0
      ? Math.round(unitPrice * (1 - discountPct / 100) * 100) / 100
      : unitPrice;
    const actorId = req.user?.user_id ?? req.user?.userId ?? null;
    const [result] = await db.execute(
      `INSERT INTO ip_booking_items
         (booking_id, product_id, product_name_snapshot, patient_id, unit_price, final_price, added_by_role, added_by_user_id, created_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, NOW())`,
      [bookingId, product.product_id, product.product_name, booking.patient_id, unitPrice, finalPrice, req.user.role, actorId]
    );
    // Keep the booking's stored total in sync — otherwise it stays frozen at
    // whatever it was before this item was added, and everything downstream
    // that reads total_amount (payment due calc, Jayamala sync payload) goes
    // stale against the real sum of ip_booking_items.
    await db.execute(
      `UPDATE ip_bookings
       SET total_amount = total_amount + ?, amount_due = amount_due + ?, updated_at = NOW()
       WHERE booking_id = ?`,
      [finalPrice, finalPrice, bookingId]
    );
    // No individual Jayamala sync here — a newly added package now reaches
    // the client server only once, in the consolidated visit_completed
    // request fired from verifyBookingOtp. This item is still saved to
    // ip_booking_items/ip_bookings above exactly as before; only the
    // immediate per-action sync was removed.

    res.status(201).json({
      success: true,
      item: {
        bookingItemId: result.insertId,
        productId:     product.product_id,
        name:          product.product_name,
        category:      product.product_category ?? 'General',
        price:         finalPrice,
      },
    });
  } catch (err) {
    console.error('❌ addItem FAILED:', err.message);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

// ── DELETE /api/bookings/:bookingId/items/:bookingItemId ──────────────────────
exports.removeItem = async (req, res) => {
  const { bookingId, bookingItemId } = req.params;
  try {
    // Fetch before deleting — need product_id/name/price for the Jayamala
    // sync below, and price to roll back the booking's stored total.
    const [[item]] = await db.execute(
      `SELECT bi.product_id, COALESCE(bi.product_name_snapshot, p.product_name) AS name, bi.final_price AS price
       FROM ip_booking_items bi
       LEFT JOIN ip_products p ON p.product_id = bi.product_id
       WHERE bi.booking_item_id = ? AND bi.booking_id = ? AND bi.removed_at IS NULL`,
      [bookingItemId, bookingId]
    );
    if (!item) {
      return res.status(404).json({ success: false, message: 'Item not found' });
    }

    const removeActorId = req.user?.user_id ?? req.user?.userId ?? null;
    const [result] = await db.execute(
      `UPDATE ip_booking_items
       SET removed_at = NOW(), removed_by_role = ?, removed_by_user_id = ?
       WHERE booking_item_id = ? AND booking_id = ? AND removed_at IS NULL`,
      [req.user.role, removeActorId, bookingItemId, bookingId]
    );
    if (result.affectedRows === 0) {
      return res.status(404).json({ success: false, message: 'Item not found' });
    }

    // Mirror of addItem's total_amount/amount_due fix — removing an item must
    // roll the booking's stored total back down too, or it stays stale high.
    const price = parseFloat(item.price ?? 0) || 0;
    await db.execute(
      `UPDATE ip_bookings
       SET total_amount = GREATEST(0, total_amount - ?),
           amount_due    = GREATEST(0, amount_due - ?),
           updated_at    = NOW()
       WHERE booking_id = ?`,
      [price, price, bookingId]
    );

    // Overpayment check: if the customer paid more than the new total (e.g.
    // a paid test was removed), create a pending refund record so the customer
    // app surfaces "Refund ₹X pending" automatically.
    const [[fresh]] = await db.execute(
      `SELECT patient_id, amount_paid, total_amount FROM ip_bookings WHERE booking_id = ?`,
      [bookingId]
    );
    if (fresh) {
      const amountPaid = parseFloat(fresh.amount_paid ?? 0);
      const newTotal   = parseFloat(fresh.total_amount ?? 0);
      if (amountPaid > newTotal + 0.5) {
        const refundAmt = +(amountPaid - newTotal).toFixed(2);
        const refundRef = `RFN_MANUAL_${Date.now()}`;
        await db.execute(
          `INSERT INTO ip_payment_transactions
             (transaction_ref, booking_id, patient_id, payment_type,
              gross_amount, net_amount, amount_paid, amount_due,
              currency, payment_status, transaction_status, is_refund,
              gateway_transaction_id, gateway_status, paid_at)
           VALUES (?, ?, ?, 'RAZORPAY', ?, ?, ?, 0, 'INR', 'refunded', 'completed', 1, ?, 'pending', NULL)`,
          [`RFN${Date.now()}`, bookingId, fresh.patient_id,
           refundAmt, refundAmt, refundAmt, refundRef]
        );
        await db.execute(
          `UPDATE ip_bookings SET refund_amount = ?, refund_status = 'pending' WHERE booking_id = ?`,
          [refundAmt, bookingId]
        );
      }
    }

    // Sync to client server — package_removed is a proposed action, not yet
    // confirmed by Jayamala; the block log will surface a status:"failure"
    // response immediately if it's rejected.
    syncBookingToClient(Number(bookingId), {
      mobile: req.user.mobile,
      type:   'technician',
      action: 'package_removed',
      removedTest: {
        id:    item.product_id,
        name:  item.name,
        price,
      },
    }).catch(err => console.error(`[clientSync] removeItem sync failed booking_id=${bookingId}:`, err.message));

    res.json({ success: true });
  } catch (err) {
    console.error('❌ removeItem FAILED:', err.message);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

// ── GET /api/bookings/:bookingId/linked-patients ─────────────────────────────
// Returns additional patients linked to this booking by the technician
exports.getLinkedPatients = async (req, res) => {
  const { bookingId } = req.params;
  try {
    // UNION: (1) old approach — patients added to ip_patient_bookings of parent
    //        (2) new approach — sibling bookings linked via visit_group_id
    const [rows] = await db.execute(
      `SELECT p.patient_id, p.patient_name, p.patient_mobile,
              NULL AS booking_ref, NULL AS reference_no, NULL AS booking_id,
              NULL AS total_amount, NULL AS amount_due, NULL AS payment_status,
              NULL AS additional_charge_amount, NULL AS additional_charge_reason,
              NULL AS technician_discount_amount, NULL AS technician_discount_reason,
              NULL AS doctor_name, NULL AS source_channel
       FROM ip_patient_bookings pb
       JOIN ip_patients p ON p.patient_id = pb.patient_id
       WHERE pb.booking_id = ?
         AND pb.patient_id != COALESCE(
           (SELECT patient_id FROM ip_bookings WHERE booking_id = ? LIMIT 1), 0
         )

       UNION

       SELECT p.patient_id, p.patient_name, p.patient_mobile,
              b2.booking_ref, b2.reference_no, b2.booking_id,
              b2.total_amount, b2.amount_due, b2.payment_status,
              b2.additional_charge_amount, b2.additional_charge_reason,
              b2.technician_discount_amount, b2.technician_discount_reason,
              b2.referring_doctor AS doctor_name, b2.source_channel
       FROM ip_bookings b1
       JOIN ip_bookings b2 ON b2.visit_group_id = b1.visit_group_id
                           AND b2.booking_id != b1.booking_id
                           AND b2.deleted_at IS NULL
       JOIN ip_patients p ON p.patient_id = b2.patient_id
       WHERE b1.booking_id = ?
         AND b1.visit_group_id IS NOT NULL

       ORDER BY patient_id ASC`,
      [bookingId, bookingId, bookingId]
    );
    res.json({ success: true, patients: rows });
  } catch (err) {
    console.error('❌ getLinkedPatients FAILED:', err.message);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

// ── PUT /api/bookings/:bookingId/lab-status ────────────────────────────────────
exports.updateLabStatus = async (req, res) => {
  const { status, reportUrl, reportId } = req.body;
  const { bookingId } = req.params;

  const allowed = ['sample_received', 'test_in_progress', 'report_ready'];
  if (!allowed.includes(status)) {
    return res.status(400).json({
      success: false,
      message: `status must be one of: ${allowed.join(', ')}`,
    });
  }

  const socketEventMap = {
    sample_received:  'sample_received_at_lab',
    test_in_progress: 'test_in_progress',
    report_ready:     'report_ready',
  };

  try {
    await db.execute(
      `UPDATE ip_technician_collection
       SET collection_status=?, updated_at=NOW()
       WHERE booking_id=?`,
      [status, bookingId]
    );

    if (status === 'report_ready') {
      await db.execute(
        `UPDATE ip_bookings SET status='completed', updated_at=NOW() WHERE booking_id=?`,
        [bookingId]
      );
    }

    const socketPayload = { bookingId: Number(bookingId) };
    if (status === 'report_ready') {
      socketPayload.reportUrl = reportUrl ?? null;
      socketPayload.reportId  = reportId  ?? null;
    }

    _pushToPatient(bookingId, socketEventMap[status], socketPayload);
    res.json({ success: true, status });
  } catch (err) {
    console.error('❌ updateLabStatus FAILED:', err.message);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};
exports.releaseResult = async (req, res) => {
  const { bookingId, resultId } = req.params;
  try {
    const [[result]] = await db.execute(
      `SELECT result_id, test_name FROM ip_test_results
       WHERE result_id = ? AND booking_id = ? AND result_status = 'released'`,
      [resultId, bookingId]
    );

    if (!result) {
      return res.status(404).json({ success: false, message: 'Released result not found for this booking' });
    }

    const testName = result.test_name ?? 'Test';

    sendToBookingOwner(
      Number(bookingId),
      'Report Ready 📄',
      `${testName} report is ready. Open the app to view and download it.`,
      { type: 'results_released', booking_id: String(bookingId), result_id: String(resultId) }
    );

    res.json({ success: true });
  } catch (err) {
    console.error('❌ releaseResult FAILED:', err.message);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

// Customer picked this technician at checkout (createBooking /
// createFamilyBooking): the booking is theirs straight away, with the SAME
// records a technician accept writes (bookingSocket 'booking_accepted'):
//   ip_technician_collection  full row — technician id + name, status
//                             'assigned', appointment date, collection address
//                             + lat/lng, patient, slot
//   ip_bookings               status 'assigned', technician_id, technician_name
//   ip_patient_bookings       collection_status 'assigned'
//   ip_booking_requests       'accepted' row for this technician (as admin assign)
//   ip_available_slots        the time moves onto the technician's own calendar
//                             when they have it free (else it stays as booked)
//   ip_bookings (background)  served branch + distance, service charge worked
//                             out (added on arrival, as after an accept)
// bookingIds: the booking, or every member of a family visit (first = main).
// Not written: the live-location "current job" and session count — those are
// for the job in hand today and are set when the technician starts it.
async function _assignPreferredTechnician(bookingIds, technicianId, { changedBy = null } = {}) {
  const mainId = bookingIds[0];
  const [[techRow]] = await db.execute(
    `SELECT u.user_name FROM ip_technicians t LEFT JOIN ip_users u ON u.user_id = t.user_id
     WHERE t.technician_id = ? LIMIT 1`,
    [technicianId]
  );
  const techName = techRow?.user_name ?? null;

  // The time onto the technician's own calendar first, so the rows below carry
  // the slot actually held (one time for the whole visit).
  try {
    const [[cur]] = await db.execute(
      `SELECT DATE_FORMAT(b.booking_date, '%Y-%m-%d') AS slot_date, ias.slot_time, ts.technician_id AS owner_id
       FROM ip_bookings b
       LEFT JOIN ip_available_slots  ias ON ias.available_slot_id = b.available_slot_id
       LEFT JOIN ip_technician_slots ts  ON ts.tech_slot_id       = ias.technician_slot_id
       WHERE b.booking_id = ? LIMIT 1`,
      [mainId]
    );
    if (cur?.slot_time && Number(cur.owner_id) !== Number(technicianId)) {
      const [[free]] = await db.execute(
        `SELECT ias.available_slot_id, ias.technician_slot_id
         FROM ip_available_slots ias
         JOIN ip_technician_slots ts ON ts.tech_slot_id = ias.technician_slot_id
         WHERE ts.technician_id = ? AND ts.slot_date = ? AND ias.slot_time = ? AND ias.is_available = 1
         LIMIT 1`,
        [technicianId, cur.slot_date, cur.slot_time]
      );
      const moved = free ? await moveBookingToSlot(mainId, free) : false;
      logPreferred(moved
        ? `Slot — moved to technician ${technicianId}'s own time ${cur.slot_date} ${cur.slot_time} (available_slot_id=${free.available_slot_id})`
        : `Slot — technician ${technicianId} has no free time ${cur.slot_date} ${cur.slot_time}; kept the booked time`);
    }
  } catch (e) {
    logPreferred(`Slot — move failed, kept the booked time — ${e.message}`);
  }

  for (const bookingId of bookingIds) {
    const [[b]] = await db.execute(
      `SELECT b.booking_date, b.collection_address, b.collection_latitude, b.collection_longitude,
              COALESCE(pb.patient_id, b.patient_id) AS patient_id,
              COALESCE(ts.slot_id, ls.slot_id, b.slot_id) AS slot_id
       FROM ip_bookings b
       LEFT JOIN ip_patient_bookings pb  ON pb.booking_id = b.booking_id
       LEFT JOIN ip_available_slots  ias ON ias.available_slot_id = b.available_slot_id
       LEFT JOIN ip_technician_slots ts  ON ts.tech_slot_id       = ias.technician_slot_id
       LEFT JOIN ip_lab_slots        ls  ON ls.lab_slot_id        = ias.lab_slot_id
       WHERE b.booking_id = ? LIMIT 1`,
      [bookingId]
    );
    await db.execute(
      `INSERT INTO ip_technician_collection
         (booking_id, technician_id, technician_name, collection_status, collection_date,
          collection_address, collection_latitude, collection_longitude,
          patient_id, slot_id, assigned_at, created_at, updated_at)
       VALUES (?, ?, ?, 'assigned', ?, ?, ?, ?, ?, ?, NOW(), NOW(), NOW())
       ON DUPLICATE KEY UPDATE
         technician_id        = VALUES(technician_id),
         technician_name      = VALUES(technician_name),
         collection_status    = 'assigned',
         collection_date      = VALUES(collection_date),
         collection_address   = VALUES(collection_address),
         collection_latitude  = VALUES(collection_latitude),
         collection_longitude = VALUES(collection_longitude),
         patient_id           = VALUES(patient_id),
         slot_id              = VALUES(slot_id),
         assigned_at          = NOW(),
         updated_at           = NOW()`,
      [bookingId, technicianId, techName, b?.booking_date ?? null,
       b?.collection_address ?? null, b?.collection_latitude ?? null, b?.collection_longitude ?? null,
       b?.patient_id ?? null, b?.slot_id ?? null]
    );
    await db.execute(
      `UPDATE ip_bookings
       SET status = 'assigned', technician_id = ?, technician_name = ?, updated_at = NOW()
       WHERE booking_id = ? AND status <> 'cancelled'`,
      [technicianId, techName, bookingId]
    );
    await db.execute(
      `UPDATE ip_patient_bookings SET collection_status = 'assigned' WHERE booking_id = ?`,
      [bookingId]
    );
    await db.execute(
      `INSERT INTO ip_booking_requests
         (booking_id, technician_id, technician_name, request_status, total_attempts, max_attempts, last_sent_at, responded_at, updated_at)
       VALUES (?, ?, ?, 'accepted', 1, 1, NOW(), NOW(), NOW())
       ON DUPLICATE KEY UPDATE
         technician_id = VALUES(technician_id), technician_name = VALUES(technician_name),
         request_status = 'accepted', responded_at = NOW(), updated_at = NOW()`,
      [bookingId, technicianId, techName ?? '']
    );
    logPreferred(`Assigned booking_id=${bookingId} → technician_id=${technicianId} name="${techName ?? '?'}" patient_id=${b?.patient_id ?? '-'} slot_id=${b?.slot_id ?? '-'}`);
  }

  // Assignment history: 'preferred', changed by the customer who picked them.
  const logged = await assignHistory.logAssigned(bookingIds, {
    technicianId, technicianName: techName, source: assignHistory.SOURCES.PREFERRED, changedByUserId: changedBy,
  });
  logPreferred(`History — ${logged} assign-history row(s) written`);

  // Served branch (the technician's own) + service charge, as after an accept
  // or admin assign — background, never blocks the booking.
  (async () => {
    try {
      const served = await recordServingBranch(mainId, { servedBranchId: await technicianBranchId(technicianId) });
      logPreferred(served.skipped
        ? `Distance — not saved: ${served.skipped}`
        : `Distance — served branch=${served.servedBranchId ?? '-'} ${served.servedDistanceKm ?? '?'} km | original branch=${served.originalBranchId ?? '-'} ${served.originalDistanceKm ?? '?'} km`);
      const sc = await serviceCharge.calculateOnAccept(mainId, { servedDistanceKm: served.servedDistanceKm ?? null });
      logPreferred(`Service charge — ${sc.skipped ? `skipped: ${sc.skipped}` : `${sc.status} ${sc.productName ?? ''} ${sc.price != null ? `₹${sc.price}` : ''}`}`);
    } catch (e) {
      logPreferred(`Distance / service charge — failed: ${e.message}`);
    }
  })();
  return { technicianName: techName };
}
exports._assignPreferredTechnician = _assignPreferredTechnician; // for tests

// Customer picked this technician at checkout: the booking is already theirs
// (no Accept / Decline). Sent to the technician app's own token
// (services/technicianPush), as type 'preferred_assignment', which every
// installed technician app shows and which refreshes its booking list.
// "You have been assigned booking Ref No. 183114 — RAJA · 30 Dec, 3:00 PM · Coimbatore."
// members > 1: a family visit. Never throws: { sent, reason }.
async function _notifyPreferredAssignment(technicianId, bookingId, members = 1) {
  if (!bookingId) return { sent: false, reason: 'no booking' };
  const { sendToTechnician } = require('../services/technicianPush');
  const [[b]] = await db.execute(
    `SELECT b.reference_no, b.booking_ref, b.city, p.patient_name,
            DATE_FORMAT(b.booking_date, '%e %b')   AS slot_date,
            TIME_FORMAT(av.slot_time, '%h:%i %p')  AS slot_time
     FROM ip_bookings b
     LEFT JOIN ip_patients p          ON p.patient_id = b.patient_id
     LEFT JOIN ip_available_slots av  ON av.available_slot_id = b.available_slot_id
     WHERE b.booking_id = ? LIMIT 1`,
    [bookingId]
  );
  const ref  = refLabelOf(b);   // "Ref No. 183114" / "Admin No. …"
  const time = b?.slot_time ? String(b.slot_time).replace(/^0/, '') : null;
  const when = [b?.slot_date, time].filter(Boolean).join(', ');
  const details = [b?.patient_name, when, b?.city].filter(Boolean).join(' · ');
  const what = members > 1 ? `family visit${ref ? ` ${ref}` : ''} (${members} members)` : `booking${ref ? ` ${ref}` : ''}`;
  return sendToTechnician(technicianId, {
    title: 'Booking Assigned 📋',
    body:  `You have been assigned ${what}${details ? ` — ${details}` : ''}. Open the app to view.`,
    data:  { type: 'preferred_assignment', source: 'customer', bookingId, refLabel: ref ?? '' },
  });
}

exports._notifyPreferredAssignment = _notifyPreferredAssignment; // for tests

// Admin assigned (or moved) a booking: push to the technician who has it now,
// and — when it was moved — to the one who had it.
//
// The new technician's push uses type 'preferred_assignment', which the
// technician app already handles (heads-up "Booking Assigned", no Accept /
// Decline, refreshes the active bookings list) — so it works on the current
// app build. source: 'admin' lets a newer app word it "Assigned by admin".
async function _notifyAdminAssignment(bookingId, technicianId, previousTechId) {
  const { sendToTechnician } = require('../services/technicianPush');
  const [[b]] = await db.execute(
    `SELECT b.reference_no, b.booking_ref, b.city, p.patient_name,
            TIME_FORMAT(av.slot_time, '%h:%i %p') AS slot_time
     FROM ip_bookings b
     LEFT JOIN ip_patients p          ON p.patient_id = b.patient_id
     LEFT JOIN ip_available_slots av  ON av.available_slot_id = b.available_slot_id
     WHERE b.booking_id = ? LIMIT 1`,
    [bookingId]
  );
  const ref = refLabelOf(b);   // "Ref No. 183114" / "Admin No. …"
  // "RAJA · 11:00 AM · Coimbatore" — whatever is known.
  const time = b?.slot_time ? String(b.slot_time).replace(/^0/, '') : null;
  const details = [b?.patient_name, time, b?.city].filter(Boolean).join(' · ');

  const sent = await sendToTechnician(technicianId, {
    title: 'Booking Assigned by Admin 📋',
    body:  `You have been assigned booking${ref ? ` ${ref}` : ''}${details ? ` — ${details}` : ''}. ` +
           'Open the app to start the journey.',
    data:  { type: 'preferred_assignment', source: 'admin', bookingId, refLabel: ref ?? '' },
  });
  blog(`📲 [ADMIN ASSIGN] booking_id=${bookingId} push to technician ${technicianId} — ${sent.sent ? 'sent' : `skipped (${sent.reason})`}`);

  if (previousTechId) {
    const old = await sendToTechnician(previousTechId, {
      title: 'Booking Unassigned',
      body:  `You are no longer assigned to booking${ref ? ` ${ref}` : ''} (reassigned by admin).`,
      data:  { type: 'booking_unassigned', booking_id: bookingId },
    });
    blog(`📲 [ADMIN ASSIGN] booking_id=${bookingId} unassign push to technician ${previousTechId} — ${old.sent ? 'sent' : `skipped (${old.reason})`}`);
  }
}

// ── PUT /api/bookings/:bookingId/admin-status ─────────────────────────────────
// Admin override for the full booking status lifecycle.
// Updates ip_bookings, ip_technician_collection, AND ip_booking_requests
// in one atomic operation so all three tables stay in sync.
exports.updateAdminStatus = async (req, res) => {
  const { bookingId }                   = req.params;
  const { status, technicianId = null } = req.body;

  // ── Status maps ────────────────────────────────────────────────────────────
  // Which ip_bookings.status each admin status resolves to (null = no change)
  const BOOKING_STATUS_MAP = {
    pending:              'pending',
    confirmed:            'confirmed',
    technician_assigned:  'assigned',    // matches socket flow → UI shows "Technician Allocated"
    // Same values the technician app writes at each step (bookingSocket.js).
    en_route:             'en_route',
    arrived:              'arrived',
    collection_started:   'collection_started',
    sample_collected:     'sample_collected',
    otp_verified:         'otp_verified',
    handed_to_lab_pending: 'handed_to_lab_pending',
    submitted_to_lab:      'handed_to_lab',  // admin verifies the technician's handover submission
    processing:            null,
    partial:               null,
    results_ready:        'completed',
    completed:            'completed',
    cancelled:            'cancelled',
  };

  // Which ip_technician_collection.collection_status each admin status resolves to
  const COLLECTION_STATUS_MAP = {
    technician_assigned: 'assigned',
    en_route:            'en_route',
    arrived:             'arrived',
    collection_started:  'collection_started',
    sample_collected:    'sample_collected',
    otp_verified:        'otp_verified',
    handed_to_lab_pending: 'handed_to_lab_pending',
    submitted_to_lab:    'handed_to_lab',
    // Lab is working on it: the technician's part stays finished (handed
    // over) — 'collected' would put it back on their Dashboard.
    processing:          'handed_to_lab',
    partial:             'handed_to_lab',
    results_ready:       'completed',
    completed:           'completed',
    cancelled:           'cancelled',
  };

  if (!Object.prototype.hasOwnProperty.call(BOOKING_STATUS_MAP, status)) {
    return res.status(400).json({
      success: false,
      message: `Invalid status. Allowed: ${Object.keys(BOOKING_STATUS_MAP).join(', ')}`,
    });
  }

  try {
    // ── 1. Update ip_bookings ──────────────────────────────────────────────
    const newBookingStatus = BOOKING_STATUS_MAP[status];
    if (newBookingStatus) {
      await db.execute(
        `UPDATE ip_bookings SET status = ?, updated_at = NOW() WHERE booking_id = ?`,
        [newBookingStatus, bookingId]
      );
    }

    // ── 2. Update / create ip_technician_collection ───────────────────────
    const collectionStatus = COLLECTION_STATUS_MAP[status];
    // Admin moved the booking from one technician to another (told below).
    let previousTechId = null;
    if (collectionStatus) {
      const [[existing]] = await db.execute(
        `SELECT tc.technician_id FROM ip_technician_collection tc WHERE tc.booking_id = ? LIMIT 1`,
        [bookingId]
      );

      const reassigning = existing && status === 'technician_assigned' && technicianId
        && Number(technicianId) !== Number(existing.technician_id);

      if (reassigning) {
        // A different technician chosen: the booking moves to them.
        const [[techRow]] = await db.execute(
          `SELECT u.user_name FROM ip_technicians t
           JOIN ip_users u ON u.user_id = t.user_id
           WHERE t.technician_id = ? LIMIT 1`,
          [technicianId]
        );
        await db.execute(
          `UPDATE ip_technician_collection
           SET technician_id = ?, technician_name = ?, collection_status = ?,
               assigned_at = NOW(), updated_at = NOW()
           WHERE booking_id = ?`,
          [technicianId, techRow?.user_name ?? null, collectionStatus, bookingId]
        );
        previousTechId = existing.technician_id;
        // The old technician is free for other jobs again.
        freeTechnician(previousTechId, Number(bookingId));
        blog(`🔁 [ADMIN ASSIGN] booking_id=${bookingId} reassigned technician ${previousTechId} → ${technicianId}`);
      } else if (existing) {
        // Row already exists — just update the status
        await db.execute(
          `UPDATE ip_technician_collection
           SET collection_status = ?, updated_at = NOW()
           WHERE booking_id = ?`,
          [collectionStatus, bookingId]
        );
      } else if (technicianId) {
        // No row yet — admin is manually assigning a technician; create the row
        const [[booking]] = await db.execute(
          `SELECT b.booking_date, b.collection_address, b.collection_latitude, b.collection_longitude,
                  b.slot_id, pb.patient_id
           FROM ip_bookings b
           LEFT JOIN ip_patient_bookings pb ON pb.booking_id = b.booking_id
           WHERE b.booking_id = ? LIMIT 1`,
          [bookingId]
        );
        const [[techRow]] = await db.execute(
          `SELECT u.user_name FROM ip_technicians t
           JOIN ip_users u ON u.user_id = t.user_id
           WHERE t.technician_id = ? LIMIT 1`,
          [technicianId]
        );
        await db.execute(
          `INSERT INTO ip_technician_collection
             (booking_id, technician_id, technician_name, collection_status, collection_date,
              collection_address, collection_latitude, collection_longitude,
              patient_id, slot_id, assigned_at, created_at, updated_at)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NOW(), NOW(), NOW())
           ON DUPLICATE KEY UPDATE
             collection_status = VALUES(collection_status),
             technician_name   = VALUES(technician_name),
             updated_at        = NOW()`,
          [
            bookingId, technicianId, techRow?.user_name ?? null, collectionStatus,
            booking?.booking_date         ?? null,
            booking?.collection_address   ?? null,
            booking?.collection_latitude  ?? null,
            booking?.collection_longitude ?? null,
            booking?.patient_id           ?? null,
            booking?.slot_id              ?? null,
          ]
        );
      }
      // If no row and no technicianId provided, skip — can't create without a tech
    }

    // Admin moved the visit to arrival or later: the service charge worked out
    // at accept goes into the bill now (no-op when there is none to add).
    if (collectionStatus && serviceCharge.ARRIVED_OR_LATER.includes(collectionStatus)) {
      const sc = await serviceCharge.applyOnArrival(bookingId);
      if (!sc.skipped) blog(`💰 [ADMIN STATUS] booking_id=${bookingId} service charge ₹${sc.fare} added on ${collectionStatus} — due ₹${sc.amountDue}`);
    }

    // ── 3. Update ip_booking_requests ─────────────────────────────────────
    if (status === 'technician_assigned') {
      // Resolve the technician to record against the request
      const [[tc]] = await db.execute(
        `SELECT technician_id FROM ip_technician_collection WHERE booking_id = ? LIMIT 1`,
        [bookingId]
      );
      const assignedTechId = tc?.technician_id ?? technicianId;

      if (assignedTechId) {
        // A search still running for this booking ends here — otherwise other
        // technicians keep getting the offer and one could accept it. The
        // customer's room stays (endSearch, unlike a cancel).
        if (typeof endSearch === 'function' && endSearch(Number(bookingId))) {
          blog(`🛑 [ADMIN ASSIGN] booking_id=${bookingId} running dispatch search stopped — tech=${assignedTechId}`);
        }

        // Fetch technician display name to keep ip_booking_requests consistent with socket inserts
        const [[techRow]] = await db.execute(
          `SELECT u.user_name FROM ip_technicians t
           JOIN ip_users u ON u.user_id = t.user_id
           WHERE t.technician_id = ? LIMIT 1`,
          [assignedTechId]
        );
        const techName = techRow?.user_name || '';

        await db.execute(
          `INSERT INTO ip_booking_requests
             (booking_id, technician_id, technician_name, request_status, total_attempts, max_attempts, last_sent_at, responded_at, updated_at)
           VALUES (?, ?, ?, 'accepted', 1, 1, NOW(), NOW(), NOW())
           ON DUPLICATE KEY UPDATE
             request_status = 'accepted',
             responded_at   = NOW(),
             updated_at     = NOW()`,
          [bookingId, assignedTechId, techName]
        );
        // Expire any other pending requests for this booking
        await db.execute(
          `UPDATE ip_booking_requests
           SET request_status = 'expired', updated_at = NOW()
           WHERE booking_id = ? AND technician_id != ? AND request_status = 'pending'`,
          [bookingId, assignedTechId]
        );

        // Admin assignment: the serving branch is the assigned technician's
        // own branch, measured customer → branch like dispatch. Logging only
        // if it fails — the assignment itself is already saved.
        try {
          const served = await recordServingBranch(bookingId, {
            servedBranchId: await technicianBranchId(assignedTechId),
          });
          blog(served.skipped
            ? `📏 [ADMIN ASSIGN] booking_id=${bookingId} distance not saved — ${served.skipped}`
            : `📏 [ADMIN ASSIGN] booking_id=${bookingId} tech=${assignedTechId} served branch=${served.servedBranchId ?? '-'} ` +
              `${served.servedDistanceKm ?? '?'} km | original branch=${served.originalBranchId ?? '-'} ${served.originalDistanceKm ?? '?'} km` +
              ` | difference ${formatDifference(served.differenceKm)}`);
          // Service charge from the technician's branch, up and down — added
          // to the bill when they arrive.
          const sc = await serviceCharge.calculateOnAccept(bookingId, { servedDistanceKm: served.servedDistanceKm ?? null });
          blog(`💰 [ADMIN ASSIGN] booking_id=${bookingId} service charge ${sc.skipped ? `skipped — ${sc.skipped}`
            : `${sc.status} — ${sc.productName ?? 'no product'} ${sc.price != null ? `₹${sc.price}` : ''} for ${sc.roundTripKm} km up & down`}`);
        } catch (distErr) {
          blog(`⚠️  [ADMIN ASSIGN] booking_id=${bookingId} distance not saved — ${distErr.message}`);
        }

        // Same notification the natural in-app accept flow sends
        // (bookingSocket.js's booking_accepted handler) — admin-assigned
        // bookings previously left the patient with no indication a
        // technician had been assigned at all.
        sendToBookingOwner(
          bookingId,
          'Phlebotomist Assigned 🧑‍⚕️',
          `${techName || 'Your phlebotomist'} has been assigned to your booking. They will be on their way soon.`,
          { type: 'technician_assigned', booking_id: String(bookingId) }
        );

        // Tell the technician too (and the one it was taken from).
        // Fire-and-forget — the assignment is already saved.
        _notifyAdminAssignment(Number(bookingId), assignedTechId, previousTechId)
          .catch((e) => blog(`⚠️  [ADMIN ASSIGN] booking_id=${bookingId} technician push failed — ${e.message}`));
      }
    } else if (status === 'cancelled') {
      await db.execute(
        `UPDATE ip_booking_requests
         SET request_status = 'expired', updated_at = NOW()
         WHERE booking_id = ? AND request_status = 'pending'`,
        [bookingId]
      );
      // Same clean-up as a customer cancel.
      stopDispatch(Number(bookingId));
      const [[cancelled]] = await db.execute(
        `SELECT b.available_slot_id, tc.technician_id
         FROM ip_bookings b
         LEFT JOIN ip_technician_collection tc ON tc.booking_id = b.booking_id
         WHERE b.booking_id = ?`,
        [bookingId]
      );
      await releaseSlotIfUnused(cancelled?.available_slot_id);
      if (cancelled?.technician_id) freeTechnician(cancelled.technician_id, Number(bookingId));
    }

    console.log(`✅ updateAdminStatus — booking_id=${bookingId} → ${status}`);
    res.json({ success: true, status });
  } catch (err) {
    console.error('❌ updateAdminStatus FAILED:', err.message);
    res.status(500).json({ success: false, message: 'Server error', detail: err.message });
  }
};

exports.updateBookingItems = async (req, res) => {
  const { bookingId } = req.params;
  const { items = [], serviceCharge = 0 } = req.body;
  const clientId = req.user.client_id;

  if (!items.length) {
    return res.status(400).json({ success: false, message: 'At least one item required' });
  }

  const conn = await db.getConnection();
  try {
    await conn.beginTransaction();

    const [[booking]] = await conn.execute(
      `SELECT b.booking_id, b.patient_id, b.status, b.amount_paid, b.payment_status,
              tc.collection_status
       FROM ip_bookings b
       LEFT JOIN ip_technician_collection tc ON tc.booking_id = b.booking_id
       WHERE b.booking_id = ? AND b.client_id = ? AND b.deleted_at IS NULL`,
      [bookingId, clientId]
    );
    if (!booking) {
      await conn.rollback();
      return res.status(404).json({ success: false, message: 'Booking not found' });
    }

    // Dynamic rules from ip_settings (defaults match the seeded values)
    const blockIfPaid    = settings.getBool('booking_edit_block_if_paid', true);
    const blockedStatuses = settings.getList(
      'booking_edit_block_collection_statuses',
      ['en_route', 'arrived', 'collection_started', 'sample_collected', 'handed_to_lab']
    );

    if (blockIfPaid && booking.payment_status === 'paid') {
      await conn.rollback();
      return res.status(400).json({ success: false, message: 'Paid bookings cannot be edited' });
    }
    if (booking.collection_status && blockedStatuses.includes(booking.collection_status)) {
      await conn.rollback();
      return res.status(400).json({ success: false, message: 'Phlebotomist is already on the way — booking cannot be edited' });
    }

    // Load active items — serves price check and soft-delete comparison
    const [currentItems] = await conn.execute(
      'SELECT booking_item_id, product_id, final_price FROM ip_booking_items WHERE booking_id = ? AND removed_at IS NULL',
      [bookingId]
    );
    const prices = await checkItemPrices(conn, items, { kept: currentItems });
    if (!prices.ok) {
      await conn.rollback();
      return res.status(409).json({ success: false, message: prices.message });
    }

    // Map product_id → booking_item_id for soft-delete comparison
    const existingMap   = new Map(currentItems.map(r => [r.product_id, r.booking_item_id]));
    const newProductIds = new Set(items.map(i => Number(i.packageId) || 0).filter(id => id > 0));
    const actorId       = req.user?.user_id ?? req.user?.userId ?? null;

    // Soft-delete items removed from the submitted list
    for (const [productId, itemId] of existingMap) {
      if (!newProductIds.has(productId)) {
        await conn.execute(
          `UPDATE ip_booking_items SET removed_at = NOW(), removed_by_role = 'customer', removed_by_user_id = ? WHERE booking_item_id = ?`,
          [actorId, itemId]
        );
      }
    }

    // INSERT only genuinely new items; skip those already in the DB
    let newTotal = 0;
    for (const item of items) {
      const rawId      = item.packageId ? Number(item.packageId) : null;
      const finalPrice = item.finalPrice ?? 0;
      newTotal += finalPrice;
      if (rawId && rawId > 0 && existingMap.has(rawId)) continue; // kept — no INSERT needed
      let validProductId = 0, productName = null;
      if (rawId) {
        const [pkgCheck] = await conn.execute(
          'SELECT product_id, product_name FROM ip_products WHERE product_id = ? LIMIT 1', [rawId]
        );
        if (pkgCheck.length > 0) { validProductId = rawId; productName = pkgCheck[0].product_name ?? null; }
      }
      const unitPrice = item.originalPrice ?? finalPrice;
      await conn.execute(
        `INSERT INTO ip_booking_items
           (booking_id, product_id, product_name_snapshot, patient_id, unit_price, final_price, added_by_role, added_by_user_id, created_at)
         VALUES (?, ?, ?, ?, ?, ?, 'customer', ?, NOW())`,
        [bookingId, validProductId, productName, booking.patient_id, unitPrice, finalPrice, req.user.user_id]
      );
    }

    newTotal += Number(serviceCharge) || 0;

    const amountPaid   = Number(booking.amount_paid) || 0;
    const newAmountDue = Math.max(0, newTotal - amountPaid);
    await conn.execute(
      `UPDATE ip_bookings SET total_amount = ?, amount_due = ?, updated_at = NOW() WHERE booking_id = ?`,
      [newTotal, newAmountDue, bookingId]
    );
    await conn.execute(
      `UPDATE ip_payment_transactions
       SET net_amount = ?, amount_due = ?, updated_at = NOW()
       WHERE booking_id = ? AND (is_refund = 0 OR is_refund IS NULL)`,
      [newTotal, newAmountDue, bookingId]
    );

    // Find doc-required booking_item_ids in the new selection
    const [docReqRows] = await conn.execute(
      `SELECT bi.booking_item_id
       FROM ip_booking_items bi
       JOIN ip_products p ON p.product_id = bi.product_id
       WHERE bi.booking_id = ?
         AND bi.removed_at IS NULL
         AND p.document_required IN (1, '1', 'yes')`,
      [bookingId]
    );
    const docRequiredItemIds = docReqRows.map(r => r.booking_item_id);

    // If no doc-required tests remain, remove stale prescription documents
    if (docRequiredItemIds.length === 0) {
      await conn.execute(
        `DELETE FROM ip_booking_documents WHERE booking_id = ? AND file_description = 'prescription'`,
        [bookingId]
      );
    }

    await conn.commit();
    console.log(`✅ updateBookingItems → booking_id=${bookingId} new_total=₹${newTotal}`);
    res.json({ success: true, newTotal, newAmountDue, docRequiredItemIds });
  } catch (err) {
    await conn.rollback();
    console.error('❌ updateBookingItems FAILED:', err.message);
    res.status(500).json({ success: false, message: 'Server error', detail: err.message });
  } finally {
    conn.release();
  }
};

// ── POST /api/bookings/:bookingId/self-edit ────────────────────────────────────
// Customer-initiated test edit after booking is paid.
// Additions  → requires razorpayPaymentId for the diff; returns needsTopUp:true if missing.
// Removals   → server auto-refunds the diff via Razorpay; no client payment needed.
// Pay-later  → just swaps items with no payment action.
exports.selfEditItems = async (req, res) => {
  const { bookingId } = req.params;
  const { items = [], razorpayPaymentId, payDiffLater = false, topUpAmount } = req.body;
  const clientId = req.user.client_id;

  if (!items.length) {
    return res.status(400).json({ success: false, message: 'At least one test is required' });
  }

  const conn = await db.getConnection();
  try {
    await conn.beginTransaction();

    const [[booking]] = await conn.execute(
      `SELECT b.booking_id, b.patient_id, b.status, b.total_amount, b.amount_paid,
              b.payment_status, b.amount_due,
              tc.collection_status
       FROM ip_bookings b
       LEFT JOIN ip_technician_collection tc ON tc.booking_id = b.booking_id
       WHERE b.booking_id = ? AND b.client_id = ? AND b.deleted_at IS NULL`,
      [bookingId, clientId]
    );
    if (!booking) {
      await conn.rollback();
      return res.status(404).json({ success: false, message: 'Booking not found' });
    }

    const blockedCollectionStatuses = ['en_route', 'arrived', 'collection_started', 'sample_collected', 'handed_to_lab'];
    const blockedBookingStatuses    = [
      'en_route', 'arrived', 'collection_started', 'sample_collected', 'collected', 'otp_verified',
      'submitted', 'handed_to_lab_pending', 'handed_to_lab', 'completed', 'cancelled',
    ];
    if (blockedCollectionStatuses.includes(booking.collection_status)) {
      await conn.rollback();
      return res.status(400).json({ success: false, message: 'Cannot edit — phlebotomist is already on the way' });
    }
    if (blockedBookingStatuses.includes(booking.status)) {
      await conn.rollback();
      return res.status(400).json({ success: false, message: 'Cannot edit booking in its current status' });
    }

    // Prices and availability, checked before any payment is asked for or
    // recorded: a test already on the booking may stay at its booked price;
    // anything new must be an active catalog product at its current price.
    const [keptItems] = await conn.execute(
      'SELECT booking_item_id, product_id, final_price FROM ip_booking_items WHERE booking_id = ? AND removed_at IS NULL',
      [bookingId]
    );
    const prices = await checkItemPrices(conn, items, { kept: keptItems });
    if (!prices.ok) {
      await conn.rollback();
      return res.status(409).json({ success: false, message: prices.message });
    }

    // Derive old items total from already-loaded rows (avoids a second query)
    const oldItemsTotal = keptItems.reduce((sum, r) => sum + (Number(r.final_price) || 0), 0);
    const oldTotal      = Number(booking.total_amount) || 0;
    const serviceCharge = Math.max(0, oldTotal - oldItemsTotal);

    // Calculate new totals from submitted items
    let newItemsTotal = 0;
    for (const item of items) newItemsTotal += Number(item.finalPrice) || 0;
    const newTotal    = newItemsTotal + serviceCharge;
    const diffAmount  = Math.round((newTotal - oldTotal) * 100) / 100; // positive = owes more

    const amountPaid = Number(booking.amount_paid) || 0;
    const isPaid     = booking.payment_status === 'paid';

    // Additions on a paid booking — client must either pay now or defer to collection
    if (diffAmount > 0.5 && isPaid && !razorpayPaymentId && !payDiffLater) {
      await conn.rollback();
      return res.json({
        success: false, needsTopUp: true, diffAmount,
        message: `Pay ₹${Math.round(diffAmount)} to add the selected tests`,
      });
    }

    // Record top-up payment when provided.
    // topUpAmount (from Flutter) = newTotal - amountPaid (clears all outstanding).
    // Fall back to diffAmount if topUpAmount not sent (older clients).
    const actualTopUp = topUpAmount ? Number(topUpAmount) : diffAmount;
    let topUp = null;
    if (diffAmount > 0.5 && isPaid && razorpayPaymentId) {
      topUp = await verifyRazorpayPayment(razorpayPaymentId, { amount: actualTopUp, checkReuse: true });
      if (!topUp.ok) {
        await conn.rollback();
        return res.status(402).json({ success: false, message: topUp.message });
      }
      await conn.execute(
        `INSERT INTO ip_payment_transactions
           (transaction_ref, booking_id, patient_id, payment_type,
            gross_amount, net_amount, amount_paid, amount_due,
            currency, payment_status, transaction_status, is_refund,
            gateway_transaction_id, gateway_status, paid_at)
         VALUES (?, ?, ?, 'RAZORPAY', ?, ?, ?, 0, 'INR', 'paid', 'completed', 0, ?, 'success', NOW())`,
        [`TUP${Date.now()}`, bookingId, booking.patient_id,
         actualTopUp, actualTopUp, actualTopUp, razorpayPaymentId]
      );
    }

    // Auto-refund removals only when the customer has actually overpaid relative to the new total.
    // If amount_due > 0 (e.g. Pay Later additions), removing a test just reduces the due — no refund.
    let refundIssued = false;
    if (diffAmount < -0.5 && isPaid && amountPaid > newTotal) {
      // Refund only what was actually overpaid — never more than amount_paid.
      const refundAmount = Math.min(amountPaid - newTotal, amountPaid);

      // Always insert the refund record so the DB stays accurate.
      // Attempt the Razorpay API call to get a real refund ID; fall back to a
      // local reference if it fails (test-mode payments, network error, etc.).
      // Loop all non-refund paid transactions LIFO — newest payment first
      // (top-up from a prior selfEditItems) so each Razorpay payment ID is
      // only refunded up to its own captured amount, covering the total
      // refundAmount across multiple transactions when needed.
      const auth = 'Basic ' + Buffer.from(`${process.env.RAZORPAY_KEY_ID}:${process.env.RAZORPAY_KEY_SECRET}`).toString('base64');
      const [txns] = await conn.execute(
        `SELECT gateway_transaction_id, amount_paid AS captured_amount
         FROM ip_payment_transactions
         WHERE booking_id = ? AND (is_refund = 0 OR is_refund IS NULL)
           AND gateway_transaction_id IS NOT NULL AND payment_status = 'paid'
         ORDER BY created_at DESC`,
        [bookingId]
      );
      let remaining = refundAmount;
      for (const txn of txns) {
        if (remaining <= 0.5) break;
        const toRefund = Math.min(remaining, txn.captured_amount);
        let rzpRefundId = null;
        try {
          const rzpRes = await fetch(
            `https://api.razorpay.com/v1/payments/${txn.gateway_transaction_id}/refund`,
            { method: 'POST', headers: { Authorization: auth, 'Content-Type': 'application/json' },
              body: JSON.stringify({ amount: Math.round(toRefund * 100) }) }
          );
          const rzpBody = await rzpRes.json();
          if (rzpRes.ok && rzpBody.id) rzpRefundId = rzpBody.id;
          else console.warn(`[selfEditItems] Razorpay refund skipped payment_id=${txn.gateway_transaction_id}:`, rzpBody);
        } catch (err) {
          console.error(`[selfEditItems] Razorpay refund error booking_id=${bookingId} payment_id=${txn.gateway_transaction_id}:`, err.message);
        }
        await conn.execute(
          `INSERT INTO ip_payment_transactions
             (transaction_ref, booking_id, patient_id, payment_type,
              gross_amount, net_amount, amount_paid, amount_due,
              currency, payment_status, transaction_status, is_refund,
              gateway_transaction_id, gateway_status, paid_at)
           VALUES (?, ?, ?, 'RAZORPAY', ?, ?, ?, 0, 'INR', 'refunded', 'completed', 1, ?, ?, NULL)`,
          [`RFN${Date.now()}`, bookingId, booking.patient_id,
           toRefund, toRefund, toRefund,
           rzpRefundId ?? `RFN_MANUAL_${Date.now()}`, rzpRefundId ? 'refunded' : 'pending']
        );
        remaining -= toRefund;
        refundIssued = true;
      }
      // No Razorpay payment found — insert a manual pending record so DB stays accurate
      if (!refundIssued) {
        await conn.execute(
          `INSERT INTO ip_payment_transactions
             (transaction_ref, booking_id, patient_id, payment_type,
              gross_amount, net_amount, amount_paid, amount_due,
              currency, payment_status, transaction_status, is_refund,
              gateway_transaction_id, gateway_status, paid_at)
           VALUES (?, ?, ?, 'RAZORPAY', ?, ?, ?, 0, 'INR', 'refunded', 'completed', 1, ?, 'pending', NULL)`,
          [`RFN${Date.now()}`, bookingId, booking.patient_id,
           refundAmount, refundAmount, refundAmount,
           `RFN_MANUAL_${Date.now()}`]
        );
        refundIssued = true;
      }
    }

    // Soft-delete removed items; INSERT genuinely new ones; keep unchanged rows
    const selfExistingMap   = new Map(keptItems.map(r => [r.product_id, r.booking_item_id]));
    const selfNewProductIds = new Set(items.map(i => Number(i.packageId) || 0).filter(id => id > 0));
    const selfActorId       = req.user?.user_id ?? req.user?.userId ?? null;

    for (const [productId, itemId] of selfExistingMap) {
      if (!selfNewProductIds.has(productId)) {
        await conn.execute(
          `UPDATE ip_booking_items SET removed_at = NOW(), removed_by_role = 'customer', removed_by_user_id = ? WHERE booking_item_id = ?`,
          [selfActorId, itemId]
        );
      }
    }
    for (const item of items) {
      const rawId = item.packageId ? Number(item.packageId) : null;
      const price = Number(item.finalPrice) || 0;
      if (rawId && rawId > 0 && selfExistingMap.has(rawId)) continue; // kept — no INSERT needed
      let productId = 0, productName = null;
      if (rawId) {
        const [rows] = await conn.execute(
          'SELECT product_id, product_name FROM ip_products WHERE product_id = ? LIMIT 1', [rawId]);
        if (rows.length) { productId = rawId; productName = rows[0].product_name ?? null; }
      }
      await conn.execute(
        `INSERT INTO ip_booking_items
           (booking_id, product_id, product_name_snapshot, patient_id, unit_price, final_price, added_by_role, added_by_user_id, created_at)
         VALUES (?, ?, ?, ?, ?, ?, 'customer', ?, NOW())`,
        [bookingId, productId, productName, booking.patient_id, price, price, req.user.user_id]
      );
    }

    // Update booking totals
    // - Top-up paid now: increase amount_paid by actualTopUp (clears prior due too)
    // - Refund issued:   decrease amount_paid by refund amount (diffAmount is negative)
    // - Pay later:       amount_paid unchanged; diff surfaces in amount_due
    const newAmountPaid = isPaid && diffAmount > 0.5 && razorpayPaymentId
      ? amountPaid + actualTopUp
      : refundIssued
        ? newTotal   // refund covered the overpayment; customer now paid exactly the new total
        : amountPaid;
    const newAmountDue  = Math.max(0, newTotal - newAmountPaid);
    await conn.execute(
      `UPDATE ip_bookings SET total_amount = ?, amount_paid = ?, amount_due = ?, updated_at = NOW() WHERE booking_id = ?`,
      [newTotal, newAmountPaid, newAmountDue, bookingId]
    );

    await conn.commit();

    if (topUp?.status === 'authorized') captureRazorpayPayment(razorpayPaymentId, topUp.amount);
    console.log(`✅ selfEditItems booking_id=${bookingId} diff=₹${diffAmount} refund=${refundIssued}`);
    res.json({
      success: true, newTotal, diffAmount,
      refundIssued,
      refundAmount: diffAmount < -0.5 && isPaid ? Math.abs(diffAmount) : 0,
      message: refundIssued
        ? `Tests updated. ₹${Math.round(Math.abs(diffAmount))} refund in 5–7 days.`
        : 'Tests updated successfully.',
    });

    syncBookingToClient(Number(bookingId), {
      mobile: req.user.mobile,
      type:   req.user.user_type ?? 'customer',
      action: 'package_update',
    }).catch(err => console.error(`[clientSync] selfEditItems sync failed booking_id=${bookingId}:`, err.message));
  } catch (err) {
    await conn.rollback();
    console.error('❌ selfEditItems FAILED:', err.message);
    res.status(500).json({ success: false, message: 'Server error' });
  } finally {
    conn.release();
  }
};

// ── POST /api/bookings/family ─────────────────────────────────────────────────
// Creates multiple bookings in one transaction sharing the same slot/visit.
// members[] = [{ patientId, items, totalAmount, serviceCharge }, ...]
// First member carries the service charge; additional members have serviceCharge = 0.
exports.createFamilyBooking = async (req, res) => {
  blog('\n🔵 [CREATE FAMILY BOOKING] ──────────────────────────');
  const clientId = req.user.client_id;
  const userId   = req.user.user_id;

  const {
    members                = [],
    availableSlotId        = null,
    collectionDate         = null,
    bookingType            = 'home_collection',
    collectionAddress      = null,
    collectionPincode      = null,
    collectionCity         = null,
    collectionLatitude     = null,
    collectionLongitude    = null,
    branchId               = null,
    paymentType            = 'pay_later',
    razorpayPaymentId      = null,
    razorpayOrderId        = null,
    notes                  = null,
    preferredTechnicianId  = null,
  } = req.body;

  blog(`[family-notes] req.body keys: ${Object.keys(req.body).join(', ')}`);
  blog(`[family-notes] notes from body: ${JSON.stringify(notes)} | members: ${members.length}`);

  if (!Array.isArray(members) || members.length < 2) {
    return res.status(400).json({ success: false, message: 'At least 2 members required' });
  }

  if (!settings.getBool('family_booking_enabled', true)) {
    return res.status(403).json({ success: false, message: 'Family booking is currently unavailable' });
  }

  const maxMembers = parseInt(settings.get('family_booking_max_members', '4'), 10);
  if (members.length > maxMembers) {
    return res.status(400).json({ success: false, message: `Maximum ${maxMembers} members allowed per visit` });
  }
  // The collection location decides the service charge when a technician
  // accepts (customer ↔ branch distance) — same check as createBooking.
  if (bookingType === 'home_collection' && (collectionLatitude == null || collectionLongitude == null)) {
    return res.status(422).json({
      success: false, code: 'MISSING_COORDINATES',
      message: 'Collection location is required for Home Collection bookings',
    });
  }

  const isPaid = paymentType === 'full' && razorpayPaymentId;

  // Future-date visits are held until the cron scheduler fires dispatch —
  // same rule as createBooking.
  const todayIST      = new Date().toLocaleDateString('en-CA', { timeZone: 'Asia/Kolkata' });
  const bookingStatus = (collectionDate && collectionDate > todayIST) ? 'scheduled' : 'pending';

  // visitGroupId is derived below from the FIRST member's own booking_id
  // (assigned atomically by the database) once it's known — not from
  // Date.now(), which two different customers' family-booking requests
  // landing in the same millisecond could collide on. That was a real,
  // confirmed defect (LT-011): two unrelated customers' bookings silently
  // merged into one visit group, and collectPayment's own ownership check
  // trusts visit_group_id to decide who may collect payment on which
  // booking — so the collision was a real cross-customer risk, not just a
  // bookkeeping oddity. Left null here; set once the first member's real
  // booking_id exists (see inside the loop below).
  let visitGroupId = null;

  // Resolve slot → lab_slot_id / technician_slot_id
  let labSlotId  = null;
  let techSlotId = null;
  if (availableSlotId) {
    try {
      const [[avSlot]] = await db.execute(
        `SELECT lab_slot_id, technician_slot_id FROM ip_available_slots WHERE available_slot_id = ?`,
        [availableSlotId]
      );
      if (avSlot) { labSlotId = avSlot.lab_slot_id ?? null; techSlotId = avSlot.technician_slot_id ?? null; }
    } catch (_) {}
  }

  const conn = await db.getConnection();
  try {
    await conn.beginTransaction();
    const createdBookings = [];
    let isFirstMember = true;

    const activeMembers = members.filter(m => m.patientId);
    const allItems = activeMembers.flatMap(m => m.items ?? []);
    const prices = await checkItemPrices(conn, allItems);
    if (!prices.ok) {
      await conn.rollback();
      return res.status(409).json({ success: false, message: prices.message });
    }

    // Calculate Home Collection service charge at booking time for the primary member.
    let familyFare = null;
    if (bookingType === 'home_collection' && branchId) {
      try {
        const mainBranchId = await resolveMainBranchId(branchId, conn);
        familyFare = await calculateHomeCollectionProduct({
          branchId: mainBranchId,
          pickupLat: collectionLatitude,
          pickupLng: collectionLongitude,
          dbConn: conn,
        });
        blog(`💰 [CREATE FAMILY BOOKING] fare calculated: branchId=${branchId}→mainBranchId=${mainBranchId} distanceKm=${familyFare.distanceKm} fare=₹${familyFare.finalFare}`);
      } catch (err) {
        if (err instanceof FareCalculationError) {
          blog(`⚠️  [CREATE FAMILY BOOKING] fare calculation failed: ${err.code} — ${err.message}`);
        } else {
          throw err;
        }
      }
    }

    // One Razorpay payment covers every member. Same rule as createBooking:
    // it is only captured after the visit is saved.
    const sumPrices = (items) => items.reduce((sum, item) => sum + (Number(item.finalPrice) || 0), 0);
    const visitTotal = Number((sumPrices(allItems) + (familyFare?.finalFare ?? 0)).toFixed(2));
    let verifiedPayment = null;
    if (isPaid) {
      verifiedPayment = await verifyRazorpayPayment(razorpayPaymentId, { amount: visitTotal, checkReuse: true });
      if (!verifiedPayment.ok) {
        await conn.rollback();
        return res.status(402).json({ success: false, message: verifiedPayment.message });
      }
    }

    for (const member of members) {
      const { patientId, items = [], doctorName: memberDoctorName = null } = member;
      if (!patientId) continue;

      // Resolve patient_id_ref
      let resolvedPatientIdRef = null;
      const [[patRow]] = await conn.execute(
        `SELECT patient_id_ref, client_id FROM ip_patients WHERE patient_id = ? LIMIT 1`, [patientId]
      );
      if (patRow?.client_id != null && patRow.client_id !== clientId) {
        await conn.rollback();
        return res.status(403).json({ success: false, message: 'This patient is not on your account' });
      }
      if (patRow?.patient_id_ref) resolvedPatientIdRef = patRow.patient_id_ref;

      // Primary member carries the service charge; additional members have 0.
      const memberFare        = (isFirstMember && familyFare) ? familyFare.finalFare           : 0;
      const totalAmount       = Number((sumPrices(items) + memberFare).toFixed(2));
      const memberDistanceKm  = (isFirstMember && familyFare) ? familyFare.distanceKm          : null;
      const memberScProductId = (isFirstMember && familyFare) ? familyFare.product.product_id : null;

      const amountPaid  = isPaid ? totalAmount : 0;
      const amountDue   = isPaid ? 0 : totalAmount;
      const txPayType   = isPaid ? 'RAZORPAY' : 'PAY_LATER';

      const [bResult] = await conn.execute(
        `INSERT INTO ip_bookings
           (booking_ref, client_id, branch_id, booking_date, lab_slot_id, available_slot_id,
            booking_type, status, total_amount, discount_amount,
            amount_paid, amount_due, source_channel, notes, referring_doctor,
            collection_address, postal_code, city,
            collection_latitude, collection_longitude,
            home_collection_fare, home_collection_distance_km, service_charge_product_id,
            patient_id, patient_id_ref, product_id,
            payment_status, visit_group_id, start_datetime, end_datetime, created_by, created_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, 'mobile_app', ?, ?,
                 ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, NOW(), NOW(), ?, NOW())`,
        [null, clientId, branchId ?? null, collectionDate ?? null, labSlotId ?? null, availableSlotId ?? null,
         bookingType, bookingStatus, totalAmount, amountPaid, amountDue, notes ?? null, memberDoctorName ?? null,
         collectionAddress ?? null, collectionPincode ?? null, collectionCity ?? null,
         collectionLatitude ?? null, collectionLongitude ?? null,
         memberFare, memberDistanceKm, memberScProductId,
         patientId, resolvedPatientIdRef,
         isPaid ? 'paid' : 'unpaid',
         visitGroupId, userId ?? null]
      );
      const carriesServiceCharge = isFirstMember && bookingType === 'home_collection';
      isFirstMember = false;
      const bookingId  = bResult.insertId;
      blog(`[family-notes] INSERT done — booking_id=${bookingId} patient_id=${patientId} notes_stored=${JSON.stringify(notes ?? null)}`);
      if (carriesServiceCharge && !familyFare) {
        // Fare calculation failed — fall back to on-the-spot collection for primary member.
        const sc = await serviceCharge.markPending(conn, bookingId);
        blog(`💰 [CREATE FAMILY BOOKING] fare unavailable — ${sc.skipped ? `not marked: ${sc.skipped}` : `pending until a technician accepts (booking_id=${bookingId})`}`);
      }
      // Same booking_id + offset scheme as createBooking above — see that
      // function's own comment. visit_group_id (below) intentionally keeps
      // its separate VG-XXXXXX format; only booking_ref changes.
      const bookingRef = String(bookingId + parseInt(settings.get('booking_ref_offset', '0'), 10));

      // First member of this request: visitGroupId isn't known yet (it was
      // inserted as NULL above), so derive it now from this booking's own
      // guaranteed-unique id and back-fill this row. Every subsequent
      // member already has visitGroupId set by this point, so their INSERT
      // above already carried the correct value — no second update needed.
      if (visitGroupId === null) {
        visitGroupId = `VG-${String(bookingId).padStart(6, '0')}`;
        await conn.execute('UPDATE ip_bookings SET booking_ref = ?, visit_group_id = ? WHERE booking_id = ?', [bookingRef, visitGroupId, bookingId]);
      } else {
        await conn.execute('UPDATE ip_bookings SET booking_ref = ? WHERE booking_id = ?', [bookingRef, bookingId]);
      }

      // Patient → booking link
      await conn.execute(
        `INSERT INTO ip_patient_bookings (booking_id, patient_id, patient_ref, created_at) VALUES (?, ?, ?, NOW())`,
        [bookingId, patientId, resolvedPatientIdRef]
      );

      // Line items
      for (const item of items) {
        const rawId = item.packageId ? Number(item.packageId) : null;
        let validProductId = 0; let productName = null;
        if (rawId) {
          const [pkgCheck] = await conn.execute(
            'SELECT product_id, product_name FROM ip_products WHERE product_id = ? LIMIT 1', [rawId]
          );
          if (pkgCheck.length > 0) { validProductId = rawId; productName = pkgCheck[0].product_name ?? null; }
        }
        await conn.execute(
          `INSERT INTO ip_booking_items (booking_id, product_id, product_name_snapshot, patient_id, unit_price, final_price, added_by_role, added_by_user_id, created_at)
           VALUES (?, ?, ?, ?, ?, ?, 'customer', ?, NOW())`,
          [bookingId, validProductId, productName, patientId, item.finalPrice ?? 0, item.finalPrice ?? 0, req.user.user_id]
        );
      }

      // Payment transaction
      const txnRef = `TXN${Date.now()}${Math.random().toString(36).slice(2, 5)}`;
      await conn.execute(
        `INSERT INTO ip_payment_transactions
           (transaction_ref, booking_id, patient_id, payment_type,
            gross_amount, discount_amount, net_amount, amount_paid, amount_due,
            currency, payment_status, transaction_status, is_refund,
            gateway_transaction_id, gateway_order_id, gateway_status, paid_at)
         VALUES (?, ?, ?, ?, ?, 0, ?, ?, ?, 'INR', ?, ?, 0, ?, ?, ?, ?)`,
        [txnRef, bookingId, patientId, txPayType,
         totalAmount, totalAmount, amountPaid, amountDue,
         isPaid ? 'paid'      : 'pending',
         isPaid ? 'completed' : 'pending',
         razorpayPaymentId ?? null,
         razorpayOrderId   ?? null,
         isPaid ? 'success' : null,
         isPaid ? new Date() : null]
      );

      if (isPaid && bookingStatus !== 'scheduled') {
        await conn.execute(
          `UPDATE ip_bookings SET status = 'confirmed', updated_at = NOW() WHERE booking_id = ?`, [bookingId]
        );
      }

      // Find booking_item_id for prescription linking:
      // prefer a doc-required item, fall back to the first item (mirrors single-booking behaviour).
      const [docRows] = await conn.execute(
        `SELECT bi.booking_item_id,
                CASE WHEN p.document_required IN (1, '1', 'yes') THEN 1 ELSE 0 END AS is_doc_required
         FROM ip_booking_items bi
         JOIN ip_products p ON p.product_id = bi.product_id
         WHERE bi.booking_id = ?
         ORDER BY is_doc_required DESC
         LIMIT 1`,
        [bookingId]
      );
      const docRequiredItemId = docRows.length > 0 ? docRows[0].booking_item_id : null;

      createdBookings.push({ bookingId, bookingRef, docRequiredItemId });
      console.log(`✅ family member booking_id=${bookingId} ref=${bookingRef} patient=${patientId} total=₹${totalAmount} docItemId=${docRequiredItemId}`);
    }

    // Mark slot used once for the whole group. Same check as createBooking.
    if (availableSlotId) {
      const [claimed] = await conn.execute(
        'UPDATE ip_available_slots SET is_available = 0, updated_at = NOW() WHERE available_slot_id = ? AND is_available = 1',
        [availableSlotId]
      );
      if (claimed.affectedRows === 0) {
        await conn.rollback();
        return res.status(409).json({ success: false, code: 'SLOT_TAKEN', message: SLOT_TAKEN_MESSAGE });
      }
    }
    if (labSlotId) {
      await conn.execute('UPDATE ip_lab_slots SET booked_count = booked_count + 1 WHERE lab_slot_id = ?', [labSlotId]);
    } else if (techSlotId) {
      await conn.execute('UPDATE ip_technician_slots SET booked_count = booked_count + 1 WHERE tech_slot_id = ?', [techSlotId]);
    }

    await conn.commit();
    console.log(`🎉 Family booking done — visitGroupId=${visitGroupId} members=${createdBookings.length}`);
    console.log('─────────────────────────────────────────────────\n');

    if (isPaid && razorpayPaymentId) captureRazorpayPayment(razorpayPaymentId, verifiedPayment.amount);

    // Assignment history: one 'booking' row per member booking.
    await assignHistory.logCreated(createdBookings.map((b) => b.bookingId), userId);

    // Preferred technician — assign to every booking in the group (one row per booking_id)
    if (preferredTechnicianId && bookingType === 'home_collection') {
      const techId = parseInt(preferredTechnicianId, 10);
      logPreferred(`─── [FAMILY] visitGroupId=${visitGroupId} preferredTechnicianId=${preferredTechnicianId} members=${createdBookings.length}`);
      if (Number.isInteger(techId) && techId > 0) {
        try {
          const [[techRow]] = await db.execute(
            `SELECT u.user_name FROM ip_technicians t LEFT JOIN ip_users u ON u.user_id = t.user_id WHERE t.technician_id = ? LIMIT 1`,
            [techId]
          );
          const techName = techRow?.user_name || '(name not found)';
          logPreferred(`[FAMILY] Customer selected technician — id=${techId} name="${techName}" visitGroupId=${visitGroupId}`);
          console.log(`[PREFERRED_TECH][FAMILY] Customer selected technician id=${techId} name="${techName}" visitGroupId=${visitGroupId}`);

          await _assignPreferredTechnician(createdBookings.map((b) => b.bookingId), techId, { changedBy: userId });

          // One push for the whole visit, about its first booking.
          _notifyPreferredAssignment(techId, createdBookings[0]?.bookingId, createdBookings.length)
            .then((r) => logPreferred(`[FAMILY] push ${r.sent ? 'sent ✅' : `skipped (${r.reason})`}`))
            .catch((e) => logPreferred(`[FAMILY] push error — ${e.message}`));
        } catch (assignErr) {
          logPreferred(`[FAMILY] Assignment error — ${assignErr.message}`);
          blog(`⚠️  Preferred technician assign failed (family) — ${assignErr.message}`);
        }
      }
    } else {
      logPreferred(`[FAMILY] Skipped — preferredTechnicianId=${preferredTechnicianId} bookingType=${bookingType}`);
    }

    for (const { bookingId } of createdBookings) {
      syncBookingToClient(bookingId, {
        mobile: req.user.mobile,
        type:   req.user.user_type ?? 'customer',
        action: 'new_booking',
      }).catch(err => console.error('[clientSync] unhandled:', err.message));
    }

    res.status(201).json({
      success:     true,
      visitGroupId,
      isScheduled: bookingStatus === 'scheduled',
      bookings:    createdBookings,
    });
  } catch (err) {
    await conn.rollback();
    blog(`❌ createFamilyBooking FAILED — ${err.message}`);
    res.status(500).json({ success: false, message: 'Server error', detail: err.message });
  } finally {
    conn.release();
  }
};

// ── POST /api/bookings/:bookingId/dispatch ────────────────────────────────────
// Called by the CodeIgniter admin portal after creating a booking.
// Reads booking + patient data from DB, then fires the existing dispatch engine
// via triggerScheduledDispatch — same path the cron scheduler uses.
// Protected by adminAuth middleware (HMAC-SHA256 shared secret).
// Who on the admin side started a dispatch: the panel may send its user's id
// (adminUserId / changedBy / createdBy); otherwise just "admin".
function _adminActor(req) {
  const id = parseInt(req.body?.adminUserId ?? req.body?.changedBy ?? req.body?.createdBy, 10);
  return Number.isInteger(id) && id > 0 ? `admin:${id}` : 'admin';
}

exports.dispatchBooking = async (req, res) => {
  const bid = parseInt(req.params.bookingId, 10);
  console.log(`\n📡 [DISPATCH-API] ── incoming ── bookingId=${bid || 'INVALID'}  ip=${req.ip}`);
  if (!bid) {
    console.warn('[DISPATCH-API] rejected — invalid bookingId');
    return res.status(400).json({ success: false, message: 'Invalid bookingId' });
  }

  try {
    // Same query as dispatchScheduler — gets all fields _handleBookingRequest needs
    const [[row]] = await db.execute(
      `SELECT
         b.booking_id,
         b.patient_id,
         b.branch_id,
         b.booking_type,
         b.status,
         b.collection_address,
         b.collection_latitude   AS patient_lat,
         b.collection_longitude  AS patient_lng,
         p.patient_name,
         p.patient_mobile,
         COALESCE(ts.slot_id, ls.slot_id) AS slot_id,
         ias.slot_time,
         (SELECT COUNT(*) FROM ip_technician_collection tc
           WHERE tc.booking_id = b.booking_id AND tc.collection_status <> 'cancelled') AS tech_rows
       FROM ip_bookings b
       JOIN ip_patients p   ON p.patient_id          = b.patient_id
       LEFT JOIN ip_available_slots  ias ON ias.available_slot_id  = b.available_slot_id
       LEFT JOIN ip_technician_slots ts  ON ts.tech_slot_id        = ias.technician_slot_id
       LEFT JOIN ip_lab_slots        ls  ON ls.lab_slot_id         = ias.lab_slot_id
       WHERE b.booking_id  = ?
         AND b.deleted_at IS NULL
       LIMIT 1`,
      [bid]
    );

    if (!row) {
      console.warn(`[DISPATCH-API] booking_id=${bid} NOT FOUND in ip_bookings`);
      return res.status(404).json({ success: false, message: 'Booking not found' });
    }

    console.log(`[DISPATCH-API] booking found — id=${bid} status=${row.status} type=${row.booking_type} patient="${row.patient_name}" branch=${row.branch_id}`);

    // A technician already has this booking (accepted or admin-assigned) —
    // even if the status still reads pending/confirmed (e.g. the accept's
    // status write hasn't landed yet, or the status was set back by hand).
    // Dispatching again would offer it straight back to that technician.
    if (Number(row.tech_rows ?? 0) > 0) {
      console.warn(`[DISPATCH-API] REJECTED — booking ${bid} already has a technician`);
      return res.status(409).json({
        success: false,
        code: 'ALREADY_ASSIGNED',
        message: 'A phlebotomist is already assigned to this booking — dispatch not needed',
      });
    }

    if (!['pending', 'confirmed'].includes(row.status)) {
      console.warn(`[DISPATCH-API] REJECTED — status='${row.status}' (must be pending or confirmed)  bookingId=${bid}`);
      return res.status(400).json({
        success: false,
        message: `Booking status is '${row.status}' — dispatch requires status 'pending' or 'confirmed'`,
      });
    }

    // "HH:MM:SS" → "HH:MM"  (null if no slot time stored)
    const slotTime    = row.slot_time ? String(row.slot_time).substring(0, 5) : null;
    const dispatchType = row.booking_type === 'home_collection' ? 'lab' : (row.booking_type ?? 'lab');

    console.log(`[DISPATCH-API] firing dispatch — bookingId=${bid} type=${dispatchType} slotTime=${slotTime ?? 'none'} lat=${row.patient_lat} lng=${row.patient_lng}`);

    // Fire and forget — dispatch runs in the background, response returns immediately
    triggerScheduledDispatch({
      bookingId:       row.booking_id,
      patientId:       row.patient_id,
      patientName:     row.patient_name   ?? 'Patient',
      patientMobile:   row.patient_mobile ?? '',
      patientAddress:  row.collection_address ?? 'Home Collection',
      patientLat:      row.patient_lat  ?? null,
      patientLng:      row.patient_lng  ?? null,
      hospital:        'MicroLab Home Collection',
      bookingType:     dispatchType,
      branchId:        row.branch_id  ?? null,
      slotId:          row.slot_id    ?? null,
      slotLabel:       null,
      appointmentTime: slotTime,
      trigger:         'admin_dispatch',
      triggeredBy:     _adminActor(req),
    }, _io);

    res.json({ success: true, message: 'Dispatch started', bookingId: bid });
  } catch (err) {
    console.error('❌ dispatchBooking FAILED:', err.message);
    res.status(500).json({ success: false, message: 'Server error' });
  }
};

// ── POST /api/bookings/admin ───────────────────────────────────────────────────
// Creates a booking from the admin portal and auto-dispatches for same-day bookings.
// Protected by adminAuth middleware (HMAC-SHA256). No patient JWT required.
// clientId must be provided in the request body (no req.user available).
exports.createAdminBooking = async (req, res) => {
  console.log('\n🔵 [ADMIN CREATE BOOKING] ─────────────────────────────');

  const {
    clientId,
    patientId,
    bookingType         = 'home_collection',
    totalAmount         = 0,
    discountAmount      = 0,
    notes               = null,
    items               = [],
    branchId            = null,
    collectionDate      = null,
    availableSlotId     = null,
    collectionAddress   = null,
    collectionPincode   = null,
    collectionCity      = null,
    collectionLatitude  = null,
    collectionLongitude = null,
    paymentType         = 'pay_later',
    razorpayPaymentId   = null,
    razorpayOrderId     = null,
  } = req.body;

  if (!clientId)  return res.status(400).json({ success: false, message: 'clientId is required' });
  if (!patientId) return res.status(400).json({ success: false, message: 'patientId is required' });

  const isPaid        = paymentType === 'full' && razorpayPaymentId;
  const amountPaid    = isPaid ? totalAmount : 0;
  const amountDue     = isPaid ? 0 : totalAmount;
  const txPaymentType = isPaid ? 'RAZORPAY' : 'PAY_LATER';

  const todayIST      = new Date().toLocaleDateString('en-CA', { timeZone: 'Asia/Kolkata' });
  const bookingStatus = (collectionDate && collectionDate > todayIST) ? 'scheduled' : 'pending';

  const conn = await db.getConnection();
  try {
    await conn.beginTransaction();

    // Resolve patient details (name + mobile needed for dispatch)
    const [[patientRow]] = await conn.execute(
      `SELECT patient_id_ref, patient_name, patient_mobile FROM ip_patients WHERE patient_id = ? LIMIT 1`,
      [patientId]
    );
    const resolvedPatientIdRef = patientRow?.patient_id_ref ?? null;

    // Resolve slot IDs from ip_available_slots
    let labSlotId  = null;
    let techSlotId = null;
    if (availableSlotId) {
      const [[avSlot]] = await conn.execute(
        `SELECT lab_slot_id, technician_slot_id FROM ip_available_slots WHERE available_slot_id = ?`,
        [availableSlotId]
      );
      if (avSlot) {
        labSlotId  = avSlot.lab_slot_id        ?? null;
        techSlotId = avSlot.technician_slot_id  ?? null;
      }
    }

    // 1. Master booking record. See createBooking's own comment above for
    // why the reference is derived from the row's own auto-increment id
    // instead of Date.now().
    const [bResult] = await conn.execute(
      `INSERT INTO ip_bookings
         (booking_ref, client_id, branch_id, booking_date, lab_slot_id, available_slot_id,
          booking_type, status, total_amount, discount_amount,
          amount_paid, amount_due, source_channel, notes,
          collection_address, postal_code, city,
          collection_latitude, collection_longitude,
          patient_id, patient_id_ref, product_id,
          payment_status, start_datetime, end_datetime, created_by, created_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'admin_panel', ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, NOW(), NOW(), NULL, NOW())`,
      [null, clientId, branchId ?? null, collectionDate ?? null,
       labSlotId ?? null, availableSlotId ?? null,
       bookingType, bookingStatus, totalAmount, discountAmount ?? 0,
       amountPaid, amountDue,
       notes ?? null,
       collectionAddress ?? null, collectionPincode ?? null, collectionCity ?? null,
       collectionLatitude ?? null, collectionLongitude ?? null,
       patientId, resolvedPatientIdRef,
       isPaid ? 'paid' : 'unpaid']
    );
    const bookingId  = bResult.insertId;
    // Same booking_id + offset scheme as createBooking — see that function's own comment.
    const bookingRef = String(bookingId + parseInt(settings.get('booking_ref_offset', '0'), 10));
    await conn.execute('UPDATE ip_bookings SET booking_ref = ? WHERE booking_id = ?', [bookingRef, bookingId]);
    console.log(`✅ [ADMIN] ip_bookings inserted → booking_id=${bookingId} ref=${bookingRef} status=${bookingStatus}`);

    // 2. Patient → booking link
    await conn.execute(
      `INSERT INTO ip_patient_bookings (booking_id, patient_id, patient_ref, created_at)
       VALUES (?, ?, ?, NOW())`,
      [bookingId, patientId, resolvedPatientIdRef]
    );

    // 3. Line items
    const bookingItemsInserted = [];
    for (const item of items) {
      const rawId = item.packageId ? Number(item.packageId) : null;
      let validProductId = 0;
      let productName    = null;
      let docRequired    = false;
      if (rawId) {
        const [pkgCheck] = await conn.execute(
          'SELECT product_id, product_name, document_required FROM ip_products WHERE product_id = ? LIMIT 1',
          [rawId]
        );
        if (pkgCheck.length > 0) {
          validProductId = rawId;
          productName    = pkgCheck[0].product_name ?? null;
          const rawDocReq = pkgCheck[0].document_required;
          docRequired    = rawDocReq === 1 || rawDocReq === '1' || rawDocReq === 'yes';
        }
      }
      const unitPrice  = item.originalPrice ?? item.finalPrice ?? 0;
      const finalPrice = item.finalPrice ?? 0;
      const [biResult] = await conn.execute(
        `INSERT INTO ip_booking_items
           (booking_id, product_id, product_name_snapshot, patient_id, unit_price, final_price, added_by_role, added_by_user_id, created_at)
         VALUES (?, ?, ?, ?, ?, ?, 'admin', NULL, NOW())`,
        [bookingId, validProductId, productName, patientId, unitPrice, finalPrice]
      );
      bookingItemsInserted.push({ bookingItemId: biResult.insertId, productId: validProductId, docRequired });
    }

    // 4. Mark slot unavailable and increment booked count
    if (availableSlotId) {
      await conn.execute(
        'UPDATE ip_available_slots SET is_available = 0, updated_at = NOW() WHERE available_slot_id = ?',
        [availableSlotId]
      );
    }
    if (labSlotId) {
      await conn.execute(
        'UPDATE ip_lab_slots SET booked_count = booked_count + 1 WHERE lab_slot_id = ?',
        [labSlotId]
      );
    } else if (techSlotId) {
      await conn.execute(
        'UPDATE ip_technician_slots SET booked_count = booked_count + 1 WHERE tech_slot_id = ?',
        [techSlotId]
      );
    }

    // 5. Payment transaction record
    const txnRef = `TXN${Date.now()}`;
    await conn.execute(
      `INSERT INTO ip_payment_transactions
         (transaction_ref, booking_id, patient_id, payment_type,
          gross_amount, discount_amount, net_amount, amount_paid, amount_due,
          currency, payment_status, transaction_status, is_refund,
          gateway_transaction_id, gateway_order_id, gateway_status, paid_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'INR', ?, ?, 0, ?, ?, ?, ?)`,
      [txnRef, bookingId, patientId, txPaymentType,
       totalAmount, discountAmount ?? 0, totalAmount - (discountAmount ?? 0),
       amountPaid, amountDue,
       isPaid ? 'paid'      : 'pending',
       isPaid ? 'completed' : 'pending',
       razorpayPaymentId ?? null,
       razorpayOrderId   ?? null,
       isPaid ? 'success' : null,
       isPaid ? new Date() : null]
    );

    await conn.commit();
    console.log(`🎉 [ADMIN] Booking created — booking_id=${bookingId} ref=${bookingRef}`);

    // Auto-dispatch for same-day bookings
    let dispatched = false;
    if (bookingStatus === 'pending' && _io) {
      const [[dispRow]] = await db.execute(
        `SELECT COALESCE(ts.slot_id, ls.slot_id) AS slot_id, ias.slot_time
         FROM ip_bookings b
         LEFT JOIN ip_available_slots  ias ON ias.available_slot_id = b.available_slot_id
         LEFT JOIN ip_technician_slots ts  ON ts.tech_slot_id       = ias.technician_slot_id
         LEFT JOIN ip_lab_slots        ls  ON ls.lab_slot_id        = ias.lab_slot_id
         WHERE b.booking_id = ? LIMIT 1`,
        [bookingId]
      );
      const slotTime     = dispRow?.slot_time ? String(dispRow.slot_time).substring(0, 5) : null;
      const dispatchType = bookingType === 'home_collection' ? 'lab' : (bookingType ?? 'lab');

      triggerScheduledDispatch({
        bookingId,
        patientId,
        patientName:     patientRow?.patient_name   ?? 'Patient',
        patientMobile:   patientRow?.patient_mobile ?? '',
        patientAddress:  collectionAddress   ?? 'Home Collection',
        patientLat:      collectionLatitude  ?? null,
        patientLng:      collectionLongitude ?? null,
        hospital:        'MicroLab Home Collection',
        bookingType:     dispatchType,
        branchId:        branchId            ?? null,
        slotId:          dispRow?.slot_id    ?? null,
        slotLabel:       null,
        appointmentTime: slotTime,
        trigger:         'admin_create',
        triggeredBy:     _adminActor(req),
      }, _io);

      dispatched = true;
      console.log(`🚀 [ADMIN] Auto-dispatch fired for booking_id=${bookingId}`);
    }

    res.status(201).json({
      success:     true,
      bookingId,
      bookingRef,
      isScheduled: bookingStatus === 'scheduled',
      dispatched,
      bookingItems: bookingItemsInserted.map(i => ({
        bookingItemId: i.bookingItemId,
        productId:     i.productId,
        docRequired:   i.docRequired,
      })),
    });
  } catch (err) {
    await conn.rollback();
    console.error('❌ createAdminBooking FAILED:', err.message);
    res.status(500).json({ success: false, message: 'Server error', detail: err.message });
  } finally {
    conn.release();
  }
};

// ── POST /api/bookings/:bookingId/reschedule ──────────────────────────────────
exports.rescheduleBooking = async (req, res) => {
  const clientId  = req.user.client_id;
  const patientId = req.user.id;
  const bookingId = parseInt(req.params.bookingId, 10);
  const { collectionDate, availableSlotId } = req.body;

  if (!collectionDate || !availableSlotId) {
    return res.status(400).json({ success: false, message: 'collectionDate and availableSlotId are required' });
  }

  try {
    // ── Load booking ──────────────────────────────────────────────────────────
    const [[booking]] = await db.execute(
      `SELECT b.booking_id, b.booking_ref, b.reference_no, b.status, b.booking_type,
              b.available_slot_id AS old_slot_id, b.booking_date AS old_date,
              b.reschedule_count, b.visit_group_id
       FROM ip_bookings b
       WHERE b.booking_id = ?
         AND (b.client_id = ? OR b.patient_id = ?)
         AND b.deleted_at IS NULL
       LIMIT 1`,
      [bookingId, clientId, patientId]
    );
    if (!booking) return res.status(404).json({ success: false, message: 'Booking not found' });

    const bookingType  = booking.booking_type;
    const suffix       = bookingType === 'home_collection' ? 'home' : 'lab';
    const isFamily     = !!booking.visit_group_id;

    // ── Load all siblings (includes self) if family booking ───────────────────
    let allBookings = [booking];
    if (isFamily) {
      const [siblings] = await db.execute(
        `SELECT booking_id, booking_ref, available_slot_id AS old_slot_id, reschedule_count
         FROM ip_bookings
         WHERE visit_group_id = ? AND deleted_at IS NULL`,
        [booking.visit_group_id]
      );
      allBookings = siblings;
      console.log(`[reschedule] family group ${booking.visit_group_id} — ${allBookings.length} member(s)`);
    }

    // ── Settings checks (use the booking that was tapped) ─────────────────────
    if (!settings.getBool(`reschedule_enabled_${suffix}`, true)) {
      return res.status(400).json({ success: false, message: 'Rescheduling is not available for this booking type' });
    }

    const maxCount = parseInt(settings.get(`reschedule_max_count_${suffix}`, '2'), 10);
    if ((booking.reschedule_count ?? 0) >= maxCount) {
      return res.status(400).json({ success: false, message: `Maximum reschedules (${maxCount}) reached for this booking` });
    }

    const minNoticeHours = parseFloat(settings.get(`reschedule_min_notice_hours_${suffix}`, '0')) || 0;
    if (minNoticeHours > 0 && booking.old_slot_id) {
      const [[oldSlot]] = await db.execute(
        `SELECT slot_time, slot_date FROM ip_available_slots WHERE available_slot_id = ?`,
        [booking.old_slot_id]
      );
      if (oldSlot) {
        const istOffsetMs    = (5 * 60 + 30) * 60 * 1000;
        const istNow         = new Date(Date.now() + istOffsetMs);
        const slotDateTime   = new Date(`${oldSlot.slot_date}T${oldSlot.slot_time}`);
        const hoursUntilSlot = (slotDateTime - istNow) / 3600000;
        if (hoursUntilSlot < minNoticeHours) {
          return res.status(400).json({
            success: false,
            message: `Rescheduling must be done at least ${minNoticeHours} hour(s) before your current slot`,
          });
        }
      }
    }

    // ── Technician collection status check ────────────────────────────────────
    let tcRow = null;
    if (bookingType === 'home_collection') {
      const [[tc]] = await db.execute(
        `SELECT collection_status, technician_id FROM ip_technician_collection WHERE booking_id = ? LIMIT 1`,
        [bookingId]
      );
      if (tc) {
        const allowed = settings.getList('reschedule_allowed_collection_statuses', ['assigned']);
        if (!allowed.includes(tc.collection_status)) {
          return res.status(400).json({
            success: false,
            message: `Cannot reschedule — technician is already ${tc.collection_status.replace(/_/g, ' ')}`,
          });
        }
        tcRow = tc;
      }
    }

    // ── Resolve new slot ──────────────────────────────────────────────────────
    const [[newSlot]] = await db.execute(
      `SELECT available_slot_id, technician_slot_id, lab_slot_id,
              TIME_FORMAT(slot_time, '%h:%i %p') AS slot_label
       FROM ip_available_slots
       WHERE available_slot_id = ? AND is_available = 1 LIMIT 1`,
      [availableSlotId]
    );
    if (!newSlot) {
      return res.status(400).json({ success: false, message: 'Selected slot is no longer available' });
    }

    const allIds = allBookings.map(b => b.booking_id);

    // Old date + time as plain text (no timezone shift), for the technician
    // History "Rescheduled" record below. Display-only, so never fatal.
    let oldDate = null;
    let oldSlotLabel = null;
    try {
      const [[old]] = await db.execute(
        `SELECT DATE_FORMAT(b.booking_date, '%Y-%m-%d') AS old_date,
                TIME_FORMAT(avs.slot_time, '%h:%i %p')   AS slot_label
         FROM ip_bookings b
         LEFT JOIN ip_available_slots avs ON avs.available_slot_id = b.available_slot_id
         WHERE b.booking_id = ? LIMIT 1`,
        [bookingId]
      );
      oldDate      = old?.old_date ?? null;
      oldSlotLabel = old?.slot_label ?? null;
    } catch (_) { /* display-only */ }

    // ── Transaction ───────────────────────────────────────────────────────────
    const conn = await db.getConnection();
    try {
      await conn.beginTransaction();

      // 1. Free the old slot once (shared across all members)
      const oldSlotId = booking.old_slot_id;
      if (oldSlotId) {
        await conn.execute(
          `UPDATE ip_available_slots SET is_available = 1, updated_at = NOW() WHERE available_slot_id = ?`,
          [oldSlotId]
        );
        const [[oldAvSlot]] = await conn.execute(
          `SELECT technician_slot_id, lab_slot_id FROM ip_available_slots WHERE available_slot_id = ?`,
          [oldSlotId]
        );
        if (oldAvSlot?.technician_slot_id) {
          await conn.execute(
            `UPDATE ip_technician_slots SET booked_count = GREATEST(0, booked_count - 1) WHERE tech_slot_id = ?`,
            [oldAvSlot.technician_slot_id]
          );
        } else if (oldAvSlot?.lab_slot_id) {
          await conn.execute(
            `UPDATE ip_lab_slots SET booked_count = GREATEST(0, booked_count - 1) WHERE lab_slot_id = ?`,
            [oldAvSlot.lab_slot_id]
          );
        }
      }

      // 2. Update ALL members to the new date + slot. A booking still waiting
      // for a technician moves to 'scheduled' when the new date is in the
      // future — only the cron scheduler can dispatch it from there.
      const todayIST = new Date().toLocaleDateString('en-CA', { timeZone: 'Asia/Kolkata' });
      await conn.execute(
        `UPDATE ip_bookings
         SET booking_date      = ?,
             available_slot_id = ?,
             lab_slot_id       = ?,
             status            = IF(? > ? AND status IN ('pending', 'confirmed'), 'scheduled', status),
             reschedule_count  = reschedule_count + 1,
             updated_at        = NOW()
         WHERE booking_id IN (${allIds.map(() => '?').join(',')})`,
        [collectionDate, availableSlotId, newSlot.lab_slot_id ?? null, collectionDate, todayIST, ...allIds]
      );

      // 3. Mark new slot as used once (shared across all members)
      await conn.execute(
        `UPDATE ip_available_slots SET is_available = 0, updated_at = NOW() WHERE available_slot_id = ?`,
        [availableSlotId]
      );
      if (newSlot.technician_slot_id) {
        await conn.execute(
          `UPDATE ip_technician_slots SET booked_count = booked_count + 1 WHERE tech_slot_id = ?`,
          [newSlot.technician_slot_id]
        );
      } else if (newSlot.lab_slot_id) {
        await conn.execute(
          `UPDATE ip_lab_slots SET booked_count = booked_count + 1 WHERE lab_slot_id = ?`,
          [newSlot.lab_slot_id]
        );
      }

      await conn.commit();
    } catch (err) {
      await conn.rollback();
      throw err;
    } finally {
      conn.release();
    }

    // ── Record the reschedule (technician History "Rescheduled" tab) ──────────
    // After the commit and best effort: the reschedule itself is already done,
    // and must not fail if migrations/create_booking_reschedules.sql hasn't
    // been run yet. One row per member booking.
    try {
      const placeholders = allIds.map(() => "(?, ?, ?, ?, ?, ?, 'customer')").join(', ');
      await db.execute(
        `INSERT INTO ip_booking_reschedules
           (booking_id, technician_id, old_date, old_slot_label, new_date, new_slot_label, rescheduled_by)
         VALUES ${placeholders}`,
        allIds.flatMap(id => [
          id, tcRow?.technician_id ?? null, oldDate, oldSlotLabel,
          collectionDate, newSlot.slot_label ?? null,
        ])
      );
    } catch (err) {
      if (err.code === 'ER_NO_SUCH_TABLE') {
        console.warn('[reschedule] ip_booking_reschedules missing — run migrations/create_booking_reschedules.sql');
      } else {
        console.error(`[reschedule] could not record reschedule booking_id=${bookingId}:`, err.message);
      }
    }

    // ── Unassign + re-dispatch (technician was assigned pre-reschedule) ───────
    // Reschedule only reaches here while collection_status='assigned' — the
    // technician hasn't started traveling yet. Rather than silently keeping
    // them pinned to a new time they may not actually be free for, the booking
    // is released and re-fed through the exact same nearest-available-
    // technician dispatch a brand-new booking uses for the new slot — it may
    // land back on the same technician, or on someone else, decided fairly.
    // Shared with technician-initiated cancel (technicianController.cancelAssignedBooking).
    if (bookingType === 'home_collection' && tcRow?.technician_id) {
      await unassignAndRedispatch({
        bookingId,
        allIds,
        technicianId: tcRow.technician_id,
        notifyTitle:  'Booking Rescheduled',
        notifyBody:   `Booking ${refLabelOf(booking) ?? ''} was rescheduled by the customer to ${collectionDate} at ${newSlot.slot_label}. You are no longer assigned — it will be re-dispatched.`,
        notifyType:   'booking_unassigned',
        trigger:      'customer_reschedule',
        triggeredBy:  `customer:${req.user?.user_id ?? '-'}`,
      });
    }

    // ── Sync all members to client server ─────────────────────────────────────
    for (const b of allBookings) {
      syncBookingToClient(b.booking_id, {
        mobile: req.user.mobile,
        type:   req.user.user_type ?? 'customer',
        action: 'reschedule',
      }).catch(err => console.error(`[clientSync] reschedule sync failed booking_id=${b.booking_id}:`, err.message));
    }

    console.log(`✅ rescheduleBooking — booking_id=${bookingId} ref=${booking.booking_ref} members=${allBookings.length} new_date=${collectionDate} new_slot=${availableSlotId}`);
    res.json({
      success:      true,
      booking_ref:  booking.booking_ref,
      new_date:     collectionDate,
      new_slot:     newSlot.slot_label,
      members_updated: allBookings.length,
    });
  } catch (err) {
    console.error('❌ rescheduleBooking FAILED:', err.message);
    res.status(500).json({ success: false, message: 'Server error', detail: err.message });
  }
};
