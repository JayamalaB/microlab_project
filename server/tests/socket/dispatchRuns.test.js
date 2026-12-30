// Every dispatch call records who started it and how the search ended
// (ip_dispatch_logs via dbLogger.logDispatchEvent):
//   DISPATCH_START   trigger=… by=…   — a search began
//   DISPATCH_END     outcome=…        — it finished
//   DISPATCH_SKIPPED trigger=… by=… reason=… — the call was refused
// Restart recovery resumes only a search whose latest START/END row is a START.
jest.mock('../../config/db');
jest.mock('../../config/firebase', () => ({ messaging: null }));
jest.mock('../../services/customerPush', () => ({ ...jest.requireActual('../../services/customerPush'), sendToBookingOwner: jest.fn() }));
jest.mock('../../services/clientSync', () => ({ syncVisitCompletionToClient: jest.fn(), syncBookingToClient: jest.fn() }));
jest.mock('../../utils/dbLogger');
jest.mock('../../services/technicianBranches', () => ({
  technicianIdsAtBranch: jest.fn(async () => [4501, 4502]),
  placeholders: (ids) => ids.map(() => '?').join(', '),
}));
const db = require('../../config/db');
const dbLogger = require('../../utils/dbLogger');
const bookingSocket = require('../../socket/bookingSocket');

const TODAY = new Date().toLocaleDateString('en-CA', { timeZone: 'Asia/Kolkata' });
const flush = () => new Promise((resolve) => setTimeout(resolve, 20));

let holders;   // booking_id → technician_id holding it
let marks;     // booking_id → latest DISPATCH_START / DISPATCH_END row
let sent;
const brought  = new Set();
const bookings = new Set();
const io = { to: (id) => ({ emit: (event, payload) => sent.push([id, event, payload]) }) };

