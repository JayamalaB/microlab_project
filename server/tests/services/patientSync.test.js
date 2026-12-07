// services/patientSync.js — customer patient edits → ASMX "patient_update".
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
const patientSync = require('../../services/patientSync');

const PATIENT = {
  patient_id: 561, patient_id_ref: '010060588', patient_name: 'Anitha Kumar',
  patient_mobile: '9888888888', patient_gender: 'Female', patient_city: 'Chennai',
  patient_address: '123, MG Road, Chennai', patient_email: '', patient_dob: new Date(1990, 5, 15),
  patient_age: 35, patient_relation: 'Self', health_conditions: null, patient_photo: '  ',
};
const MOBILE = '9888888888';
const sign = (secret, b) => crypto.createHmac('sha256', secret)
  .update(`${b.mobile_no}|${b.user_type}|${b.timestamp}`).digest('hex');
const asmxXml = (inner) => `<?xml version="1.0" encoding="utf-8"?>\n<string xmlns="http://tempuri.org/">${inner}</string>`;
const SUCCESS = asmxXml(JSON.stringify({ status: 'success', patient_id: '010060588', action: 'patient_details_updated' }));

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
      const [code, body] = replies.shift() ?? [200, SUCCESS];
      res.writeHead(code, { 'Content-Type': 'text/xml' });
      res.end(body);
    });
  });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  process.env.ASMX_PATIENT_UPDATE_URL = `http://127.0.0.1:${server.address().port}/Neuralarc.asmx/PatientUpdate`;
});
afterAll(async () => {
  delete process.env.ASMX_PATIENT_UPDATE_URL;
  await new Promise((r) => server.close(r));
});
beforeEach(() => {
  received = []; replies = [];
  db.execute.mockReset().mockImplementation(async (sql) =>
    /SELECT patient_id, patient_id_ref/.test(sql) ? [[PATIENT]] : [{ affectedRows: 1 }]);
  refreshSecret.mockClear();
});
const sentJson = (i = 0) => JSON.parse(new URLSearchParams(received[i].raw).get('patientJson'));
const logRows = () => db.execute.mock.calls
  .filter(([sql]) => /INSERT INTO ip_asmx_logs/.test(sql)).map(([, p]) => p);
const statusWrites = () => db.execute.mock.calls
  .filter(([sql]) => /SET asmx_sync_status = \?/.test(sql)).map(([, p]) => p[0]);

// ── Payload format ──────────────────────────────────────────────────────────
describe('payload — the agreed format', () => {
  test('patient_details: CAPITAL name, lowercase gender, dd/mm/yyyy, age as text, empties → ""', () => {
    expect(patientSync.buildPatientDetails(PATIENT)).toEqual({
      name: 'ANITHA KUMAR', mobile: '9888888888', gender: 'female', location: 'Chennai',
      address: '123, MG Road, Chennai', email: '', date_of_birth: '15/06/1990', age: '35',
      relation: 'Self', health_condition: '', photo: '',
    });
  });

  test('user_type patient_user; secure_id = HMAC of mobile|user_type|timestamp; patient_id as text', () => {
    const p = patientSync.buildPayload(PATIENT, MOBILE, 'test-only-secret', 1796647184);
    expect(p).toMatchObject({ mobile_no: '9888888888', user_type: 'patient_user', timestamp: '1796647184',
      action: 'patient_update', patient_id: '010060588' });
    expect(p.secure_id).toBe(sign('test-only-secret', p));
    expect(p.secure_id).toMatch(/^[0-9a-f]{64}$/);
  });

  test('DOB from a DATE string; none or unreadable → ""', () => {
    expect(patientSync.formatDob('2010-01-05')).toBe('05/01/2010');
    expect(patientSync.formatDob(null)).toBe('');
    expect(patientSync.formatDob('garbage')).toBe('');
  });
});

describe('parseReply — ASMX XML wrapper', () => {
  test('JSON inside <string>, with XML entities', () => {
    const r = patientSync.parseReply(asmxXml('{&quot;status&quot;:&quot;failure&quot;,&quot;msg&quot;:&quot;A &amp; B&quot;}'));
    expect(r.json).toEqual({ status: 'failure', msg: 'A & B' });
  });
  test('a bare code', () => {
    expect(patientSync.parseReply(asmxXml('401'))).toMatchObject({ code: '401', json: null });
  });
  test('not JSON', () => {
    expect(patientSync.parseReply(asmxXml('Server busy'))).toMatchObject({ inner: 'Server busy', json: null, code: null });
  });
});

