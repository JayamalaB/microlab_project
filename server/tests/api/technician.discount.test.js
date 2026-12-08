// Tests the technician's on-site discount — server/controllers/technicianController.js:
// getDiscount, applyDiscount, removeDiscount.
//
// One ₹ amount + a required reason for the whole visit, from Arrived up to
// Sample Collected, never more than what is due. It comes off total_amount;
// a family visit's discount is split in proportion to what each member owes,
// the rounding remainder on the last one. Applying again replaces it.
jest.mock('../../config/db');
const db      = require('../../config/db');
const request = require('supertest');
const { buildTestApp } = require('../helpers/testApp');
const { technicianToken, primeAuthCheck } = require('../helpers/jwt');

const technicianRoutes = require('../../routes/technicians');
const app   = buildTestApp('/api/technicians', technicianRoutes);
const token = technicianToken({ id: 17 });
const auth  = (r) => r.set('Authorization', `Bearer ${token}`);
const url   = '/api/technicians/bookings/900/discount';

const booking = (over = {}) => ({
  booking_id: 900, status: 'assigned', total_amount: '1000.00', amount_paid: '0.00',
  payment_status: 'unpaid', additional_charge_amount: '0.00', visit_group_id: null,
  package_charges: '0.00', collection_status: 'arrived', ...over,
});
// A row of the visit as _visitDiscountRows reads it.
const member = (id, total, over = {}) => ({
  booking_id: id, total_amount: String(total), amount_paid: '0.00', payment_status: 'unpaid',
  reference_no: null, technician_discount_amount: '0.00', technician_discount_reason: null, ...over,
});

function wireConn(answers) {
  const conn = {
    beginTransaction: jest.fn().mockResolvedValue(),
    commit:   jest.fn().mockResolvedValue(),
    rollback: jest.fn().mockResolvedValue(),
    release:  jest.fn(),
    execute:  jest.fn(async (sql) => {
      for (const [re, value] of answers) if (re.test(sql)) return value;
      return [{ affectedRows: 1 }];
    }),
  };
  db.getConnection.mockResolvedValue(conn);
  return conn;
}
const BOOKING = /FROM ip_bookings b/;
const VISIT   = /SELECT booking_id, total_amount/;
const updates = (conn) => conn.execute.mock.calls.filter(c => /^\s*UPDATE ip_bookings/.test(c[0]));

beforeEach(() => {
  db.execute.mockReset().mockResolvedValue([[], {}]);
  db.query.mockReset().mockResolvedValue([[], {}]);
  db.getConnection.mockReset();
});

