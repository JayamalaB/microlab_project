// Customer picks a preferred technician at checkout: _assignPreferredTechnician
// writes the same records a technician accept does — full
// ip_technician_collection row, ip_bookings status/technician id/name,
// ip_patient_bookings status, an 'accepted' request row — moves the time onto
// the technician's own calendar when free, and works out the served branch +
// service charge.
jest.mock('../../config/db');
jest.mock('../../services/clientSync', () => ({ syncBookingToClient: jest.fn(), syncVisitCompletionToClient: jest.fn() }));
jest.mock('../../socket/bookingSocket', () => ({
  triggerScheduledDispatch: jest.fn(), freeTechnician: jest.fn(), unassignAndRedispatch: jest.fn(),
  stopDispatch: jest.fn(), endSearch: jest.fn(), redispatchBooking: jest.fn(), forceTechnicianOffline: jest.fn(),
}));
jest.mock('../../services/slotChange', () => ({
  releaseSlotIfUnused: jest.fn(), moveBookingToSlot: jest.fn().mockResolvedValue(true),
}));
jest.mock('../../services/dispatchDistance', () => ({
  ...jest.requireActual('../../services/dispatchDistance'),
  recordServingBranch: jest.fn().mockResolvedValue({ servedBranchId: 4, servedDistanceKm: 6.2 }),
  technicianBranchId: jest.fn().mockResolvedValue(4),
}));
jest.mock('../../services/serviceCharge', () => ({
  ARRIVED_OR_LATER: ['arrived'], markPending: jest.fn(), applyOnArrival: jest.fn(),
  calculateOnAccept: jest.fn().mockResolvedValue({ status: 'calculated', price: 150 }),
}));
jest.mock('../../utils/dbLogger');

const fs = require('fs');
const db = require('../../config/db');
const { moveBookingToSlot } = require('../../services/slotChange');
const { recordServingBranch } = require('../../services/dispatchDistance');
const serviceCharge = require('../../services/serviceCharge');
const { _assignPreferredTechnician } = require('../../controllers/bookingController');

const flush = () => new Promise((r) => setImmediate(r));
const booking = (id) => ({ booking_date: '2026-12-30', collection_address: '12 Main St', collection_latitude: 11.01,
  collection_longitude: 76.95, patient_id: 500 + id, slot_id: 3 });

function wireDb({ owner = 99, free = { available_slot_id: 77, technician_slot_id: 8 } } = {}) {
  db.execute.mockImplementation(async (sql, params = []) => {
    if (/SELECT u\.user_name FROM ip_technicians/.test(sql)) return [[{ user_name: 'Ravi' }]];
    if (/ts\.technician_id AS owner_id/.test(sql)) return [[{ slot_date: '2026-12-30', slot_time: '15:00:00', owner_id: owner }]];
    if (/WHERE ts\.technician_id = \? AND ts\.slot_date = \?/.test(sql)) return [free ? [free] : []];
    if (/SELECT b\.booking_date, b\.collection_address/.test(sql)) return [[booking(params[0])]];
    return [{ affectedRows: 1 }];
  });
}
const calls = (re) => db.execute.mock.calls.filter(([s]) => re.test(s));

beforeEach(() => {
  jest.clearAllMocks();
  db.execute.mockReset();
  jest.spyOn(fs, 'appendFileSync').mockImplementation(() => {});
  jest.spyOn(console, 'log').mockImplementation(() => {});
});
afterEach(() => jest.restoreAllMocks());

test('single booking: the same records as a technician accept', async () => {
  wireDb();
  await _assignPreferredTechnician([412], 7, { changedBy: 231 });
  await flush();

  const [tcSql, tc] = calls(/INSERT INTO ip_technician_collection/)[0];
  expect(tcSql).toMatch(/technician_name, collection_status, collection_date,\s+collection_address, collection_latitude, collection_longitude,\s+patient_id, slot_id/);
  expect(tc).toEqual([412, 7, 'Ravi', '2026-12-30', '12 Main St', 11.01, 76.95, 912, 3]);

  expect(calls(/UPDATE ip_bookings\s+SET status = 'assigned', technician_id = \?, technician_name = \?/)[0][1]).toEqual([7, 'Ravi', 412]);
  expect(calls(/UPDATE ip_patient_bookings SET collection_status = 'assigned'/)[0][1]).toEqual([412]);
  expect(calls(/INSERT INTO ip_booking_requests/)[0][1]).toEqual([412, 7, 'Ravi']);

  // The time moves onto Ravi's own calendar (it was another technician's).
  expect(moveBookingToSlot).toHaveBeenCalledWith(412, { available_slot_id: 77, technician_slot_id: 8 });
  // Served branch + service charge, like an accept.
  expect(recordServingBranch).toHaveBeenCalledWith(412, { servedBranchId: 4 });
  expect(serviceCharge.calculateOnAccept).toHaveBeenCalledWith(412, { servedDistanceKm: 6.2 });

  // Assignment history: one 'preferred' row, changed by the customer.
  const hist = calls(/INSERT INTO ip_booking_assign_history/);
  expect(hist).toHaveLength(1);
  expect(hist[0][1]).toEqual([7, 'Ravi', 'Preferred technician chosen by customer (mobile app)', 'preferred', 231, 7, 'customer', 412, 7]);
});

test('the slot is already the technician\'s own: not moved', async () => {
  wireDb({ owner: 7 });
  await _assignPreferredTechnician([412], 7);
  expect(moveBookingToSlot).not.toHaveBeenCalled();
});

test('the technician has no free time then: assigned anyway, time kept as booked', async () => {
  wireDb({ free: null });
  await _assignPreferredTechnician([412], 7);
  expect(moveBookingToSlot).not.toHaveBeenCalled();
  expect(calls(/INSERT INTO ip_technician_collection/)).toHaveLength(1);
});

test('family visit: every member gets the full rows; slot, distance and charge once for the visit', async () => {
  wireDb();
  await _assignPreferredTechnician([412, 413, 414], 7);
  await flush();
  expect(calls(/INSERT INTO ip_technician_collection/).map(([, p]) => [p[0], p[7]]))
    .toEqual([[412, 912], [413, 913], [414, 914]]);              // each member's own patient
  expect(calls(/SET status = 'assigned', technician_id/)).toHaveLength(3);
  expect(calls(/INSERT INTO ip_booking_requests/)).toHaveLength(3);
  expect(moveBookingToSlot).toHaveBeenCalledTimes(1);
  expect(recordServingBranch).toHaveBeenCalledTimes(1);
  expect(serviceCharge.calculateOnAccept).toHaveBeenCalledTimes(1);
  // One history insert covering all three members.
  const hist = calls(/INSERT INTO ip_booking_assign_history/);
  expect(hist).toHaveLength(1);
  expect(hist[0][1].slice(7, 10)).toEqual([412, 413, 414]);
});