// ── Send before save ────────────────────────────────────────────────────────
describe('sendBeforeSave', () => {
  test('success: one form field "patientJson", never a raw JSON body', async () => {
    const r = await patientSync.sendBeforeSave(PATIENT, MOBILE);
    expect(r).toMatchObject({ ok: true, kind: 'success' });
    expect(received).toHaveLength(1);
    expect(received[0].contentType).toBe('application/x-www-form-urlencoded');
    expect(received[0].raw.startsWith('patientJson=')).toBe(true);
    const body = sentJson();
    expect(body.patient_details.date_of_birth).toBe('15/06/1990');
    expect(body.secure_id).toBe(sign('test-only-secret', body));
  });

  test('ip_asmx_logs holds JSON only: the request JSON sent and ASMX\'s reply JSON — never the secret', async () => {
    await patientSync.sendBeforeSave(PATIENT, MOBILE);
    const rows = logRows();
    expect(rows).toHaveLength(1);
    const [endpoint, , , mobile, reqJson, resJson, httpStatus, success, err] = rows[0];
    expect(endpoint).toBe('PatientUpdate');
    expect(mobile).toBe(MOBILE);
    expect(JSON.parse(reqJson)).toEqual(sentJson());
    expect(JSON.parse(resJson)).toEqual({ status: 'success', patient_id: '010060588', action: 'patient_details_updated' });
    expect(resJson).not.toMatch(/<string|xml/);
    expect([httpStatus, success, err]).toEqual([200, 1, null]);
    expect(JSON.stringify(rows)).not.toContain('test-only-secret');
  });

  test('a reply that is not JSON is stored as JSON: { code } or { reply }; no reply → NULL', async () => {
    replies.push([200, asmxXml('401')], [200, asmxXml('Server busy')]);
    await patientSync.sendBeforeSave(PATIENT, MOBILE);   // 401, then retry gets "Server busy"
    replies.push([500, '']);
    await patientSync.sendBeforeSave(PATIENT, MOBILE);
    const responses = logRows().map((r) => r[5]);
    expect(JSON.parse(responses[0])).toEqual({ code: '401' });
    expect(JSON.parse(responses[1])).toEqual({ reply: 'Server busy' });
    expect(responses[2]).toBeNull();   // empty reply
  });

  test('bare "401" → secret reloaded, NEW timestamp, resent once; both attempts logged', async () => {
    const realNow = Date.now;
    let t = 1796647184000;
    Date.now = () => (t += 1000);
    try {
      replies.push([200, asmxXml('401')]);
      const r = await patientSync.sendBeforeSave(PATIENT, MOBILE);
      expect(r.ok).toBe(true);
    } finally { Date.now = realNow; }
    expect(refreshSecret).toHaveBeenCalledTimes(1);
    expect(received).toHaveLength(2);
    const [a, b] = [sentJson(0), sentJson(1)];
    expect(b.timestamp).not.toBe(a.timestamp);
    expect(b.secure_id).toBe(sign('test-only-secret-rotated', b));
    const rows = logRows();
    expect(rows).toHaveLength(2);
    expect(rows[0][7]).toBe(0);
    expect(rows[0][8]).toBe('ASMX returned code 401');
  });

  test('still 401 after the retry → failure with the code', async () => {
    replies.push([200, asmxXml('401')], [200, asmxXml('401')]);
    const r = await patientSync.sendBeforeSave(PATIENT, MOBILE);
    expect(r).toMatchObject({ ok: false, kind: 'refused', message: 'ASMX returned code 401' });
  });

  test('status "failure" → refused with ASMX\'s msg', async () => {
    replies.push([200, asmxXml(JSON.stringify({ status: 'failure', msg: 'Patient not found' }))]);
    const r = await patientSync.sendBeforeSave(PATIENT, MOBILE);
    expect(r).toMatchObject({ ok: false, kind: 'refused', message: 'Patient not found' });
    expect(refreshSecret).not.toHaveBeenCalled();
  });

  test('non-JSON reply → failure showing the text', async () => {
    replies.push([200, asmxXml('Server busy')]);
    const r = await patientSync.sendBeforeSave(PATIENT, MOBILE);
    expect(r).toMatchObject({ ok: false, message: 'Unexpected reply: Server busy' });
  });

  test('ASMX down (500) → down', async () => {
    replies.push([500, 'Internal error']);
    expect(await patientSync.sendBeforeSave(PATIENT, MOBILE)).toMatchObject({ ok: false, kind: 'down' });
  });

  test('no URL configured → not sent, not ok', async () => {
    const url = process.env.ASMX_PATIENT_UPDATE_URL;
    delete process.env.ASMX_PATIENT_UPDATE_URL;
    try {
      expect(await patientSync.sendBeforeSave(PATIENT, MOBILE)).toMatchObject({ ok: false, kind: 'not_configured' });
      expect(received).toHaveLength(0);
    } finally { process.env.ASMX_PATIENT_UPDATE_URL = url; }
  });
});

// ── Retry job + login guard ─────────────────────────────────────────────────
describe('retry job and login guard', () => {
  test('pending edits are resent with the account login number and marked synced', async () => {
    db.execute.mockImplementation(async (sql) => {
      if (/asmx_sync_status = 'pending' AND p\.patient_id_ref/.test(sql)) return [[{ patient_id: 561, account_mobile: '9876543210' }]];
      if (/SELECT patient_id, patient_id_ref/.test(sql)) return [[PATIENT]];
      return [{ affectedRows: 1 }];
    });
    expect(await patientSync.retryPendingPatientUpdates()).toBe(1);
    expect(sentJson().mobile_no).toBe('9876543210');
    expect(statusWrites()).toEqual(['synced']);
  });

  test('a refused retry is marked failed; ASMX down stays pending', async () => {
    replies.push([200, asmxXml(JSON.stringify({ status: 'failure', msg: 'Patient not found' }))]);
    expect(await patientSync.sendPatientUpdate(561, { mobile: MOBILE })).toBe('failed');
    replies.push([503, '']);
    expect(await patientSync.sendPatientUpdate(561, { mobile: MOBILE })).toBe('pending');
  });

  test('pendingPatientIds: the ids the login copy must leave alone; empty before the migration', async () => {
    db.execute.mockResolvedValueOnce([[{ patient_id: 561 }, { patient_id: '563' }]]);
    expect([...(await patientSync.pendingPatientIds(7))]).toEqual([561, 563]);
    db.execute.mockRejectedValueOnce(new Error("Unknown column 'asmx_sync_status'"));
    expect((await patientSync.pendingPatientIds(7)).size).toBe(0);
  });
});
