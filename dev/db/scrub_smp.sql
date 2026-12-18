-- scrub_smp.sql — run against a FRESH local restore of Smart Meal Planner prod.
-- Invoked by dev/db/clone_prod_db.sh; never run against production.
--
--   psql -v ON_ERROR_STOP=1 -v keep_email=you@example.com -d smart_meal_planner_dev_staging -f scrub_smp.sql
--
-- Result: every account except keep_email gets a fake email/name/no address and YOUR
-- password hash (log in as any test user with your own password). Kroger/session/reset/
-- invite tokens and Stripe/PayPal ids are removed for everyone. Preferences, menus,
-- ratings and the recipe library are kept.

\set QUIET on
SELECT set_config('scrub.user_table', 'user_profiles', false);

DO $$
BEGIN
    IF inet_server_addr() IS NOT NULL AND host(inet_server_addr()) NOT IN ('127.0.0.1', '::1') THEN
        RAISE EXCEPTION 'Refusing to scrub a non-local server (%).', inet_server_addr();
    END IF;
    IF current_database() !~ '_staging$' THEN
        RAISE EXCEPTION 'Refusing to scrub % — target must end in _staging.', current_database();
    END IF;
END $$;

SELECT set_config('scrub.keep_email', :'keep_email', false);
DO $$
DECLARE oid text;
BEGIN
    SELECT id::text INTO oid FROM user_profiles WHERE lower(email) = lower(current_setting('scrub.keep_email'));
    IF oid IS NULL THEN
        RAISE EXCEPTION 'keep_email % not found in user_profiles — aborting so you are not locked out',
            current_setting('scrub.keep_email');
    END IF;
    PERFORM set_config('scrub.owner_id', oid, false);
    PERFORM set_config('scrub.owner_cfg_ids', '{}', false);
    RAISE NOTICE 'Keeping owner user_profiles.id = %', oid;
END $$;

\ir scrub_helpers.sql

DO $$
DECLARE
    owner_hash text;
    owner_orgs text := format('owner_id::text IS DISTINCT FROM %L', current_setting('scrub.owner_id'));
BEGIN
    -- ── Short-lived auth artefacts: nothing worth keeping ───────────────────────────
    PERFORM pg_temp.truncate_if_exists('user_tokens');
    PERFORM pg_temp.truncate_if_exists('password_reset_requests');
    PERFORM pg_temp.truncate_if_exists('temp_kroger_tokens');

    -- ── Generic, schema-driven passes ───────────────────────────────────────────────
    PERFORM pg_temp.wipe_secrets();        -- kroger_*_token, verification/reset/invitation tokens, …
    PERFORM pg_temp.wipe_payment_ids();    -- stripe_* / paypal_* ids
    PERFORM pg_temp.hash_external_ids();
    PERFORM pg_temp.fake_emails();         -- user_profiles.email, users.email, contact_email, invitations
    PERFORM pg_temp.wipe_locations();      -- address, zip_code, latitude/longitude, contact_phone, ip_address

    -- ── Users ───────────────────────────────────────────────────────────────────────
    SELECT hashed_password INTO owner_hash FROM user_profiles WHERE id::text = current_setting('scrub.owner_id');
    PERFORM pg_temp.run('user_identity', 'user_profiles', 'name',
        format('name = ''Dev Cook '' || upper(left(md5(id::text), 6)), hashed_password = %L', owner_hash),
        pg_temp.not_owner('user_profiles'));
    PERFORM pg_temp.run('user_identity', 'users', 'name', 'name = ''Legacy User''');  -- vestigial table

    -- ── Payment method display data ────────────────────────────────────────────────
    PERFORM pg_temp.scrub_col('payment', 'payment_methods', 'last_four', 'NULL');

    -- ── Organizations other than the owner's ────────────────────────────────────────
    PERFORM pg_temp.run('org', 'organizations', 'name',
        'name = ''Dev Org '' || id, description = NULL', owner_orgs);
    PERFORM pg_temp.run('org', 'organization_settings', 'website_url',
        'website_url = NULL',
        format('organization_id IN (SELECT id FROM organizations WHERE %s)', owner_orgs));

    -- ── Private client data written by coaches / clients ────────────────────────────
    PERFORM pg_temp.scrub_col('free_text', 'client_notes', 'content', '''[scrubbed]''');
    PERFORM pg_temp.scrub_col('free_text', 'client_notes', 'title', '''Note''');
    PERFORM pg_temp.scrub_col('free_text', 'onboarding_responses', 'response_data', '''{}''::jsonb');
    PERFORM pg_temp.scrub_col('free_text', 'onboarding_responses', 'notes', 'NULL');
    PERFORM pg_temp.scrub_col('free_text', 'user_management_logs', 'metadata', 'NULL');
END $$;

\set QUIET off
SELECT step, count(*) AS columns, sum(rows) AS rows_changed, bool_and(ok) AS all_ok
FROM scrub_log GROUP BY step ORDER BY step;

SELECT pg_temp.audit();
