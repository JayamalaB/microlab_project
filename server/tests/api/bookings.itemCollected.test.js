// Technician ticks a test on Manage Booking —
// PATCH /api/bookings/:bookingId/items/:bookingItemId/collected
// (bookingController.setItemCollected). A tick is stored as item_status
// 'collected' with collected_at = NOW(); an untick as 'pending' / NULL.
// Older app builds still send 'completed' — stored as 'collected' as well.
jest.mock('../../config/db');
jest.mock('../../services/clientSync', () => ({
  syncBookingToClient: jest.fn().mockResolvedValue(undefined),
  syncVisitCompletionToClient: jest.fn(),
}));
jest.mock('../../socket/bookingSocket', () => ({
  triggerScheduledDispatch: jest.fn(), freeTechnician: jest.fn(), unassignAndRedispatch: jest.fn(),
  stopDispatch: jest.fn(), endSearch: jest.fn(() => false), redispatchBooking: jest.fn(), forceTechnicianOffline: jest.fn(),
}));
jest.mock('../../utils/sms');
jest.mock('../../utils/dbLogger');

const db = require('../../config/db');
const bookingController = require('../../controllers/bookingController');

const mockRes = () => ({ json: jest.fn(), status: jest.fn().mockReturnThis() });
const req = (status) => ({ params: { bookingId: '411', bookingItemId: '900' }, body: { status } });

beforeEach(() => {
  jest.clearAllMocks();
  db.execute = jest.fn().mockResolvedValue([{ affectedRows: 1 }]);
});

test.each([
  ['collected', 'collected', 'NOW()'],
  ['completed', 'collected', 'NOW()'],   // older app build
  ['pending',   'pending',   'NULL'],
])('status %s → item_status %s, collected_at %s', async (sent, stored, at) => {
  const res = mockRes();
  await bookingController.setItemCollected(req(sent), res);
  const [sql, params] = db.execute.mock.calls[0];
  expect(sql).toContain(`collected_at = ${at}`);
  expect(params).toEqual([stored, null, '900', '411']);
  expect(res.json).toHaveBeenCalledWith({ success: true, bookingItemId: 900, status: stored, reason: null });
});

test('anything else is refused (400) and nothing is written', async () => {
  const res = mockRes();
  await bookingController.setItemCollected(req('done'), res);
  expect(res.status).toHaveBeenCalledWith(400);
  expect(db.execute).not.toHaveBeenCalled();
});

test('no such item on this booking → 404', async () => {
  db.execute = jest.fn().mockResolvedValue([{ affectedRows: 0 }]);
  const res = mockRes();
  await bookingController.setItemCollected(req('collected'), res);
  expect(res.status).toHaveBeenCalledWith(404);
});

describe('reason for a test left pending', () => {
  test('pending with a reason saves it in pending_reason', async () => {
    const res = mockRes();
    await bookingController.setItemCollected(
      { params: { bookingId: '411', bookingItemId: '900' }, body: { status: 'pending', reason: '  Patient refused ' } }, res);
    const [sql, params] = db.execute.mock.calls[0];
    expect(sql).toContain('pending_reason = ?');
    expect(params).toEqual(['pending', 'Patient refused', '900', '411']);
    expect(res.json).toHaveBeenCalledWith(expect.objectContaining({ status: 'pending', reason: 'Patient refused' }));
  });

  test('ticking clears the reason', async () => {
    const res = mockRes();
    await bookingController.setItemCollected(
      { params: { bookingId: '411', bookingItemId: '900' }, body: { status: 'collected', reason: 'ignored' } }, res);
    expect(db.execute.mock.calls[0][1]).toEqual(['collected', null, '900', '411']);
  });

  test('before the migration: saved without the reason column', async () => {
    const missing = Object.assign(new Error("Unknown column 'pending_reason'"), { code: 'ER_BAD_FIELD_ERROR', errno: 1054 });
    db.execute = jest.fn().mockRejectedValueOnce(missing).mockResolvedValueOnce([{ affectedRows: 1 }]);
    const res = mockRes();
    await bookingController.setItemCollected(
      { params: { bookingId: '411', bookingItemId: '900' }, body: { status: 'pending', reason: 'Patient refused' } }, res);
    expect(db.execute.mock.calls[1][0]).not.toContain('pending_reason');
    expect(db.execute.mock.calls[1][1]).toEqual(['pending', '900', '411']);
    expect(res.json).toHaveBeenCalledWith(expect.objectContaining({ success: true }));
  });
});
