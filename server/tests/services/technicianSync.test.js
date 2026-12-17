// services/technicianSync.js — technician profile edits → ASMX "technician_update".
// A tiny local HTTP server plays ASMX, so the real request/reply code runs.
jest.mock('../../config/db');
jest.mock('../../services/secretCache', () => ({
  getSecret:     jest.fn(async () => 'test-only-secret'),
  refreshSecret: jest.fn(async () => 'test-only-secret-rotated'),
}));

const http   = require('http');
const crypto = require('crypto');
const db     = require('../../config/db');
const { refreshSecret } = require('../../services/secretCache');
const technicianSync = require('../../services/technicianSync');

const TECH = {
  technician_id_ref: '0262', mobile: '9888888888',
  name: 'Ravi Kumar', email: null, tech_photo: 'https://x.test/uploads/technician_7_1_a.jpg',
  default_branch_code: '25', branch_codes: ['25', '03'],
};
const sign = (secret, b) => crypto.createHmac('sha256', secret)
  .update(`${b.mobile_no}|${b.user_type}|${b.timestamp}`).digest('hex');
const xml = (o) => `<?xml version="1.0"?>\n<string xmlns="http://tempuri.org/">${typeof o === 'string' ? o : JSON.stringify(o)}</string>`;

let server, received, replies;
beforeAll(async () => {
  jest.spyOn(console, 'log').mockImplementation(() => {});
  server = http.createServer((req, res) => {
    let data = '';
    req.on('data', (c) => (data += c));
    req.on('end', () => {
      received.push({ contentType: req.headers['content-type'], form: new URLSearchParams(data) });
      const [code, body] = replies.shift() ?? [200, xml({ status: 'success' })];
      res.writeHead(code); res.end(body);
    });
  });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
});
afterAll(() => new Promise((r) => server.close(r)));
beforeEach(() => {
  process.env.ASMX_TECHNICIAN_UPDATE_URL = `http://127.0.0.1:${server.address().port}/TechnicianUpdate`;
  received = []; replies = [];
  db.execute.mockReset().mockResolvedValue([{ affectedRows: 1 }]);
  refreshSecret.mockClear();
});
afterEach(() => {
  delete process.env.ASMX_TECHNICIAN_UPDATE_URL;
  delete process.env.ASMX_TECHNICIAN_UPDATE_PARAM;
});
const sent = (i = 0, param = 'technicianJson') => JSON.parse(received[i].form.get(param));

test('sends the agreed JSON in one form field, correctly signed', async () => {
  expect(await technicianSync.sendBeforeSave(TECH)).toEqual({ ok: true, kind: 'success', message: null });
  expect(received[0].contentType).toBe('application/x-www-form-urlencoded');
  const b = sent();
  expect(b).toEqual({
    mobile_no: '9888888888', user_type: 'technician',
    timestamp: expect.stringMatching(/^\d{10}$/), secure_id: sign('test-only-secret', b),
    action: 'technician_update', technician_id: '0262',
    name: 'Ravi Kumar', email: '',
    tech_photo: '',                       // this test's photo file doesn't exist → ''
    AssignBranchId: '25', branch_Id: ['25', '03'],
  });
});

test('an uploaded photo is sent as plain base64 (no data: prefix)', async () => {
  const fs = require('fs');
  const path = require('path');
  const file = `technician_7_${Date.now()}_b64test.jpg`;
  const full = path.join(__dirname, '..', '..', 'uploads', file);
  fs.mkdirSync(path.dirname(full), { recursive: true });
  fs.writeFileSync(full, Buffer.from('fake-jpeg-bytes'));
  try {
    await technicianSync.sendBeforeSave({ ...TECH, tech_photo: `https://x.test/uploads/${file}` });
    expect(sent().tech_photo).toBe(Buffer.from('fake-jpeg-bytes').toString('base64'));
  } finally {
    fs.unlinkSync(full);
  }
});

test('the registry photo saved at login (asmx_technician_<id>.jpg) is sent as base64 too', async () => {
  const fs = require('fs');
  const path = require('path');
  const file = 'asmx_technician_999007.jpg';
  const full = path.join(__dirname, '..', '..', 'uploads', file);
  fs.mkdirSync(path.dirname(full), { recursive: true });
  fs.writeFileSync(full, Buffer.from('registry-jpeg-bytes'));
  try {
    await technicianSync.sendBeforeSave({ ...TECH, tech_photo: `https://x.test/uploads/${file}` });
    expect(sent().tech_photo).toBe(Buffer.from('registry-jpeg-bytes').toString('base64'));
  } finally {
    fs.unlinkSync(full);
  }
});

