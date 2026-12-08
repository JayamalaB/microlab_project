// GET /api/sliders?placement=… and GET /api/sliders/image/:id (routes/sliders.js)
// — login / home slides from ip_app_sliders (admin panel). Public endpoints.
jest.mock('../../config/db');
const request = require('supertest');
const db      = require('../../config/db');
const { buildTestApp } = require('../helpers/testApp');
const sliders = require('../../routes/sliders');

const app = buildTestApp('/api/sliders', sliders);

const ROW = {
  slider_id: 1, title: 'Book from home', subtitle: null,
  image_path: 'uploads/app_sliders/img_1080x1350_x.jpg', width: 1080, height: 1350,
  fit_mode: 'crop', crop_position: 'center', link_type: 'none', link_url: null, product_id: null,
};

beforeAll(() => { jest.spyOn(console, 'error').mockImplementation(() => {}); });
beforeEach(() => { db.execute.mockReset(); });
afterEach(() => { delete global.fetch; });

describe('GET /api/sliders', () => {
  test('placement is required and must be login or home', async () => {
    expect((await request(app).get('/api/sliders')).status).toBe(400);
    expect((await request(app).get('/api/sliders?placement=banner')).status).toBe(400);
    expect(db.execute).not.toHaveBeenCalled();
  });

  test('live slides of that placement, in order; image_url is a path on our server', async () => {
    db.execute.mockResolvedValueOnce([[ROW, { ...ROW, slider_id: 2, title: 'Fast results' }]]);
    const res = await request(app).get('/api/sliders?placement=login');
    expect(res.status).toBe(200);
    expect(res.body.data.map((s) => s.slider_id)).toEqual([1, 2]);
    expect(res.body.data[0]).toMatchObject({ title: 'Book from home', image_url: '/api/sliders/image/1',
      fit_mode: 'crop', crop_position: 'center', link_type: 'none' });
    expect(res.body.data[0].image_path).toBeUndefined();   // admin-host path isn't exposed

    const [sql, params] = db.execute.mock.calls[0];
    expect(sql).toMatch(/is_active = 1/);
    expect(sql).toMatch(/start_date IS NULL OR start_date <= \?/);
    expect(sql).toMatch(/end_date\s+IS NULL OR end_date\s+>= \?/);
    expect(sql).toMatch(/ORDER BY sort_order ASC, slider_id ASC/);
    expect(params[0]).toBe('login');
    expect(params[1]).toMatch(/^\d{4}-\d{2}-\d{2}$/);       // today (IST)
  });

  test('a row without an image is left out', async () => {
    db.execute.mockResolvedValueOnce([[{ ...ROW, image_path: '' }]]);
    const res = await request(app).get('/api/sliders?placement=home');
    expect(res.body.data).toEqual([]);
  });

  test('database error → 500, app keeps its built-in slides', async () => {
    db.execute.mockRejectedValueOnce(new Error('db down'));
    expect((await request(app).get('/api/sliders?placement=login')).status).toBe(500);
  });
});

describe('GET /api/sliders/image/:id', () => {
  test('passes the image through from the admin host, cached, with CORS', async () => {
    db.execute.mockResolvedValueOnce([[{ image_path: 'uploads/app_sliders/img_1080x1350_x.jpg' }]]);
    global.fetch = jest.fn(async () => ({
      ok: true, status: 200,
      headers: { get: () => 'image/jpeg' },
      arrayBuffer: async () => new Uint8Array([0xff, 0xd8, 0xff]).buffer,
    }));
    const res = await request(app).get('/api/sliders/image/1');
    expect(res.status).toBe(200);
    expect(global.fetch).toHaveBeenCalledWith(
      'https://adminmicro.neuralarc.com/microlab/uploads/app_sliders/img_1080x1350_x.jpg');
    expect(res.headers['content-type']).toMatch(/image\/jpeg/);
    expect(res.headers['cache-control']).toBe('public, max-age=3600');
    expect(res.headers['access-control-allow-origin']).toBe('*');
  });

  test('not live / unknown → 404; bad id → 400; upstream missing → 502', async () => {
    expect((await request(app).get('/api/sliders/image/abc')).status).toBe(400);

    db.execute.mockResolvedValueOnce([[]]);
    expect((await request(app).get('/api/sliders/image/9')).status).toBe(404);

    db.execute.mockResolvedValueOnce([[{ image_path: 'uploads/app_sliders/gone.jpg' }]]);
    global.fetch = jest.fn(async () => ({ ok: false, status: 404 }));
    expect((await request(app).get('/api/sliders/image/1')).status).toBe(502);
  });

  test('image path → admin URL; absolute URLs kept', () => {
    expect(sliders._resolveImageUrl('/uploads/a.jpg')).toBe('https://adminmicro.neuralarc.com/microlab/uploads/a.jpg');
    expect(sliders._resolveImageUrl('https://cdn.example.com/a.jpg')).toBe('https://cdn.example.com/a.jpg');
  });
});
