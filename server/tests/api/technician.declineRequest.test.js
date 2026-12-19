// POST /api/technicians/bookings/:bookingId/decline — the Decline button on the
// booking-request notification, pressed without opening the app
// (technicianController.declineBookingRequest → bookingSocket.declineOffer).
jest.mock('../../config/db');
jest.mock('../../socket/bookingSocket', () => ({
  declineOffer: jest.fn(),
  forceTechnicianOffline: jest.fn(),
  unassignAndRedispatch: jest.fn(),
}));
const { declineOffer } = require('../../socket/bookingSocket');
const technicianController = require('../../controllers/technicianController');

const mockRes = () => ({ json: jest.fn(), status: jest.fn().mockReturnThis() });
const req = (bookingId) => ({ user: { id: 4301 }, params: { bookingId } });

beforeEach(() => {
  jest.clearAllMocks();
  jest.spyOn(console, 'log').mockImplementation(() => {});
  jest.spyOn(console, 'error').mockImplementation(() => {});
});

test('declines for the logged-in technician and reports whether the search moved on', async () => {
  declineOffer.mockResolvedValue({ found: true, moved: true });
  const res = mockRes();
  await technicianController.declineBookingRequest(req('73051'), res);
  expect(declineOffer).toHaveBeenCalledWith(73051, 4301, { fromNotification: true });
  expect(res.json).toHaveBeenCalledWith({ success: true, moved: true });
});

test('a late decline (offer already moved on) is still OK, moved=false', async () => {
  declineOffer.mockResolvedValue({ found: true, moved: false });
  const res = mockRes();
  await technicianController.declineBookingRequest(req('73051'), res);
  expect(res.json).toHaveBeenCalledWith({ success: true, moved: false });
});

test('no request for this technician on the booking: 404', async () => {
  declineOffer.mockResolvedValue({ found: false, moved: false });
  const res = mockRes();
  await technicianController.declineBookingRequest(req('73051'), res);
  expect(res.status).toHaveBeenCalledWith(404);
});

test('bad booking id: 400, nothing declined', async () => {
  const res = mockRes();
  await technicianController.declineBookingRequest(req('abc'), res);
  expect(res.status).toHaveBeenCalledWith(400);
  expect(declineOffer).not.toHaveBeenCalled();
});

test('server error: 500', async () => {
  declineOffer.mockRejectedValue(new Error('db down'));
  const res = mockRes();
  await technicianController.declineBookingRequest(req('73051'), res);
  expect(res.status).toHaveBeenCalledWith(500);
});