function wireDb() {
  db.execute.mockReset().mockImplementation(async (sql, params = []) => {
    const id = Number(params[0]);
    if (/SELECT technician_id, technician_name FROM ip_technician_collection/.test(sql)) {
      return [holders.has(id) ? [{ technician_id: holders.get(id), technician_name: 'Holder' }] : []];
    }
    if (/SELECT b\.status, b\.deleted_at, tc\.technician_id/.test(sql)) {
      return [[{ status: 'pending', deleted_at: null, technician_id: null, technician_name: null, slot_date: TODAY, slot_hm: null }]];
    }
    if (/DATE_FORMAT\(b\.booking_date/.test(sql)) return [[{ slot_date: TODAY, slot_hm: null }]];
    if (/SELECT technician_active FROM ip_technicians/.test(sql)) return [[{ technician_active: 1 }]];
    if (/SELECT booking_date FROM ip_bookings/.test(sql)) return [[{ booking_date: TODAY }]];
    if (/MAX\(id\) AS max_id/.test(sql)) {
      return [params.map(Number).filter((b) => marks.has(b)).map((b) => ({ booking_id: b, ...marks.get(b) }))];
    }
    if (/FROM ip_bookings b\s+JOIN ip_patients p/.test(sql)) {
      return [[{ booking_id: id, patient_id: 502, branch_id: 4, booking_type: 'home_collection',
        collection_address: 'x', patient_lat: 13.05, patient_lng: 80.25, patient_name: 'Bala',
        patient_mobile: '9000000000', slot_id: null, slot_time: null }]];
    }
    if (/^\s*(UPDATE|INSERT|DELETE)/.test(sql)) return [{ affectedRows: 1, insertId: 1 }];
    return [[]];
  });
}

function connect(id, user = null) {
  const handlers = {};
  const emitted  = [];
  const socket = { id, data: user ? { user } : {}, on: (e, h) => { handlers[e] = h; }, once: () => {},
    emit: (event, payload) => emitted.push([event, payload]) };
  bookingSocket(io, socket);
  return { handlers, emitted };
}

async function online(socketId, technicianId) {
  const tech = connect(socketId);
  tech.handlers.technician_online({ technicianId, technicianName: `Tech ${technicianId}`, lat: 13.05, lng: 80.25 });
  brought.add(technicianId);
  await flush();
  return tech;
}

// [tag, details] rows written for one booking
const rows = (bookingId) => dbLogger.logDispatchEvent.mock.calls
  .filter(([b, tag]) => Number(b) === bookingId && /^DISPATCH_|^NOT_RESUMED/.test(tag))
  .map(([, tag, details]) => [tag, details]);

beforeAll(() => {
  jest.spyOn(console, 'log').mockImplementation(() => {});
  jest.spyOn(console, 'warn').mockImplementation(() => {});
  jest.spyOn(console, 'error').mockImplementation(() => {});
  jest.spyOn(process.stdout, 'write').mockImplementation(() => true);
});
beforeEach(() => { holders = new Map(); marks = new Map(); sent = []; dbLogger.logDispatchEvent.mockClear(); wireDb(); });
afterEach(() => {
  const { handlers } = connect('cleanup');
  for (const technicianId of brought) handlers.technician_offline({ technicianId });
  brought.clear();
  for (const bookingId of bookings) bookingSocket.stopDispatch(bookingId);
  bookings.clear();
});

test('customer app: START with the customer, END when a technician accepts', async () => {
  const tech = await online('s-r-1', 4501);
  bookings.add(75001);
  const patient = connect('p-75001', { id: 502, user_id: 231 });
  patient.handlers.booking_request({ bookingId: 75001, patientId: 502, patientName: 'Bala', patientLat: 13.05, patientLng: 80.25 });
  await flush();
  expect(rows(75001)).toEqual([['DISPATCH_START', 'trigger=customer_app by=customer:231']]);
  // The REQUEST line carries the same trigger.
  expect(dbLogger.logDispatchEvent.mock.calls.find(([b, t]) => b === 75001 && t === 'REQUEST')[2])
    .toMatch(/^trigger=customer_app by=customer:231 \| patient=Bala/);

  await tech.handlers.booking_accepted({ bookingId: 75001, technicianId: 4501, technicianName: 'Tech 4501' });
  await flush();
  expect(rows(75001)).toEqual([
    ['DISPATCH_START', 'trigger=customer_app by=customer:231'],
    ['DISPATCH_END', 'outcome=accepted tech=4501'],
  ]);
  bookingSocket.freeTechnician(4501, 75001);
});

test('a call for a booking a technician holds: SKIPPED with who and why, no START', async () => {
  holders.set(75002, 4502);
  const patient = connect('p-75002', { id: 502, user_id: 231 });
  await patient.handlers.booking_request({ bookingId: 75002, patientId: 502, patientName: 'Bala' });
  await flush();
  expect(rows(75002)).toEqual([['DISPATCH_SKIPPED', 'trigger=customer_app by=customer:231 reason=held tech=4502']]);
});

test('redispatch after a technician cancel: START names the trigger and the technician', async () => {
  await online('s-r-3', 4501);
  bookings.add(75003);
  await bookingSocket.redispatchBooking(75003, { reason: 'technician_cancel', triggeredBy: 'technician:6' });
  await flush();
  expect(rows(75003)[0]).toEqual(['DISPATCH_START', 'trigger=technician_cancel by=technician:6']);
});

test('admin / scheduler triggers are passed through as given', async () => {
  await online('s-r-4', 4501);
  bookings.add(75004);
  await bookingSocket.triggerScheduledDispatch({
    bookingId: 75004, patientId: 502, patientName: 'Bala', patientLat: 13.05, patientLng: 80.25,
    bookingType: 'lab', branchId: 4, trigger: 'admin_dispatch', triggeredBy: 'admin:15',
  }, io);
  await flush();
  expect(rows(75004)[0]).toEqual(['DISPATCH_START', 'trigger=admin_dispatch by=admin:15']);
});

test('customer cancels the search: END with that outcome', async () => {
  await online('s-r-5', 4501);
  bookings.add(75005);
  const patient = connect('p-75005', { id: 502, user_id: 231 });
  patient.handlers.booking_request({ bookingId: 75005, patientId: 502, patientName: 'Bala', patientLat: 13.05, patientLng: 80.25 });
  await flush();
  patient.handlers.patient_cancel_search({ bookingId: 75005 });
  expect(rows(75005)[1]).toEqual(['DISPATCH_END', 'outcome=customer_cancelled_search']);
});

describe('restart recovery', () => {
  function recoveryRows(ids) {
    const base = db.execute.getMockImplementation();
    db.execute.mockImplementation(async (sql, params) => {
      if (/WHERE b\.status IN \('pending', 'confirmed'\)\s+AND b\.booking_type = 'home_collection'\s+AND b\.booking_date = \?/.test(sql)) {
        return [ids.map((booking_id) => ({ booking_id }))];
      }
      return base(sql, params);
    });
  }
  const redispatched = () => db.execute.mock.calls
    .filter(([s]) => /FROM ip_bookings b\s+JOIN ip_patients p/.test(s))
    .map(([, p]) => Number(p[0]));

  test('resumes only a search that was running; an ended one is left alone', async () => {
    marks.set(75010, { tag: 'DISPATCH_END', details: 'outcome=exhausted tried=[6]' }); // like booking 451
    marks.set(75011, { tag: 'DISPATCH_START', details: 'trigger=customer_app by=customer:231' });
    // 75012: no START/END rows yet (before this change) → resumed as before
    recoveryRows([75010, 75011, 75012]);
    [75010, 75011, 75012].forEach((b) => bookings.add(b));
    await bookingSocket.recoverPendingDispatches();
    await flush();
    expect(redispatched().sort()).toEqual([75011, 75012]);
    expect(rows(75010)).toEqual([['NOT_RESUMED', 'search had ended (outcome=exhausted tried=[6]) -> not restarted after server restart']]);
    expect(rows(75011)[0]).toEqual(['DISPATCH_START', 'trigger=server_restart by=system']);
  });

  test('the run lookup failing: everything resumed as before', async () => {
    marks.set(75013, { tag: 'DISPATCH_END', details: 'outcome=exhausted' });
    recoveryRows([75013]);
    bookings.add(75013);
    const base = db.execute.getMockImplementation();
    db.execute.mockImplementation(async (sql, params) => {
      if (/MAX\(id\) AS max_id/.test(sql)) throw new Error('db down');
      return base(sql, params);
    });
    await bookingSocket.recoverPendingDispatches();
    await flush();
    expect(redispatched()).toEqual([75013]);
  });
});
