// PUT /api/technicians/profile (name, email, photo in one call) and the two
// older photo endpoints — real route, real multipart upload, mocked db + ASMX.
jest.mock('../../config/db');
jest.mock('../../socket/bookingSocket', () => ({
  forceTechnicianOffline: jest.fn(), unassignAndRedispatch: jest.fn(),
  refreshTechnicianBranches: jest.fn(async () => {}),
}));
jest.mock('../../utils/sms');
jest.mock('../../utils/dbLogger');
jest.mock('../../services/userSessions', () => ({ isCurrentToken: jest.fn(async () => true) }));
jest.mock('../../services/technicianSync', () => ({
  isConfigured: jest.fn(() => true), sendBeforeSave: jest.fn(),
}));

const fs      = require('fs');
const path    = require('path');
const request = require('supertest');
const db      = require('../../config/db');
const technicianSync = require('../../services/technicianSync');
const bookingSocket  = require('../../socket/bookingSocket');
const { buildTestApp } = require('../helpers/testApp');
const { technicianToken, customerToken } = require('../helpers/jwt');

const app     = buildTestApp('/api/technicians', require('../../routes/technicians'));
const TECH_ID = 990017;   // only this test's files match in uploads/
const token   = technicianToken({ id: TECH_ID });
const UPLOADS = path.join(__dirname, '..', '..', 'uploads');
const files   = () => fs.readdirSync(UPLOADS).filter((f) => f.startsWith(`technician_${TECH_ID}_`));
const wipe    = () => files().forEach((f) => fs.unlinkSync(path.join(UPLOADS, f)));
const JPG     = Buffer.from('fake-jpg');
const tick    = () => new Promise((r) => setTimeout(r, 50));   // fs.unlink is fire-and-forget

let current, updateError, branchRows;
const updates = () => db.execute.mock.calls.filter(([sql]) => /UPDATE ip_users u/.test(sql));
const call = (method, url = '/api/technicians/profile', t = token) =>
  request(app)[method](url).set('Authorization', `Bearer ${t}`);

beforeEach(() => {
  jest.spyOn(console, 'error').mockImplementation(() => {});
  wipe();
  updateError = null;
  // ip_branches rows the branch check finds (active, with a code)
  branchRows = [{ branch_id: 3, branch_code: '03' }, { branch_id: 7, branch_code: '25' }];
  current = { user_name: 'Old Name', user_email: 'old@x.com', user_mobile_no: '9888888888',
    technician_id_ref: '262', tech_photo: 'https://registry.test/photo.jpg' };
  db.execute.mockReset().mockImplementation(async (sql) => {
    if (/SELECT u.user_name/.test(sql)) return [current ? [current] : []];
    if (/UPDATE ip_users u/.test(sql) && updateError) throw updateError;
    if (/FROM ip_branches\s+WHERE branch_id IN/.test(sql)) return [branchRows];
    if (/FROM ip_branches/.test(sql)) return [[]];
    if (/FROM ip_technicians WHERE technician_id/.test(sql)) return [[]];
    return [{ affectedRows: 1 }];
  });
  technicianSync.isConfigured.mockReturnValue(true);
  bookingSocket.refreshTechnicianBranches.mockClear();
  technicianSync.sendBeforeSave.mockReset().mockResolvedValue({ ok: true, kind: 'success', message: null });
});
afterAll(wipe);

