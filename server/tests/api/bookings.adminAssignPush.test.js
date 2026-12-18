// Admin assigns a technician (PUT /api/bookings/:id/admin-status,
// status technician_assigned) — bookingController.updateAdminStatus:
//   - the technician gets a push ('preferred_assignment', source admin) with
//     the Ref No. — the customer still gets "Phlebotomist Assigned";
//   - choosing a different technician moves the booking to them, frees the
//     old one and tells them "Booking Unassigned".
jest.mock('../../config/db');
jest.mock('../../services/clientSync', () => ({
  syncBookingToClient: jest.fn().mockResolvedValue(undefined),
  syncVisitCompletionToClient: jest.fn(),
}));
jest.mock('../../socket/bookingSocket', () => ({
  triggerScheduledDispatch: jest.fn(), freeTechnician: jest.fn(), unassignAndRedispatch: jest.fn(),
  stopDispatch: jest.fn(), endSearch: jest.fn(() => false), redispatchBooking: jest.fn(), forceTechnicianOffline: jest.fn(),
}));
jest.mock('../../services/technicianPush', () => ({ sendToTechnician: jest.fn().mockResolvedValue({ sent: true }) }));
jest.mock('../../services/customerPush', () => ({
  ...jest.requireActual('../../services/customerPush'),
  sendToBookingOwner: jest.fn().mockResolvedValue(undefined),
}));
jest.mock('../../services/serviceCharge', () => ({
  ARRIVED_OR_LATER: ['arrived'],
  applyOnArrival: jest.fn().mockResolvedValue({ skipped: 'n/a' }),
  calculateOnAccept: jest.fn().mockResolvedValue({ skipped: 'n/a' }),
}));
jest.mock('../../utils/sms');
jest.mock('../../utils/dbLogger');

const db = require('../../config/db');
const { sendToTechnician } = require('../../services/technicianPush');
const { sendToBookingOwner } = require('../../services/customerPush');
const { freeTechnician, endSearch, stopDispatch } = require('../../socket/bookingSocket');
const bookingController = require('../../controllers/bookingController');

const mockRes = () => ({ json: jest.fn(), status: jest.fn().mockReturnThis() });
const assignReq = (technicianId) => ({ params: { bookingId: '500' }, body: { status: 'technician_assigned', technicianId } });
const flush = () => new Promise((r) => setImmediate(r));

// DB answers keyed on the SQL text. [current] = technician already on the booking.
function wireDb({ current = null, after = 9 } = {}) {
  db.execute.mockImplementation(async (sql) => {
    if (/SELECT tc\.technician_id FROM ip_technician_collection tc/.test(sql)) return [current ? [{ technician_id: current }] : []];
    if (/SELECT technician_id FROM ip_technician_collection/.test(sql)) return [[{ technician_id: after }]];
    if (/SELECT u\.user_name FROM ip_technicians/.test(sql)) return [[{ user_name: 'Suresh' }]];
    if (/SELECT b\.reference_no, b\.booking_ref, b\.city/.test(sql)) {
      return [[{ reference_no: '183114', booking_ref: '10000500', city: 'Coimbatore', patient_name: 'RAJA', slot_time: '11:00 AM' }]];
    }
    return [[], {}];
  });
}

beforeEach(() => {
  jest.clearAllMocks();
  db.execute.mockReset();
  jest.spyOn(console, 'log').mockImplementation(() => {});
  jest.spyOn(process.stdout, 'write').mockImplementation(() => true);
});
afterEach(() => jest.restoreAllMocks());

test('the assigned technician gets a push with the Ref No.', async () => {
  wireDb({ current: null, after: 9 });
  const res = mockRes();
  await bookingController.updateAdminStatus(assignReq(9), res);
  await flush();

  expect(res.json).toHaveBeenCalledWith({ success: true, status: 'technician_assigned' });
  expect(sendToTechnician).toHaveBeenCalledTimes(1);
  expect(sendToTechnician).toHaveBeenCalledWith(9, {
    title: 'Booking Assigned by Admin 📋',
    body:  'You have been assigned booking Ref No. 183114 — RAJA · 11:00 AM · Coimbatore. Open the app to start the journey.',
    data:  { type: 'preferred_assignment', source: 'admin', bookingId: 500, refLabel: 'Ref No. 183114' },
  });
  // The customer is still told too.
  expect(sendToBookingOwner).toHaveBeenCalledWith('500', 'Phlebotomist Assigned 🧑‍⚕️', expect.any(String), expect.any(Object));
});

test('the same technician again: one push, nobody unassigned', async () => {
  wireDb({ current: 9, after: 9 });
  await bookingController.updateAdminStatus(assignReq(9), mockRes());
  await flush();
  expect(sendToTechnician).toHaveBeenCalledTimes(1);
  expect(freeTechnician).not.toHaveBeenCalled();
  expect(db.execute.mock.calls.some(([sql]) => /SET technician_id = \?/.test(sql))).toBe(false);
});

test('a different technician: the booking moves, the old one is freed and told', async () => {
  wireDb({ current: 7, after: 9 });
  await bookingController.updateAdminStatus(assignReq(9), mockRes());
  await flush();

  const move = db.execute.mock.calls.find(([sql]) => /SET technician_id = \?, technician_name = \?/.test(sql));
  expect(move[1]).toEqual([9, 'Suresh', 'assigned', '500']);
  expect(freeTechnician).toHaveBeenCalledWith(7, 500);
  expect(sendToTechnician).toHaveBeenCalledWith(9, expect.objectContaining({ title: 'Booking Assigned by Admin 📋' }));
  expect(sendToTechnician).toHaveBeenCalledWith(7, {
    title: 'Booking Unassigned',
    body:  'You are no longer assigned to booking Ref No. 183114 (reassigned by admin).',
    data:  { type: 'booking_unassigned', booking_id: 500 },
  });
});

test('a failed technician push never fails the assignment', async () => {
  wireDb({ current: null, after: 9 });
  sendToTechnician.mockRejectedValueOnce(new Error('fcm down'));
  const res = mockRes();
  await bookingController.updateAdminStatus(assignReq(9), res);
  await flush();
  expect(res.json).toHaveBeenCalledWith({ success: true, status: 'technician_assigned' });
});

test('other admin statuses send no technician push', async () => {
  wireDb({ current: 9, after: 9 });
  await bookingController.updateAdminStatus({ params: { bookingId: '500' }, body: { status: 'en_route' } }, mockRes());
  await flush();
  expect(sendToTechnician).not.toHaveBeenCalled();
});

test('assigning ends a dispatch search still running, and keeps the booking going (not a cancel)', async () => {
  wireDb({ current: null, after: 9 });
  endSearch.mockReturnValueOnce(true);
  const res = mockRes();
  await bookingController.updateAdminStatus(assignReq(9), res);
  await flush();

  expect(endSearch).toHaveBeenCalledWith(500);
  expect(stopDispatch).not.toHaveBeenCalled(); // the cancel path, which also drops the customer's room
  expect(res.json).toHaveBeenCalledWith({ success: true, status: 'technician_assigned' });
});
