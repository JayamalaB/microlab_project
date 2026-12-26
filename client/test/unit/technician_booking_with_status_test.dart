import 'package:flutter_test/flutter_test.dart';
import 'package:microlab/models/technician_booking.dart';

// Manage Booking lists prescriptions per patient: a copy that loses
// patientId hides the customer's upload. withStatus must keep every field.
void main() {
  test('withStatus changes only the status', () {
    final b = TechnicianBooking(
      id: '411', bookingRef: '10000325', referenceNo: '184330', patientId: 344,
      customerName: 'JOHN DOE', customerPhone: '9000000000', address: 'Addr',
      city: 'Coimbatore', pincode: '641001', date: DateTime(2026, 12, 24),
      timeSlot: '12:30 PM', testNames: const ['Home Collection'],
      mode: 'Home Collection', status: 'Confirmed', docRequired: true,
      amountPaid: 675, paymentStatus: 'paid', visitGroupId: 'VG1',
      patientLat: 11.0, patientLng: 76.9, hospital: 'Lab', collectionNotes: 'Gate 2',
    );
    final c = b.withStatus('Journey Started');
    expect(c.status, 'Journey Started');
    expect(c.patientId, 344);
    expect(c.visitGroupId, 'VG1');
    expect(c.docRequired, isTrue);
    expect(c.paymentStatus, 'paid');
    expect(c.amountPaid, 675);
    expect(c.collectionNotes, 'Gate 2');
    expect(c.bookingRef, '10000325');
    expect(c.referenceNo, '184330');
    expect(c.patientLat, 11.0);
  });
}
