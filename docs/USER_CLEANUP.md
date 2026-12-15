# Disable public signup and remove confirmed spam accounts

## Stop new registrations first

Keep these strings in each `instances/INSTANCE_NAME/values.yaml`. With the pinned
chart, an unquoted YAML `false` falls back to the web default of `true`.

```yaml
authCreate_user_via_api: "false"
authCreate_user_via_web: "false"
```

These [CKAN settings](https://docs.ckan.org/en/2.8/maintaining/configuration.html#ckan-auth-create-user-via-web)
leave existing accounts in place. Use a sysadmin to provision new users.

1. The [workflow](../workflows/templates/cco-exec-workflow-template.yaml) downloads
   `master`. Once the reviewed change is there, compare the full instance values
   and image tag with the live deployment before updating.
2. Start with one active site. Use `cco-update-instance` in the `datacity`
   Argo namespace with `INSTANCE_NAME` and `RECREATE_HELM=false`. The chart's
   config checksum triggers a rollout. The [recreate option](../workflows/values-cco.yaml)
   deletes the release and ingresses. Check the deployment strategy and capacity
   first. A single replica with `Recreate` needs a maintenance window.
3. After rollout, verify both `ckan.auth.create_user_via_*` values are `false`
   in the new CKAN pod's `production.ini`. Check the public hostname without
   cookies. Expect HTTP 403 for registration. Test existing login, dataset search
   and an authenticated integration before continuing one site at a time.

```sh
curl -sS -o /dev/null -w '%{http_code}\n' "$SITE_URL/user/register"
```

## Decide what can be removed

CKAN 2.8.12 has no reliable self-registration flag. Even an unused account
can have an API key and a `new user` event. A profile link, lack of memberships,
or a non-admin role alone cannot identify spam. Anonymous browsing sessions
are separate from accounts.

For individual confirmed accounts, a sysadmin can use the
[`user_delete` action](https://docs.ckan.org/en/2.8/api/index.html#ckan.logic.action.delete.user_delete)
with the account ID. In this build it marks the user and memberships deleted,
retains the rows and commits each call. Avoid millions of API calls. The bulk
procedure below handles **active, reviewed spam accounts only**. Skip individual
soft deletion for the accounts selected for that procedure.

## Review one tenant on an isolated restore

Use a verified backup of the tenant's **CKAN database**. Restore to an isolated
server with jobs, mail and outbound integrations disabled. Verify the host,
database and backup time. Keep the original restore available for comparison.
Never run the following scripts in the live pod or on the shared production
database. They assume the DataCity CKAN 2.8.12 schema and PostgreSQL 9.6.

Use a private working directory outside Git with `umask 077`. Use a fresh
`psql -X` session connected to the restore. Keep all CSV files private and
separate per tenant. Use one row per ID, no headers. Replace the paths below.

```sql
\conninfo
SELECT current_database(), count(*) AS accounts FROM public."user";
SELECT date_trunc('month', created)::date AS month, count(*) AS accounts,
       count(*) FILTER (WHERE about ~* 'https?://|www[.]') AS profiles_with_links
FROM public."user" GROUP BY 1 ORDER BY 1;
\copy (SELECT id FROM public."user" WHERE sysadmin IS TRUE OR name IN ('admin','default','ckan_site_user')) TO 'keep.csv' CSV
```

Add the actual `ckan.site_id` account, municipal staff, service accounts,
API clients, importers and any other known users to `keep.csv` by ID.
Deduplicate the list. Compare foreign keys, triggers, extension tables and
external references with [the review filters](user-cleanup-review.sql).
Stop and extend the exclusions if the schema or integrations differ.

Identify a specific spam campaign from registration bursts, logs and private
profile review. Look for repeated text in `"user".about` during a burst.
Use a distinctive phrase or URL fragment unique to that campaign.
A generic marker like `https://` also matches real people.

```sql
\i /path/to/datacity-k8s/docs/user-cleanup-review.sql
\prompt 'Confirmed campaign text: ' marker
CREATE TEMP VIEW matches AS SELECT * FROM dc_review
WHERE btrim(:'marker') <> '' AND strpos(about, :'marker') > 0;
SELECT count(*), min(created), max(created) FROM matches;
SELECT id, created, activity_stream_last_viewed, email_last_sent
FROM matches ORDER BY activity_stream_last_viewed DESC NULLS LAST LIMIT 20;
\copy (SELECT id, profile_hash FROM matches ORDER BY id) TO 'candidates.csv' CSV
```

Review samples across the time range and exceptions with the site owner.
Check for later dashboard use, legitimate API usage and ownership outside CKAN. Keep uncertain
accounts. Only explicitly approved rows go into `reviewed.csv` with both
columns intact. The hash detects changes to profile fields and dashboard
timestamps between review and cleanup.
Repeat for other campaigns, deduplicating by ID. Accounts with no usable
evidence or protected history stay in place.

## Rehearse physical removal

The [batch script](user-cleanup-batch.sql) bypasses CKAN hooks and takes write
locks. It checks the expected database name, protected IDs, profile hashes,
memberships, authorship, activity and other references again. It removes only
the approved accounts and their own unlinked profile events. The dashboard
foreign key cascades. An error aborts the whole batch. The supplied file ends
with **ROLLBACK** so a successful rehearsal also leaves the data intact.

Run from the private directory containing `keep.csv`. Configure the client to
connect only to the isolated restore and set `EXPECTED_DB` independently to
its verified database name. The same name can exist on different servers.

```sh
umask 077
mkdir batches
split -l 1000 -a 6 reviewed.csv batches/part-
cp batches/part-aaaaaa approved.csv
psql -X -v expected_db="$EXPECTED_DB" -f /path/to/datacity-k8s/docs/user-cleanup-batch.sql
```

1. Start with a few IDs. Inspect counts and confirm rollback. After approval,
   copy both SQL files together to the private directory and replace the final
   `ROLLBACK;` with `COMMIT;` **only in the offline copy**. Test one batch,
   verify the remaining accounts, then process one file at a time as
   `approved.csv`. Use a fresh process per batch and record completed files.
   Stop on an error, a count mismatch, low free space or excessive write load.
2. Before cutover, pause all tenant writes and jobs, take a fresh backup and
   repeat on a fresh isolated restore. Recheck protected users and approvals.
   Keep writes paused through validation so the replacement cannot lose updates.
   Never replace unrelated tenants on the shared server.
3. Compare the account delta with the approved IDs. Check that every protected
   ID and all datasets, memberships and revisions survived. Check for new
   orphaned activity or dashboards. Run [ordinary vacuum and statistics
   collection](https://www.postgresql.org/docs/9.6/sql-vacuum.html) outside a transaction.

```sql
VACUUM (ANALYZE) public."user";
VACUUM (ANALYZE) public.activity;
VACUUM (ANALYZE) public.dashboard;
```

4. Validate the cleaned tenant with the application before switching traffic.
   Test login, organizations, API clients, search and directory latency. If
   checks fail, keep or restore the original tenant database before resuming
   writes. Retain the backup through the rollback window and securely remove
   temporary lists and restores afterwards.
