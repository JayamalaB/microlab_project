-- ip_booking_assign_history: who changed_by was acting as.
-- changed_by is only a user id, and one mobile number can be both a customer
-- and a technician, so the role is stored on each row.
--   customer   — created the booking / chose the preferred technician (server)
--   technician — accepted the offer (server)
--   admin      — manual assign / reassign (admin panel)
--   system     — rows with no user (admin panel: dispatch / earlier)
-- Safe to run twice. Run BEFORE uploading the server code that writes it
-- (the server still works without it: it then writes rows without the role).

ALTER TABLE ip_booking_assign_history
  ADD COLUMN IF NOT EXISTS changed_by_role VARCHAR(20) NULL AFTER changed_by;

-- Optional, for rows written before this column existed (server rows only;
-- the reason text identifies them):
-- UPDATE ip_booking_assign_history SET changed_by_role = 'customer'
--  WHERE changed_by_role IS NULL AND source IN ('booking', 'created', 'preferred')
--    AND reason LIKE '%customer mobile app%';
-- UPDATE ip_booking_assign_history SET changed_by_role = 'technician'
--  WHERE changed_by_role IS NULL AND source = 'accept'
--    AND reason LIKE 'Accepted via dispatch%';
-- UPDATE ip_booking_assign_history SET source = 'created'
--  WHERE source = 'booking' AND reason LIKE 'Booking created from customer mobile app%';
