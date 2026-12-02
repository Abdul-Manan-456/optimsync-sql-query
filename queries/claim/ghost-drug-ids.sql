-- ============================================================================
-- GHOST DRUG IDS: claims whose drug_id has no row in public.drug
-- ============================================================================
--
-- WHY:
--   dbt model `claim` fails with
--     insert or update on table "claim" violates foreign key constraint
--     "claim_drug_id_fkey"  DETAIL: Key (drug_id)=(...) is not present in "drug"
--   One such row aborts the whole incremental insert.
--
-- WHERE THE GHOSTS LIVE:
--   public.claim is protected by the FK, so the ghosts are NOT in it. They sit
--   in the raw feed (optimsync_standard_schema.claims) that the model reads.
--   Query 1 and 2 therefore look at the raw table. Query 3 double-checks
--   public.claim itself and should return 0.
--   EXCEPTION: on a DB where the FK does not exist yet, the ghosts ARE inside
--   public.claim and adding the FK fails with the same error (for example
--   prisma "AddForeignKey ... claim_drug_id_fkey"). There query 3 is not 0 and
--   query 3b lists the offending drug ids.
--
-- REASON BUCKETS (first match wins):
--   1_claim_has_legacy_id  claim.drug_id equals some public.drug.legacy_id
--                          (drug is staged under its NEW id, claim still
--                          carries the old one)
--   2_claim_has_new_id     raw drug with that id carries a legacy_id that IS
--                          staged in public.drug (drug is staged under its
--                          LEGACY id, claim carries the new one)
--   3_raw_drug_not_staged  the drug exists in the raw drugs feed but never
--                          reached public.drug (e.g. fell out of the 1 day
--                          incremental window)
--   4_drug_never_sent      no raw drug row with that id at all
--
-- blocking_next_run = claims the next incremental run will try to insert
--   (updated in the last day and not yet in public.claim). Slight over-count:
--   the model also drops claims whose prescription is not staged.
-- ============================================================================

-- 1) SUMMARY: how many ghost drug ids / claims, per reason (last row = total)
WITH raw_drug AS (
  SELECT DISTINCT cast(id AS text) AS id, cast(legacy_id AS text) AS legacy_id
  FROM optimsync_standard_schema.drugs
),
ghost AS (
  SELECT DISTINCT
    cast(c.id AS text)      AS claim_id,
    cast(c.drug_id AS text) AS drug_id,
    c.updated_at
  FROM optimsync_standard_schema.claims c
  WHERE c.drug_id IS NOT NULL
    AND NOT EXISTS (SELECT 1 FROM public.drug d WHERE d.id = cast(c.drug_id AS text))
),
classified AS (
  SELECT
    g.*,
    CASE
      WHEN EXISTS (SELECT 1 FROM public.drug d WHERE d.legacy_id = g.drug_id)
        THEN '1_claim_has_legacy_id'
      WHEN EXISTS (SELECT 1 FROM raw_drug r JOIN public.drug d ON d.id = r.legacy_id WHERE r.id = g.drug_id)
        THEN '2_claim_has_new_id'
      WHEN EXISTS (SELECT 1 FROM raw_drug r WHERE r.id = g.drug_id)
        THEN '3_raw_drug_not_staged'
      ELSE '4_drug_never_sent'
    END AS reason,
    (g.updated_at >= now() - interval '1 day'
      AND NOT EXISTS (SELECT 1 FROM public.claim t WHERE t.id = g.claim_id)) AS blocking
  FROM ghost g
)
SELECT
  coalesce(reason, 'TOTAL')                        AS reason,
  count(DISTINCT drug_id)                          AS ghost_drug_ids,
  count(DISTINCT claim_id)                         AS claims,
  count(DISTINCT claim_id) FILTER (WHERE blocking) AS blocking_next_run
FROM classified
GROUP BY ROLLUP (reason)
ORDER BY 1;

