// PUT /api/patients/:id — the customer edits a patient (Profile / Family Members).
// A patient already in ASMX is sent to ASMX FIRST (services/patientSync,
// mocked here — its own tests cover the sending) and saved only when ASMX
// says success. The Self profile keeps its mobile (the login number) and
// stays "Self".
jest.mock('../../config/db');
jest.mock('../../services/patientSync', () => ({
  sendBeforeSave:    jest.fn(async () => ({ ok: true, kind: 'success', message: null })),
  markEdited:        jest.fn(async () => {}),
  sendPatientUpdate: jest.fn(async () => 'synced'),
  pendingPatientIds: jest.fn(async () => new Set()),
  retryPendingPatientUpdates: jest.fn(async () => 0),
}));

const request = require('supertest');
const db      = require('../../config/db');
const patientSync = require('../../services/patientSync');
const { buildTestApp } = require('../helpers/testApp');
const { customerToken, primeAuthCheck } = require('../helpers/jwt');

const app   = buildTestApp('/api/patients', require('../../routes/patients'));
const token = customerToken({ userId: 4001, clientId: 2001, mobile: '9888888888' });

const BODY = {
  name: 'Anitha Kumar', mobile: '9888888888', gender: 'Female', location: 'Chennai',
  address: '123, MG Road, Chennai', relation: 'Self', date_of_birth: '1990-06-15', age: '35',
};

// db.query calls in order: current row, ip_users name, [Self: ip_users + ip_clients], UPDATE, saved row.
function mockPatient(current, saved) {
  db.query.mockReset().mockImplementation(async (sql) => {
    if (/SELECT patient_id, patient_id_ref, patient_mobile, patient_relation/.test(sql)) return [[current]];
    if (/SELECT user_name FROM ip_users/.test(sql)) return [[{ user_name: 'ANITHA KUMAR' }]];
    if (/^\s*UPDATE ip_patients/.test(sql)) return [{ affectedRows: 1 }];
    if (/AS name/.test(sql)) return [[saved]];
    return [{ affectedRows: 1 }];
  });
}
const put = (id, body) => request(app).put(`/api/patients/${id}`).set('Authorization', `Bearer ${token}`).send(body);
const updateParams = () => db.query.mock.calls.find(([sql]) => /^\s*UPDATE ip_patients/.test(sql))[1];
const anyWrite = () => db.query.mock.calls.some(([sql]) => /^\s*UPDATE (ip_patients|ip_users|ip_clients)/.test(sql));

beforeAll(() => { jest.spyOn(process.stdout, 'write').mockImplementation(() => true); });
beforeEach(() => {
  db.execute.mockReset().mockResolvedValue([[], {}]);
  patientSync.markEdited.mockClear(); patientSync.sendBeforeSave.mockClear();
  patientSync.sendBeforeSave.mockResolvedValue({ ok: true, kind: 'success', message: null });
});

test('a patient already in ASMX: sent first with the new details, then saved', async () => {
  mockPatient({ patient_id: 561, patient_id_ref: '010060588', patient_mobile: '9888888888', patient_relation: 'Self' },
              { patient_id: 561, patient_id_ref: '010060588', name: 'ANITHA KUMAR' });
  primeAuthCheck(db, token);
  const res = await put(561, BODY);
  expect(res.status).toBe(200);
  expect(res.body.asmxSync).toBe('synced');
  expect(patientSync.sendBeforeSave).toHaveBeenCalledWith(expect.objectContaining({
    patient_id: 561, patient_id_ref: '010060588', patient_name: 'Anitha Kumar',
    patient_dob: '1990-06-15', patient_relation: 'Self',
  }), '9888888888');
  expect(anyWrite()).toBe(true);
  expect(patientSync.markEdited).toHaveBeenCalledWith(561, 'customer');
});

test('ASMX refuses: nothing saved, the app gets ASMX\'s message', async () => {
  patientSync.sendBeforeSave.mockResolvedValueOnce({ ok: false, kind: 'refused', message: 'Patient not found' });
  mockPatient({ patient_id: 561, patient_id_ref: '010060588', patient_mobile: '9888888888', patient_relation: 'Self' },
              { patient_id: 561 });
  primeAuthCheck(db, token);
  const res = await put(561, BODY);
  expect(res.status).toBe(422);
  expect(res.body).toMatchObject({ success: false, message: 'Could not update: Patient not found' });
  expect(anyWrite()).toBe(false);
  expect(patientSync.markEdited).not.toHaveBeenCalled();
});

test('ASMX down: nothing saved, "try again"', async () => {
  patientSync.sendBeforeSave.mockResolvedValueOnce({ ok: false, kind: 'down', message: 'timeout' });
  mockPatient({ patient_id: 563, patient_id_ref: '010314135', patient_mobile: '9777777777', patient_relation: 'Spouse' },
              { patient_id: 563 });
  primeAuthCheck(db, token);
  const res = await put(563, { ...BODY, relation: 'Spouse', mobile: '9777777777' });
  expect(res.status).toBe(502);
  expect(res.body.message).toMatch(/try again/);
  expect(anyWrite()).toBe(false);
});

test('Self profile: mobile and relation are kept, whatever the app sends', async () => {
  mockPatient({ patient_id: 561, patient_id_ref: '010060588', patient_mobile: '9888888888', patient_relation: 'Self' },
              { patient_id: 561, patient_id_ref: '010060588' });
  primeAuthCheck(db, token);
  await put(561, { ...BODY, mobile: '9000000000', relation: 'Spouse' });
  const p = updateParams();
  expect(p[1]).toBe('9888888888');   // patient_mobile
  expect(p[8]).toBe('Self');         // patient_relation
  // ASMX gets the kept values too.
  expect(patientSync.sendBeforeSave.mock.calls[0][0]).toMatchObject({ patient_mobile: '9888888888', patient_relation: 'Self' });
});

test('family member: mobile and relation can change', async () => {
  mockPatient({ patient_id: 563, patient_id_ref: '010314135', patient_mobile: '9777777777', patient_relation: 'Spouse' },
              { patient_id: 563, patient_id_ref: '010314135' });
  primeAuthCheck(db, token);
  await put(563, { ...BODY, mobile: '9666666666', relation: 'Friend' });
  const p = updateParams();
  expect(p[1]).toBe('9666666666');
  expect(p[8]).toBe('Friend');
});

test('a patient not in ASMX yet: saved locally, nothing sent', async () => {
  mockPatient({ patient_id: 570, patient_id_ref: null, patient_mobile: '9555555555', patient_relation: 'Son' },
              { patient_id: 570, patient_id_ref: null });
  primeAuthCheck(db, token);
  const res = await put(570, { ...BODY, relation: 'Son', mobile: '9555555555' });
  expect(res.status).toBe(200);
  expect(res.body.asmxSync).toBe('local');
  expect(patientSync.sendBeforeSave).not.toHaveBeenCalled();
});
