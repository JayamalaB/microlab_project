// A booking a technician already holds (ip_technician_collection row, not
// cancelled — e.g. assigned by admin, or accepted before a restart) is never
// sent out again, and nobody else can take it by accepting an offer:
//   - booking_request for a held booking starts no search (ALREADY_HELD);
//   - booking_accepted from another technician is refused, the offer closed
//     on their phone, the holder's row untouched, and a running search ends;
//   - the holder accepting again still goes through;
//   - a family visit's other members held by another technician stay theirs.
jest.mock('../../config/db');
jest.mock('../../config/firebase', () => ({ messaging: null }));
jest.mock('../../services/customerPush', () => ({ ...jest.requireActual('../../services/customerPush'), sendToBookingOwner: jest.fn() }));
jest.mock('../../services/clientSync', () => ({ syncVisitCompletionToClient: jest.fn(), syncBookingToClient: jest.fn() }));
jest.mock('../../utils/dbLogger');
jest.mock('../../services/technicianBranches', () => ({
  technicianIdsAtBranch: jest.fn(async () => [4301, 4302]),
  placeholders: (ids) => ids.map(() => '?').join(', '),
}));
const db = require('../../config/db');
const bookingSocket = require('../../socket/bookingSocket');

const TODAY = new Date().toLocaleDateString('en-CA', { timeZone: 'Asia/Kolkata' });
const flush = () => new Promise(resolve => setTimeout(resolve, 20));

let holders;     // booking_id → technician_id holding it
let visitGroup;  // booking_id → visit_group_id
let cancelledIds; // bookings cancelled in the DB
let dbStateFails; // the per-attempt DB check throws
let sent;        // [socketId, event] sent through io.to()
const brought  = new Set();
const bookings = new Set();
const io = { to: (id) => ({ emit: (event) => sent.push([id, event]) }) };

function wireDb() {
  db.execute.mockReset().mockImplementation(async (sql, params = []) => {
    if (/SELECT technician_id, technician_name FROM ip_technician_collection/.test(sql)) {
      const t = holders.get(Number(params[0]));
      return [t ? [{ technician_id: t, technician_name: `Tech ${t}` }] : []];
    }
    if (/SELECT b\.status, b\.deleted_at, tc\.technician_id/.test(sql)) {
      if (dbStateFails) throw new Error("db down");
      const id = Number(params[0]); const t = holders.get(id);
      return [[{ status: cancelledIds.has(id) ? "cancelled" : "pending", deleted_at: null,
        technician_id: t ?? null, technician_name: t ? `Tech ${t}` : null }]];
    }
    if (/SELECT technician_active FROM ip_technicians/.test(sql)) return [[{ technician_active: 1 }]];
    if (/SELECT visit_group_id FROM ip_bookings/.test(sql)) {
      return [[{ visit_group_id: visitGroup.get(Number(params[0])) ?? null }]];
    }
    if (/SELECT booking_date FROM ip_bookings/.test(sql)) return [[{ booking_date: TODAY }]];
    if (/SELECT status FROM ip_bookings/.test(sql)) return [[{ status: 'pending' }]];
    if (/^\s*(UPDATE|INSERT|DELETE)/.test(sql)) return [{ affectedRows: 1, insertId: 1 }];
    return [[]];
  });
}

function connect(id) {
  const handlers = {};
  const emitted  = [];
  const socket = {
    id, on: (e, h) => { handlers[e] = h; }, once: () => {},
    emit: (event, payload) => emitted.push([event, payload]),
  };
  bookingSocket(io, socket);
  return { handlers, emitted, socket };
}

async function online(socketId, technicianId, lat) {
  const tech = connect(socketId);
  tech.handlers.technician_online({ technicianId, technicianName: `Tech ${technicianId}`, lat, lng: 80.25 });
  brought.add(technicianId);
  await flush();
  return tech;
}

