const express = require('express');
const router  = express.Router();
const ctrl    = require('../controllers/prescriptionRequestController');
const auth    = require('../middleware/auth');
const { requireTechnician, requireBookingAccess } = require('../middleware/access');

// POST /api/prescription-requests — submit prescription request
router.post('/', auth, ctrl.submit);

// GET /api/prescription-requests/mine — patient's own requests
router.get('/mine', auth, ctrl.getMine);

// Technician: doctor prescriptions of the patients on a booking's visit,
// and marking one reviewed against that visit.
router.get('/booking/:bookingId', auth, requireTechnician, requireBookingAccess, ctrl.getForBooking);
router.patch('/booking/:bookingId/:requestId/review', auth, requireTechnician, requireBookingAccess, ctrl.reviewForBooking);

module.exports = router;