test('JSON name + email (older apps): ASMX first with the current photo, then saved', async () => {
  technicianSync.sendBeforeSave.mockImplementation(async () => {
    expect(updates()).toHaveLength(0);
    return { ok: true, kind: 'success', message: null };
  });
  const res = await call('put').send({ name: '  Ravi   Kumar ', email: 'ravi@x.com' });
  expect(res.status).toBe(200);
  expect(technicianSync.sendBeforeSave).toHaveBeenCalledWith({
    technician_id_ref: '262', mobile: '9888888888',
    name: 'Ravi Kumar', email: 'ravi@x.com', tech_photo: 'https://registry.test/photo.jpg',
    default_branch_code: null, branch_codes: [],
  });
  expect(updates()[0][0]).not.toContain('tech_photo');
  expect(updates()[0][1]).toEqual(['Ravi Kumar', 'ravi@x.com', TECH_ID]);
  expect(res.body).toEqual({
    success: true, message: 'Profile updated', asmxSync: 'synced',
    profile: { technician_id: TECH_ID, user_name: 'Ravi Kumar', user_email: 'ravi@x.com', tech_photo: 'https://registry.test/photo.jpg' },
  });
});

test('name, email and photo in one multipart call', async () => {
  const res = await call('put').field('name', 'Ravi Kumar').field('email', '').attach('photo', JPG, 'me.jpg');
  expect(res.status).toBe(200);
  const [file] = files();
  expect(res.body.profile).toMatchObject({ user_name: 'Ravi Kumar', user_email: null });
  expect(res.body.profile.tech_photo.endsWith(`/uploads/${file}`)).toBe(true);
  expect(updates()).toHaveLength(1);
  expect(updates()[0][1]).toEqual(['Ravi Kumar', null, res.body.profile.tech_photo, TECH_ID]);
});

test('photo only: name and email stay, the previous upload is deleted', async () => {
  const old = `technician_${TECH_ID}_1_old.jpg`;
  fs.writeFileSync(path.join(UPLOADS, old), 'x');
  current.tech_photo = `https://x.test/uploads/${old}`;
  const res = await call('put').attach('photo', JPG, 'me.jpg');
  expect(res.status).toBe(200);
  expect(technicianSync.sendBeforeSave.mock.calls[0][0]).toMatchObject({ name: 'Old Name', email: 'old@x.com' });
  expect(updates()[0][0]).not.toContain('user_name');
  await tick();
  expect(files()).toHaveLength(1);
  expect(files()).not.toContain(old);
});

test('remove_photo clears the photo', async () => {
  const res = await call('put').field('remove_photo', 'true');
  expect(res.status).toBe(200);
  expect(updates()[0][1]).toEqual([null, TECH_ID]);
  expect(technicianSync.sendBeforeSave.mock.calls[0][0].tech_photo).toBeNull();
  expect(res.body.profile.tech_photo).toBeNull();
});

test.each([
  ['refused', 'Technician not found', 422, 'Could not update: Technician not found'],
  ['down',    'timeout',              502, expect.stringMatching(/try again/)],
])('ASMX %s: nothing saved, the uploaded file is removed', async (kind, message, status, shown) => {
  technicianSync.sendBeforeSave.mockResolvedValue({ ok: false, kind, message });
  const res = await call('put').field('name', 'Ravi Kumar').attach('photo', JPG, 'me.jpg');
  expect(res.status).toBe(status);
  expect(res.body).toEqual({ success: false, message: shown, asmxSync: 'failed' });
  expect(updates()).toHaveLength(0);
  await tick();
  expect(files()).toHaveLength(0);
});

test.each([
  ['not linked to ASMX', () => { current.technician_id_ref = null; }],
  ['ASMX URL not set',   () => technicianSync.isConfigured.mockReturnValue(false)],
])('%s: saved here only', async (_n, setup) => {
  setup();
  const res = await call('put').send({ name: 'Ravi Kumar', email: '' });
  expect(res.body).toMatchObject({ success: true, asmxSync: 'local' });
  expect(technicianSync.sendBeforeSave).not.toHaveBeenCalled();
  expect(updates()).toHaveLength(1);
});

test('our save fails after ASMX accepted the photo: the file stays', async () => {
  updateError = new Error('db down');
  const res = await call('put').attach('photo', JPG, 'me.jpg');
  expect(res.status).toBe(500);
  await tick();
  expect(files()).toHaveLength(1);
});

