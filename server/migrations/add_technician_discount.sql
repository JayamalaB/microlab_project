-- Technician on-site discount (Manage Booking → Discount card).
-- One ₹ discount per visit with a reason, given between Arrived and Sample
-- Collected; on a family visit it is split across the members' bookings.
--   technician_discount_amount — rupees, already taken OFF total_amount
--                                (bill before it = total_amount + this)
--   technician_discount_reason — the technician's reason (required)
--   technician_discount_by     — ip_technicians id who gave it
--   technician_discount_at     — when it was given
-- Kept apart from discount_amount / discount_reason, which hold the discount
-- given when the booking was made (admin / coupon).
-- Existing bookings get 0 / NULL, so nothing changes for them.
-- Run BEFORE restarting the server. Safe to run more than once.
ALTER TABLE ip_bookings
  ADD COLUMN IF NOT EXISTS technician_discount_amount DECIMAL(10,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS technician_discount_reason VARCHAR(255) NULL DEFAULT NULL,
  ADD COLUMN IF NOT EXISTS technician_discount_by     INT NULL DEFAULT NULL,
  ADD COLUMN IF NOT EXISTS technician_discount_at     DATETIME NULL DEFAULT NULL;
