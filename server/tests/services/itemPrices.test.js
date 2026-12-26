// Tests services/itemPrices.js — the two catalog prices are both valid, and
// anything else the app sends is refused.
const { checkItemPrices } = require('../../services/itemPrices');

const conn = (rows) => ({ query: jest.fn().mockResolvedValue([rows]) });
const product = { product_id: 7, product_price: '1000.00', discount_percent: '10.00' };

beforeAll(() => { jest.spyOn(console, 'warn').mockImplementation(() => {}); });

test('the full price is valid', async () => {
  expect(await checkItemPrices(conn([product]), [{ packageId: 7, finalPrice: 1000 }])).toEqual({ ok: true });
});

test('the discounted price is valid', async () => {
  expect((await checkItemPrices(conn([product]), [{ packageId: 7, finalPrice: 900 }])).ok).toBe(true);
});

test('a product with no discount is valid at its price', async () => {
  const rows = [{ product_id: 7, product_price: '499.50', discount_percent: null }];
  expect((await checkItemPrices(conn(rows), [{ packageId: '7', finalPrice: 499.5 }])).ok).toBe(true);
});

test.each([[1], [0], [899], [-900], ['abc']])('a price of %p is refused', async (finalPrice) => {
  const r = await checkItemPrices(conn([product]), [{ packageId: 7, finalPrice }]);
  expect(r.ok).toBe(false);
  expect(r.message).toMatch(/price has changed/);
});

test('an item with no product is refused, not stored as free', async () => {
  const r = await checkItemPrices(conn([]), [{ packageId: 7, finalPrice: 1 }]);
  expect(r.ok).toBe(false);
  expect(r.message).toMatch(/no longer available/);
});

test('an item with no product id at all is refused', async () => {
  const r = await checkItemPrices(conn([]), [{ packageId: 0, finalPrice: 1 }]);
  expect(r.ok).toBe(false);
});

test('an empty list runs no query', async () => {
  const c = conn([]);
  expect(await checkItemPrices(c, [])).toEqual({ ok: true });
  expect(c.query).not.toHaveBeenCalled();
});

// ── Switched-off / deleted products ────────────────────────────────────────
test('a switched-off product is refused as no longer available', async () => {
  const r = await checkItemPrices(conn([{ ...product, product_active: 0, deleted_at: null }]),
    [{ packageId: 7, finalPrice: 1000 }]);
  expect(r).toEqual({ ok: false, message: expect.stringMatching(/no longer available/) });
});

test('a deleted product is refused as no longer available', async () => {
  const r = await checkItemPrices(conn([{ ...product, product_active: 1, deleted_at: '2026-12-20 10:00:00' }]),
    [{ packageId: 7, finalPrice: 1000 }]);
  expect(r.ok).toBe(false);
  expect(r.message).toMatch(/no longer available/);
});

test('an active product is valid', async () => {
  const r = await checkItemPrices(conn([{ ...product, product_active: 1, deleted_at: null }]),
    [{ packageId: 7, finalPrice: 900 }]);
  expect(r).toEqual({ ok: true });
});

// ── Editing a booking: tests already on it ─────────────────────────────────
test('a test already on the booking keeps its booked price after a catalog change', async () => {
  const c = conn([product]); // catalog is now 1000 / 900
  const r = await checkItemPrices(c, [{ packageId: 7, finalPrice: 750 }],
    { kept: [{ product_id: 7, final_price: '750.00' }] });
  expect(r).toEqual({ ok: true });
  expect(c.query).not.toHaveBeenCalled();
});

test('a test already on the booking stays even if the product was switched off', async () => {
  const c = conn([{ ...product, product_active: 0 }]);
  const r = await checkItemPrices(c, [{ packageId: 7, finalPrice: 750 }],
    { kept: [{ product_id: 7, final_price: 750 }] });
  expect(r.ok).toBe(true);
});

test('a kept test sent at a different price is checked against the catalog', async () => {
  const r = await checkItemPrices(conn([product]), [{ packageId: 7, finalPrice: 1 }],
    { kept: [{ product_id: 7, final_price: 750 }] });
  expect(r.ok).toBe(false);
  expect(r.message).toMatch(/price has changed/);
});

test('one kept row covers one item: a second copy is checked', async () => {
  const r = await checkItemPrices(conn([{ ...product, product_active: 0 }]),
    [{ packageId: 7, finalPrice: 750 }, { packageId: 7, finalPrice: 750 }],
    { kept: [{ product_id: 7, final_price: 750 }] });
  expect(r.ok).toBe(false);
});

test('a new switched-off test is refused while the kept ones pass', async () => {
  const c = conn([{ product_id: 8, product_price: 300, discount_percent: 0, product_active: 0 }]);
  const r = await checkItemPrices(c,
    [{ packageId: 7, finalPrice: 750 }, { packageId: 8, finalPrice: 300 }],
    { kept: [{ product_id: 7, final_price: 750 }] });
  expect(r.message).toMatch(/no longer available/);
  expect(c.query.mock.calls[0][1]).toEqual([[8]]);
});
