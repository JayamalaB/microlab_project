-- Customer patient edits → Jayamala/ASMX "patient_update" (services/patientSync.js).
--
--   edited_via        who last edited the patient in our app: 'customer' (admin later)
--   asmx_sync_status  NULL    — not edited, or patient not in ASMX yet (no patient_id_ref)
--                     synced  — ASMX accepted the edit
--                     pending — not delivered yet; retried every 5 minutes, and the
--                               login copy from ASMX leaves this patient alone
--                     failed  — ASMX refused it (see ip_asmx_logs, endpoint PatientUpdate)
--   asmx_synced_at    when ASMX last accepted an edit
--
-- Safe to run once. The server works before it is run (edits just aren't tracked).

ALTER TABLE ip_patients
  ADD COLUMN edited_via       VARCHAR(20) NULL DEFAULT NULL,
  ADD COLUMN asmx_sync_status VARCHAR(10) NULL DEFAULT NULL,
  ADD COLUMN asmx_synced_at   DATETIME    NULL DEFAULT NULL,
  ADD INDEX idx_patients_asmx_sync (asmx_sync_status);
