// The registry photo at technician login — controllers/authController.js
// verifyOtp. TechnicianLoginCheck sends tech_photo either as a link or as the
// photo itself in base64. ip_technicians.tech_photo holds a link only, so
// base64 is saved as uploads/asmx_technician_<technician_id>.<jpg|png> and its
// link stored. A bad photo never stops the login, a photo the technician
// uploaded in the app always wins, and the base64 never reaches the logs.
//
// DB answers are keyed on the SQL text (not call order).
jest.mock('../../config/db');
jest.mock('../../config/firebase', () => ({ messaging: null }));
jest.mock('../../utils/sms');
const fs      = require('fs');
const path    = require('path');
const db      = require('../../config/db');
const request = require('supertest');
const { buildTestApp } = require('../helpers/testApp');

const authRoutes = require('../../routes/auth');
const app = buildTestApp('/api/auth', authRoutes);

const UPLOADS = path.join(__dirname, '..', '..', 'uploads');
// Our technician_ids in these tests: far from any real row's.
const EXISTING_ID = 990006;
const INSERTED_ID = 990601;

// Smallest valid-looking images: the format signature plus some bytes.
const JPEG = Buffer.concat([Buffer.from([0xFF, 0xD8, 0xFF, 0xE0]), Buffer.alloc(200, 7), Buffer.from([0xFF, 0xD9])]);
const PNG  = Buffer.concat([Buffer.from([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]), Buffer.alloc(200, 9)]);
const JPEG_B64 = JPEG.toString('base64');
const PNG_B64  = PNG.toString('base64');

const BRANCHES = [{ branch_id: 1, branch_code: '01' }];
const REGISTRY = { technician_id: 'X9', name: 'Test Tech', branch_id: ['01'], default_branch_id: '01' };

const restore = [];
function wire({ photo, existing }) {
  const realFetch = global.fetch;
  global.fetch = jest.fn(async () => ({
    status: 200,
    text: async () => `<string xmlns="http://tempuri.org/">${JSON.stringify(
      { status: 'success', technician: { ...REGISTRY, tech_photo: photo } })}</string>`,
  }));
  restore.push(() => { global.fetch = realFetch; });

  db.query.mockReset().mockImplementation(async (sql, params = []) => {
    if (/^\s*UPDATE ip_users\s+SET user_otp = NULL/.test(sql)) return [{ affectedRows: 1 }];
    if (/SELECT user_id, client_id, user_name, user_microlab_type/.test(sql)) {
      return [[{ user_id: 17, client_id: null, user_name: 'Test Tech', user_microlab_type: 'technician', user_mobile_no: '9000000001' }]];
    }
    if (/SELECT is_logged_in, user_auth_token/.test(sql)) return [[{ is_logged_in: 0, user_auth_token: null }]];
    if (/SELECT user_id, user_branch_id, user_city/.test(sql)) return [[{ user_id: 17, user_branch_id: 1, user_city: 'Chennai' }]];
    if (/FROM ip_technicians tech/.test(sql) || /JOIN ip_technicians tech/.test(sql)) return [existing ? [existing] : []];
    if (/SELECT branch_id, branch_code FROM ip_branches/.test(sql)) return [BRANCHES];
    if (/SELECT branch_id FROM ip_branches WHERE branch_id = \?/.test(sql)) {
      return [BRANCHES.filter(b => b.branch_id === Number(params[0]))];
    }
    if (/^\s*INSERT INTO ip_technicians\s/.test(sql)) return [{ insertId: INSERTED_ID }];
    if (/SELECT t.branch_id, t.technician_code/.test(sql)) return [[]]; // re-read: fall back to what login set
    if (/^\s*SELECT/.test(sql)) return [[]];
    return [{ affectedRows: 1, insertId: 1 }];
  });
}

const existingRow = (tech_photo = null) =>
  ({ user_id: 17, technician_id: EXISTING_ID, branch_id: 1, default_branch_id: '01', tech_photo });
const login = () => request(app).post('/api/auth/verify-otp').send({ mobile: '9000000001', otp: '1234', role: 'technician' });
const refreshPhoto = () => db.query.mock.calls.find(c => /^\s*UPDATE ip_technicians\s+SET technician_id_ref/.test(c[0]))?.[1][6];
const fileOf = (id, ext) => path.join(UPLOADS, `asmx_technician_${id}.${ext}`);
const removeTestFiles = () => {
  for (const id of [EXISTING_ID, INSERTED_ID]) {
    for (const ext of ['jpg', 'png']) fs.rmSync(fileOf(id, ext), { force: true });
  }
};

let stdout;
beforeEach(() => {
  removeTestFiles();
  db.execute.mockReset().mockResolvedValue([[], {}]);
  stdout = jest.spyOn(process.stdout, 'write');
});
afterEach(() => {
  stdout.mockRestore();
  while (restore.length) restore.pop()();
  removeTestFiles();
});

