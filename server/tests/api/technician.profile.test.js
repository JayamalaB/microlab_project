// Technician Profile: Today's Summary counts. Editing: technician.profileUpdate.test.js.
jest.mock('../../config/db');
jest.mock('../../socket/bookingSocket', () => ({
  forceTechnicianOffline: jest.fn(), unassignAndRedispatch: jest.fn(),
}));
jest.mock('../../services/technicianBranches', () => ({ getTechnicianBranches: jest.fn().mockResolvedValue([]) }));
jest.mock('../../utils/sms');
jest.mock('../../utils/dbLogger');

const db = require('../../config/db');
const technicianController = require('../../controllers/technicianController');

const mockRes = () => ({ json: jest.fn(), status: jest.fn().mockReturnThis() });

beforeEach(() => {
  jest.clearAllMocks();
  db.execute.mockReset().mockResolvedValue([[], {}]);
});

describe("getProfile Today's Summary", () => {
  test('counts per booking like History, leaves out cancelled, Completed = handed to lab or later', async () => {
    db.execute
      .mockResolvedValueOnce([[{ user_name: 'Nirosh', technician_id: 7 }]])
      .mockResolvedValueOnce([[{ assigned_today: 2, completed_today: 1, pending_today: 1, total_done: 9 }]]);
    const res = mockRes();
    await technicianController.getProfile({ params: { technicianId: '7' } }, res);

    const [sql, params] = db.execute.mock.calls[1];
    expect(sql).not.toContain('visit_group_id');
    expect(sql).toContain("'handed_to_lab_pending'");
    expect(sql).not.toContain("'sample_collected'");
    expect(sql).not.toContain("'collection_started'");
    expect(sql).toContain("<> 'cancelled'");
    expect(sql).toContain('BETWEEN ? AND ?');
    expect(params[2]).toBe(params[3]); // no period → today only
    expect(res.json).toHaveBeenCalledWith(expect.objectContaining({
      success: true,
      stats: expect.objectContaining({
        assigned_today: 2, completed_today: 1, pending_today: 1, total_done: 9,
        rescheduled: 0, period: 'today',
      }),
    }));
  });

  test('period filter uses its date range and counts reschedules', async () => {
    db.execute
      .mockResolvedValueOnce([[{ user_name: 'Nirosh', technician_id: 7 }]])
      .mockResolvedValueOnce([[{ assigned_today: 5, completed_today: 4, pending_today: 1, total_done: 9 }]])
      .mockResolvedValueOnce([[{ n: 2 }]]);
    const res = mockRes();
    await technicianController.getProfile({ params: { technicianId: '7' }, query: { period: 'last_month' } }, res);

    const { from, to } = technicianController._summaryRange('last_month');
    expect(db.execute.mock.calls[1][1]).toEqual(['7', '7', from, to]);
    // Rescheduled is counted by the appointment date it moved FROM (History's rule).
    expect(db.execute.mock.calls[2][0]).toContain('ip_booking_reschedules');
    expect(db.execute.mock.calls[2][0]).toContain('r.old_date BETWEEN');
    expect(db.execute.mock.calls[2][1]).toEqual(['7', from, to]);
    expect(res.json).toHaveBeenCalledWith(expect.objectContaining({
      stats: expect.objectContaining({ rescheduled: 2, period: 'last_month', from, to }),
    }));
  });

  test('without the reschedule table the count is 0, not an error', async () => {
    db.execute
      .mockResolvedValueOnce([[{ user_name: 'Nirosh', technician_id: 7 }]])
      .mockResolvedValueOnce([[{ assigned_today: 0, completed_today: 0, pending_today: 0, total_done: 0 }]])
      .mockRejectedValueOnce(Object.assign(new Error('no table'), { code: 'ER_NO_SUCH_TABLE' }));
    const res = mockRes();
    await technicianController.getProfile({ params: { technicianId: '7' }, query: { period: 'this_week' } }, res);
    expect(res.status).not.toHaveBeenCalled();
    expect(res.json).toHaveBeenCalledWith(expect.objectContaining({
      stats: expect.objectContaining({ rescheduled: 0 }),
    }));
  });
});

describe('summary date ranges (IST, weeks Mon–Sun)', () => {
  // Wed 18 Nov 2026, 10:00 IST
  const now = new Date('2026-11-18T04:30:00Z');
  test.each([
    ['all',        '2000-01-01', '2999-12-31'],
    ['today',      '2026-11-18', '2026-11-18'],
    ['tomorrow',   '2026-11-19', '2026-11-19'],
    ['yesterday',  '2026-11-17', '2026-11-17'],
    ['this_week',  '2026-11-16', '2026-11-18'],
    ['last_week',  '2026-11-09', '2026-11-15'],
    ['this_month', '2026-11-01', '2026-11-18'],
    ['last_month', '2026-10-01', '2026-10-31'],
    ['bogus',      '2026-11-18', '2026-11-18'],
  ])('%s → %s..%s', (period, from, to) => {
    expect(technicianController._summaryRange(period, now)).toEqual({ from, to });
  });

  test('last month in January is December of last year', () => {
    expect(technicianController._summaryRange('last_month', new Date('2027-01-10T06:00:00Z')))
      .toEqual({ from: '2026-12-01', to: '2026-12-31' });
  });

  test('late evening UTC is already the next day in IST', () => {
    // 20:00 UTC on Sun 22 Nov = 01:30 IST Mon 23 Nov
    expect(technicianController._summaryRange('today', new Date('2026-11-22T20:00:00Z')))
      .toEqual({ from: '2026-11-23', to: '2026-11-23' });
  });
});

describe('yesterday', () => {
  test('on the 1st of a month it is the last day of the previous month', () => {
    expect(technicianController._summaryRange('yesterday', new Date('2027-01-01T06:00:00Z')))
      .toEqual({ from: '2026-12-31', to: '2026-12-31' });
  });
});
