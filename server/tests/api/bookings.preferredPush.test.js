// Customer picked a technician at checkout (createBooking / createFamilyBooking):
// the push goes through services/technicianPush (the technician app's own
// token), as 'preferred_assignment' so the app refreshes its booking list,
// and says when the job is: "Ref No. 183114 — RAJA · 30 Dec, 3:00 PM · Coimbatore".
jest.mock('../../config/db');
jest.mock('../../services/clientSync', () => ({ syncBookingToClient: jest.fn(), syncVisitCompletionToClient: jest.fn() }));
jest.mock('../../socket/bookingSocket', () => ({
  triggerScheduledDispatch: jest.fn(), freeTechnician: jest.fn(), unassignAndRedispatch: jest.fn(),
  stopDispatch: jest.fn(), endSearch: jest.fn(), redispatchBooking: jest.fn(), forceTechnicianOffline: jest.fn(),
}));
jest.mock('../../services/technicianPush', () => ({ sendToTechnician: jest.fn().mockResolvedValue({ sent: true }) }));
jest.mock('../../utils/dbLogger');

const db = require('../../config/db');
const { sendToTechnician } = require('../../services/technicianPush');
const { _notifyPreferredAssignment } = require('../../controllers/bookingController');

const row = { reference_no: '183114', booking_ref: '10000412', city: 'Coimbatore',
  patient_name: 'KUMAR', slot_date: '30 Dec', slot_time: '03:00 PM' };

beforeEach(() => {
  jest.clearAllMocks();
  db.execute.mockReset().mockResolvedValue([[row]]);
});

test('single booking: technician-app push with Ref No., patient, date and time', async () => {
  await expect(_notifyPreferredAssignment(7, 412)).resolves.toEqual({ sent: true });
  expect(sendToTechnician).toHaveBeenCalledWith(7, {
    title: 'Booking Assigned 📋',
    body:  'You have been assigned booking Ref No. 183114 — KUMAR · 30 Dec, 3:00 PM · Coimbatore. Open the app to view.',
    data:  { type: 'preferred_assignment', source: 'customer', bookingId: 412, refLabel: 'Ref No. 183114' },
  });
});

test('family visit: one push, Ref No. instead of the internal group id, member count', async () => {
  await _notifyPreferredAssignment(7, 412, 3);
  const msg = sendToTechnician.mock.calls[0][1];
  expect(msg.body).toBe('You have been assigned family visit Ref No. 183114 (3 members) — KUMAR · 30 Dec, 3:00 PM · Coimbatore. Open the app to view.');
  expect(msg.data.type).toBe('preferred_assignment'); // the app refreshes its list
});

test('before the lab numbers it, the Admin No. is used; missing details are left out', async () => {
  db.execute.mockResolvedValue([[{ booking_ref: '10000412', patient_name: 'KUMAR', slot_date: '30 Dec' }]]);
  await _notifyPreferredAssignment(7, 412);
  expect(sendToTechnician.mock.calls[0][1].body)
    .toBe('You have been assigned booking Admin No. 10000412 — KUMAR · 30 Dec. Open the app to view.');
});

test('no booking id: nothing sent', async () => {
  await expect(_notifyPreferredAssignment(7, undefined)).resolves.toEqual({ sent: false, reason: 'no booking' });
  expect(sendToTechnician).not.toHaveBeenCalled();
});
