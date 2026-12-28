// Test prescriptions (ip_prescription_requests) on a technician's visit:
//   GET   /api/prescription-requests/booking/:bookingId
//   PATCH /api/prescription-requests/booking/:bookingId/:requestId/review
// Booking access has its own tests (accessControl); here it is let through.
jest.mock('../../middleware/access', () => ({
  ...jest.requireActual('../../middleware/access'),
  requireBookingAccess: (_req, _res, next) => next(),
}));
jest.mock('../../config/db');
const db      = require('../../config/db');
const request = require('supertest');
const { buildTestApp } = require('../helpers/testApp');
const { customerToken, technicianToken, primeAuthCheck } = require('../helpers/jwt');

const app = buildTestApp('/api/prescription-requests', require('../../routes/prescriptionRequests'));
const techToken = technicianToken({ id: 17 });
const custToken = customerToken({ id: 501, userId: 42, clientId: 10 });

// Visit: booking 900 (patient 501) + family booking 901 (patient 502).
const VISIT = [{ booking_id: 900, patient_id: 501 }, { booking_id: 901, patient_id: 502 }];

beforeEach(() => {
  db.execute.mockReset().mockResolvedValue([[], {}]);
  db.query.mockReset().mockResolvedValue([[], {}]);
});

describe('GET /booking/:bookingId', () => {
  test('a customer token is refused', async () => {
    primeAuthCheck(db, custToken);
    const res = await request(app).get('/api/prescription-requests/booking/900')
      .set('Authorization', `Bearer ${custToken}`);
    expect(res.status).toBe(403);
  });

  test("lists the visit patients' open and linked test prescriptions", async () => {
    primeAuthCheck(db, techToken);
    db.execute
      .mockResolvedValueOnce([VISIT])
      .mockResolvedValueOnce([[{
        request_id: 55, patient_id: 502, patient_name: 'Meena', status: 'pending',
        file_paths: '["https://cdn.example.com/a.jpg"]', notes: 'Fever',
      }]]);
    const res = await request(app).get('/api/prescription-requests/booking/900')
      .set('Authorization', `Bearer ${techToken}`);
    expect(res.status).toBe(200);
    expect(res.body.requests).toEqual([expect.objectContaining({
      request_id: 55, patient_name: 'Meena', file_paths: ['https://cdn.example.com/a.jpg'],
      status: 'pending', lab_status: 'pending',
    })]);
    const [sql, params] = db.execute.mock.calls.at(-1);
    expect(sql).toMatch(/r\.status IN \('pending', 'called', 'booking_pending'\) AND r\.reviewed_at IS NULL/);
    expect(sql).toMatch(/OR r\.converted_booking_id IN/);
    expect(params).toEqual([501, 502, 900, 901]);
  });

  test('admin "called" is still to review; a reviewed or converted one shows as reviewed', async () => {
    primeAuthCheck(db, techToken);
    db.execute
      .mockResolvedValueOnce([VISIT])
      .mockResolvedValueOnce([[
        { request_id: 60, patient_id: 501, status: 'called', reviewed_at: null, file_paths: '[]' },
        { request_id: 61, patient_id: 501, status: 'pending', reviewed_at: '2026-12-28 10:00:00', converted_booking_id: 900, file_paths: '[]' },
        { request_id: 62, patient_id: 502, status: 'converted', reviewed_at: null, converted_booking_id: 901, file_paths: '[]' },
      ]]);
    const res = await request(app).get('/api/prescription-requests/booking/900')
      .set('Authorization', `Bearer ${techToken}`);
    expect(res.body.requests.map((r) => [r.request_id, r.status, r.lab_status])).toEqual([
      [60, 'pending', 'called'],
      [61, 'reviewed', 'pending'],
      [62, 'reviewed', 'converted'],
    ]);
  });

  test('no table yet: an empty list, not an error', async () => {
    primeAuthCheck(db, techToken);
    const missing = Object.assign(new Error('no table'), { code: 'ER_NO_SUCH_TABLE', errno: 1146 });
    db.execute.mockResolvedValueOnce([VISIT]).mockRejectedValueOnce(missing);
    const res = await request(app).get('/api/prescription-requests/booking/900')
      .set('Authorization', `Bearer ${techToken}`);
    expect(res.status).toBe(200);
    expect(res.body.requests).toEqual([]);
  });
});

