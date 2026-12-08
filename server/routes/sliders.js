// ─────────────────────────────────────────────────────────────────────────────
// App image sliders — ip_app_sliders, managed in the admin panel.
// ─────────────────────────────────────────────────────────────────────────────
//   placement = 'login' → the photo slides above the login form
//   placement = 'home'  → the customer home banner (ready, not used by the app yet)
//
// Public (no login): the login screen shows them before anyone has signed in.
// Only marketing images and their captions — nothing personal.
//
// Images live on the admin panel's host, like the chatbot banners
// (routes/chat.js): image_path "uploads/app_sliders/<file>" →
// https://adminmicro.neuralarc.com/microlab/uploads/app_sliders/<file>.
// They're passed through /api/sliders/image/:id so the web build can load
// them too (the admin host sends no CORS header).
// ─────────────────────────────────────────────────────────────────────────────
const express = require('express');
const router  = express.Router();
const db      = require('../config/db');

const ADMIN_ASSET_BASE_URL = 'https://adminmicro.neuralarc.com/microlab';
const PLACEMENTS = new Set(['login', 'home']);

function resolveImageUrl(imagePath) {
  if (!imagePath) return null;
  if (/^https?:\/\//i.test(imagePath)) return imagePath;
  return `${ADMIN_ASSET_BASE_URL}/${String(imagePath).replace(/^\/+/, '')}`;
}

// Showing now: active, and today inside start_date..end_date when set (IST).
const LIVE_WHERE = `
  is_active = 1
  AND (start_date IS NULL OR start_date <= ?)
  AND (end_date   IS NULL OR end_date   >= ?)`;
const todayIST = () => new Date().toLocaleDateString('en-CA', { timeZone: 'Asia/Kolkata' }); // YYYY-MM-DD

/**
 * GET /api/sliders?placement=login
 * Slides showing now, in order. image_url is a path on this server — the app
 * puts its own server address in front.
 */
router.get('/', async (req, res) => {
  const placement = String(req.query.placement || '').toLowerCase();
  if (!PLACEMENTS.has(placement)) {
    return res.status(400).json({ success: false, message: 'placement must be login or home' });
  }
  try {
    const today = todayIST();
    const [rows] = await db.execute(
      `SELECT slider_id, title, subtitle, image_path, width, height, fit_mode, crop_position,
              link_type, link_url, product_id
       FROM ip_app_sliders
       WHERE placement = ? AND ${LIVE_WHERE}
       ORDER BY sort_order ASC, slider_id ASC`,
      [placement, today, today]
    );
    const data = rows
      .filter((r) => r.image_path)
      .map((r) => ({
        slider_id:     r.slider_id,
        title:         r.title ?? '',
        subtitle:      r.subtitle ?? null,
        image_url:     `/api/sliders/image/${r.slider_id}`,
        width:         r.width,
        height:        r.height,
        fit_mode:      r.fit_mode,
        crop_position: r.crop_position,
        link_type:     r.link_type,
        link_url:      r.link_url ?? null,
        product_id:    r.product_id ?? null,
      }));
    res.set('Cache-Control', 'public, max-age=300');
    res.json({ success: true, data });
  } catch (err) {
    console.error('[sliders] list error:', err.message);
    res.status(500).json({ success: false, message: 'Could not load sliders' });
  }
});

/**
 * GET /api/sliders/image/:id
 * The slide's image, fetched from the admin host and passed through (cached
 * an hour). Only a slide that is showing now can be fetched.
 */
router.get('/image/:id', async (req, res) => {
  const id = parseInt(req.params.id, 10);
  if (!Number.isInteger(id) || id <= 0) return res.status(400).send('Invalid slider id');
  try {
    const today = todayIST();
    const [rows] = await db.execute(
      `SELECT image_path FROM ip_app_sliders WHERE slider_id = ? AND ${LIVE_WHERE} LIMIT 1`,
      [id, today, today]
    );
    if (!rows.length || !rows[0].image_path) return res.status(404).send('Slider not found');

    const upstream = await fetch(resolveImageUrl(rows[0].image_path));
    if (!upstream.ok) {
      console.error(`[sliders] image ${id} upstream HTTP ${upstream.status}`);
      return res.status(502).send(`Image not available (${upstream.status})`);
    }
    const buffer = Buffer.from(await upstream.arrayBuffer());
    res.set('Content-Type', upstream.headers.get('content-type') || 'image/jpeg');
    res.set('Cache-Control', 'public, max-age=3600');
    res.set('Access-Control-Allow-Origin', '*');
    res.send(buffer);
  } catch (err) {
    console.error(`[sliders] image ${id} error:`, err.message);
    res.status(500).send('Error loading image');
  }
});

module.exports = router;
module.exports._resolveImageUrl = resolveImageUrl;   // for tests
