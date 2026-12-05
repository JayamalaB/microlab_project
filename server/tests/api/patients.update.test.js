// PUT /api/patients/:id — the customer edits a patient (Profile / Family Members).
// The edit is saved, then sent to ASMX in the background (services/patientSync,
// mocked here — its own tests cover the sending). The Self profile keeps its
// mobile (the login number) and stays "Self".
jest.mock('../../config/db');
jest.mock('../../services/patientSync', () => ({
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
    if (/SELECT patient_id, patient_mobile, patient_relation/.test(sql)) return [[current]];
    if (/SELECT user_name FROM ip_users/.test(sql)) return [[{ user_name: 'ANITHA KUMAR' }]];
    if (/^\s*UPDATE ip_patients/.test(sql)) return [{ affectedRows: 1 }];
    if (/AS name/.test(sql)) return [[saved]];
    return [{ affectedRows: 1 }];
  });
}
const put = (id, body) => request(app).put(`/api/patients/${id}`).set('Authorization', `Bearer ${token}`).send(body);
const updateParams = () => db.query.mock.calls.find(([sql]) => /^\s*UPDATE ip_patients/.test(sql))[1];

beforeAll(() => { jest.spyOn(process.stdout, 'write').mockImplementation(() => true); });
beforeEach(() => {
  db.execute.mockReset().mockResolvedValue([[], {}]);
  patientSync.markEdited.mockClear(); patientSync.sendPatientUpdate.mockClear();
});

test('a patient already in ASMX: saved, marked customer-edited, sent to ASMX in the background', async () => {
  mockPatient({ patient_id: 561, patient_mobile: '9888888888', patient_relation: 'Self' },
              { patient_id: 561, patient_id_ref: '010060588', name: 'ANITHA KUMAR' });
  primeAuthCheck(db, token);
  const res = await put(561, BODY);
  expect(res.status).toBe(200);
  expect(res.body.asmxSync).toBe('pending');
  expect(patientSync.markEdited).toHaveBeenCalledWith(561, 'customer');
  expect(patientSync.sendPatientUpdate).toHaveBeenCalledWith(561, { mobile: '9888888888', type: 'customer' });
});

test('Self profile: mobile and relation are kept, whatever the app sends', async () => {
  mockPatient({ patient_id: 561, patient_mobile: '9888888888', patient_relation: 'Self' },
              { patient_id: 561, patient_id_ref: '010060588' });
  primeAuthCheck(db, token);
  await put(561, { ...BODY, mobile: '9000000000', relation: 'Spouse' });
  const p = updateParams();
  expect(p[1]).toBe('9888888888');   // patient_mobile
  expect(p[8]).toBe('Self');         // patient_relation
});

test('family member: mobile and relation can change', async () => {
  mockPatient({ patient_id: 563, patient_mobile: '9777777777', patient_relation: 'Spouse' },
              { patient_id: 563, patient_id_ref: '010314135' });
  primeAuthCheck(db, token);
  await put(563, { ...BODY, mobile: '9666666666', relation: 'Friend' });
  const p = updateParams();
  expect(p[1]).toBe('9666666666');
  expect(p[8]).toBe('Friend');
});

test('a patient not in ASMX yet: reply says local; the sync is still called so it logs LOCAL (it sends nothing)', async () => {
  mockPatient({ patient_id: 570, patient_mobile: '9555555555', patient_relation: 'Son' },
              { patient_id: 570, patient_id_ref: null });
  primeAuthCheck(db, token);
  const res = await put(570, { ...BODY, relation: 'Son', mobile: '9555555555' });
  expect(res.body.asmxSync).toBe('local');
  expect(patientSync.sendPatientUpdate).toHaveBeenCalledWith(570, { mobile: '9888888888', type: 'customer' });
});