describe('POST /api/technicians/bookings/:bookingId/discount', () => {
  const post = (body) => auth(request(app).post(url)).send(body);

  test('takes the discount off the total and the amount due', async () => {
    primeAuthCheck(db, token);
    const conn = wireConn([[BOOKING, [[booking()]]], [VISIT, [[member(900, '1000.00')]]]]);

    const res = await post({ amount: 150, reason: '  Senior citizen  ' });
    expect(res.status).toBe(200);
    expect(res.body).toMatchObject({ success: true, discountAmount: 150, amountDue: 850, reason: 'Senior citizen', maxDiscount: 1000 });
    const [u] = updates(conn);
    expect(u[0]).toMatch(/technician_discount_at = NOW\(\)/);
    // total, discount, reason, by, due, status, id
    expect(u[1]).toEqual([850, 150, 'Senior citizen', 17, 850, 'unpaid', 900]);
    expect(conn.commit).toHaveBeenCalled();
    expect(conn.release).toHaveBeenCalled();
  });

  test('applying again replaces the earlier discount (not on top of it)', async () => {
    primeAuthCheck(db, token);
    // ₹100 already given: total 900 → the bill before it was 1000.
    const conn = wireConn([[BOOKING, [[booking({ total_amount: '900.00' })]]],
      [VISIT, [[member(900, '900.00', { technician_discount_amount: '100.00', technician_discount_reason: 'Old' })]]]]);
    const res = await post({ amount: 200, reason: 'New reason' });
    expect(res.body).toMatchObject({ discountAmount: 200, amountDue: 800 });
    expect(updates(conn)[0][1]).toEqual([800, 200, 'New reason', 17, 800, 'unpaid', 900]);
  });

  test('a family visit is split equally, even when the amounts differ', async () => {
    primeAuthCheck(db, token);
    const conn = wireConn([
      [BOOKING, [[booking({ visit_group_id: 'VG-1' })]]],
      [VISIT, [[member(900, '600.00'), member(901, '500.00'), member(902, '500.00')]]],
    ]);
    const res = await post({ amount: 150, reason: 'Family' });
    expect(res.status).toBe(200);
    expect(res.body.bookings).toEqual([
      { bookingId: 900, discount: 50, totalAmount: 550 },
      { bookingId: 901, discount: 50, totalAmount: 450 },
      { bookingId: 902, discount: 50, totalAmount: 450 },
    ]);
    expect(res.body).toMatchObject({ discountAmount: 150, amountDue: 1450 });
    expect(updates(conn)).toHaveLength(3);
  });

  test('a member who owes less than an equal share gets their due; the rest is shared', async () => {
    primeAuthCheck(db, token);
    wireConn([
      [BOOKING, [[booking({ visit_group_id: 'VG-1' })]]],
      [VISIT, [[member(900, '600.00'), member(901, '500.00', { amount_paid: '480.00', payment_status: 'partial' }),
                member(902, '500.00')]]],
    ]);
    // B owes ₹20 → gets ₹20; the other ₹130 is ₹65 each for A and C.
    const res = await post({ amount: 150, reason: 'x' });
    expect(res.body.bookings.map(b => b.discount)).toEqual([65, 20, 65]);
    expect(res.body.discountAmount).toBe(150);
  });

  test('the whole due can be given — every member ends at zero', async () => {
    primeAuthCheck(db, token);
    wireConn([
      [BOOKING, [[booking({ visit_group_id: 'VG-1' })]]],
      [VISIT, [[member(900, '600.00'), member(901, '20.00')]]],
    ]);
    const res = await post({ amount: 620, reason: 'x' });
    expect(res.body.bookings.map(b => b.discount)).toEqual([600, 20]);
    expect(res.body.amountDue).toBe(0);
  });

  test('shares round to paise and still add up to the discount', async () => {
    primeAuthCheck(db, token);
    wireConn([
      [BOOKING, [[booking({ visit_group_id: 'VG-1' })]]],
      [VISIT, [[member(900, '100.00'), member(901, '100.00'), member(902, '100.00')]]],
    ]);
    const res = await post({ amount: 100, reason: 'Split' });
    expect(res.body.bookings.map(b => b.discount)).toEqual([33.33, 33.33, 33.34]);
    expect(res.body.discountAmount).toBe(100);
  });

  test('a fully paid member gets no share — the others share it equally', async () => {
    primeAuthCheck(db, token);
    const conn = wireConn([
      [BOOKING, [[booking({ visit_group_id: 'VG-1' })]]],
      [VISIT, [[member(900, '600.00'), member(901, '500.00', { amount_paid: '500.00', payment_status: 'paid' }),
                member(902, '500.00')]]],
    ]);
    const res = await post({ amount: 150, reason: 'Late' });
    expect(res.body.bookings).toEqual([
      { bookingId: 900, discount: 75, totalAmount: 525 },
      { bookingId: 901, discount: 0,  totalAmount: 500 },
      { bookingId: 902, discount: 75, totalAmount: 425 },
    ]);
    expect(updates(conn)[1][1]).toEqual([500, 0, null, null, 0, 'paid', 901]);
  });

  test('after a part payment the status stays partial, or becomes paid when nothing is left', async () => {
    primeAuthCheck(db, token);
    wireConn([[BOOKING, [[booking()]]], [VISIT, [[member(900, '1000.00', { amount_paid: '400.00', payment_status: 'partial' })]]]]);
    expect((await post({ amount: 100, reason: 'x' })).body).toMatchObject({ amountDue: 500 });

    primeAuthCheck(db, token);
    const conn = wireConn([[BOOKING, [[booking()]]], [VISIT, [[member(900, '1000.00', { amount_paid: '400.00', payment_status: 'partial' })]]]]);
    expect((await post({ amount: 600, reason: 'x' })).body).toMatchObject({ amountDue: 0 });
    expect(updates(conn)[0][1].slice(4, 6)).toEqual([0, 'paid']);
  });

  test('more than the amount due is refused', async () => {
    primeAuthCheck(db, token);
    const conn = wireConn([[BOOKING, [[booking()]]], [VISIT, [[member(900, '1000.00', { amount_paid: '700.00' })]]]]);
    const res = await post({ amount: 301, reason: 'Too much' });
    expect(res.status).toBe(400);
    expect(res.body).toMatchObject({ code: 'MORE_THAN_DUE', maxDiscount: 300 });
    expect(updates(conn)).toHaveLength(0);
    expect(conn.rollback).toHaveBeenCalled();
  });

  test('nothing due (fully paid at booking) is refused', async () => {
    primeAuthCheck(db, token);
    const conn = wireConn([[BOOKING, [[booking()]]], [VISIT, [[member(900, '1000.00', { amount_paid: '1000.00', payment_status: 'paid' })]]]]);
    const res = await post({ amount: 10, reason: 'x' });
    expect(res.status).toBe(409);
    expect(res.body.code).toBe('NOTHING_DUE');
    expect(updates(conn)).toHaveLength(0);
  });

  test('amount and reason are required', async () => {
    for (const body of [{ reason: 'x' }, { amount: 0, reason: 'x' }, { amount: -5, reason: 'x' }, { amount: 'abc', reason: 'x' }, { amount: 50 }, { amount: 50, reason: '   ' }]) {
      primeAuthCheck(db, token);
      expect((await post(body)).status).toBe(400);
    }
    expect(db.getConnection).not.toHaveBeenCalled();
  });

  test('not allowed before arrival or from OTP Verified on', async () => {
    for (const s of ['en_route', 'otp_verified', 'handed_to_lab']) {
      primeAuthCheck(db, token);
      const conn = wireConn([[BOOKING, [[booking({ collection_status: s })]]]]);
      const res = await post({ amount: 50, reason: 'x' });
      expect(res.status).toBe(409);
      expect(res.body.code).toBe('OUTSIDE_WINDOW');
      expect(updates(conn)).toHaveLength(0);
    }
  });

  test('a booking not assigned to this technician is refused', async () => {
    primeAuthCheck(db, token);
    wireConn([[BOOKING, [[]]]]);
    expect((await post({ amount: 50, reason: 'x' })).status).toBe(404);
  });

  test('the rows are locked while the totals change', async () => {
    primeAuthCheck(db, token);
    const conn = wireConn([[BOOKING, [[booking()]]], [VISIT, [[member(900, '1000.00')]]]]);
    await post({ amount: 50, reason: 'x' });
    expect(conn.execute.mock.calls.find(c => BOOKING.test(c[0]))[0]).toMatch(/FOR UPDATE$/);
    expect(conn.execute.mock.calls.find(c => VISIT.test(c[0]))[0]).toMatch(/FOR UPDATE/);
  });

  test('a database error rolls back and releases the connection', async () => {
    primeAuthCheck(db, token);
    const conn = wireConn([[BOOKING, [[booking()]]], [VISIT, [[member(900, '1000.00')]]]]);
    conn.execute.mockImplementationOnce(async () => [[booking()]])
      .mockImplementationOnce(async () => [[member(900, '1000.00')]])
      .mockImplementationOnce(async () => { throw new Error('db down'); });
    jest.spyOn(console, 'error').mockImplementationOnce(() => {});
    expect((await post({ amount: 50, reason: 'x' })).status).toBe(500);
    expect(conn.rollback).toHaveBeenCalled();
    expect(conn.commit).not.toHaveBeenCalled();
    expect(conn.release).toHaveBeenCalled();
  });
});

