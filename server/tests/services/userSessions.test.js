// services/userSessions.js — one login session per user per role, so one
// mobile number can be logged in to the customer and technician apps at once.
jest.mock('../../config/db');
const db       = require('../../config/db');
const request  = require('supertest');
const sessions = require('../../services/userSessions');
const { buildTestApp } = require('../helpers/testApp');
const { customerToken, technicianToken } = require('../helpers/jwt');

const missingTable = () =>
  Object.assign(new Error("Table 'ip_user_sessions' doesn't exist"), { code: 'ER_NO_SUCH_TABLE' });

beforeEach(() => {
  db.execute.mockReset().mockResolvedValue([[], {}]);
  db.query.mockReset().mockResolvedValue([[], {}]);
  sessions._resetForTests();
});

describe('roles', () => {
  test('technician stays technician; anything else is the customer app', () => {
    expect(sessions.roleOf('technician')).toBe('technician');
    expect(sessions.roleOf('customer')).toBe('customer');
    expect(sessions.roleOf('patient')).toBe('customer');
    expect(sessions.roleOf(undefined)).toBe('customer');
  });

  test('role of a token', () => {
    expect(sessions.roleOfToken({ role: 'technician', userId: 1 })).toBe('technician');
    expect(sessions.roleOfToken({ role: 'customer', user_id: 1 })).toBe('customer');
    expect(sessions.roleOfToken({ userId: 1 })).toBe('technician'); // no role: technician tokens carry userId
    expect(sessions.roleOfToken({ user_id: 1 })).toBe('customer');
  });
});

describe('isCurrentToken', () => {
  test("a technician token is checked against the technician session, not the customer one", async () => {
    db.execute.mockResolvedValueOnce([[{ user_auth_token: 'tech-token' }]]);
    const ok = await sessions.isCurrentToken({ role: 'technician', userId: 42 }, 'tech-token');
    expect(ok).toBe(true);
    const [sql, params] = db.execute.mock.calls[0];
    expect(sql).toMatch(/FROM ip_user_sessions WHERE user_id = \? AND role = \?/);
    expect(params).toEqual([42, 'technician']);
  });

  test('a token replaced by a newer login of the same app is rejected', async () => {
    db.execute.mockResolvedValueOnce([[{ user_auth_token: 'newer-token' }]]);
    expect(await sessions.isCurrentToken({ role: 'customer', user_id: 42 }, 'old-token')).toBe(false);
  });

  test('a logged-out session (row with no token) is rejected without looking at ip_users', async () => {
    db.execute.mockResolvedValueOnce([[{ user_auth_token: null }]]);
    expect(await sessions.isCurrentToken({ role: 'customer', user_id: 42 }, 'tok')).toBe(false);
    expect(db.execute).toHaveBeenCalledTimes(1);
  });

  test('no session row yet: falls back to the ip_users column', async () => {
    db.execute
      .mockResolvedValueOnce([[]])                              // no ip_user_sessions row
      .mockResolvedValueOnce([[{ user_auth_token: 'tok' }]]);   // ip_users
    expect(await sessions.isCurrentToken({ role: 'customer', user_id: 42 }, 'tok')).toBe(true);
    expect(db.execute.mock.calls[1][0]).toMatch(/FROM ip_users/);
  });

  test('without the table, uses the old single-session column on ip_users', async () => {
    db.execute
      .mockRejectedValueOnce(missingTable())
      .mockResolvedValueOnce([[{ user_auth_token: 'tok' }]]);
    expect(await sessions.isCurrentToken({ role: 'technician', userId: 42 }, 'tok')).toBe(true);
    expect(db.execute.mock.calls[1][0]).toMatch(/SELECT user_auth_token, user_active, deleted_at FROM ip_users WHERE user_id = \?/);
    expect(sessions.dualRoleEnabled()).toBe(false);

    // Stays in legacy mode (no retry of the missing table on every request).
    db.execute.mockResolvedValueOnce([[{ user_auth_token: 'tok' }]]);
    await sessions.isCurrentToken({ role: 'technician', userId: 42 }, 'tok');
    expect(db.execute.mock.calls[2][0]).toMatch(/FROM ip_users/);
  });

  test('a deactivated account (user_active = 0) is rejected even with the current token', async () => {
    db.execute.mockResolvedValueOnce([[{ user_auth_token: 'tok', user_active: 0, deleted_at: null }]]);
    expect(await sessions.isCurrentToken({ role: 'customer', user_id: 42 }, 'tok')).toBe(false);
    expect(db.execute.mock.calls[0][0]).toMatch(/user_active/);
  });

  test('an active account with the current token is accepted', async () => {
    db.execute.mockResolvedValueOnce([[{ user_auth_token: 'tok', user_active: 1, deleted_at: null }]]);
    expect(await sessions.isCurrentToken({ role: 'technician', userId: 42 }, 'tok')).toBe(true);
  });

  test('a soft-deleted account (deleted_at set) is rejected', async () => {
    db.execute.mockResolvedValueOnce([[{ user_auth_token: 'tok', user_active: 1, deleted_at: new Date() }]]);
    expect(await sessions.isCurrentToken({ role: 'customer', user_id: 42 }, 'tok')).toBe(false);
  });

  test('legacy ip_users fallback also refuses a deactivated account', async () => {
    db.execute
      .mockResolvedValueOnce([[]])
      .mockResolvedValueOnce([[{ user_auth_token: 'tok', user_active: 0 }]]);
    expect(await sessions.isCurrentToken({ role: 'customer', user_id: 42 }, 'tok')).toBe(false);
  });

  test('other database errors are not hidden', async () => {
    db.execute.mockRejectedValueOnce(new Error('connection lost'));
    await expect(sessions.isCurrentToken({ role: 'customer', user_id: 1 }, 't')).rejects.toThrow('connection lost');
  });
});

