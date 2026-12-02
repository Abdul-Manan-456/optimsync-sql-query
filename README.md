# optimsync-sql-query

Hand-run SQL for the OptimSync Postgres database (`optimusync`): reports, data
heals and manual deletes. This file is the shared context for those queries:
how the tables relate, which query touches which table, and the traps already
found. Facts marked "dev" were checked on the dev DB on 2026-12-02; re-check
before relying on them elsewhere.

## 1. Where the data comes from

```
pharmacy systems (liberty, pioneer, digitalrx, srs)
        |  Fivetran
        v
optimsync_standard_schema.*      raw feed, plural names, varchar ids
  claims, prescriptions, fills, script_insurances, drugs, patients,
  prescribers, referral_claims, raw_encounters
        |  dbt (projects/dbt/models/staging/fivetran), incremental
        v
public.*                         app tables, singular names, text ids
  claim, prescription, fill, insurance, drug, patient, prescriber,
  referral_claim, encounter, claim_changes, latest_pricing
        ^
        |  the API (projects/api, Prisma) reads and writes these directly
```

- `liberty_raw_data.*` is an older raw schema with the same eight tables. Only
  `drug/heal-drug.sql` reads it.
- Raw to public name changes: `script_insurances` -> `insurance`,
  `raw_encounters` -> `encounter`, every other table just loses its `s`.
- Raw ids are `varchar`, public ids are `text`: cast (`cast(c.drug_id AS text)`)
  when joining a raw table to a public one.
- The dbt models only read raw rows with `updated_at` in the last 1 day.
  `claim` is append-only: it inserts claims missing from `public.claim` and
  never updates an existing row. Two consequences:
  - A fix made in `public.claim` is not overwritten by dbt.
  - A claim deleted from `public.claim` comes back if its raw row was updated
    in the last day. To change what dbt will insert, fix the raw table.
- `prescription` is only staged when its patient, drug and prescriber are
  staged, and `claim` needs its prescription. One missing parent blocks the
  rows below it.
- `claim_changes` is an append-only change log (`change_id` is unique, `id` is
  the claim id). A sync cron writes rows with `is_synced` not true back to the
  raw feed.
- `latest_pricing` is rebuilt by dbt from `pricing` (one row per source + ndc,
  taken from the newest version with more than 40,000 rows). Never edit it by
  hand; change `pricing` instead.

## 2. Table map

### The claim tree

```
claim (c)
 +- prescription (p)     c.prescription_id    = p.id
 |   +- patient          p.patient_id         = patient.id
 |   +- prescriber       p.prescriber_id      = prescriber.id
 |   +- drug             p.drug_prescribed_id = drug.id     (prescribed drug)
 +- drug                 c.drug_id            = drug.id     (dispensed drug)
 +- fill (f)             f.prescription_id = c.prescription_id
 |   |                   AND f.refill_number = c.refill_number   (no FK, join by value)
 |   +- insurance        f.primary_id / f.secondary_id / f.tertiary_id = insurance.id
 +- pharmacy             c.pharmacy_id        = pharmacy.id
     +- workspace_pharmacy   pharmacy_id + workspace_id  (pharmacy <-> covered entity)
         +- workspace        the covered entity (340B health center)
```

- Shared between claims: patient, prescriber, drug, and prescription (one
  prescription, one claim and one fill per `refill_number`).
- Unique per claim: its fill and that fill's insurance rows.
- A claim is identified for humans by `script_number` (Rx No.) +
  `refill_number` (Fill No.), both integers. The pair is only unique inside one
  pharmacy, so always add `pharmacy_id`.
- `workspace.id` and `pharmacy.id` are Clerk org ids (`org_...`). Workspace
  columns are camelCase and need quotes: `w."coveredEntityName"`,
  `w."isDeleted"`.

### What hangs off a claim (dev foreign keys)

| Child table | Column | On delete of the claim |
|---|---|---|
| `claim_activity_log` | `claim_id` | RESTRICT: delete these rows first |
| `invoice_claim` | `claim_id` | RESTRICT: an invoiced claim cannot be deleted |
| `referral_claim` | `claim_id` | CASCADE: the referral row is deleted too |
| `order_items` | `claim_id` | SET NULL |
| `esp_claims` | `claim_id`, `fill_id`, `primary_insurance_id` | SET NULL (leaves an empty shell) |
| `encounter` | `claim_id`, `fill_id`, `insurance_id` | SET NULL |
| `mtf_payment` | `claim_id` | SET NULL |
| `package_balance_entry` | `claim_id`, `order_id` | no FK, rows keep the old id (ledger) |
| `claim_changes` | `id` = claim id | no FK, rows stay |
| `claim_embedding` | | no FK, rows stay |

### Orders and invoices