const request = async (bookingId) => {
  bookings.add(bookingId);
  const patient = connect(`p-${bookingId}-${Math.random()}`);
  patient.handlers.booking_request({
    bookingId, patientId: 502, patientName: 'Bala', patientLat: 13.05, patientLng: 80.25,
  });
  await flush();
};
const offersTo = (socketId) => sent.filter(([id, e]) => id === socketId && e === 'booking_request').length;
const jobRowFor = (technicianId) => db.execute.mock.calls.find(([sql, params]) =>
  /INSERT INTO ip_technician_collection/.test(sql) && /VALUES/.test(sql) && params?.[1] === technicianId);
const accept = async (tech, bookingId, technicianId) => {
  tech.handlers.booking_accepted({ bookingId, technicianId, technicianName: `Tech ${technicianId}` });
  await flush();
};

beforeAll(() => {
  jest.spyOn(console, 'log').mockImplementation(() => {});
  jest.spyOn(console, 'warn').mockImplementation(() => {});
  jest.spyOn(console, 'error').mockImplementation(() => {});
  jest.spyOn(process.stdout, 'write').mockImplementation(() => true);
});
beforeEach(() => { holders = new Map(); visitGroup = new Map(); cancelledIds = new Set(); dbStateFails = false; sent = []; wireDb(); });
afterEach(() => {
  const { handlers } = connect('cleanup');
  for (const technicianId of brought) handlers.technician_offline({ technicianId });
  brought.clear();
  for (const bookingId of bookings) bookingSocket.stopDispatch(bookingId);
  bookings.clear();
});

describe('dispatch never starts for a booking a technician holds', () => {
  test('held (assigned by admin): nobody is offered it', async () => {
    holders.set(73001, 4302);
    await online('s-h-1', 4301, 13.05);
    await request(73001);
    expect(offersTo('s-h-1')).toBe(0);
  });

  test('not held: dispatched exactly as before', async () => {
    await online('s-h-2', 4301, 13.05);
    await request(73002);
    expect(offersTo('s-h-2')).toBe(1);
  });

  test('redispatch (scheduler / restart / app did not start) skips a held booking too', async () => {
    // redispatchBooking loads the booking then goes through the same entry.
    db.execute.mockImplementation(async (sql, params = []) => {
      if (/SELECT technician_id, technician_name FROM ip_technician_collection/.test(sql)) {
        return [[{ technician_id: 4302, technician_name: 'Tech 4302' }]];
      }
      if (/FROM ip_bookings b\s+JOIN ip_patients p/.test(sql)) {
        return [[{ booking_id: 73003, patient_id: 502, branch_id: 4, booking_type: 'home_collection',
          collection_address: 'x', patient_lat: 13.05, patient_lng: 80.25, patient_name: 'Bala',
          patient_mobile: '9000000000', slot_id: null, slot_time: null }]];
      }
      if (/^\s*(UPDATE|INSERT|DELETE)/.test(sql)) return [{ affectedRows: 1 }];
      return [[]];
    });
    await online('s-h-3', 4301, 13.05);
    bookings.add(73003);
    await bookingSocket.redispatchBooking(73003, { reason: 'test' });
    await flush();
    expect(offersTo('s-h-3')).toBe(0);
  });
});

