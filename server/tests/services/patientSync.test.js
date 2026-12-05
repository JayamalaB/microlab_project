// services/patientSync.js — customer patient edits → ASMX "patient_update".
// A tiny local HTTP server plays ASMX, so the real request/reply code runs.
jest.mock('../../config/db');
jest.mock('../../services/secretCache', () => ({
  getSecret:     jest.fn(async () => 'test-only-secret'),
  refreshSecret: jest.fn(async () => 'test-only-secret-rotated'),
}));
jest.mock('../../services/asmxLogger', () => ({ logAsmx: jest.fn(async () => {}) }));

const http   = require('http');
const crypto = require('crypto');
const db     = require('../../config/db');
const { refreshSecret } = require('../../services/secretCache');
const { logAsmx } = require('../../services/asmxLogger');
const patientSync = require('../../services/patientSync');

const PATIENT = {
  patient_id: 561, patient_id_ref: '010060588', patient_name: 'Anitha Kumar',
  patient_mobile: '9888888888', patient_gender: 'Female', patient_city: 'Chennai',
  patient_address: '123, MG Road, Chennai', patient_email: '', patient_dob: new Date(1990, 5, 15),
  patient_age: 35, patient_relation: 'Self', health_conditions: null, patient_photo: '  ',
};
const CUSTOMER = { mobile: '9888888888', type: 'customer' };
const sign = (secret, b) => crypto.createHmac('sha256', secret)
  .update(`${b.mobile_no}|${b.user_type}|${b.timestamp}`).digest('hex');

// ── Fake ASMX ───────────────────────────────────────────────────────────────
let server, received, replies;
beforeAll(async () => {
  jest.spyOn(console, 'log').mockImplementation(() => {});
  jest.spyOn(console, 'warn').mockImplementation(() => {});
  jest.spyOn(console, 'error').mockImplementation(() => {});
  server = http.createServer((req, res) => {
    let data = '';
    req.on('data', (c) => (data += c));
    req.on('end', () => {
      received.push({ contentType: req.headers['content-type'], raw: data });
      const [code, body, asXml] = replies.shift() ?? [200, { status: 'success', action: 'patient_details_updated' }];
      const json = JSON.stringify(body);
      res.writeHead(code, { 'Content-Type': asXml ? 'text/xml' : 'application/json' });
      res.end(asXml ? `<?xml version="1.0"?><string xmlns="http://tempuri.org/">${json}</string>` : json);
    });
  });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  process.env.ASMX_PATIENT_UPDATE_URL = `http://127.0.0.1:${server.address().port}/micro_patient_update.php`;
});
afterAll(async () => {
  delete process.env.ASMX_PATIENT_UPDATE_URL;
  delete process.env.ASMX_PATIENT_UPDATE_PARAM;
  await new Promise((r) => server.close(r));
});
beforeEach(() => {
  received = []; replies = [];
  delete process.env.ASMX_PATIENT_UPDATE_PARAM;
  db.execute.mockReset().mockImplementation(async (sql) =>
    /SELECT patient_id, patient_id_ref/.test(sql) ? [[PATIENT]] : [{ affectedRows: 1 }]);
  refreshSecret.mockClear(); logAsmx.mockClear();
});
const statusWrites = () => db.execute.mock.calls
  .filter(([sql]) => /SET asmx_sync_status = \?/.test(sql)).map(([, p]) => p[0]);

// ── Payload format ──────────────────────────────────────────────────────────
describe('payload — the agreed format', () => {
  test('patient_details: CAPITAL name, lowercase gender, DD-MM-YY, age as text, empties → null', () => {
    expect(patientSync.buildPatientDetails(PATIENT)).toEqual({
      name: 'ANITHA KUMAR', mobile: '9888888888', gender: 'female', location: 'Chennai',
      address: '123, MG Road, Chennai', email: null, date_of_birth: '15-06-90', age: '35',
      relation: 'Self', health_condition: null, photo: null,
    });
  });

  test('wrapper: same signing as the booking sync; patient_id is text with leading zeros', () => {
    const p = patientSync.buildPayload(PATIENT, CUSTOMER, 'test-only-secret', 1796299930);
    expect(p).toMatchObject({ mobile_no: '9888888888', user_type: 'customer', timestamp: '1796299930',
      action: 'patient_update', patient_id: '010060588' });
    expect(p.secure_id).toBe(sign('test-only-secret', p));
  });

  test('DOB from a DATE string too; none → null', () => {
    expect(patientSync.formatDobShort('2010-01-05')).toBe('05-01-10');
    expect(patientSync.formatDobShort(null)).toBeNull();
  });
});