-- 2) DETAIL: one row per ghost drug id, with the drug it should resolve to (if any)
WITH raw_drug AS (
  SELECT DISTINCT cast(id AS text) AS id, cast(legacy_id AS text) AS legacy_id
  FROM optimsync_standard_schema.drugs
),
ghost AS (
  SELECT
    cast(c.drug_id AS text)       AS drug_id,
    cast(c.source AS text)        AS source,
    count(DISTINCT c.id)          AS claims,
    count(DISTINCT c.pharmacy_id) AS pharmacies,
    max(c.updated_at)             AS last_claim_updated_at
  FROM optimsync_standard_schema.claims c
  WHERE c.drug_id IS NOT NULL
    AND NOT EXISTS (SELECT 1 FROM public.drug d WHERE d.id = cast(c.drug_id AS text))
  GROUP BY 1, 2
)
SELECT
  g.drug_id,
  g.source,
  g.claims,
  g.pharmacies,
  g.last_claim_updated_at,
  by_legacy.id         AS staged_drug_with_this_legacy_id,  -- bucket 1
  r.legacy_id          AS raw_drug_legacy_id,               -- bucket 2 when staged_legacy is set
  staged_legacy.id     AS staged_drug_under_raw_legacy_id,
  (r.id IS NOT NULL)   AS in_raw_drugs                      -- true + nothing staged = bucket 3, false = bucket 4
FROM ghost g
LEFT JOIN LATERAL (SELECT d.id FROM public.drug d WHERE d.legacy_id = g.drug_id LIMIT 1) by_legacy ON true
LEFT JOIN LATERAL (SELECT r.id, r.legacy_id FROM raw_drug r WHERE r.id = g.drug_id ORDER BY r.legacy_id NULLS LAST LIMIT 1) r ON true
LEFT JOIN public.drug staged_legacy ON staged_legacy.id = r.legacy_id
ORDER BY g.last_claim_updated_at DESC, g.claims DESC;

-- 3) SANITY: ghosts inside public.claim itself (expected 0 while the FK is valid)
SELECT count(*) AS ghost_claims, count(DISTINCT c.drug_id) AS ghost_drug_ids
FROM public.claim c
WHERE c.drug_id IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM public.drug d WHERE d.id = c.drug_id);

-- 3b) DETAIL: one row per ghost drug id inside public.claim (empty while the FK is valid).
--     staged_drug_with_this_legacy_id set = the drug exists under its new id and the
--     claim still carries the old one. NULL = no drug row matches at all.
SELECT
  c.drug_id,
  c.source,
  count(*)                      AS claims,
  count(DISTINCT c.pharmacy_id) AS pharmacies,
  max(c.updated_at)             AS last_claim_updated_at,
  by_legacy.id                  AS staged_drug_with_this_legacy_id
FROM public.claim c
LEFT JOIN LATERAL (SELECT d.id FROM public.drug d WHERE d.legacy_id = c.drug_id LIMIT 1) by_legacy ON true
WHERE c.drug_id IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM public.drug d WHERE d.id = c.drug_id)
GROUP BY c.drug_id, c.source, by_legacy.id
ORDER BY claims DESC, c.drug_id;

-- ============================================================================
-- 4) TEMPORARY MANUAL UNBLOCK: null the ghost drug_id on liberty claims
-- ============================================================================
-- Acts on the RAW feed table, because that is where the ghosts are. The next
-- dbt `claim` run then inserts those claims with drug_id NULL (price NULL,
-- is340b = 0). Keep the output of 4a: it is the only record of the old ids.

-- 4a) PREVIEW: the rows 4b will change (expect a handful)
SELECT c.id AS claim_id, c.drug_id, c.pharmacy_id, c.prescription_id, c.updated_at
FROM optimsync_standard_schema.claims c
WHERE c.source = 'liberty'
  AND c.drug_id IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM public.drug d WHERE d.id = cast(c.drug_id AS text))
ORDER BY c.updated_at DESC;

-- 4b) NULL the ghost drug_id
UPDATE optimsync_standard_schema.claims c
SET drug_id = NULL
WHERE c.source = 'liberty'
  AND c.drug_id IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM public.drug d WHERE d.id = cast(c.drug_id AS text));