```
order  <- order_ndc_line.order_id   RESTRICT
order  <- order_items.order_id      RESTRICT   (order_items.order_ndc_line_id -> order_ndc_line, SET NULL)
invoice <- invoice_claim.invoice_id CASCADE
```

- Delete order: `order_items`, then `order_ndc_line`, then `"order"`.
  `order` is a reserved word, always quote it.
- `package_balance_entry` is the package ledger. It must outlive the order, so
  it has no FK. If an order has ledger rows the app expects VOID, not delete.
- A claim is "ordered" when an `order_items` row has its `claim_id`, "invoiced"
  when an `invoice_claim` row has it.
- Orders are found by `order_code`, invoices by `invoice_number`.

### Other tables used here

- `pricing`: wholesaler price lists. Columns `source` (`cardinal`, `mckesson`),
  `version` (integer, higher is newer), `ndc`, `price`, `wac_price`,
  `package_size`, `drug_name`. No foreign keys.
- `feature_flag`: one row per (`workspace_id`, `feature_name`) or
  (`pharmacy_id`, `feature_name`), enforced by two unique indexes. `value` is
  ENABLE / DISABLE / EXCLUSIVE, `entity_type` is WORKSPACE / PHARMACY / SYSTEM.
  The valid `feature_name` list is in the header of
  `queries/feature_flag/upsert-feature-flag.sql`.
- `encounter`: one row per encounter file line, linked to the claim it matched
  (`claim_id`, `fill_id`, `insurance_id`, ...).

### Claim columns that matter

| Column | Notes |
|---|---|
| `qa_status` | text. Dev values: QUALIFIED, DISQUALIFIED, DISQUALIFIED_PICKUP_DATE, DISQUALIFIED_NOT_340B |
| `status` | text, not normalised across sources: P / Paid, R / Rejected / REJECTED, BILLED, A / Accepted, ... The manual fixes here use `'P'` |
| `type` | text: B1 (billing), B2 (reversal), also `Claim`, `Reversal` and empty. The manual fixes use `'B1'` |
| `source` | liberty, pioneer, digitalrx, srs |
| `is_removed_by_pharmacy` | soft delete flag. The app sets `checked_by_pharmacy = false` with it |
| `date_submitted` | timestamp without time zone, stored in UTC |
| `npi` | NPI the claim was submitted under. A pharmacy can own two (`pharmacy.npi`, `pharmacy.secondary_npi`) |
| `drug_id`, `legacy_id` | see the ghost drug note in section 4 |

## 3. Query index

`R` = read-only, `U` = updates rows, `D` = deletes rows.

| File | Kind | What it does | Tables written | Tables read |
|---|---|---|---|---|
| `claim/claim-join-model.sql` | R | Reference joins of the claim tree, ids only, with dev counts of the exceptions | | claim, prescription, drug, prescriber, patient, fill, insurance, pharmacy |
| `claim/ghost-drug-ids.sql` | R + U | Finds claims whose `drug_id` has no `drug` row (cause of `claim_drug_id_fkey` failures in dbt), by reason. Step 4 nulls the id on raw liberty claims | `optimsync_standard_schema.claims` | raw claims, raw drugs, drug, claim |
| `claim/heal-claim-npi.sql` | U | Fills empty `claim.npi` from `pharmacy.npi`, never overwrites | claim | pharmacy |
| `claim/requalify-claims-by-rx-number.sql` | U | Sets a list of (script_number, refill_number) claims back to QUALIFIED / P / B1 and not removed | claim | |
| `claim/soft-delete-unordered-claims.sql` | U | Sets `is_removed_by_pharmacy` on claims with no `order_items` row, per pharmacy | claim | order_items, invoice_claim, pharmacy |
| `claim/hard-delete-unordered-claims.sql` | D | Deletes un-ordered, un-invoiced claims with their fill, insurance, activity log and ESP rows, per pharmacy and date range | claim_activity_log, esp_claims, claim, fill, insurance | order_items, invoice_claim, package_balance_entry, referral_claim, encounter, mtf_payment |
| `claim/manual-sync-encounter-to-standard-schema.sql` | U | Pushes one encounter's values into the raw feed tables and marks its `claim_changes` rows synced | raw claims, prescriptions, patients, fills, script_insurances; claim_changes | encounter, raw prescribers |
| `drug/heal-drug.sql` | U | Fills empty `drug.ndc` / `drug.name` from `liberty_raw_data.drugs` | drug | liberty_raw_data.drugs |
| `feature_flag/upsert-feature-flag.sql` | U | Create or update a flag for a list of workspaces or pharmacies | feature_flag | workspace, pharmacy |
| `feature_flag/encounter-claims.sql` | U | Seeds `encounter_claims` = DISABLE for every live workspace | feature_flag | workspace |
| `invoice/delete-invoice-with-claims.sql` | D | Deletes invoices by `invoice_number` with their `invoice_claim` rows. Claims are kept | invoice_claim, invoice | |
| `order/delete-order-with-items.sql` | D | Deletes orders by `order_code` with their items and NDC lines. Claims and ledger rows are kept | order_items, order_ndc_line, order | package_balance_entry |
| `pricing/pricing-query.sql` | R + D | Lists pricing versions per source, deletes all but the newest 10 of one source | pricing | |
| `daily-count.sql` | R | Claims per day for one workspace | | claim, workspace_pharmacy, fill, insurance, prescription, prescriber |
| `group-by-insurance.sql` | R | Distinct primary insurances (bin, pcn, group) for one workspace | | claim, workspace_pharmacy, fill, insurance, pharmacy |
| `group-by-providers.sql` | R | Distinct prescribers for one workspace | | claim, workspace_pharmacy, fill, prescription, drug, prescriber, insurance, patient, pharmacy |