describe('writes', () => {
  test('saveLogin stores the login under its own role', async () => {
    const expiry = new Date();
    await sessions.saveLogin(42, 'technician', 'tok', expiry);
    const [sql, params] = db.query.mock.calls[0];
    expect(sql).toMatch(/INSERT INTO ip_user_sessions/);
    expect(sql).toMatch(/ON DUPLICATE KEY UPDATE/);
    expect(params).toEqual([42, 'technician', 'tok', expiry]);
  });

  test('clearLogin ends only that role', async () => {
    await sessions.clearLogin(42, 'customer');
    const [sql, params] = db.query.mock.calls[0];
    expect(sql).toMatch(/UPDATE ip_user_sessions[\s\S]*WHERE user_id = \? AND role = \?/);
    expect(params).toEqual([42, 'customer']);
  });

  test('clearTechnicianPushToken forgets the technician app token everywhere', async () => {
    await sessions.clearTechnicianPushToken(7);
    const sqls = db.query.mock.calls.map(([sql]) => sql);
    expect(sqls).toHaveLength(3);
    // ip_users mirror: only when it is this technician's token (customer token kept).
    expect(sqls[0]).toMatch(/SET u\.user_notification_token = NULL/);
    expect(sqls[0]).toMatch(/u\.user_notification_token = s\.fcm_token OR u\.user_notification_token = tll\.fcm_token/);
    expect(sqls[1]).toMatch(/SET s\.fcm_token = NULL[\s\S]*s\.role = 'technician'/);
    expect(sqls[2]).toMatch(/UPDATE ip_technician_live_location SET fcm_token = NULL/);
    db.query.mock.calls.forEach(([, params]) => expect(params).toEqual([7]));
  });

  test('clearTechnicianPushToken without the table clears the ip_users token and live location', async () => {
    db.query.mockRejectedValueOnce(missingTable());
    await sessions.clearTechnicianPushToken(7);
    const sqls = db.query.mock.calls.map(([sql]) => sql);
    expect(sqls[1]).toMatch(/SET u\.user_notification_token = NULL\s+WHERE t\.technician_id = \?$/);
    expect(sqls.some((s) => /ip_user_sessions/.test(s) && s !== sqls[0])).toBe(false);
    expect(sqls[sqls.length - 1]).toMatch(/ip_technician_live_location SET fcm_token = NULL/);
  });

  test('writes are skipped quietly without the table', async () => {
    db.query.mockRejectedValueOnce(missingTable());
    await expect(sessions.saveFcmToken(42, 'customer', 'fcm')).resolves.toBeUndefined();
  });

  test('closeCustomerSide reports false without the table, so the caller deletes as before', async () => {
    db.query.mockRejectedValueOnce(missingTable());
    expect(await sessions.closeCustomerSide(42)).toBe(false);
  });
});