describe('Accept on a booking another technician holds', () => {
  test('is refused: offer closed, holder row untouched, request expired, search ended', async () => {
    const other = await online('s-a-1', 4301, 13.05);
    await online('s-a-2', 4302, 13.06);
    await request(73011);
    expect(offersTo('s-a-1')).toBe(1);

    holders.set(73011, 4302);               // admin assigns 4302 while the offer is on 4301's phone
    await accept(other, 73011, 4301);

    expect(other.emitted).toContainEqual(['booking_cancelled', { bookingId: 73011 }]);
    expect(jobRowFor(4301)).toBeUndefined();
    expect(db.execute.mock.calls.some(([sql, p]) =>
      /SET request_status = 'expired'/.test(sql) && p[0] === 73011 && p[1] === 4301)).toBe(true);
    // The search is gone: ending it again finds nothing running.
    expect(bookingSocket.stopDispatch(73011)).toBe(false);
  });

  test('an old offer tapped later (no search running) is refused too', async () => {
    holders.set(73012, 4302);
    const late = await online('s-a-3', 4301, 13.05);
    await accept(late, 73012, 4301);

    expect(late.emitted).toContainEqual(['booking_cancelled', { bookingId: 73012 }]);
    expect(jobRowFor(4301)).toBeUndefined();
  });

  test('the holder accepting again still goes through', async () => {
    holders.set(73013, 4301);
    const holder = await online('s-a-4', 4301, 13.05);
    await accept(holder, 73013, 4301);

    expect(jobRowFor(4301)).toBeDefined();
    expect(holder.emitted.find(([e]) => e === 'booking_cancelled')).toBeUndefined();
  });

  test('nobody holds it: the accept works as before', async () => {
    const tech = await online('s-a-5', 4301, 13.05);
    await request(73014);
    await accept(tech, 73014, 4301);
    expect(jobRowFor(4301)).toBeDefined();
  });
});

