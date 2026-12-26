class TechnicianBooking {
  final String id;
  final String? bookingRef;
  final int? patientId;
  final String customerName;
  final String customerPhone;
  final String address;
  final String city;
  final String pincode;
  final DateTime date;
  final String timeSlot;
  final List<String> testNames;
  final String mode;
  final String status;
  final bool isVip;
  final bool docRequired;
  final bool docVerified;
  final double serviceChargePaid;
  final double testsTotal;
  final double amountPaid;
  final String paymentStatus;
  final DateTime? assignedAt;
  final String? visitGroupId;
  // Navigation fields — populated for socket-assigned bookings
  final double? patientLat;
  final double? patientLng;
  final String hospital;
  final String? referenceNo;
  final String? collectionNotes;
  // History "Rescheduled" rows only: where the customer moved the booking to
  // (date/timeSlot above are the old appointment this technician had).
  final DateTime? rescheduledToDate;
  final String? rescheduledToSlot;
  final DateTime? rescheduledAt;
  final String? rescheduledBy; // 'customer' | 'technician'

  TechnicianBooking({
    required this.id,
    this.bookingRef,
    this.referenceNo,
    this.patientId,
    required this.customerName,
    required this.customerPhone,
    required this.address,
    required this.city,
    required this.pincode,
    required this.date,
    required this.timeSlot,
    required this.testNames,
    required this.mode,
    required this.status,
    this.isVip = false,
    this.docRequired = false,
    this.docVerified = false,
    this.serviceChargePaid = 99.0,
    this.testsTotal = 0.0,
    this.amountPaid = 0.0,
    this.paymentStatus = 'pending',
    this.assignedAt,
    this.visitGroupId,
    this.patientLat,
    this.patientLng,
    this.hospital = '',
    this.collectionNotes,
    this.rescheduledToDate,
    this.rescheduledToSlot,
    this.rescheduledAt,
    this.rescheduledBy,
  });

  /// The same booking with a new [status] — every other field kept. Rebuilding
  /// a booking by hand once dropped patientId, which hid the customer's
  /// prescription on Manage Booking (documents are listed per patient).
  TechnicianBooking withStatus(String status) => TechnicianBooking(
        id: id,
        bookingRef: bookingRef,
        referenceNo: referenceNo,
        patientId: patientId,
        customerName: customerName,
        customerPhone: customerPhone,
        address: address,
        city: city,
        pincode: pincode,
        date: date,
        timeSlot: timeSlot,
        testNames: testNames,
        mode: mode,
        status: status,
        isVip: isVip,
        docRequired: docRequired,
        docVerified: docVerified,
        serviceChargePaid: serviceChargePaid,
        testsTotal: testsTotal,
        amountPaid: amountPaid,
        paymentStatus: paymentStatus,
        assignedAt: assignedAt,
        visitGroupId: visitGroupId,
        patientLat: patientLat,
        patientLng: patientLng,
        hospital: hospital,
        collectionNotes: collectionNotes,
        rescheduledToDate: rescheduledToDate,
        rescheduledToSlot: rescheduledToSlot,
        rescheduledAt: rescheduledAt,
        rescheduledBy: rescheduledBy,
      );

  /// "Booking No. 10000122 · Ref No. 182154" — Booking No. = booking_ref
  /// (our number, used by the admin panel), Ref No. = reference_no (the lab
  /// system's bill number, set once synced). Whichever exist; '' when neither.
  String get numbersLabel {
    final no  = bookingRef?.trim() ?? '';
    final ref = referenceNo?.trim() ?? '';
    return [
      if (no.isNotEmpty) 'Booking No. $no',
      if (ref.isNotEmpty) 'Ref No. $ref',
    ].join('  ·  ');
  }
}
