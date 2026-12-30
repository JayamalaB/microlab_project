jest.mock('../../config/db');
const db = require('../../config/db');
const assignHistory = require('../../services/assignHistory');

const badField = () => Object.assign(new Error("Unknown column 'changed_by_role' in 'field list'"), { code: 'ER_BAD_FIELD_ERROR' });

describe('assignHistory', () => {
  beforeEach(() => {
    assignHistory._resetForTests();
    db.execute.mockReset();
    db.execute.mockResolvedValue([{ affectedRows: 1 }, {}]);
    jest.spyOn(console, 'error').mockImplementation(() => {});
    jest.spyOn(console, 'warn').mockImplementation(() => {});
  });
  afterEach(() => jest.restoreAllMocks());

  test("logCreated: one 'created' / 'pending' row per booking, by the customer (role customer)", async () => {
    db.execute.mockResolvedValueOnce([{ affectedRows: 3 }, {}]);
    const n = await assignHistory.logCreated([501, 502, 503, 502], 231);
    expect(n).toBe(3);
    const [sql, params] = db.execute.mock.calls[0];
    expect(sql).toMatch(/INSERT INTO ip_booking_assign_history/);
    expect(sql).toMatch(/changed_by, changed_by_role, changed_at/);
    expect(sql).toMatch(/IF\(b\.visit_group_id IS NOT NULL, ' \(family visit\)', ''\)/);
    expect(params).toEqual(['Booking created from customer mobile app', 'created', 231, 'customer', 501, 502, 503]);
    expect(params).not.toContain('booking'); // the admin panel's "chosen while booking"
  });

  test('logCreated does nothing without booking ids', async () => {
    expect(await assignHistory.logCreated([], 231)).toBe(0);
    expect(db.execute).not.toHaveBeenCalled();
  });

  test("logAssigned 'preferred': the technician, by the customer (role customer)", async () => {
    await assignHistory.logAssigned([601], {
      technicianId: 6, technicianName: 'NiroshKumar', source: 'preferred', changedByUserId: 231,
    });
    const [sql, params] = db.execute.mock.calls[0];
    expect(sql).toMatch(/'technician_assigned'/);
    expect(sql).toMatch(/NOT EXISTS/); // latest row already this technician → skipped
    expect(params).toEqual([6, 'NiroshKumar', 'Preferred technician chosen by customer (mobile app)', 'preferred',
      231, 6, 'customer', 601, 6]);
  });

  test("logAssigned 'accept': by the technician's login user (role technician)", async () => {
    await assignHistory.logAssigned([701, 702], { technicianId: '6', technicianName: '', source: 'accept' });
    const [sql, params] = db.execute.mock.calls[0];
    expect(sql).toMatch(/COALESCE\(\?, \(SELECT t\.user_id FROM ip_technicians t WHERE t\.technician_id = \?/);
    expect(params).toEqual([6, null, 'Accepted via dispatch (technician mobile app)', 'accept',
      null, 6, 'technician', 701, 702, 6]);
  });

  test('logAssigned does nothing without a technician', async () => {
    expect(await assignHistory.logAssigned([701], { technicianId: null, source: 'accept' })).toBe(0);
    expect(db.execute).not.toHaveBeenCalled();
  });

  test('migration not run yet: the row is written without the role, and stays so', async () => {
    db.execute.mockRejectedValueOnce(badField());
    expect(await assignHistory.logCreated([501], 231)).toBe(1);
    expect(db.execute.mock.calls[1][0]).not.toMatch(/changed_by_role/);
    expect(db.execute.mock.calls[1][1]).toEqual(['Booking created from customer mobile app', 'created', 231, 501]);

    await assignHistory.logAssigned([601], { technicianId: 6, source: 'accept' });
    expect(db.execute).toHaveBeenCalledTimes(3); // no second failed try
    expect(db.execute.mock.calls[2][0]).not.toMatch(/changed_by_role/);
    expect(console.warn).toHaveBeenCalledTimes(1);
  });

  test('a failed write is logged, never thrown', async () => {
    db.execute.mockRejectedValueOnce(new Error('boom'));
    await expect(assignHistory.logCreated([1], 2)).resolves.toBe(0);
    db.execute.mockRejectedValueOnce(new Error('boom'));
    await expect(assignHistory.logAssigned([1], { technicianId: 6, source: 'accept' })).resolves.toBe(0);
    expect(console.error).toHaveBeenCalledTimes(2);
  });
});