describe('DELETE /api/technicians/bookings/:bookingId/discount', () => {
  const del = () => auth(request(app).delete(url));

  test('puts the amounts back and clears the reason', async () => {
    primeAuthCheck(db, token);
    const conn = wireConn([[BOOKING, [[booking({ total_amount: '850.00' })]]],
      [VISIT, [[member(900, '850.00', { technician_discount_amount: '150.00', technician_discount_reason: 'Senior' })]]]]);
    const res = await del();
    expect(res.status).toBe(200);
    expect(res.body).toMatchObject({ discountAmount: 0, amountDue: 1000, reason: null });
    const [u] = updates(conn);
    expect(u[0]).toMatch(/technician_discount_at = NULL/);
    expect(u[1]).toEqual([1000, 0, null, null, 1000, 'unpaid', 900]);
  });

  test('no discount on the visit → 404', async () => {
    primeAuthCheck(db, token);
    const conn = wireConn([[BOOKING, [[booking()]]], [VISIT, [[member(900, '1000.00')]]]]);
    const res = await del();
    expect(res.status).toBe(404);
    expect(res.body.code).toBe('NO_DISCOUNT');
    expect(updates(conn)).toHaveLength(0);
  });

  test('not allowed from OTP Verified on', async () => {
    primeAuthCheck(db, token);
    wireConn([[BOOKING, [[booking({ collection_status: 'otp_verified' })]]]]);
    expect((await del()).status).toBe(409);
  });
});

