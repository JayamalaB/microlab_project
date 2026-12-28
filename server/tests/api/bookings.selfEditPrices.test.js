// Customer edit (POST /api/bookings/:bookingId/self-edit) checks prices and
// availability before anything is saved or paid: tests already on the booking
// are passed as `kept`, a refusal is a 409 with the customer's message, and
// nothing is deleted, inserted or charged.
jest.mock('../../config/db');
jest.mock('../../services/clientSync');
jest.mock('../../services/itemPrices', () => ({ checkItemPrices: jest.fn() }));
jest.mock('../../services/razorpayVerify', () => ({ verifyRazorpayPayment: jest.fn() }));
const db = require('../../config/db');
const { checkItemPrices } = require('../../services/itemPrices');
const { verifyRazorpayPayment } = require('../../services/razorpayVerify');
const request = require('supertest');
const { buildTestApp } = require('../helpers/testApp');
const { customerToken, primeAuthCheck } = require('../helpers/jwt');
const { createMockConnection } = require('../helpers/mockConnection');

const app   = buildTestApp('/api/bookings', require('../../routes/bookings'));
const token = customerToken({ clientId: 2001 });
const KEPT  = [{ product_id: 7, final_price: '750.00' }];

let conn;
beforeEach(() => {
  db.execute.mockReset().mockResolvedValue([[], {}]);
  checkItemPrices.mockReset();
  verifyRazorpayPayment.mockReset().mockResolvedValue({ ok: true, amount: 300 });
  conn = createMockConnection();
  conn.execute.mockImplementation(async (sql) => {
    if (/FROM ip_bookings b/.test(sql)) {
      return [[{ booking_id: 900, patient_id: 501, status: 'confirmed', total_amount: 750,
                 amount_paid: 0, payment_status: 'pending', amount_due: 750, collection_status: 'assigned' }]];
    }
    if (/SELECT booking_item_id, product_id, final_price FROM ip_booking_items WHERE booking_id = \? AND removed_at IS NULL/.test(sql)) return [KEPT];
    if (/SUM\(final_price\)/.test(sql)) return [[{ items_total: 750 }]];
    return /^\s*SELECT/.test(sql) ? [[]] : [{}];
  });
  db.getConnection.mockReset().mockResolvedValue(conn);
});

const writes = () => conn.execute.mock.calls.filter(([s]) => /^\s*(INSERT|DELETE|UPDATE)/.test(s)).length;

test('a changed price is refused with 409 and nothing is saved', async () => {
  primeAuthCheck(db, token);
  checkItemPrices.mockResolvedValue({ ok: false, message: 'A test price has changed. Please go back, refresh your cart and try again.' });
  const res = await request(app).post('/api/bookings/900/self-edit')
    .set('Authorization', `Bearer ${token}`)
    .send({ items: [{ packageId: 7, finalPrice: 750 }, { packageId: 8, finalPrice: 1 }] });
  expect(res.status).toBe(409);
  expect(res.body).toEqual({ success: false, message: expect.stringMatching(/price has changed/) });
  expect(writes()).toBe(0);
  expect(conn.rollback).toHaveBeenCalled();
  expect(verifyRazorpayPayment).not.toHaveBeenCalled();
});

test('the tests already on the booking are passed as kept', async () => {
  primeAuthCheck(db, token);
  checkItemPrices.mockResolvedValue({ ok: true });
  const items = [{ packageId: 7, finalPrice: 750 }];
  await request(app).post('/api/bookings/900/self-edit')
    .set('Authorization', `Bearer ${token}`).send({ items });
  expect(checkItemPrices).toHaveBeenCalledWith(conn, items, { kept: KEPT });
});

test('a switched-off package is refused before a top-up payment is recorded', async () => {
  primeAuthCheck(db, token);
  checkItemPrices.mockResolvedValue({ ok: false, message: 'A selected test is no longer available. Please update your cart and try again.' });
  const res = await request(app).post('/api/bookings/900/self-edit')
    .set('Authorization', `Bearer ${token}`)
    .send({ items: [{ packageId: 9, finalPrice: 300 }], razorpayPaymentId: 'pay_x' });
  expect(res.status).toBe(409);
  expect(res.body.message).toMatch(/no longer available/);
  expect(verifyRazorpayPayment).not.toHaveBeenCalled();
  expect(writes()).toBe(0);
});