test.each([
  [{}], [{ name: '' }], [{ name: 'N' }], [{ name: 'Ravi123' }], [{ name: 'Ravi', email: 'not-an-email' }],
])('invalid %j → 400, nothing sent or saved', async (body) => {
  const res = await call('put').send(body);
  expect(res.status).toBe(400);
  expect(technicianSync.sendBeforeSave).not.toHaveBeenCalled();
  expect(updates()).toHaveLength(0);
});

test('photo together with remove_photo, or an invalid name: 400 and the file is removed', async () => {
  expect((await call('put').field('remove_photo', 'true').attach('photo', JPG, 'me.jpg')).status).toBe(400);
  expect((await call('put').field('name', '1').attach('photo', JPG, 'me.jpg')).status).toBe(400);
  await tick();
  expect(files()).toHaveLength(0);
});

test('wrong file type → 422; too large → 422', async () => {
  expect((await call('put').attach('photo', JPG, 'me.pdf')).status).toBe(422);
  const big = await call('put').attach('photo', Buffer.alloc(5 * 1024 * 1024 + 1), 'me.jpg');
  expect(big.status).toBe(422);
  expect(big.body.message).toBe('File too large');
});

test('customer token → 403; unknown technician → 404', async () => {
  expect((await call('put', undefined, customerToken()).send({ name: 'Ravi' })).status).toBe(403);
  current = null;
  expect((await call('put').send({ name: 'Ravi' })).status).toBe(404);
});

describe('older photo endpoints', () => {
  test('upload and remove go through ASMX and keep their old replies', async () => {
    const up = await call('post', '/api/technicians/profile/photo').attach('photo', JPG, 'me.jpg');
    expect(up.body).toMatchObject({ success: true, message: 'Photo updated', tech_photo: expect.stringContaining('/uploads/technician_') });
    const rm = await call('delete', '/api/technicians/profile/photo');
    expect(rm.body).toMatchObject({ success: true, message: 'Photo removed', tech_photo: null });
    expect(technicianSync.sendBeforeSave).toHaveBeenCalledTimes(2);
  });
  test('upload without a file → 422', async () => {
    expect((await call('post', '/api/technicians/profile/photo')).status).toBe(422);
  });
});

