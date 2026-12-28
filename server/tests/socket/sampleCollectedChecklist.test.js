// Sample Collected waits for the test checklist (socket 'sample_collected'):
//   - a current app (checklist: true) is refused while a test on the visit is
//     neither collected nor left pending with a reason, and told which ones;
//   - once every test is settled, the step goes through and is acknowledged;
//   - an older app (no checklist flag) is handled as before;
//   - before the pending_reason migration, nothing is blocked.
jest.mock('../../config/db');
jest.mock('../../config/firebase', () => ({ messaging: null }));
jest.mock('../../services/customerPush', () => ({ ...jest.requireActual('../../services/customerPush'), sendToBookingOwner: jest.fn() }));
jest.mock('../../services/clientSync', () => ({ syncVisitCompletionToClient: jest.fn(), syncBookingToClient: jest.fn() }));
jest.mock('../../utils/dbLogger');
const db = require('../../config/db');
const bookingSocket = require('../../socket/bookingSocket');

const flush = () => new Promise((r) => setTimeout(r, 20));
const io = { to: () => ({ emit: () => {} }) };

let openItems;        // rows the checklist query returns
let noReasonColumn;   // the pending_reason migration not run yet
let unverifiedDocs;   // rows the prescription query returns

function wireDb() {
  db.execute.mockReset().mockImplementation(async (sql) => {
    if (/AND \(bi\.pending_reason IS NULL/.test(sql)) {
      if (noReasonColumn) { const e = new Error("Unknown column 'bi.pending_reason'"); e.code = 'ER_BAD_FIELD_ERROR'; e.errno = 1054; throw e; }
      return [openItems];
    }
    if (/COALESCE\(bd\.doc_status, 'pending_review'\) <> 'verified'/.test(sql)) return [unverifiedDocs];
    if (/SELECT 1 FROM DUAL WHERE 1 = 0/.test(sql)) return [[]];
    if (/^\s*(UPDATE|INSERT|DELETE)/.test(sql)) return [{ affectedRows: 1, changedRows: 1 }];
    return [[]];
  });
}

function connect() {
  const handlers = {};
  const emitted = [];
  const socket = { id: `s-${Math.random()}`, on: (e, h) => { handlers[e] = h; }, once: () => {},
    emit: (event, payload) => emitted.push([event, payload]) };
  bookingSocket(io, socket);
  return { handlers, emitted };
}

const statusWrites = () => db.execute.mock.calls.filter(([sql]) =>
  /UPDATE ip_technician_collection\s+SET collection_status = 'sample_collected'/.test(sql)).length;
const ackOf = (t) => t.emitted.filter(([e]) => e === 'sample_collected_ack').map(([, p]) => p).pop();

beforeEach(() => { openItems = []; noReasonColumn = false; unverifiedDocs = []; wireDb(); });

test('refused while a test is neither collected nor given a reason', async () => {
  openItems = [{ booking_item_id: 902, booking_id: 700, name: 'Renal Function Test (RFT)' }];
  const t = connect();
  await t.handlers.sample_collected({ bookingId: 700, technicianId: 4301, checklist: true });
  await flush();
  expect(statusWrites()).toBe(0);
  expect(ackOf(t)).toEqual(expect.objectContaining({
    success: false, code: 'ITEMS_UNCHECKED',
    items: [{ bookingItemId: 902, bookingId: 700, name: 'Renal Function Test (RFT)' }],
  }));
  expect(ackOf(t).message).toContain('Renal Function Test (RFT)');
});

test('every test settled: status written and acknowledged', async () => {
  const t = connect();
  await t.handlers.sample_collected({ bookingId: 701, technicianId: 4301, checklist: true });
  await flush();
  expect(statusWrites()).toBe(1);
  expect(ackOf(t)).toEqual({ bookingId: 701, success: true });
});

test('older app (no checklist flag) goes through as before', async () => {
  openItems = [{ booking_item_id: 903, booking_id: 702, name: 'CBC' }];
  const t = connect();
  await t.handlers.sample_collected({ bookingId: 702, technicianId: 4301 });
  await flush();
  expect(statusWrites()).toBe(1);
});

test('before the pending_reason migration nothing is blocked', async () => {
  noReasonColumn = true;
  const t = connect();
  await t.handlers.sample_collected({ bookingId: 703, technicianId: 4301, checklist: true });
  await flush();
  expect(statusWrites()).toBe(1);
  expect(ackOf(t)).toEqual({ bookingId: 703, success: true });
});

test('a failed status write is reported to a waiting app', async () => {
  db.execute.mockImplementation(async (sql) => {
    if (/AND \(bi\.pending_reason IS NULL/.test(sql)) return [[]];
    if (/UPDATE ip_technician_collection\s+SET collection_status = 'sample_collected'/.test(sql)) throw new Error('db down');
    return [{ affectedRows: 1 }];
  });
  const t = connect();
  await t.handlers.sample_collected({ bookingId: 704, technicianId: 4301, checklist: true });
  await flush();
  expect(ackOf(t)).toEqual(expect.objectContaining({ success: false }));
});

test('refused while a test/package prescription is not verified', async () => {
  unverifiedDocs = [{ doc_id: 47, booking_id: 705, patient_id: 344, patient_name: 'Ravi' }];
  const t = connect();
  await t.handlers.sample_collected({ bookingId: 705, technicianId: 4301, checklist: true });
  await flush();
  expect(statusWrites()).toBe(0);
  expect(ackOf(t)).toEqual(expect.objectContaining({
    success: false, code: 'PRESCRIPTION_UNVERIFIED',
    docs: [{ docId: 47, bookingId: 705, patientId: 344, patientName: 'Ravi' }],
  }));
  expect(ackOf(t).message).toContain('Ravi');
});

test('older app is not checked for prescriptions', async () => {
  unverifiedDocs = [{ doc_id: 48, booking_id: 706, patient_id: 345, patient_name: 'Meena' }];
  const t = connect();
  await t.handlers.sample_collected({ bookingId: 706, technicianId: 4301 });
  await flush();
  expect(statusWrites()).toBe(1);
});

test('a removed test (soft-deleted) is not counted as unchecked', async () => {
  const t = connect();
  await t.handlers.sample_collected({ bookingId: 707, technicianId: 4301, checklist: true });
  await flush();
  const [sql] = db.execute.mock.calls.find(([s]) => /AND \(bi\.pending_reason IS NULL/.test(s));
  expect(sql).toMatch(/AND bi\.removed_at IS NULL/);
});