describe('GET /api/technicians/bookings/:bookingId/discount', () => {
  const get = () => auth(request(app).get(url));

  test('shows the card after arrival while something is due', async () => {
    primeAuthCheck(db, token);
    wireConn([[BOOKING, [[booking()]]], [VISIT, [[member(900, '1000.00')]]]]);
    const res = await get();
    expect(res.status).toBe(200);
    expect(res.body).toMatchObject({ discountAmount: 0, reason: null, amountDue: 1000, maxDiscount: 1000, canEdit: true, showCard: true });
  });

  test('returns the current discount and its reason', async () => {
    primeAuthCheck(db, token);
    wireConn([[BOOKING, [[booking({ visit_group_id: 'VG-1' })]]],
      [VISIT, [[member(900, '450.00', { technician_discount_amount: '50.00', technician_discount_reason: 'Family' }),
                member(901, '475.00', { technician_discount_amount: '25.00', technician_discount_reason: 'Family' })]]]]);
    const res = await get();
    expect(res.body).toMatchObject({ discountAmount: 75, reason: 'Family', amountDue: 925, maxDiscount: 1000 });
  });

  test('hidden when the visit was fully paid at booking', async () => {
    primeAuthCheck(db, token);
    wireConn([[BOOKING, [[booking()]]], [VISIT, [[member(900, '1000.00', { amount_paid: '1000.00', payment_status: 'paid' })]]]]);
    expect((await get()).body).toMatchObject({ showCard: false, canEdit: false });
  });

  test('hidden before arrival; read-only after OTP Verified', async () => {
    primeAuthCheck(db, token);
    wireConn([[BOOKING, [[booking({ collection_status: 'en_route' })]]], [VISIT, [[member(900, '1000.00')]]]]);
    expect((await get()).body).toMatchObject({ showCard: false, canEdit: false });

    primeAuthCheck(db, token);
    wireConn([[BOOKING, [[booking({ collection_status: 'otp_verified' })]]],
      [VISIT, [[member(900, '900.00', { technician_discount_amount: '100.00', technician_discount_reason: 'x' })]]]]);
    expect((await get()).body).toMatchObject({ showCard: true, canEdit: false, discountAmount: 100 });
  });
});