describe('middleware/auth.js uses the token\'s own role', () => {
  const authRoutes = require('../../routes/auth');
  const app = buildTestApp('/api/auth', authRoutes);

  test('a customer request is checked against the customer session', async () => {
    const token = customerToken({ userId: 42 });
    db.execute.mockResolvedValueOnce([[{ user_auth_token: token }]]);
    db.query.mockResolvedValue([{ affectedRows: 1 }]);

    const res = await request(app).post('/api/auth/fcm-token')
      .set('Authorization', `Bearer ${token}`).send({ token: 'fcm-1' });

    expect(res.status).toBe(200);
    expect(db.execute.mock.calls[0][1]).toEqual([42, 'customer']);
    // The push token is stored for the customer app.
    const save = db.query.mock.calls.find(c => /INSERT INTO ip_user_sessions \(user_id, role, fcm_token\)/.test(c[0]));
    expect(save[1]).toEqual([42, 'customer', 'fcm-1']);
  });

  test('a technician request is checked against the technician session', async () => {
    const token = technicianToken({ userId: 501 });
    db.execute.mockResolvedValueOnce([[{ user_auth_token: token }]]);

    const res = await request(app).post('/api/auth/fcm-token')
      .set('Authorization', `Bearer ${token}`).send({ token: 'fcm-2' });

    expect(res.status).toBe(200);
    expect(db.execute.mock.calls[0][1]).toEqual([501, 'technician']);
  });
});

