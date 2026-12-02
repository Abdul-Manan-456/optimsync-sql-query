-- ============================================================================
-- MANUAL UPDATE / CREATE of one claim's records in optimsync_standard_schema
-- ============================================================================
--
-- WHAT:
--   Pushes the values of one public.encounter row back into the raw feed
--   tables (optimsync_standard_schema.*): claim, prescription, patient
--   (created if missing), fill and primary insurance. Then marks the pending
--   public.claim_changes rows as synced so the sync cron does not write the
--   reversal back over the fix.
--
-- IDS TO REPLACE WHEN REUSING (the values below are from the case this was
-- written for):
--   encounter id    25dcd99478a6070e42012b8e0c49abc3
--   claim id        1061ac94-7a7a-5de4-a172-80b8817b5dee  (also claim_changes.id)
--   prescription id 339c31bc-c017-5f16-b50f-a095d02ec235
--   patient id      59e707eb-8f77-5930-9373-698339aff375
--   prescriber id   d386924c-735e-5a91-b0d0-c1da5999506d
--   fill id         4cd7b6ce-535a-5e4e-bc9e-ce867aa279fa
--   Also case specific in step 1: type, status, date_submitted.
--   Expected counts (step 7 "UPDATE 3" in particular) are for this case too.
--
-- HOW:
--   Run the whole thing in one transaction. Check every row count against the
--   "expect" comment before COMMIT; ROLLBACK if any is wrong.
-- ============================================================================

BEGIN;

-- 1. Claim (expect UPDATE 1)
UPDATE optimsync_standard_schema.claims c
SET type           = 'B1',
    status         = 'P',
    message        = NULL,
    date_submitted = '2026-11-09 14:34:24.3+00',
    bin            = e.primary_bin,
    pcn            = e.primary_pcn,
    replied_total  = e.total_price_paid::numeric,
    replied_copay  = e.patient_pay::numeric,
    updated_at     = now()
FROM public.encounter e
WHERE e.id = '25dcd99478a6070e42012b8e0c49abc3'
  AND c.id = '1061ac94-7a7a-5de4-a172-80b8817b5dee';

-- 2. Prescription (expect UPDATE 1)
UPDATE optimsync_standard_schema.prescriptions p
SET patient_id    = '59e707eb-8f77-5930-9373-698339aff375',
    prescriber_id = 'd386924c-735e-5a91-b0d0-c1da5999506d',
    written_date  = e.written_date::date,
    updated_at    = now()
FROM public.encounter e
WHERE e.id = '25dcd99478a6070e42012b8e0c49abc3'
  AND p.id = '339c31bc-c017-5f16-b50f-a095d02ec235';

-- 3. Patient: create if missing (expect INSERT 0 1), then refresh (expect UPDATE 1)
INSERT INTO optimsync_standard_schema.patients
  (id, first_name, last_name, birth_date, gender, state, created_at, updated_at, _fivetran_synced, _fivetran_deleted)
SELECT '59e707eb-8f77-5930-9373-698339aff375', upper(e.patient_first_name), upper(e.patient_last_name),
       e.patient_birth_date::date, e.patient_gender, e.patient_state, now(), now(), now(), false
FROM public.encounter e
WHERE e.id = '25dcd99478a6070e42012b8e0c49abc3'
  AND NOT EXISTS (SELECT 1 FROM optimsync_standard_schema.patients x
                  WHERE x.id = '59e707eb-8f77-5930-9373-698339aff375');

UPDATE optimsync_standard_schema.patients
SET updated_at = now()
WHERE id = '59e707eb-8f77-5930-9373-698339aff375';

-- 4. Prescriber: already exists, check only (expect one row, npi_matches = true)
SELECT pb.id, pb.npi = e.prescriber_npi AS npi_matches
FROM optimsync_standard_schema.prescribers pb, public.encounter e
WHERE pb.id = 'd386924c-735e-5a91-b0d0-c1da5999506d'
  AND e.id = '25dcd99478a6070e42012b8e0c49abc3';

-- 5. Fill (expect UPDATE 1)
UPDATE optimsync_standard_schema.fills f
SET dispense_date     = e.dispense_date::date,
    dispense_quantity = e.dispense_quantity::numeric,
    days_supply       = e.days_supply::numeric,
    patient_pay       = e.patient_pay::numeric,
    updated_at        = now()
FROM public.encounter e
WHERE e.id = '25dcd99478a6070e42012b8e0c49abc3'
  AND f.id = '4cd7b6ce-535a-5e4e-bc9e-ce867aa279fa';

-- 6. Insurance (expect UPDATE 1)
UPDATE optimsync_standard_schema.script_insurances i
SET bin           = e.primary_bin,
    pcn           = e.primary_pcn,
    group_number  = e.primary_group_number,
    insurance_pay = e.primary_insurance_pay::numeric,
    patient_pay   = e.patient_pay::numeric,
    updated_at    = now()
FROM public.encounter e
WHERE e.id = '25dcd99478a6070e42012b8e0c49abc3'
  AND i.id = (SELECT primary_id FROM optimsync_standard_schema.fills
              WHERE id = '4cd7b6ce-535a-5e4e-bc9e-ce867aa279fa');

-- 7. claim_changes: stop the sync cron from writing the reversal back (expect UPDATE 3)
UPDATE public.claim_changes
SET is_synced = true
WHERE id = '1061ac94-7a7a-5de4-a172-80b8817b5dee'
  AND is_synced IS DISTINCT FROM true;

COMMIT;   -- or ROLLBACK; if any count is wrong
