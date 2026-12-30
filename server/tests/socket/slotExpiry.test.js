// Strict slot expiry (0 minutes): once a booking's slot start time is reached
// (or its date is past), nothing dispatches it again — not the customer's app,
// a decline moving the search on, a technician-cancel redispatch, the
// scheduler, or restart recovery. The booking is left pending for the admin.
jest.mock('../../config/db');
jest.mock('../../config/firebase', () => ({ messaging: null }));
jest.mock('../../services/customerPush', () => ({ ...jest.requireActual('../../services/customerPush'), sendToBookingOwner: jest.fn() }));
jest.mock('../../services/clientSync', () => ({ syncVisitCompletionToClient: jest.fn(), syncBookingToClient: jest.fn() }));
jest.mock('../../utils/dbLogger');
jest.mock('../../services/technicianBranches', () => ({
  technicianIdsAtBranch: jest.fn(async () => [4401, 4402]),
  placeholders: (ids) => ids.map(() => '?').join(', '),
}));
const db = require('../../config/db');
const bookingSocket = require('../../socket/bookingSocket');

const TODAY = new Date().toLocaleDateString('en-CA', { timeZone: 'Asia/Kolkata' });
const PAST  = { slot_date: '2000-01-01', slot_hm: '15:00' };
const OPEN  = { slot_date: TODAY, slot_hm: null }; // today, no slot time chosen
const flush = () => new Promise((resolve) => setTimeout(resolve, 20));

let slots;  // booking_id → { slot_date, slot_hm }
let sent;   // [room/socketId, event, payload] sent through io.to()
const brought  = new Set();
const bookings = new Set();
const io = { to: (id) => ({ emit: (event, payload) => sent.push([id, event, payload]) }) };

