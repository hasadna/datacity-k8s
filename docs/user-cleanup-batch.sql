-- Rehearsal on an isolated, offline CKAN 2.8.12 restore only. See USER_CLEANUP.md.
-- Run as a fresh psql process with -X -v expected_db=... -f ... . Rolls back by default.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL lock_timeout = '1s';
SET LOCAL statement_timeout = '60s';
-- With ON_ERROR_STOP, \gset aborts if the database name does not match.
SELECT current_database() AS checked_db WHERE current_database() = :'expected_db' \gset

CREATE TEMP TABLE dc_batch (id text PRIMARY KEY, profile_hash text NOT NULL);
\copy dc_batch (id, profile_hash) FROM 'approved.csv' CSV
ANALYZE dc_batch;
\ir user-cleanup-review.sql

-- No concurrent writers, including CKAN workers and import jobs.
LOCK TABLE public."user", public.activity, public.activity_detail, public.dashboard,
    public.member, public.member_revision, public.package, public.package_revision,
    public.revision, public.ckanext_pages, public.authorization_group_user, public.rating,
    public.user_following_dataset, public.user_following_group, public.user_following_user,
    public.task_status IN SHARE ROW EXCLUSIVE MODE NOWAIT;

DO $$
DECLARE
    requested integer := (SELECT count(*) FROM dc_batch);
    removed integer;
    events integer;
BEGIN
    IF requested NOT BETWEEN 1 AND 1000 THEN
        RAISE EXCEPTION 'Supply 1 to 1000 reviewed accounts';
    END IF;
    IF EXISTS (
        SELECT FROM pg_constraint
        WHERE contype = 'f' AND confdeltype NOT IN ('a', 'r')
          AND confrelid IN ('public."user"'::regclass, 'public.dashboard'::regclass,
                            'public.activity'::regclass)
          AND NOT (confrelid = 'public."user"'::regclass AND confdeltype = 'c'
                   AND conrelid IN ('public.dashboard'::regclass,
                                    'public.user_following_dataset'::regclass,
                                    'public.user_following_group'::regclass,
                                    'public.user_following_user'::regclass))
    ) OR EXISTS (
        SELECT FROM pg_trigger
        WHERE NOT tgisinternal AND tgrelid IN ('public."user"'::regclass,
            'public.activity'::regclass, 'public.dashboard'::regclass)
    ) THEN
        RAISE EXCEPTION 'Unexpected cascade or trigger. Review the restored schema';
    END IF;
    -- Bind the ID filter to the view so PostgreSQL 9.6 can use the user index
    -- instead of evaluating every profile for each batch.
    IF (SELECT count(*) FROM dc_batch JOIN dc_review v USING (id, profile_hash)
        WHERE v.id = ANY (ARRAY(SELECT id FROM dc_batch))) <> requested THEN
        RAISE EXCEPTION 'Missing, changed or protected account. Re-review this batch';
    END IF;

    DELETE FROM public.activity a USING dc_batch b
    WHERE a.user_id = b.id AND a.object_id = b.id
      AND a.activity_type IN ('new user', 'changed user')
      AND a.revision_id IS NULL AND a.data IS NULL;
    GET DIAGNOSTICS events = ROW_COUNT;

    -- dashboard.user_id cascades on these tenants. All other dependencies were excluded.
    DELETE FROM public."user" u USING dc_batch b WHERE u.id = b.id;
    GET DIAGNOSTICS removed = ROW_COUNT;
    IF removed <> requested
       OR EXISTS (SELECT FROM public.dashboard d JOIN dc_batch b ON d.user_id = b.id)
       OR EXISTS (SELECT FROM public.activity a JOIN dc_batch b ON a.user_id = b.id)
       OR EXISTS (SELECT FROM public.activity a JOIN dc_batch b ON a.object_id = b.id) THEN
        RAISE EXCEPTION 'Unexpected removal count or remaining references';
    END IF;
    RAISE NOTICE 'Accounts removed in transaction = %, profile events = %', removed, events;
END $$;
ROLLBACK;
