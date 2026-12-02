-- ============================================================================
-- RE-QUALIFY CLAIMS BY RX NUMBER (bulk version of the one-by-one fix)
-- ============================================================================
--
-- WHAT IT DOES:
--   For every (script_number, refill_number) pair in the list it sets:
--     is_removed_by_pharmacy = false
--     qa_status              = 'QUALIFIED'
--     status                 = 'P'
--     type                   = 'B1'
--     updated_at             = now (UTC)
--
-- THE LIST:
--   29 pairs from the "Mismatched" sheet of "Claims_Match_Mismatch.xlsx"
--   (29 rows): Rx No. = script_number, Fill No. = refill_number.
--   The sheet has no Type/Status columns, so every row is in the list.
--
-- HOW TO RUN:
--   1. Run step 1. Expect 29 rows, all with the same pharmacy_id.
--        fewer rows = some RX numbers have no claim row
--        more rows  = an RX number also exists at another pharmacy
--   2. Put that pharmacy_id in step 2 (replace PHARMACY-ID-HERE).
--   3. Run step 2. The UPDATE count must equal the step 1 row count.
--      If not, run ROLLBACK instead of COMMIT.
-- ============================================================================


-- ----------------------------------------------------------------------------
-- STEP 1: preview - the claims that will be updated, with their current values
-- ----------------------------------------------------------------------------
SELECT
  id,
  pharmacy_id,
  script_number,
  refill_number,
  status,
  type,
  qa_status,
  is_removed_by_pharmacy,
  date_submitted
FROM claim
WHERE (script_number, refill_number) IN (
  (481371, 6),   -- GLUCOCARD EXPRESSION STRIPS
  (494130, 2),   -- ASPIRIN LOW DOSE 81MG TBEC
  (495867, 4),   -- TECHLITE PEN NEEDLE 32G X 4 MM MISC
  (495873, 3),   -- TRUE METRIX GLUCOSE TEST STRIP
  (505718, 2),   -- EMBRACE PEN NEEDLE 32G 4MM
  (507323, 1),   -- CALCIUM CARB-CHOLECALCI 600-10 TABS
  (507352, 3),   -- PILLCARD
  (507393, 3),   -- AMLODIPINE 10 MG TABLET
  (507693, 1),   -- GLIPIZIDE ER 2.5MG TB24
  (508118, 2),   -- ELIQUIS 5MG TABS
  (513204, 0),   -- SPIRONOLACTONE 100 MG TABLET
  (513207, 0),   -- ESTRADIOL 2MG TABS
  (513208, 0),   -- ESCITALOPRAM OXALATE 10MG TABS
  (513667, 0),   -- SERTRALINE HCL 50MG TABS
  (513668, 0),   -- METFORMIN HCL ER
  (513669, 0),   -- LANTUS SOLOSTAR 100UNIT/ML SOPN
  (513670, 0),   -- PEN NEEDLE, DIABETIC 31 GAUGE X 3/16"
  (513766, 0),   -- SENNOSIDES 8.6 MG-DOCUSATE SODIUM 50 MG TABLET
  (513768, 0),   -- REGULOID
  (514016, 0),   -- METRONIDAZOLE 500MG TABS
  (514030, 0),   -- LANTUS SOLOSTAR 100UNIT/ML SOPN
  (514038, 0),   -- FAMOTIDINE 20 MG TABLET
  (514048, 0),   -- ISOSORBIDE DINITRATE 10 MG TABLET
  (514061, 0),   -- DOXYCYCLINE HYCLATE 100MG CAPS
  (514073, 0),   -- DEBROX 6.5 % EAR DROPS
  (514076, 0),   -- JARDIANCE 10MG TABS
  (514244, 0),   -- LISINOPRIL 10MG TABS
  (514245, 0),   -- METFORMIN HCL ER 500MG TB24
  (514274, 0)    -- IBUPROFEN 100MG/5ML SUSP
)
ORDER BY script_number, refill_number;


-- ----------------------------------------------------------------------------
-- STEP 2: update the claims (same list as step 1)
-- ----------------------------------------------------------------------------
BEGIN;

UPDATE claim
SET is_removed_by_pharmacy = false,
    qa_status              = 'QUALIFIED',
    status                 = 'P',
    type                   = 'B1',
    updated_at             = NOW() AT TIME ZONE 'UTC'
WHERE pharmacy_id = 'PHARMACY-ID-HERE'
  AND (script_number, refill_number) IN (
  (481371, 6),
  (494130, 2),
  (495867, 4),
  (495873, 3),
  (505718, 2),
  (507323, 1),
  (507352, 3),
  (507393, 3),
  (507693, 1),
  (508118, 2),
  (513204, 0),
  (513207, 0),
  (513208, 0),
  (513667, 0),
  (513668, 0),
  (513669, 0),
  (513670, 0),
  (513766, 0),
  (513768, 0),
  (514016, 0),
  (514030, 0),
  (514038, 0),
  (514048, 0),
  (514061, 0),
  (514073, 0),
  (514076, 0),
  (514244, 0),
  (514245, 0),
  (514274, 0)
);

COMMIT;   -- or run ROLLBACK instead of COMMIT if the count does not match step 1
