-- Audit trail columns for ip_booking_items
-- Records who added or soft-deleted each test/package line.
-- Safe to run twice (IF NOT EXISTS).

ALTER TABLE ip_booking_items
  ADD COLUMN IF NOT EXISTS added_by_role      ENUM('customer','technician','admin') NULL AFTER final_price,
  ADD COLUMN IF NOT EXISTS added_by_user_id   INT                                  NULL AFTER added_by_role,
  ADD COLUMN IF NOT EXISTS removed_at         DATETIME                             NULL AFTER added_by_user_id,
  ADD COLUMN IF NOT EXISTS removed_by_role    ENUM('customer','technician','admin') NULL AFTER removed_at,
  ADD COLUMN IF NOT EXISTS removed_by_user_id INT                                  NULL AFTER removed_by_role;