test('no branches known: AssignBranchId "" and branch_Id []', async () => {
  await technicianSync.sendBeforeSave({ ...TECH, default_branch_code: null, branch_codes: undefined });
  expect(sent()).toMatchObject({ AssignBranchId: '', branch_Id: [] });
});

test('the form field name comes from ASMX_TECHNICIAN_UPDATE_PARAM', async () => {
  process.env.ASMX_TECHNICIAN_UPDATE_PARAM = 'otherJson';
  await technicianSync.sendBeforeSave(TECH);
  expect(sent(0, 'otherJson').action).toBe('technician_update');
});

test('logs to ip_asmx_logs without secure_id', async () => {
  await technicianSync.sendBeforeSave(TECH);
  const [sql, p] = db.execute.mock.calls[0];
  expect(sql).toMatch(/INSERT INTO ip_asmx_logs/);
  expect(p[0]).toBe('TechnicianUpdate');
  expect(p[3]).toBe('9888888888');
  expect(p[4]).toContain('technician_update');
  expect(p[4]).not.toContain('secure_id');
  expect(p[7]).toBe(1);
});

test('technician_sync.log: one block per update, without secret or secure_id', async () => {
  const fs = require('fs');
  const write = jest.spyOn(fs, 'appendFileSync').mockImplementation(() => {});
  replies = [[401, xml({ status: 'failure', msg: 'Invalid secure_id' })]];
  await technicianSync.sendBeforeSave(TECH);
  const blocks = write.mock.calls.filter(([f]) => /technician_sync\.log$/.test(f)).map(([, b]) => b);
  write.mockRestore();
  expect(blocks).toHaveLength(1);
  expect(blocks[0]).toMatch(/TECHNICIAN UPDATE  ref=0262  by=technician:9888888888/);
  expect(blocks[0]).toMatch(/RETRY[\s\S]*RESULT    SUCCESS/);
  expect(blocks[0]).not.toContain('test-only-secret');
  expect(blocks[0]).not.toContain(sent(0).secure_id);
  expect(blocks[0]).not.toContain(sent(1).secure_id);
});

test.each([
  ['JSON 401',  [401, xml({ status: 'failure', msg: 'Invalid secure_id' })]],
  ['bare code', [200, xml('401')]],
])('signature refused (%s): secret reloaded, sent once more', async (_n, refused) => {
  replies = [refused];
  expect((await technicianSync.sendBeforeSave(TECH)).ok).toBe(true);
  expect(refreshSecret).toHaveBeenCalledTimes(1);
  expect(received).toHaveLength(2);
  expect(sent(1).secure_id).toBe(sign('test-only-secret-rotated', sent(1)));
});

test('signature refused twice: gives up after the one retry', async () => {
  const no = [401, xml({ status: 'failure', msg: 'Invalid secure_id' })];
  replies = [no, no, no];
  expect(await technicianSync.sendBeforeSave(TECH)).toMatchObject({ ok: false, kind: 'refused' });
  expect(received).toHaveLength(2);
});

test('refused: ASMX\'s own message, no retry', async () => {
  replies = [[200, xml({ status: 'failure', msg: 'Technician not found' })]];
  expect(await technicianSync.sendBeforeSave(TECH)).toEqual({ ok: false, kind: 'refused', message: 'Technician not found' });
  expect(received).toHaveLength(1);
});

test('HTTP 500 and no connection are "down"', async () => {
  replies = [[500, 'oops']];
  expect(await technicianSync.sendBeforeSave(TECH)).toMatchObject({ ok: false, kind: 'down' });
  process.env.ASMX_TECHNICIAN_UPDATE_URL = 'http://127.0.0.1:1/x';
  expect(await technicianSync.sendBeforeSave(TECH)).toMatchObject({ ok: false, kind: 'down' });
});

test('isConfigured follows the .env setting', () => {
  expect(technicianSync.isConfigured()).toBe(true);
  process.env.ASMX_TECHNICIAN_UPDATE_URL = '';
  expect(technicianSync.isConfigured()).toBe(false);
});
