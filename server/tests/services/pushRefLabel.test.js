// The booking number shown in push notifications (services/customerPush.js):
// the lab's reference_no ("Ref No. 183114"), or our Admin No. before the
// booking has synced — never the internal booking_id.
jest.mock('../../config/db');
jest.mock('../../config/firebase', () => ({ messaging: { send: jest.fn().mockResolvedValue('id') } }));
jest.mock('../../utils/dbLogger');
const db = require('../../config/db');
const { messaging } = require('../../config/firebase');
const { refLabelOf, refLabel, withRef, sendToBookingOwner } = require('../../services/customerPush');
const fs = require('fs');

beforeEach(() => {
  db.execute.mockReset();
  messaging.send.mockClear();
  jest.spyOn(fs, 'appendFileSync').mockImplementation(() => {});
  jest.spyOn(process.stdout, 'write').mockImplementation(() => true);
});
afterEach(() => jest.restoreAllMocks());

describe('refLabelOf', () => {
  test('the lab reference number first', () => {
    expect(refLabelOf({ reference_no: '183114', booking_ref: '10000122' })).toBe('Ref No. 183114');
  });
  test('Admin No. before the lab sync', () => {
    expect(refLabelOf({ reference_no: null, booking_ref: '10000122' })).toBe('Admin No. 10000122');
    expect(refLabelOf({ reference_no: '  ', booking_ref: '10000122' })).toBe('Admin No. 10000122');
  });
  test('null when neither is known', () => {
    expect(refLabelOf({})).toBeNull();
    expect(refLabelOf(null)).toBeNull();
  });
});

describe('withRef', () => {
  test('adds the number to the end of the message', () => {
    expect(withRef('Your phlebotomist has arrived at your location.', { reference_no: '183114' }))
      .toBe('Your phlebotomist has arrived at your location. Ref No. 183114');
  });
  test('leaves a message that already names the booking', () => {
    const body = 'Your phlebotomist moved booking Ref No. 183114 to 6 Dec, 11:00 AM.';
    expect(withRef(body, { reference_no: '183114' })).toBe(body);
  });
  test('unchanged when no number is known', () => {
    expect(withRef('Hello.', {})).toBe('Hello.');
  });
});

describe('refLabel (by booking id)', () => {
  test('looks the booking up', async () => {
    db.execute.mockResolvedValueOnce([[{ reference_no: '183114', booking_ref: '10000122' }]]);
    expect(await refLabel(900)).toBe('Ref No. 183114');
  });
  test('empty on a database error — never blocks a push', async () => {
    db.execute.mockRejectedValueOnce(new Error('db down'));
    expect(await refLabel(900)).toBe('');
  });
});

describe('sendToBookingOwner', () => {
  test('the customer push carries the Ref No.', async () => {
    db.execute.mockResolvedValueOnce([[{
      user_notification_token: 'tok', user_mobile_no: '9000000001', client_id: 10,
      reference_no: '183114', booking_ref: '10000122',
    }]]);
    await sendToBookingOwner(900, 'Phlebotomist Arrived 📍', 'Your phlebotomist has arrived at your location.');
    expect(messaging.send).toHaveBeenCalledWith(expect.objectContaining({
      notification: { title: 'Phlebotomist Arrived 📍', body: 'Your phlebotomist has arrived at your location. Ref No. 183114' },
    }));
  });
});