describe('PATCH /booking/:bookingId/:requestId/review', () => {
  test("records the review and links it to that patient's booking, without changing status", async () => {
    primeAuthCheck(db, techToken);
    db.execute
      .mockResolvedValueOnce([VISIT])
      .mockResolvedValueOnce([[{ request_id: 55, patient_id: 502, status: 'pending', converted_booking_id: null, reviewed_at: null }]])
      .mockResolvedValueOnce([{ affectedRows: 1 }]);
    const res = await request(app).patch('/api/prescription-requests/booking/900/55/review')
      .set('Authorization', `Bearer ${techToken}`).send({ notes: '  CBC, TSH advised ' });
    expect(res.status).toBe(200);
    expect(res.body).toEqual({ success: true, requestId: 55, status: 'reviewed', bookingId: 901 });
    const [sql, params] = db.execute.mock.calls.at(-1);
    // The live status enum has no 'reviewed' value — status must not be written.
    expect(sql).not.toMatch(/status\s*=/);
    expect(sql).toMatch(/reviewed_by = \?, reviewed_at = NOW\(\)/);
    expect(params[0]).toEqual(expect.any(Number)); // the technician's user id
    expect(params.slice(1)).toEqual([901, 'CBC, TSH advised', 55]);
  });

  test('a request the admin team marked "booking_pending" can still be reviewed', async () => {
    primeAuthCheck(db, techToken);
    db.execute
      .mockResolvedValueOnce([VISIT])
      .mockResolvedValueOnce([[{ request_id: 58, patient_id: 501, status: 'booking_pending', converted_booking_id: null, reviewed_at: null }]])
      .mockResolvedValueOnce([{ affectedRows: 1 }]);
    const res = await request(app).patch('/api/prescription-requests/booking/900/58/review')
      .set('Authorization', `Bearer ${techToken}`);
    expect(res.status).toBe(200);
    expect(res.body.bookingId).toBe(900);
  });

  test('reviewing again on the same visit succeeds without a second update', async () => {
    primeAuthCheck(db, techToken);
    db.execute
      .mockResolvedValueOnce([VISIT])
      .mockResolvedValueOnce([[{ request_id: 59, patient_id: 501, status: 'pending', converted_booking_id: 900, reviewed_at: '2026-12-28 10:00:00' }]]);
    const res = await request(app).patch('/api/prescription-requests/booking/900/59/review')
      .set('Authorization', `Bearer ${techToken}`);
    expect(res.status).toBe(200);
    expect(res.body).toEqual({ success: true, requestId: 59, status: 'reviewed', bookingId: 900 });
    expect(db.execute.mock.calls.some(([s]) => /UPDATE ip_prescription_requests/.test(s))).toBe(false);
  });

  test("another patient's prescription is not found (404)", async () => {
    primeAuthCheck(db, techToken);
    db.execute
      .mockResolvedValueOnce([VISIT])
      .mockResolvedValueOnce([[{ request_id: 56, patient_id: 999, status: 'pending', converted_booking_id: null }]]);
    const res = await request(app).patch('/api/prescription-requests/booking/900/56/review')
      .set('Authorization', `Bearer ${techToken}`);
    expect(res.status).toBe(404);
    expect(db.execute.mock.calls.some(([s]) => /UPDATE ip_prescription_requests/.test(s))).toBe(false);
  });

  test('already reviewed for a different booking is left alone (404)', async () => {
    primeAuthCheck(db, techToken);
    db.execute
      .mockResolvedValueOnce([VISIT])
      .mockResolvedValueOnce([[{ request_id: 57, patient_id: 501, status: 'pending', converted_booking_id: 333, reviewed_at: '2026-12-20 09:00:00' }]]);
    const res = await request(app).patch('/api/prescription-requests/booking/900/57/review')
      .set('Authorization', `Bearer ${techToken}`);
    expect(res.status).toBe(404);
  });
});
