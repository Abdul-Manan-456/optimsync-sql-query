-- ============================================================================
-- HARD DELETE UN-ORDERED CLAIMS: delete claim + its fill + its insurance rows
-- ============================================================================
--
-- WHAT IT DOES:
--   Really deletes rows (not a soft delete, see soft-delete-unordered-claims.sql
--   for that). For the chosen pharmacy and date range it deletes:
--     claim               the claims themselves
--     fill                the fill of each claim (same prescription_id + refill_number)
--     insurance           the primary / secondary / tertiary insurance of those fills
--     claim_activity_log  log rows of those claims (the FK blocks the claim delete otherwise)
--     esp_claims          ESP check rows of those claims (the FKs would only blank
--                         their claim_id / fill_id / insurance id and leave empty shells)
--
-- WHAT IT KEEPS:
--   patient, prescription, prescriber, drug - shared between claims, never touched.
--   A prescription can end up with no claims left. That is expected.
--   claim_changes and claim_embedding also stay (no FK, they keep rows for the
--   deleted claim ids). Clean them separately if stale rows there matter.
--
-- WHICH CLAIMS:
--   1. Only the pharmacies in the pharmacy_id line of step 1.
--   2. Only claims with date_submitted inside the date range of step 1.
--      FROM is included, TO is not: '2025-01-01' to '2026-11-01' means
--      everything up to 2026-10-31 23:59:59. date_submitted is stored in UTC.
--   3. Only claims that are not ordered and not invoiced: no order_items row,
--      no invoice_claim row and no package_balance_entry row for the claim.
--
--   Keep the TO date at least 2 days in the past. The dbt claim model
--   re-inserts any claim that is missing from public.claim when its raw feed
--   row was updated in the last day, so a very recent claim comes back.
--
-- SAFETY RULES BUILT IN:
--   - A fill is only deleted when no claim outside the delete list matches it.
--   - An insurance row is only deleted when nothing outside the delete list
--     uses it (other fills, referral_claim, encounter).
--
-- HOW TO RUN:
--   Run all steps in ONE session, in order (the temp tables of step 1 only
--   exist in the session that created them).
--
--   Step 1 builds the delete lists. Set the pharmacy_id and the two dates here.
--          This is the only place with values to change.
--   Step 2 shows how many rows each delete will remove. linked_referral,
--          linked_encounter and linked_mtf_payment should be 0. If not, stop:
--          those rows would be deleted (referral_claim) or lose their claim link.
--   Step 3 lists the claims that will be deleted (first 500).
--   Step 4 deletes inside a transaction. Each DELETE row count must equal the
--          step 2 number for that table. If not, run ROLLBACK instead of COMMIT.
--
-- CHECKED ON THE DEV DB (2026-12-01, east-side-pharmacy, 2025-01-01 to 2026-11-30):
--   13,540 claims, 13,269 fills, 13,269 insurance rows, 1,496 activity log
--   rows, 317 esp_claims rows. 271 of the claims have no fill row at all.
-- ============================================================================


-- ----------------------------------------------------------------------------
-- STEP 1: build the delete lists (set pharmacy_id and the date range here)
-- ----------------------------------------------------------------------------
DROP TABLE IF EXISTS _del_insurance;
DROP TABLE IF EXISTS _del_fill;
DROP TABLE IF EXISTS _del_claim;

CREATE TEMP TABLE _del_claim AS
SELECT
  c.id,
  c.pharmacy_id,
  c.prescription_id,
  c.refill_number,
  c.script_number,
  c.date_submitted,
  c.qa_status
FROM "claim" c
WHERE c.pharmacy_id IN ('PHARMACY-ID-HERE')
  AND c.date_submitted >= '2025-01-01'   -- FROM date, included
  AND c.date_submitted <  '2026-11-01'   -- TO date, not included
  AND NOT EXISTS (SELECT 1 FROM "order_items" oi            WHERE oi.claim_id  = c.id)
  AND NOT EXISTS (SELECT 1 FROM "invoice_claim" ic          WHERE ic.claim_id  = c.id)
  AND NOT EXISTS (SELECT 1 FROM "package_balance_entry" pbe WHERE pbe.claim_id = c.id);

CREATE INDEX ON _del_claim (id);
CREATE INDEX ON _del_claim (prescription_id, refill_number);