describe('branches (default branch + My Branches)', () => {
  const branchUpdate = () => updates().find(([sql]) => /t\.branch_ids = \?/.test(sql));

  test('chosen branches go to ASMX as codes (default first), then saved, and dispatch is refreshed', async () => {
    const res = await call('put').send({ name: 'Ravi Kumar', branch_ids: [3, 7], default_branch_id: 7 });
    expect(res.status).toBe(200);
    expect(technicianSync.sendBeforeSave.mock.calls[0][0]).toMatchObject({
      default_branch_code: '25', branch_codes: ['25', '03'],
    });
    const [sql, params] = branchUpdate();
    expect(sql).toMatch(/t\.default_branch_id = \?, t\.branch_id = \?/);
    expect(params).toEqual(['Ravi Kumar', '["25","03"]', '25', 7, TECH_ID]);
    expect(bookingSocket.refreshTechnicianBranches).toHaveBeenCalledWith(TECH_ID, 7);
  });

  test('multipart form: branch_ids as "3,7" with a photo', async () => {
    const res = await call('put').field('name', 'Ravi Kumar').field('branch_ids', '3,7')
      .field('default_branch_id', '3').attach('photo', JPG, 'me.jpg');
    expect(res.status).toBe(200);
    expect(technicianSync.sendBeforeSave.mock.calls[0][0]).toMatchObject({
      default_branch_code: '03', branch_codes: ['03', '25'],
    });
  });

  test('branches only (no name): allowed', async () => {
    const res = await call('put').send({ branch_ids: '[7]', default_branch_id: 7 });
    expect(res.status).toBe(200);
    expect(branchUpdate()[1]).toEqual(['["25"]', '25', 7, TECH_ID]);
  });

  test('a name-only edit still sends the current branches (never empty)', async () => {
    current.branch_ids = '["03","25"]';
    current.default_branch_id = '25';
    await call('put').send({ name: 'Ravi Kumar' });
    expect(technicianSync.sendBeforeSave.mock.calls[0][0]).toMatchObject({
      default_branch_code: '25', branch_codes: ['03', '25'],
    });
    expect(branchUpdate()).toBeUndefined();          // branches not rewritten
    expect(bookingSocket.refreshTechnicianBranches).not.toHaveBeenCalled();
  });

  test('no default code yet: the own branch code is used and added to the list', async () => {
    current.branch_ids = null;
    current.default_branch_id = null;
    current.own_branch_code = '07';
    await call('put').send({ name: 'Ravi Kumar' });
    expect(technicianSync.sendBeforeSave.mock.calls[0][0]).toMatchObject({
      default_branch_code: '07', branch_codes: ['07'],
    });
  });

  test.each([
    ['no branches',                     { branch_ids: [], default_branch_id: 3 }, /at least one branch/],
    ['default not among them',          { branch_ids: [3], default_branch_id: 7 }, /default branch/],
    ['no default',                      { branch_ids: [3] },                       /default branch/],
    ['unreadable list',                 { branch_ids: 'abc', default_branch_id: 3 }, /at least one branch/],
  ])('%s → 400, nothing sent or saved', async (_n, body, msg) => {
    const res = await call('put').send({ name: 'Ravi Kumar', ...body });
    expect(res.status).toBe(400);
    expect(res.body.message).toMatch(msg);
    expect(technicianSync.sendBeforeSave).not.toHaveBeenCalled();
    expect(updates()).toHaveLength(0);
  });

  test('a branch that is inactive or has no code → 400', async () => {
    branchRows = [{ branch_id: 3, branch_code: '03' }];   // 9 not found
    const res = await call('put').send({ name: 'Ravi Kumar', branch_ids: [3, 9], default_branch_id: 3 });
    expect(res.status).toBe(400);
    expect(res.body.message).toMatch(/not available/);
    expect(technicianSync.sendBeforeSave).not.toHaveBeenCalled();
  });

  test('ASMX refuses: branches are not saved', async () => {
    technicianSync.sendBeforeSave.mockResolvedValue({ ok: false, kind: 'refused', message: 'Invalid branch' });
    const res = await call('put').send({ name: 'Ravi Kumar', branch_ids: [3], default_branch_id: 3 });
    expect(res.status).toBe(422);
    expect(updates()).toHaveLength(0);
    expect(bookingSocket.refreshTechnicianBranches).not.toHaveBeenCalled();
  });
});

describe('GET /api/technicians/branch-options', () => {
  test('lists active branches with a code', async () => {
    db.execute.mockImplementation(async (sql) => {
      if (/FROM ip_branches/.test(sql)) {
        expect(sql).toMatch(/branch_active = 1/);
        expect(sql).toMatch(/branch_code IS NOT NULL AND TRIM\(branch_code\) <> ''/);
        return [[{ branch_id: '7', branch_name: 'COIMBATORE', branch_code: '25',
          branch_address: '12A, Cowley Brown Road', branch_city: 'Coimbatore', branch_pincode: '641002' }]];
      }
      return [{ affectedRows: 1 }];
    });
    const res = await call('get', '/api/technicians/branch-options');
    expect(res.status).toBe(200);
    expect(res.body.data).toEqual([{ branch_id: 7, branch_name: 'COIMBATORE', branch_code: '25',
      address: '12A, Cowley Brown Road', city: 'Coimbatore', pincode: '641002' }]);
  });

  test('customer token → 403', async () => {
    expect((await call('get', '/api/technicians/branch-options', customerToken())).status).toBe(403);
  });
});
