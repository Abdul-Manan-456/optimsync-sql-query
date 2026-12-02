-- ============================================================================
-- PRICING VERSIONS: see the versions in the pricing table and delete old ones
-- ============================================================================
--
-- PART A (read-only): what versions exist right now.
--   Query A1 lists every version per source with its size and dates and says
--            whether the cleanup in part B would KEEP or DROP it.
--   Query A2 gives one summary row per source.
--   To look at one source, uncomment the WHERE source = ... line.
--   Rows with a NULL source show as '(null)'.
--
-- PART B (deletes): keep the newest 10 versions of one source, delete the rest.
--   Set the source ('cardinal' below) in every statement of part B, then run
--   the steps in order.
--   Rows with a NULL source are never matched and are not deleted.
--   Step B1 previews the versions that will be deleted.
--   Step B2 deletes inside a transaction. If the deleted row count does not
--           match step B1's total, run ROLLBACK instead of COMMIT.
--
-- To keep a different number of versions, change the 10 in A1 and A2 and
-- OFFSET 10 in B1 and B2.


-- ############################################################################
-- PART A: current versions (read-only)
-- ############################################################################

-- ----------------------------------------------------------------------------
-- QUERY A1: every version per source, newest first
-- ----------------------------------------------------------------------------
SELECT
  COALESCE(source, '(null)')                      AS source,
  version,
  DENSE_RANK() OVER (PARTITION BY source
                     ORDER BY version DESC)       AS rank_newest_first,
  CASE WHEN DENSE_RANK() OVER (PARTITION BY source ORDER BY version DESC) <= 10
       THEN 'KEEP' ELSE 'DROP' END                AS cleanup_action,  -- keep top 10
  COUNT(*)                                        AS rows,
  COUNT(DISTINCT ndc)                             AS distinct_ndcs,
  MIN(created_at)                                 AS first_created_at,
  MAX(created_at)                                 AS last_created_at
FROM pricing
-- WHERE source = 'cardinal'
GROUP BY source, version
ORDER BY source, version DESC;


-- ----------------------------------------------------------------------------
-- QUERY A2: summary per source - how many versions, and what the cleanup removes
-- ----------------------------------------------------------------------------
WITH v AS (
  SELECT
    source,
    version,
    COUNT(*) AS rows,
    DENSE_RANK() OVER (PARTITION BY source ORDER BY version DESC) AS rnk
  FROM pricing
  -- WHERE source = 'cardinal'
  GROUP BY source, version
)
SELECT
  COALESCE(source, '(null)')               AS source,
  COUNT(*)                                 AS version_count,
  MAX(version)                             AS latest_version,
  MIN(version)                             AS oldest_version,
  SUM(rows)                                AS total_rows,
  COUNT(*)  FILTER (WHERE rnk > 10)        AS versions_to_drop,   -- keep top 10
  COALESCE(SUM(rows) FILTER (WHERE rnk > 10), 0) AS rows_to_drop
FROM v
GROUP BY source
ORDER BY source;


-- ############################################################################
-- PART B: delete old versions of one source (keeps the newest 10)
-- ############################################################################

-- ----------------------------------------------------------------------------
-- STEP B1: preview - versions older than the newest 10, with their row counts
-- ----------------------------------------------------------------------------
SELECT
  version,
  COUNT(*)                     AS rows_to_delete,
  MIN(created_at)              AS first_created_at,
  MAX(created_at)              AS last_created_at,
  SUM(COUNT(*)) OVER ()        AS total_rows_to_delete
FROM pricing
WHERE source = 'cardinal'
  AND version IN (
    SELECT version
    FROM (
      SELECT DISTINCT version
      FROM pricing
      WHERE source = 'cardinal'
      ORDER BY version DESC
      OFFSET 10 -- keep the top 10, target everything older
    ) AS versions_to_drop
  )
GROUP BY version
ORDER BY version DESC;


-- ----------------------------------------------------------------------------
-- STEP B2: delete inside a transaction
-- ----------------------------------------------------------------------------
BEGIN;

DELETE FROM pricing
WHERE source = 'cardinal'
  AND version IN (
    SELECT version
    FROM (
      SELECT DISTINCT version
      FROM pricing
      WHERE source = 'cardinal'
      ORDER BY version DESC
      OFFSET 10 -- keep the top 10, target everything older
    ) AS versions_to_drop
  );
-- The client reports "DELETE <n>". <n> must equal total_rows_to_delete from step B1.

-- Check: should return exactly 10 (or fewer if the source had fewer to begin with).
SELECT COUNT(DISTINCT version) AS versions_left
FROM pricing
WHERE source = 'cardinal';

-- Run one of these by hand after checking the counts above:
-- COMMIT;     -- counts match
-- ROLLBACK;   -- anything looks wrong