// ── Sending ─────────────────────────────────────────────────────────────────
describe('sendPatientUpdate', () => {
  test('ASMX says success → synced; JSON body sent; signature never logged', async () => {
    expect(await patientSync.sendPatientUpdate(561, CUSTOMER)).toBe('synced');
    expect(received).toHaveLength(1);
    expect(received[0].contentType).toBe('application/json');
    const body = JSON.parse(received[0].raw);
    expect(body.patient_details.name).toBe('ANITHA KUMAR');
    expect(body.secure_id).toBe(sign('test-only-secret', body));
    expect(statusWrites()).toEqual(['synced']);
    const logged = logAsmx.mock.calls[0][1];
    expect(logged.success).toBe(true);
    expect(logged.request.secure_id).toBeUndefined();
  });

  test('ASMX style: JSON in a form field, XML-wrapped reply', async () => {
    process.env.ASMX_PATIENT_UPDATE_PARAM = 'patientJson';
    replies.push([200, { status: 'success', patient_id: '010060588', action: 'patient_details_updated' }, true]);
    expect(await patientSync.sendPatientUpdate(561, CUSTOMER)).toBe('synced');
    expect(received[0].contentType).toBe('application/x-www-form-urlencoded');
    const form = new URLSearchParams(received[0].raw);
    expect(JSON.parse(form.get('patientJson')).action).toBe('patient_update');
  });

  test('signature refused → secret refreshed, resent once', async () => {
    replies.push([401, { status: 'failure', msg: 'Invalid secure_id' }]);
    expect(await patientSync.sendPatientUpdate(561, CUSTOMER)).toBe('synced');
    expect(refreshSecret).toHaveBeenCalledTimes(1);
    expect(received).toHaveLength(2);
    expect(JSON.parse(received[1].raw).secure_id).toBe(sign('test-only-secret-rotated', JSON.parse(received[1].raw)));
  });

  test('ASMX down (500) → pending, retried later', async () => {
    replies.push([500, { status: 'failure', msg: 'Server error' }]);
    expect(await patientSync.sendPatientUpdate(561, CUSTOMER)).toBe('pending');
    expect(statusWrites()).toEqual(['pending']);
  });

  test('ASMX refuses the data (404 / 400) → failed, not retried', async () => {
    replies.push([404, { status: 'failure', msg: 'Patient not found' }]);
    expect(await patientSync.sendPatientUpdate(561, CUSTOMER)).toBe('failed');
    expect(statusWrites()).toEqual(['failed']);
    expect(logAsmx.mock.calls[0][1].errorMessage).toBe('Patient not found');
  });

  test('no URL configured → nothing sent, kept pending', async () => {
    const url = process.env.ASMX_PATIENT_UPDATE_URL;
    delete process.env.ASMX_PATIENT_UPDATE_URL;
    try {
      expect(await patientSync.sendPatientUpdate(561, CUSTOMER)).toBe('pending');
      expect(received).toHaveLength(0);
    } finally { process.env.ASMX_PATIENT_UPDATE_URL = url; }
  });

  test('patient not in ASMX yet (no patient_id_ref) → local, nothing sent', async () => {
    db.execute.mockImplementation(async (sql) =>
      /SELECT patient_id, patient_id_ref/.test(sql) ? [[{ ...PATIENT, patient_id_ref: null }]] : [{}]);
    expect(await patientSync.sendPatientUpdate(561, CUSTOMER)).toBe('local');
    expect(received).toHaveLength(0);
  });

  test('before the migration (columns missing) the send still works', async () => {
    db.execute.mockImplementation(async (sql) => {
      if (/SELECT patient_id, patient_id_ref/.test(sql)) return [[PATIENT]];
      throw new Error("Unknown column 'asmx_sync_status'");
    });
    expect(await patientSync.sendPatientUpdate(561, CUSTOMER)).toBe('synced');
  });
});

// ── Retry + login guard ─────────────────────────────────────────────────────
describe('retry job and login guard', () => {
  test('pending edits are resent with the account login number', async () => {
    db.execute.mockImplementation(async (sql) => {
      if (/asmx_sync_status = 'pending' AND p\.patient_id_ref/.test(sql)) return [[{ patient_id: 561, account_mobile: '9876543210' }]];
      if (/SELECT patient_id, patient_id_ref/.test(sql)) return [[PATIENT]];
      return [{ affectedRows: 1 }];
    });
    expect(await patientSync.retryPendingPatientUpdates()).toBe(1);
    expect(JSON.parse(received[0].raw).mobile_no).toBe('9876543210');
  });

  test('pendingPatientIds: the ids the login copy must leave alone; empty before the migration', async () => {
    db.execute.mockResolvedValueOnce([[{ patient_id: 561 }, { patient_id: '563' }]]);
    expect([...(await patientSync.pendingPatientIds(7))]).toEqual([561, 563]);
    db.execute.mockRejectedValueOnce(new Error("Unknown column 'asmx_sync_status'"));
    expect((await patientSync.pendingPatientIds(7)).size).toBe(0);
  });
});