describe('deleteAccount on a number that is also a technician', () => {
  const authRoutes = require('../../routes/auth');
  const app = buildTestApp('/api/auth', authRoutes);

  test('closes the customer side and marks the patient rows inactive; user_active is kept for the technician app', async () => {
    const token = customerToken({ userId: 42 });
    const conn = fakeConnection();
    db.getConnection.mockResolvedValueOnce(conn);
    db.execute.mockResolvedValueOnce([[{ user_auth_token: token }]]);
    db.query
      .mockResolvedValueOnce([[{ technician_id: 7 }]])  // is a technician
      .mockResolvedValueOnce([[{ client_id: 910 }]]);   // the account's client_id

    const res = await request(app).delete('/api/auth/account')
      .set('Authorization', `Bearer ${token}`);

    expect(res.status).toBe(200);
    const calls = db.query.mock.calls;
    expect(calls.some(c => /closed_at = NOW\(\)/.test(c[0]))).toBe(true);
    expect(calls.find(c => /UPDATE ip_clients SET client_active = 0/.test(c[0]))[1]).toEqual([910]);
    expect(calls.find(c => /UPDATE ip_patients SET patient_active = 0/.test(c[0]))[0]).toMatch(/patient_relation = 'Self'/);
    expect(calls.some(c => /user_active = 0/.test(c[0]))).toBe(false);   // technician login keeps working
    expect(calls.some(c => /deleted_at = NOW\(\)/.test(c[0]))).toBe(false);
    expect(conn.commit).toHaveBeenCalled();
    expect(conn.release).toHaveBeenCalled();
  });

  test('without ip_user_sessions (legacy), a technician number is deactivated as a whole, as before', async () => {
    const token = customerToken({ userId: 46 });
    const techConn = fakeConnection();
    const mainConn = fakeConnection();
    db.getConnection.mockResolvedValueOnce(techConn).mockResolvedValueOnce(mainConn);
    db.execute.mockResolvedValueOnce([[{ user_auth_token: token }]]);
    db.query
      .mockResolvedValueOnce([[{ technician_id: 8 }]])   // is a technician
      .mockResolvedValueOnce([[{ client_id: 911 }]])
      .mockRejectedValueOnce(missingTable());            // closeCustomerSide: no table

    const res = await request(app).delete('/api/auth/account')
      .set('Authorization', `Bearer ${token}`);

    expect(res.status).toBe(200);
    expect(techConn.rollback).toHaveBeenCalled();         // nothing half-written
    expect(mainConn.commit).toHaveBeenCalled();
    expect(db.query.mock.calls.some(c => /UPDATE ip_users SET user_active = 0/.test(c[0]))).toBe(true);
  });

  // The transaction runs on a pooled connection; its queries go to db.query
  // so the assertions below see them in order.
  const fakeConnection = () => ({
    beginTransaction: jest.fn(async () => {}),
    query:            (...args) => db.query(...args),
    commit:           jest.fn(async () => {}),
    rollback:         jest.fn(async () => {}),
    release:          jest.fn(),
  });

  test('a customer-only number is set inactive (user_active = 0), not deleted — admin can reactivate', async () => {
    const token = customerToken({ userId: 43 });
    const conn = fakeConnection();
    db.getConnection.mockResolvedValueOnce(conn);
    db.execute.mockResolvedValueOnce([[{ user_auth_token: token }]]);
    db.query
      .mockResolvedValueOnce([[]])                     // not a technician
      .mockResolvedValueOnce([[{ client_id: 900 }]]);  // the account's client_id

    const res = await request(app).delete('/api/auth/account')
      .set('Authorization', `Bearer ${token}`);

    expect(res.status).toBe(200);
    const sqls = db.query.mock.calls.map(c => c[0]);
    expect(sqls.some(s => /SET user_active = 0/.test(s))).toBe(true);
    expect(sqls.some(s => /deleted_at = NOW\(\)/.test(s))).toBe(false);
    expect(conn.commit).toHaveBeenCalled();
    expect(conn.release).toHaveBeenCalled();
  });

  test('deactivates the same three tables as the admin panel: client, Self patient, user', async () => {
    const token = customerToken({ userId: 44 });
    db.getConnection.mockResolvedValueOnce(fakeConnection());
    db.execute.mockResolvedValueOnce([[{ user_auth_token: token }]]);
    db.query
      .mockResolvedValueOnce([[]])                     // not a technician
      .mockResolvedValueOnce([[{ client_id: 901 }]]);

    await request(app).delete('/api/auth/account').set('Authorization', `Bearer ${token}`);

    const calls   = db.query.mock.calls;
    const client  = calls.find(c => /UPDATE ip_clients SET client_active = 0/.test(c[0]));
    const patient = calls.find(c => /UPDATE ip_patients SET patient_active = 0/.test(c[0]));
    const user    = calls.find(c => /UPDATE ip_users SET user_active = 0/.test(c[0]));
    expect(client[1]).toEqual([901]);
    expect(patient[0]).toMatch(/patient_relation = 'Self'/);           // family members stay active
    expect(patient[1]).toEqual([901]);
    expect(user[0]).toMatch(/COALESCE\(user_type, 0\) NOT IN \(1, 2\)/); // admin logins keep access
    expect(user[0]).toMatch(/technician_active = 1/);                   // active technicians keep access
    expect(user[1]).toEqual([901]);
  });

  test('a failed update rolls the whole deactivation back', async () => {
    const token = customerToken({ userId: 45 });
    const conn = fakeConnection();
    db.getConnection.mockResolvedValueOnce(conn);
    db.execute.mockResolvedValueOnce([[{ user_auth_token: token }]]);
    db.query
      .mockResolvedValueOnce([[]])
      .mockResolvedValueOnce([[{ client_id: 902 }]])
      .mockRejectedValueOnce(new Error('lock wait timeout'));  // ip_clients update fails

    const res = await request(app).delete('/api/auth/account').set('Authorization', `Bearer ${token}`);

    expect(res.status).toBe(500);
    expect(conn.rollback).toHaveBeenCalled();
    expect(conn.commit).not.toHaveBeenCalled();
    expect(conn.release).toHaveBeenCalled();
  });
});
