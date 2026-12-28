-- Why a test on a visit was NOT collected.
--
-- When the technician marks "Sample Collected", every test must be either
-- collected (ip_booking_items.item_status = 'collected') or left pending WITH
-- a reason — e.g. "Patient refused", "Sample not collected", or their own text.
-- The reason is stored here; it is cleared again if the test is later ticked.
--
-- Safe to run more than once (IF NOT EXISTS). Until it is run, the app and server keep working: the
-- reason is just not saved and the server does not require it.
ALTER TABLE ip_booking_items
  ADD COLUMN IF NOT EXISTS pending_reason VARCHAR(255) NULL DEFAULT NULL AFTER collected_at;