`generate-report.js` runs the last three and writes one sheet each to
`report.xlsx` (`node generate-report.js`). It connects to `127.0.0.1:5432`;
check what the proxy on that port points at before running it. The workspace id
and the date range are hard-coded inside those three SQL files.

## 4. Traps already found

1. **Use `NOT EXISTS`, not `NOT IN`, against `order_items.claim_id`.** The
   column is NULL on pre-order lines, so `id NOT IN (SELECT claim_id ...)`
   matches nothing.
2. **`claim JOIN fill` is not one to one.** On dev 2,311 claims have no fill
   with a matching `refill_number` (inner join drops them) and 24 match more
   than one fill (duplicates). Use `LEFT JOIN` when every claim must stay.
3. **`claim.drug_id` and `prescription.drug_prescribed_id` differ** on about
   5.6% of dev claims. Use `c.drug_id` for the dispensed drug.
4. **Ghost drug ids.** A drug can be staged under its new id while the claim
   still carries the old one (`drug.legacy_id`), or the other way round. One
   such claim aborts the whole dbt `claim` insert. The ghosts sit in the raw
   feed, not in `public.claim`, while the FK is in place.
5. **Claims can have no `pharmacy_id`** (10,717 on dev on 2026-10-27). A
   pharmacy filter drops them, removing the filter includes them.
6. **Prisma defaults are client-side.** The DB has no default for `id` or
   `updated_at`: raw SQL must set `gen_random_uuid()::text` and `now()` itself.
7. **`feature_name` is free text.** A typo creates a flag nothing reads.
8. **Deleting very recent claims does not stick**, see the dbt note in
   section 1. Keep delete ranges at least 2 days in the past.
9. **Dates:** `date_submitted >= from AND < to` (to excluded). `BETWEEN` on a
   timestamp cuts off the last day after midnight.
10. **A manual fix should write what the app writes.** Look up the controller
    in `projects/api/src` first (for example `updateClaimsByPharmacy` for
    removing a claim) and note in the header what the script skips, such as
    the `claim_activity_log` rows.
11. **`insurance` rows are per fill** (about 848k rows for 230k fills on dev),
    so the same payer appears many times. Deduplicate by bin + pcn +
    group_number when listing payers.

## 5. Conventions for a new query

- Path: `queries/<main table>/<verb>-<what>.sql`, lower case with dashes.
- Header comment: title line, then WHAT IT DOES / WHY, WHICH rows, HOW TO RUN,
  and dated counts from the dev DB when it was checked.
- Anything that writes: a count preview, a row preview, then the write inside
  `BEGIN; ... COMMIT;` with the note to `ROLLBACK` when the count differs from
  the preview. Make re-running safe (the `WHERE` no longer matches healed rows).
- Deletes go children first. Check the foreign keys of every table involved
  instead of trusting this file:

  ```sql
  SELECT conrelid::regclass AS child, pg_get_constraintdef(oid)
  FROM pg_constraint
  WHERE contype = 'f' AND confrelid = 'claim'::regclass;
  ```

- Values to fill in are placeholders (`'PHARMACY-ID-HERE'`,
  `'org_xxxxxxxxxxxxxxxx'`). Do not commit real pharmacy, workspace, patient or
  claim ids.
- Heals leave `updated_at` alone (backfill). Changes that mimic an app action
  set `updated_at = NOW() AT TIME ZONE 'UTC'`.
- Add the new file to the index in section 3.

## 6. Where to check things

| Need | Look at |
|---|---|
| Columns, enums, relations | `~/optimsync/projects/api/prisma/schema.prisma` |
| What an app action writes | `~/optimsync/projects/api/src/controllers`, `src/services` |
| How raw rows become public rows | `~/optimsync/projects/dbt/models/staging/fivetran/*.sql`, `sources.yml` |
| Valid feature flag names | admin app validators in `~/optimsync/projects/apps` |
| Real FK rules and row counts | the dev DB (`pg_constraint`, `information_schema`) |
