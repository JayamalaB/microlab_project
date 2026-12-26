'use strict';
// Checks the test prices a customer's app sent against ip_products. A price is
// valid when it is the product's price or its discounted price: GET /api/tests
// applies discount_percent only when the offer flag is on, GET /api/packages
// always applies it, so the app can legitimately hold either one.
//
// A product that is switched off (product_active = 0) or deleted is no longer
// available, even if the app still has it cached.
//
// `items` are the app's [{ packageId, finalPrice }]. When a booking is being
// edited, `kept` is what is already on it ([{ product_id, final_price }] from
// ip_booking_items): an item matching one of those — same product, same
// price — stays as it was booked, even if the catalog price has changed or the
// product was switched off since. Each kept row covers one item.
//
// Returns { ok: true } or { ok: false, message } — the message is written for
// the customer.

const PRICE_CHANGED = 'A test price has changed. Please go back, refresh your cart and try again.';
const UNAVAILABLE   = 'A selected test is no longer available. Please update your cart and try again.';

const sameMoney = (a, b) => Math.abs(a - b) < 0.01;

// Missing columns (older test rows) count as available; only an explicit
// switch-off or a deletion makes a product unavailable.
const isAvailable = (p) =>
  (p.product_active === undefined || p.product_active === null || Number(p.product_active) === 1) &&
  (p.deleted_at === undefined || p.deleted_at === null);

async function checkItemPrices(conn, items, { kept = [] } = {}) {
  // Items already on the booking, unchanged, need no catalog check.
  const pool = kept.map(k => ({ id: Number(k.product_id), price: Number(k.final_price) }));
  const toCheck = items.filter((item) => {
    const i = pool.findIndex(k => k.id === Number(item.packageId) && k.id > 0 &&
                                  sameMoney(k.price, Number(item.finalPrice)));
    if (i === -1) return true;
    pool.splice(i, 1);
    return false;
  });

  const ids = [...new Set(toCheck.map(i => Number(i.packageId)).filter(Boolean))];
  const [rows] = ids.length
    ? await conn.query(
        'SELECT product_id, product_price, discount_percent, product_active, deleted_at FROM ip_products WHERE product_id IN (?)',
        [ids]
      )
    : [[]];
  const products = new Map(rows.map(r => [Number(r.product_id), r]));

  for (const item of toCheck) {
    const product = products.get(Number(item.packageId));
    if (!product || !isAvailable(product)) {
      console.warn(`[itemPrices] REJECTED product_id=${item.packageId} — ${product ? 'inactive or deleted' : 'not found'}`);
      return { ok: false, message: UNAVAILABLE };
    }
    const full       = Number(product.product_price) || 0;
    const discounted = Math.round(full * (1 - (Number(product.discount_percent) || 0) / 100) * 100) / 100;
    const sent       = Number(item.finalPrice);
    if (!sameMoney(sent, full) && !sameMoney(sent, discounted)) {
      console.warn(`[itemPrices] REJECTED product_id=${item.packageId} sent=${item.finalPrice} full=${full} discounted=${discounted}`);
      return { ok: false, message: PRICE_CHANGED };
    }
  }
  return { ok: true };
}

module.exports = { checkItemPrices };