test('family visit: members another technician holds are left out of the cascade', async () => {
  visitGroup.set(73021, 'VG-73021');
  const tech = await online('s-f-1', 4301, 13.05);
  await request(73021);
  await accept(tech, 73021, 4301);
  await flush();

  const cascade = db.execute.mock.calls.find(([sql]) =>
    /INSERT INTO ip_technician_collection/.test(sql) && /WHERE b\.visit_group_id = \?/.test(sql));
  expect(cascade).toBeDefined();
  expect(cascade[0]).toMatch(/NOT EXISTS \(SELECT 1 FROM ip_technician_collection held[\s\S]*held\.technician_id <> \?/);
  const params = cascade[1];
  expect(params.slice(-3)).toEqual(['VG-73021', 73021, 4301]);
});

test('endSearch ends a running search and leaves the booking going', async () => {
  await online('s-e-1', 4301, 13.05);
  await request(73031);
  expect(bookingSocket.endSearch(73031)).toBe(true);
  expect(bookingSocket.endSearch(73031)).toBe(false);
});

// Every offer of a running search checks the DB first (the admin panel
// assigns/cancels by writing the DB, which the in-memory search never hears).
describe('each dispatch attempt checks the DB before offering', () => {
  const decline = async (tech, bookingId, technicianId) => {
    tech.handlers.booking_rejected({ bookingId, technicianId });
    await flush();
  };
  const requestRowFor = (bookingId, technicianId) => db.execute.mock.calls.some(([sql, p]) =>
    /INSERT INTO ip_booking_requests/.test(sql) && p[0] === bookingId && p[1] === technicianId);

  test('assigned in the DB mid-search: no further offer, quiet stop, request row untouched', async () => {
    const first = await online('s-d-1', 4301, 13.05);
    await online('s-d-2', 4302, 13.06);
    await request(73041);
    expect(offersTo('s-d-1')).toBe(1);

    holders.set(73041, 4399);               // admin panel assigns 4399 straight in the DB
    await decline(first, 73041, 4301);      // the search moves on to its next attempt

    expect(offersTo('s-d-2')).toBe(0);                         // nobody else offered
    expect(requestRowFor(73041, 4302)).toBe(false);            // admin's request row not overwritten
    expect(sent.some(([, e]) => e === 'booking_timeout')).toBe(false); // no "no technician" to the customer
    expect(bookingSocket.stopDispatch(73041)).toBe(false);     // search is gone
  });

  test('cancelled in the DB mid-search: the search stops', async () => {
    const first = await online('s-d-3', 4301, 13.05);
    await online('s-d-4', 4302, 13.06);
    await request(73042);

    cancelledIds.add(73042);
    await decline(first, 73042, 4301);

    expect(offersTo('s-d-4')).toBe(0);
    expect(bookingSocket.stopDispatch(73042)).toBe(false);
  });

  test('still free: the next technician is offered as before', async () => {
    const first = await online('s-d-5', 4301, 13.05);
    await online('s-d-6', 4302, 13.06);
    await request(73043);

    await decline(first, 73043, 4301);
    expect(offersTo('s-d-6')).toBe(1);
  });

  test('the DB check fails: offers carry on (dispatch never stalls on it)', async () => {
    dbStateFails = true;
    await online('s-d-7', 4301, 13.05);
    await request(73044);
    expect(offersTo('s-d-7')).toBe(1);
  });
});

// Decline from the notification without opening the app goes through the
// same code as the in-app decline (socket booking_rejected).
describe('declineOffer (notification Decline, REST)', () => {
  test('the technician holding the offer declines: the next one is offered at once', async () => {
    await online('s-x-1', 4301, 13.05);
    await online('s-x-2', 4302, 13.06);
    await request(73051);
    expect(offersTo('s-x-1')).toBe(1);

    const r = await bookingSocket.declineOffer('73051', 4301);   // REST passes a string id
    await flush();

    expect(r).toEqual({ found: true, moved: true });
    expect(offersTo('s-x-2')).toBe(1);
    expect(db.execute.mock.calls.some(([sql, p]) =>
      /SET request_status = 'rejected'/.test(sql) && String(p[0]) === '73051' && p[1] === 4301)).toBe(true);
  });

  test('a late decline (offer already moved on) does not skip the next technician', async () => {
    await online('s-x-3', 4301, 13.05);
    const second = await online('s-x-4', 4302, 13.06);
    await request(73052);
    second.handlers.booking_rejected({ bookingId: 73052, technicianId: 4301 }); // 4301 (holding it) declines in the app
    await flush();
    expect(offersTo('s-x-4')).toBe(1);   // now 4302 holds the offer

    const r = await bookingSocket.declineOffer(73052, 4301); // 4301 again, too late
    await flush();
    expect(r.moved).toBe(false);
    expect(offersTo('s-x-4')).toBe(1);   // still on 4302, not skipped
  });

  test('no request row for this technician: found=false', async () => {
    db.execute.mockImplementation(async (sql) =>
      (/SET request_status = 'rejected'/.test(sql) ? [{ affectedRows: 0 }] : [[]]));
    const r = await bookingSocket.declineOffer(73053, 4301);
    expect(r).toEqual({ found: false, moved: false });
  });

  test('declined from the notification: that app is told to close its popup', async () => {
    await online('s-x-7', 4301, 13.05);
    await online('s-x-8', 4302, 13.06);
    await request(73055);

    await bookingSocket.declineOffer('73055', 4301, { fromNotification: true });
    await flush();

    expect(sent).toContainEqual(['s-x-7', 'booking_cancelled']);
    expect(sent).not.toContainEqual(['s-x-8', 'booking_cancelled']);
    expect(offersTo('s-x-8')).toBe(1);
  });

  test('in-app Decline sends no booking_cancelled back (the popup closes itself)', async () => {
    const first = await online('s-x-9', 4301, 13.05);
    await online('s-x-10', 4302, 13.06);
    await request(73056);
    first.handlers.booking_rejected({ bookingId: 73056, technicianId: 4301 });
    await flush();
    expect(sent).not.toContainEqual(['s-x-9', 'booking_cancelled']);
  });

  test('in-app Decline (socket booking_rejected) still moves the search on', async () => {
    const first = await online('s-x-5', 4301, 13.05);
    await online('s-x-6', 4302, 13.06);
    await request(73054);
    first.handlers.booking_rejected({ bookingId: 73054, technicianId: 4301 });
    await flush();
    expect(offersTo('s-x-6')).toBe(1);
  });
});