function wireDb() {
  db.execute.mockReset().mockImplementation(async (sql, params = []) => {
    const id = Number(params[0]);
    if (/SELECT b\.status, b\.deleted_at, tc\.technician_id/.test(sql)) {
      return [[{ status: 'pending', deleted_at: null, technician_id: null, technician_name: null, ...(slots.get(id) ?? OPEN) }]];
    }
    if (/DATE_FORMAT\(b\.booking_date/.test(sql)) return [[slots.get(id) ?? OPEN]];
    if (/SELECT technician_active FROM ip_technicians/.test(sql)) return [[{ technician_active: 1 }]];
    if (/SELECT booking_date FROM ip_bookings/.test(sql)) return [[{ booking_date: TODAY }]];
    if (/FROM ip_bookings b\s+JOIN ip_patients p/.test(sql)) {
      return [[{ booking_id: id, patient_id: 502, branch_id: 4, booking_type: 'home_collection',
        collection_address: 'x', patient_lat: 13.05, patient_lng: 80.25, patient_name: 'Bala',
        patient_mobile: '9000000000', slot_id: null, slot_time: null }]];
    }
    if (/^\s*(UPDATE|INSERT|DELETE)/.test(sql)) return [{ affectedRows: 1, insertId: 1 }];
    return [[]];
  });
}

function connect(id) {
  const handlers = {};
  const emitted  = [];
  const socket = { id, on: (e, h) => { handlers[e] = h; }, once: () => {},
    emit: (event, payload) => emitted.push([event, payload]) };
  bookingSocket(io, socket);
  return { handlers, emitted };
}

async function online(socketId, technicianId, lat) {
  const tech = connect(socketId);
  tech.handlers.technician_online({ technicianId, technicianName: `Tech ${technicianId}`, lat, lng: 80.25 });
  brought.add(technicianId);
  await flush();
  return tech;
}

async function request(bookingId) {
  bookings.add(bookingId);
  const patient = connect(`p-${bookingId}-${Math.random()}`);
  patient.handlers.booking_request({ bookingId, patientId: 502, patientName: 'Bala', patientLat: 13.05, patientLng: 80.25 });
  await flush();
  return patient;
}

const offersTo = (socketId) => sent.filter(([id, e]) => id === socketId && e === 'booking_request').length;

beforeAll(() => {
  jest.spyOn(console, 'log').mockImplementation(() => {});
  jest.spyOn(console, 'warn').mockImplementation(() => {});
  jest.spyOn(console, 'error').mockImplementation(() => {});
  jest.spyOn(process.stdout, 'write').mockImplementation(() => true);
});
beforeEach(() => { slots = new Map(); sent = []; wireDb(); });
afterEach(() => {
  const { handlers } = connect('cleanup');
  for (const technicianId of brought) handlers.technician_offline({ technicianId });
  brought.clear();
  for (const bookingId of bookings) bookingSocket.stopDispatch(bookingId);
  bookings.clear();
});

describe('_isSlotExpired — strict, 0 minutes', () => {
  const at = (h, m) => ({ date: '2026-12-28', minutes: h * 60 + m });
  test('before the slot start: still open', () => {
    expect(bookingSocket._isSlotExpired('2026-12-28', '15:00', at(14, 59))).toBe(false);
  });
  test('at the slot start, and after it: expired', () => {
    expect(bookingSocket._isSlotExpired('2026-12-28', '15:00', at(15, 0))).toBe(true);
    expect(bookingSocket._isSlotExpired('2026-12-28', '15:00', at(16, 0))).toBe(true);
  });
  test('a past date is expired whatever the time; a future date is not', () => {
    expect(bookingSocket._isSlotExpired('2026-12-27', '23:00', at(0, 5))).toBe(true);
    expect(bookingSocket._isSlotExpired('2026-12-27', null, at(0, 5))).toBe(true);
    expect(bookingSocket._isSlotExpired('2026-12-29', '09:00', at(23, 0))).toBe(false);
  });
  test('today with no slot time chosen, or no date at all: not expired', () => {
    expect(bookingSocket._isSlotExpired('2026-12-28', null, at(20, 0))).toBe(false);
    expect(bookingSocket._isSlotExpired(null, '15:00', at(20, 0))).toBe(false);
  });
});

describe('no dispatch once the slot has started', () => {
  test("customer's app (booking_request / retry): nobody is offered it; the app is told", async () => {
    slots.set(74001, PAST);
    await online('s-x-1', 4401, 13.05);
    const patient = await request(74001);
    expect(offersTo('s-x-1')).toBe(0);
    expect(patient.emitted).toContainEqual(['booking_timeout', { bookingId: 74001, reason: 'slot_passed' }]);
    expect(db.execute.mock.calls.some(([s]) => /INSERT INTO ip_booking_requests/.test(s))).toBe(false);
  });

  test('a slot still open is dispatched exactly as before', async () => {
    await online('s-x-2', 4401, 13.05);
    await request(74002);
    expect(offersTo('s-x-2')).toBe(1);
  });

  test('declined after the slot started: the next technician is not offered it', async () => {
    const first  = await online('s-x-3', 4401, 13.05);
    await online('s-x-4', 4402, 13.20);
    await request(74003);
    expect(offersTo('s-x-3')).toBe(1);
    slots.set(74003, PAST); // slot start time reached while the offer was out
    first.handlers.booking_rejected({ bookingId: 74003, technicianId: 4401 });
    await flush();
    expect(offersTo('s-x-4')).toBe(0);
    expect(sent).toContainEqual(['74003', 'booking_timeout', { bookingId: 74003, reason: 'slot_passed' }]);
    // Left as it is for the admin: no status change written by the stop.
    expect(db.execute.mock.calls.some(([s]) => /UPDATE ip_bookings\s+SET status/.test(s))).toBe(false);
  });

  test('redispatch (technician cancel / scheduler / app did not start): skipped', async () => {
    slots.set(74004, PAST);
    await online('s-x-5', 4401, 13.05);
    bookings.add(74004);
    await bookingSocket.redispatchBooking(74004, { reason: 'test' });
    await flush();
    expect(offersTo('s-x-5')).toBe(0);
  });

  test('accept tapped after the slot started: refused, popup closed, request expired, search stopped', async () => {
    const tech = await online('s-x-7', 4401, 13.05);
    await online('s-x-8', 4402, 13.20);
    await request(74007);
    expect(offersTo('s-x-7')).toBe(1);
    slots.set(74007, PAST); // slot start reached while the offer is on the phone
    await tech.handlers.booking_accepted({ bookingId: 74007, technicianId: 4401, technicianName: 'Tech 4401' });
    await flush();
    const sqls = db.execute.mock.calls.map(([s]) => s);
    expect(sqls.some((s) => /INSERT INTO ip_technician_collection/.test(s))).toBe(false);
    expect(sqls.some((s) => /UPDATE ip_bookings\s+SET status = 'assigned'/.test(s))).toBe(false);
    expect(sqls.some((s) => /ip_booking_assign_history/.test(s))).toBe(false); // refused: no history
    expect(sqls.some((s) => /UPDATE ip_booking_requests SET request_status = 'expired'/.test(s))).toBe(true);
    expect(tech.emitted).toContainEqual(['booking_cancelled', { bookingId: 74007 }]);
    expect(sent).toContainEqual(['74007', 'booking_timeout', { bookingId: 74007, reason: 'slot_passed' }]);
    expect(offersTo('s-x-8')).toBe(0); // search stopped: nobody else is offered it
    // A refused accept leaves nothing claimed: the admin can still assign it.
    await tech.handlers.booking_accepted({ bookingId: 74007, technicianId: 4401, technicianName: 'Tech 4401' });
    expect(db.execute.mock.calls.some(([s]) => /INSERT INTO ip_technician_collection/.test(s))).toBe(false);
  });

  test('accept tapped before the slot started: assigned exactly as before', async () => {
    const tech = await online('s-x-9', 4401, 13.05);
    await request(74008);
    await tech.handlers.booking_accepted({ bookingId: 74008, technicianId: 4401, technicianName: 'Tech 4401' });
    await flush();
    const sqls = db.execute.mock.calls.map(([s]) => s);
    expect(sqls.some((s) => /INSERT INTO ip_technician_collection/.test(s))).toBe(true);
    expect(tech.emitted).not.toContainEqual(['booking_cancelled', { bookingId: 74008 }]);
    // Assignment history: one 'accept' row, changed_by = the technician's login user.
    const hist = db.execute.mock.calls.filter(([s]) => /INSERT INTO ip_booking_assign_history/.test(s));
    expect(hist).toHaveLength(1);
    expect(hist[0][1]).toEqual([4401, 'Tech 4401', 'Accepted via dispatch (technician mobile app)', 'accept', null, 4401, 'technician', 74008, 4401]);
    bookingSocket.freeTechnician(4401, 74008);
  });

  test('restart recovery skips an expired booking and restarts an open one', async () => {
    slots.set(74005, PAST);
    const base = db.execute.getMockImplementation();
    db.execute.mockImplementation(async (sql, params) => {
      if (/WHERE b\.status IN \('pending', 'confirmed'\)\s+AND b\.booking_type = 'home_collection'\s+AND b\.booking_date = \?/.test(sql)) {
        return [[{ booking_id: 74005 }, { booking_id: 74006 }]];
      }
      return base(sql, params);
    });
    await online('s-x-6', 4401, 13.05);
    bookings.add(74005); bookings.add(74006);
    await bookingSocket.recoverPendingDispatches();
    await flush();
    // redispatchBooking's first step loads the booking (JOIN ip_patients): only
    // the open one gets that far; the expired one is never handed to dispatch.
    const redispatched = db.execute.mock.calls
      .filter(([s]) => /FROM ip_bookings b\s+JOIN ip_patients p/.test(s))
      .map(([, p]) => Number(p[0]));
    expect(redispatched).toEqual([74006]);
    expect(offersTo('s-x-6')).toBe(0); // and never offered the expired one
  });
});
