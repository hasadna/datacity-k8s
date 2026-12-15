-- CKAN 2.8.12, psql, one isolated copy of one tenant. See USER_CLEANUP.md.
-- This file creates only session-local objects. Inclusion is not evidence of spam.
\set ON_ERROR_STOP on
SET search_path = pg_catalog, pg_temp;
SET DateStyle = 'ISO, YMD';

CREATE TEMP TABLE dc_keep (id text PRIMARY KEY);
\copy dc_keep (id) FROM 'keep.csv' CSV
DO $$
BEGIN
    IF NOT EXISTS (SELECT FROM dc_keep)
       OR EXISTS (SELECT FROM dc_keep k LEFT JOIN public."user" u USING (id)
                  WHERE u.id IS NULL) THEN
        RAISE EXCEPTION 'Missing or unknown protected IDs. Check the tenant and keep.csv';
    END IF;
END $$;

-- Include historical relationships and references without foreign keys.
CREATE TEMP VIEW dc_credits AS
    SELECT author, maintainer, author_email, maintainer_email FROM public.package
    UNION ALL
    SELECT author, maintainer, author_email, maintainer_email FROM public.package_revision;

CREATE TEMP VIEW dc_names AS
    SELECT author AS name FROM public.revision
    UNION ALL SELECT author FROM dc_credits
    UNION ALL SELECT maintainer FROM dc_credits;

CREATE TEMP VIEW dc_referenced AS
    SELECT table_id AS id FROM public.member
    UNION ALL SELECT table_id FROM public.member_revision
    UNION ALL SELECT creator_user_id FROM public.package
    UNION ALL SELECT creator_user_id FROM public.package_revision
    UNION ALL SELECT user_id FROM public.ckanext_pages
    UNION ALL SELECT user_id FROM public.authorization_group_user
    UNION ALL SELECT user_id FROM public.rating
    UNION ALL SELECT follower_id FROM public.user_following_dataset
    UNION ALL SELECT follower_id FROM public.user_following_group
    UNION ALL SELECT follower_id FROM public.user_following_user
    UNION ALL SELECT object_id FROM public.user_following_user
    UNION ALL SELECT object_id FROM public.activity_detail
    UNION ALL SELECT entity_id FROM public.task_status
    UNION ALL SELECT name FROM dc_names;

CREATE TEMP VIEW dc_review AS
SELECT u.id, u.created, u.about, d.activity_stream_last_viewed, d.email_last_sent,
       md5(ROW(u.name, u.fullname, u.email, u.created, u.about,
               d.activity_stream_last_viewed, d.email_last_sent)::text) AS profile_hash
FROM public."user" u
LEFT JOIN public.dashboard d ON d.user_id = u.id
WHERE u.sysadmin IS FALSE AND u.state = 'active'
  AND u.name NOT IN ('admin', 'default', 'ckan_site_user')
  AND nullif(u.reset_key, '') IS NULL
  AND u.activity_streams_email_notifications IS FALSE
  AND nullif(btrim(u.about), '') IS NOT NULL
  AND NOT EXISTS (SELECT FROM dc_keep k WHERE k.id = u.id)
  AND NOT EXISTS (SELECT FROM dc_referenced r WHERE r.id = u.id)
  AND NOT EXISTS (SELECT FROM dc_names n WHERE n.name = u.name)
  AND NOT EXISTS (SELECT FROM dc_names n WHERE n.name = nullif(u.fullname, ''))
  AND NOT EXISTS (
      SELECT FROM (
          SELECT author_email AS email FROM dc_credits
          UNION ALL SELECT maintainer_email FROM dc_credits
      ) p
      WHERE lower(nullif(u.email, '')) = lower(p.email)
  )
  -- Accept only the account's own, unlinked profile events.
  AND EXISTS (SELECT FROM public.activity a
              WHERE a.user_id = u.id AND a.activity_type = 'new user')
  AND NOT EXISTS (SELECT FROM public.activity a
                  WHERE a.object_id = u.id AND a.user_id IS DISTINCT FROM u.id)
  AND NOT EXISTS (
      SELECT FROM public.activity a
      WHERE a.user_id = u.id
        AND (a.object_id IS DISTINCT FROM u.id OR a.activity_type IS NULL
             OR a.activity_type NOT IN ('new user', 'changed user')
             OR a.revision_id IS NOT NULL OR a.data IS NOT NULL
             OR EXISTS (SELECT FROM public.activity_detail d WHERE d.activity_id = a.id))
  );
