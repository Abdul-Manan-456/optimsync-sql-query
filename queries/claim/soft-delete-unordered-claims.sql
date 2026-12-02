-- ============================================================================
-- SOFT DELETE UN-ORDERED CLAIMS: set claim.is_removed_by_pharmacy = true
-- ============================================================================
--
-- WHAT IT DOES:
--   Soft delete only, no row is deleted. It writes what the app's own
--   "remove claim" action writes (updateClaimsByPharmacy in
--   api/src/controllers/prescription.controller.ts):
--     claim.is_removed_by_pharmacy = true
--     claim.checked_by_pharmacy    = false
--     claim.updated_at             = now (UTC)
--   No log rows are written (the app also writes claim_activity_log and
--   activity_log; this script does not). The old checked_by_pharmacy value is
--   therefore not kept anywhere: save the step 2 output if it may be needed.
--
-- WHICH CLAIMS:
--   1. Only un-ordered claims: no order_items row has claim_id = claim.id.
--      Any order_items row counts, whatever its line_item_status.
--      This is NOT EXISTS on purpose. order_items.claim_id is NULL on
--      pre-order lines, so "id NOT IN (SELECT claim_id FROM order_items)"
--      would match nothing at all.
--   2. Claims already removed are skipped, so re-running is safe.
--   3. Only the pharmacies listed in the pharmacy_id line.
--
-- HOW TO RUN:
--   Set the pharmacy_id list in all three steps, then run them in order.
--   To target every pharmacy, delete the pharmacy_id line in all three steps.
--   That also includes claims with no pharmacy_id, and on the dev DB it is
--   almost the whole table (220,230 of 220,766 claims on 2026-11-30).
--
--   Step 1 shows how many claims will be removed, per pharmacy.
--          on_an_invoice = claims that have an invoice_claim row but no
--          order_items row. They match the rule and WILL be removed. If that
--          is not wanted, look at them before running step 3.
--   Step 2 lists the claims that will be removed (first 500).
--   Step 3 applies the change inside a transaction. The updated row count
--          must equal the step 1 total. If not, run ROLLBACK instead of COMMIT.
-- ============================================================================


-- ----------------------------------------------------------------------------
-- STEP 1: preview - how many un-ordered claims will be removed, per pharmacy
-- ----------------------------------------------------------------------------
SELECT
  c.pharmacy_id,
  ph.pharmacy_name,
  COUNT(*)                                                AS claims_to_remove,
  COUNT(*) FILTER (WHERE c.checked_by_pharmacy IS TRUE)   AS currently_checked,
  COUNT(*) FILTER (WHERE EXISTS (
    SELECT 1 FROM "invoice_claim" ic WHERE ic.claim_id = c.id
  ))                                                      AS on_an_invoice
FROM "claim" c
LEFT JOIN "pharmacy" ph ON ph.id = c.pharmacy_id
WHERE c.is_removed_by_pharmacy IS NOT TRUE
  AND NOT EXISTS (SELECT 1 FROM "order_items" oi WHERE oi.claim_id = c.id)
  AND c.pharmacy_id IN ('PHARMACY-ID-HERE')
GROUP BY c.pharmacy_id, ph.pharmacy_name
ORDER BY claims_to_remove DESC;


-- ----------------------------------------------------------------------------
-- STEP 2: preview - the claims that will be removed (first 500, newest first)
-- ----------------------------------------------------------------------------
SELECT
  c.id,
  c.pharmacy_id,
  c.script_number,
  c.refill_number,
  c.date_submitted,
  c.qa_status,
  c.checked_by_pharmacy
FROM "claim" c
WHERE c.is_removed_by_pharmacy IS NOT TRUE
  AND NOT EXISTS (SELECT 1 FROM "order_items" oi WHERE oi.claim_id = c.id)
  AND c.pharmacy_id IN ('PHARMACY-ID-HERE')
ORDER BY c.date_submitted DESC NULLS LAST, c.id
LIMIT 500;


-- ----------------------------------------------------------------------------
-- STEP 3: soft delete the claims
-- ----------------------------------------------------------------------------
BEGIN;

UPDATE "claim" c
SET is_removed_by_pharmacy = true,
    checked_by_pharmacy    = false,
    updated_at             = NOW() AT TIME ZONE 'UTC'
WHERE c.is_removed_by_pharmacy IS NOT TRUE
  AND NOT EXISTS (SELECT 1 FROM "order_items" oi WHERE oi.claim_id = c.id)
  AND c.pharmacy_id IN ('PHARMACY-ID-HERE');

COMMIT;   -- or run ROLLBACK instead of COMMIT if the row count does not match step 1