-- fills of those claims, skipping any fill that a claim outside the list also matches
CREATE TEMP TABLE _del_fill AS
SELECT DISTINCT f.id, f.primary_id, f.secondary_id, f.tertiary_id
FROM _del_claim d
JOIN "fill" f ON f.prescription_id = d.prescription_id
             AND f.refill_number   = d.refill_number
WHERE NOT EXISTS (
  SELECT 1
  FROM "claim" c2
  WHERE c2.prescription_id = f.prescription_id
    AND c2.refill_number   = f.refill_number
    AND NOT EXISTS (SELECT 1 FROM _del_claim d2 WHERE d2.id = c2.id)
);

CREATE INDEX ON _del_fill (id);

-- insurance rows of those fills, skipping any row used outside the list
CREATE TEMP TABLE _del_insurance AS
SELECT i.id
FROM (
  SELECT primary_id   AS id FROM _del_fill WHERE primary_id   IS NOT NULL
  UNION
  SELECT secondary_id       FROM _del_fill WHERE secondary_id IS NOT NULL
  UNION
  SELECT tertiary_id        FROM _del_fill WHERE tertiary_id  IS NOT NULL
) i
WHERE NOT EXISTS (
        SELECT 1 FROM "fill" f
        WHERE i.id IN (f.primary_id, f.secondary_id, f.tertiary_id)
          AND NOT EXISTS (SELECT 1 FROM _del_fill df WHERE df.id = f.id)
      )
  AND NOT EXISTS (SELECT 1 FROM "referral_claim" rc WHERE rc.primary_id  = i.id)
  AND NOT EXISTS (SELECT 1 FROM "encounter" e       WHERE e.insurance_id = i.id);

CREATE INDEX ON _del_insurance (id);


-- ----------------------------------------------------------------------------
-- STEP 2: preview - how many rows each delete in step 4 will remove
-- ----------------------------------------------------------------------------
SELECT
  (SELECT COUNT(*) FROM _del_claim)                                                  AS claims,
  (SELECT MIN(date_submitted) FROM _del_claim)                                       AS oldest_claim,
  (SELECT MAX(date_submitted) FROM _del_claim)                                       AS newest_claim,
  (SELECT COUNT(*) FROM _del_fill)                                                   AS fills,
  (SELECT COUNT(*) FROM _del_insurance)                                              AS insurances,
  (SELECT COUNT(*) FROM "claim_activity_log" l
     WHERE l.claim_id IN (SELECT id FROM _del_claim))                                AS activity_log_rows,
  (SELECT COUNT(*) FROM "esp_claims" e
     WHERE e.claim_id IN (SELECT id FROM _del_claim))     514137514137                            AS esp_claims_rows,
  -- the three below should be 0, see HOW TO RUN
  (SELECT COUNT(*) FROM "referral_claim" rc
     WHERE rc.claim_id IN (SELECT id FROM _del_claim))                               AS linked_referral,
  (SELECT COUNT(*) FROM "encounter" en
     WHERE en.claim_id IN (SELECT id FROM _del_claim)
        OR en.fill_id  IN (SELECT id FROM _del_fill))                                AS linked_encounter,
  (SELECT COUNT(*) FROM "mtf_payment" m
     WHERE m.claim_id IN (SELECT id FROM _del_claim))                                AS linked_mtf_payment;


-- ----------------------------------------------------------------------------
-- STEP 3: preview - the claims that will be deleted (first 500, newest first)
-- ----------------------------------------------------------------------------
SELECT
  d.id,
  d.pharmacy_id,
  d.script_number,
  d.refill_number,
  d.date_submitted,
  d.qa_status
FROM _del_claim d
ORDER BY d.date_submitted DESC, d.id
LIMIT 500;


-- ----------------------------------------------------------------------------
-- STEP 4: delete (children first, then claim, fill, insurance)
-- ----------------------------------------------------------------------------
BEGIN;

DELETE FROM "claim_activity_log" l
WHERE l.claim_id IN (SELECT id FROM _del_claim);

DELETE FROM "esp_claims" e
WHERE e.claim_id IN (SELECT id FROM _del_claim);

DELETE FROM "claim" c
WHERE c.id IN (SELECT id FROM _del_claim);

DELETE FROM "fill" f
WHERE f.id IN (SELECT id FROM _del_fill);

DELETE FROM "insurance" i
WHERE i.id IN (SELECT id FROM _del_insurance);

COMMIT;   -- or run ROLLBACK instead of COMMIT if a row count does not match step 2
