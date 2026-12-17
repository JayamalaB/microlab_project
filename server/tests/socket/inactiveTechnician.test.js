// Deactivated technicians (ip_technicians.technician_active != 1, set by the
// admin panel's Deactivate — MicroLab doc "fields to update when deactivating
// an account"): never sent a booking request, and an Accept tapped on an
// offer that reached the phone before the deactivation is refused.
jest.mock('../../config/db');
jest.mock('../../config/firebase', () => ({ messaging: null }));
jest.mock('../../services/customerPush', () => ({ ...jest.requireActual('../../services/customerPush'), sendToBookingOwner: jest.fn() }));
jest.mock('../../services/clientSync', () => ({ syncVisitCompletionToClient: jest.fn(), syncBookingToClient: jest.fn() }));
jest.mock('../../utils/dbLogger');
jest.mock('../../services/technicianBranches', () => ({
  technicianIdsAtBranch: jest.fn(async () => [4201, 4202]),
  placeholders: (ids) => ids.map(() => '?').join(', '),
}));
const db = require('../../config/db');
const bookingSocket = require('../../socket/bookingSocket');

const TODAY = new Date().toLocaleDateString('en-CA', { timeZone: 'Asia/Kolkata' });
const flush = () => new Promise(resolve => setTimeout(resolve, 20));

let inactive; // technician_ids whose technician_active = 0
let sent;     // [socketId, event] sent through io.to()
const brought = new Set();
const bookings = new Set(); // searches started, stopped after each test
const io = { to: (id) => ({ emit: (event) => sent.push([id, event]) }) };

function wireDb() {
  db.execute.mockReset().mockImplementation(async (sql, params = []) => {
    if (/SELECT technician_active FROM ip_technicians/.test(sql)) {
      return [[{ technician_active: inactive.has(Number(params[0])) ? 0 : 1 }]];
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

// 4201 is nearer the patient than 4202, so it is offered the job first.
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
  /INSERT INTO ip_technician_collection/.test(sql) && params?.[1] === technicianId);

beforeAll(() => {
  jest.spyOn(console, 'log').mockImplementation(() => {});
  jest.spyOn(console, 'warn').mockImplementation(() => {});
  jest.spyOn(console, 'error').mockImplementation(() => {});
  jest.spyOn(process.stdout, 'write').mockImplementation(() => true);
});
beforeEach(() => { inactive = new Set(); sent = []; wireDb(); });
afterEach(() => {
  const { handlers } = connect('cleanup');
  for (const technicianId of brought) handlers.technician_offline({ technicianId });
  brought.clear();
  for (const bookingId of bookings) bookingSocket.stopDispatch(bookingId);
  bookings.clear();
});

describe('dispatch skips deactivated technicians', () => {
  test('an inactive technician gets no request; the next active one does', async () => {
    inactive.add(4201);
    await online('s-in-1', 4201, 13.05);   // nearest, but inactive
    await online('s-ac-1', 4202, 13.06);
    await request(72001);

    expect(offersTo('s-in-1')).toBe(0);
    expect(offersTo('s-ac-1')).toBe(1);
  });

  test('active technicians are dispatched exactly as before', async () => {
    await online('s-ac-2', 4201, 13.05);
    await request(72002);
    expect(offersTo('s-ac-2')).toBe(1);
  });
});

describe('Accept from a technician deactivated after the offer reached them', () => {
  test('is refused: offer closed on their phone, no job row, search moves to the next technician', async () => {
    const first  = await online('s-in-3', 4201, 13.05);
    await online('s-ac-3', 4202, 13.06);
    await request(72003);
    expect(offersTo('s-in-3')).toBe(1);      // offered while still active

    inactive.add(4201);                        // admin deactivates now
    first.handlers.booking_accepted({ bookingId: 72003, technicianId: 4201, technicianName: 'Tech 4201' });
    await flush();

    expect(first.emitted).toContainEqual(['booking_cancelled', { bookingId: 72003 }]);
    expect(jobRowFor(4201)).toBeUndefined();   // the job was not given to them
    expect(offersTo('s-ac-3')).toBe(1);        // next technician offered at once, no 40 s wait
  });

  test('an active technician accepting still gets the job', async () => {
    const tech = await online('s-ac-4', 4201, 13.05);
    await request(72004);
    tech.handlers.booking_accepted({ bookingId: 72004, technicianId: 4201, technicianName: 'Tech 4201' });
    await flush();

    expect(jobRowFor(4201)).toBeDefined();
    expect(tech.emitted.find(([e]) => e === 'booking_cancelled')).toBeUndefined();
  });
});