// Every log the login wrote: console/otp.log lines and the ip_asmx_logs row.
const allLogText = () => [
  ...stdout.mock.calls.map(c => String(c[0])),
  ...db.execute.mock.calls.map(c => JSON.stringify(c[1] ?? [])),
].join('\n');

describe('base64 photo from the registry', () => {
  test('JPEG: saved as asmx_technician_<id>.jpg, only its link is stored and returned', async () => {
    wire({ photo: JPEG_B64, existing: existingRow() });
    const res = await login();

    expect(res.status).toBe(200);
    const url = refreshPhoto();
    expect(url).toMatch(new RegExp(`/uploads/asmx_technician_${EXISTING_ID}\\.jpg$`));
    expect(fs.readFileSync(fileOf(EXISTING_ID, 'jpg')).equals(JPEG)).toBe(true);
    expect(res.body.data.user.tech_photo).toBe(url);
  });

  test('the base64 never appears in the logs (only its length)', async () => {
    wire({ photo: JPEG_B64, existing: existingRow() });
    await login();

    const logs = allLogText();
    expect(logs).not.toContain(JPEG_B64);
    expect(logs).toContain(`[base64 ${JPEG_B64.length} chars]`);
  });

  test('PNG with a data: prefix: saved as .png, and an older .jpg of the technician is removed', async () => {
    fs.mkdirSync(UPLOADS, { recursive: true });
    fs.writeFileSync(fileOf(EXISTING_ID, 'jpg'), JPEG);
    wire({ photo: `data:image/png;base64,${PNG_B64}`, existing: existingRow() });
    const res = await login();

    expect(res.status).toBe(200);
    expect(refreshPhoto()).toMatch(new RegExp(`/uploads/asmx_technician_${EXISTING_ID}\\.png$`));
    expect(fs.readFileSync(fileOf(EXISTING_ID, 'png')).equals(PNG)).toBe(true);
    expect(fs.existsSync(fileOf(EXISTING_ID, 'jpg'))).toBe(false);
  });

  test('first login (new ip_technicians row): the photo is saved under the new technician_id', async () => {
    wire({ photo: JPEG_B64, existing: null });
    const res = await login();

    expect(res.status).toBe(200);
    const insert = db.query.mock.calls.find(c => /^\s*INSERT INTO ip_technicians\s/.test(c[0]));
    expect(insert[1]).not.toContain(JPEG_B64);
    const photoUpdate = db.query.mock.calls.find(c => /UPDATE ip_technicians SET tech_photo = \?/.test(c[0]));
    expect(photoUpdate[1][0]).toMatch(new RegExp(`/uploads/asmx_technician_${INSERTED_ID}\\.jpg$`));
    expect(photoUpdate[1][1]).toBe(INSERTED_ID);
    expect(fs.existsSync(fileOf(INSERTED_ID, 'jpg'))).toBe(true);
  });
});

describe('link from the registry', () => {
  test('a URL is stored as it is and no file is written', async () => {
    wire({ photo: 'https://registry.test/photos/x9.jpg', existing: existingRow() });
    const res = await login();

    expect(res.status).toBe(200);
    expect(refreshPhoto()).toBe('https://registry.test/photos/x9.jpg');
    expect(fs.existsSync(fileOf(EXISTING_ID, 'jpg'))).toBe(false);
  });

  test('first login: a URL goes straight into the INSERT', async () => {
    wire({ photo: 'https://registry.test/photos/x9.jpg', existing: null });
    await login();

    const insert = db.query.mock.calls.find(c => /^\s*INSERT INTO ip_technicians\s/.test(c[0]));
    expect(insert[1]).toContain('https://registry.test/photos/x9.jpg');
    expect(db.query.mock.calls.some(c => /UPDATE ip_technicians SET tech_photo = \?/.test(c[0]))).toBe(false);
  });
});

describe('bad or missing photo — login still works, stored photo kept', () => {
  test.each([
    ['empty string', ''],
    ['not base64', 'this is not a photo!'],
    ['base64 of something that is not JPEG/PNG', Buffer.from('GIF89a just some gif-ish bytes').toString('base64')],
  ])('%s → COALESCE(NULL) keeps the stored photo', async (_label, photo) => {
    wire({ photo, existing: existingRow('https://x.test/uploads/asmx_technician_old.jpg') });
    const res = await login();

    expect(res.status).toBe(200);
    expect(refreshPhoto()).toBeNull();
    expect(fs.existsSync(fileOf(EXISTING_ID, 'jpg'))).toBe(false);
  });
});

describe('a photo the technician uploaded in the app wins', () => {
  test('the registry base64 is not saved and nothing replaces the uploaded photo', async () => {
    wire({ photo: JPEG_B64, existing: existingRow(`https://x.test/uploads/technician_${EXISTING_ID}_1700000000_abc.jpg`) });
    const res = await login();

    expect(res.status).toBe(200);
    expect(refreshPhoto()).toBeNull();
    expect(fs.existsSync(fileOf(EXISTING_ID, 'jpg'))).toBe(false);
  });
});
