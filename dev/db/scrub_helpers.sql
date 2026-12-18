-- scrub_helpers.sql — generic, schema-driven scrubbing helpers.
-- Shared by MyAthleteIQ and Smart Meal Planner dev clones (keep both copies identical).
--
-- Required settings before \ir-ing this file:
--   scrub.user_table   — the table holding app users ("user" / "user_profiles")
--   scrub.owner_id     — the kept account's id (as text)
--   scrub.owner_cfg_ids — optional text[] literal of extra owner-scoped ids (e.g. trainingconfig ids)
--
-- Every helper only touches tables/columns that actually exist, so it is safe
-- against schema drift. Rows belonging to the owner are left alone where the
-- table has a user_id / training_config_id / client_id column.

CREATE TEMP TABLE IF NOT EXISTS scrub_log (
    step    text,
    tbl     text,
    col     text,
    rows    bigint,
    ok      boolean,
    detail  text
);

CREATE OR REPLACE FUNCTION pg_temp.has_col(tbl text, col text) RETURNS boolean
LANGUAGE sql STABLE AS $$
    SELECT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = tbl AND column_name = col
    )
$$;

CREATE OR REPLACE FUNCTION pg_temp.has_table(tbl text) RETURNS boolean
LANGUAGE sql STABLE AS $$
    SELECT EXISTS (
        SELECT 1 FROM information_schema.tables
        WHERE table_schema = 'public' AND table_name = tbl AND table_type = 'BASE TABLE'
    )
$$;

-- SQL predicate selecting rows that do NOT belong to the kept owner.
CREATE OR REPLACE FUNCTION pg_temp.not_owner(tbl text) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    owner text := current_setting('scrub.owner_id');
    cfgs  text := coalesce(nullif(current_setting('scrub.owner_cfg_ids', true), ''), '{}');
BEGIN
    IF tbl = current_setting('scrub.user_table') THEN
        RETURN format('id::text <> %L', owner);
    ELSIF pg_temp.has_col(tbl, 'user_id') THEN
        RETURN format('user_id::text IS DISTINCT FROM %L', owner);
    ELSIF pg_temp.has_col(tbl, 'training_config_id') THEN
        RETURN format('NOT (coalesce(training_config_id::text, '''') = ANY (%L::text[]))', cfgs);
    ELSIF pg_temp.has_col(tbl, 'client_id') THEN
        RETURN format('client_id::text IS DISTINCT FROM %L', owner);
    END IF;
    RETURN 'true';
END $$;

-- Run one UPDATE and log it. Failures are logged (ok=false), not raised, so the
-- audit at the end can fail the whole clone with a complete list.
CREATE OR REPLACE FUNCTION pg_temp.run(step text, tbl text, col text, set_expr text, where_expr text DEFAULT 'true')
RETURNS void LANGUAGE plpgsql AS $$
DECLARE n bigint;
BEGIN
    IF NOT pg_temp.has_table(tbl) OR (col IS NOT NULL AND NOT pg_temp.has_col(tbl, col)) THEN
        RETURN;
    END IF;
    EXECUTE format('UPDATE public.%I SET %s WHERE (%s)', tbl, set_expr, where_expr);
    GET DIAGNOSTICS n = ROW_COUNT;
    INSERT INTO scrub_log VALUES (step, tbl, col, n, true, NULL);
EXCEPTION WHEN OTHERS THEN
    INSERT INTO scrub_log VALUES (step, tbl, col, NULL, false, SQLERRM);
END $$;

-- Convenience: set one column for non-owner rows.
CREATE OR REPLACE FUNCTION pg_temp.scrub_col(step text, tbl text, col text, value_expr text)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pg_temp.run(step, tbl, col,
        format('%I = %s', col, value_expr),
        format('%s AND %I IS NOT NULL', pg_temp.not_owner(tbl), col));
END $$;

CREATE OR REPLACE FUNCTION pg_temp.truncate_if_exists(tbl text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    IF pg_temp.has_table(tbl) THEN
        EXECUTE format('TRUNCATE public.%I CASCADE', tbl);
        INSERT INTO scrub_log VALUES ('truncate', tbl, NULL, NULL, true, NULL);
    END IF;
END $$;

-- Columns whose NAME marks them as credentials. Applies to ALL rows (owner too:
-- prod tokens must never be usable from dev).
CREATE OR REPLACE FUNCTION pg_temp.secret_columns()
RETURNS TABLE (tbl text, col text, nullable boolean, dtype text, maxlen int)
LANGUAGE sql STABLE AS $$
    SELECT c.table_name::text, c.column_name::text, c.is_nullable = 'YES',
           c.data_type::text, c.character_maximum_length::int
    FROM information_schema.columns c
    JOIN information_schema.tables t
      ON t.table_schema = c.table_schema AND t.table_name = c.table_name
    WHERE c.table_schema = 'public'
      AND t.table_type = 'BASE TABLE'
      AND c.data_type IN ('text', 'character varying', 'character', 'jsonb', 'json', 'bytea')
      AND c.column_name ~* '(token|secret|password|passwd|api_?key|_enc$|encrypted|credential|private_?key)'
      AND c.column_name NOT IN ('hashed_password')
$$;

CREATE OR REPLACE FUNCTION pg_temp.wipe_secrets() RETURNS void
LANGUAGE plpgsql AS $$
DECLARE r record; v text;
BEGIN
    FOR r IN SELECT * FROM pg_temp.secret_columns() LOOP
        IF r.nullable THEN
            v := 'NULL';
        ELSIF r.dtype IN ('jsonb', 'json') THEN
            v := format('''{}''::%s', r.dtype);
        ELSIF r.dtype = 'bytea' THEN
            v := 'decode(md5(random()::text), ''hex'')';
        ELSE
            -- NOT NULL (often UNIQUE): random, length-safe filler
            v := format('left(''scrubbed_'' || md5(random()::text || %I::text), %s)', r.col, coalesce(r.maxlen, 64));
        END IF;
        PERFORM pg_temp.run('secret', r.tbl, r.col, format('%I = %s', r.col, v), format('%I IS NOT NULL', r.col));
    END LOOP;
END $$;

-- Payment-provider identifiers (customer/subscription/payment method/invoice ids). ALL rows.
CREATE OR REPLACE FUNCTION pg_temp.wipe_payment_ids() RETURNS void
LANGUAGE plpgsql AS $$
DECLARE r record;
BEGIN
    FOR r IN
        SELECT c.table_name::text AS tbl, c.column_name::text AS col, c.is_nullable = 'YES' AS nullable
        FROM information_schema.columns c
        JOIN information_schema.tables t ON t.table_schema = c.table_schema AND t.table_name = c.table_name
        WHERE c.table_schema = 'public' AND t.table_type = 'BASE TABLE'
          AND c.data_type IN ('text', 'character varying')
          AND c.column_name ~* '^(stripe|paypal)_.*(customer|subscription|payment_method|invoice|billing_agreement|charge|intent).*'
          AND c.column_name !~* '(status|price|plan)'
    LOOP
        PERFORM pg_temp.run('payment_id', r.tbl, r.col,
            format('%I = %s', r.col,
                   CASE WHEN r.nullable THEN 'NULL'
                        ELSE format('''scrubbed_'' || left(md5(%I), 12)', r.col) END),
            format('%I IS NOT NULL', r.col));
    END LOOP;
END $$;

-- External account ids on text columns (garmin_user_id, whoop_user_id, polar_member_id,
-- intervals_athlete_id, strava athlete ids, …). Hashed deterministically so joins
-- between tables still line up. ALL rows. Our own FKs are uuid/int so are not matched.
CREATE OR REPLACE FUNCTION pg_temp.hash_external_ids() RETURNS void
LANGUAGE plpgsql AS $$
DECLARE r record;
BEGIN
    FOR r IN
        SELECT c.table_name::text AS tbl, c.column_name::text AS col
        FROM information_schema.columns c
        JOIN information_schema.tables t ON t.table_schema = c.table_schema AND t.table_name = c.table_name
        WHERE c.table_schema = 'public' AND t.table_type = 'BASE TABLE'
          AND c.data_type IN ('text', 'character varying')
          AND c.column_name ~* '(_user_id|_member_id|athlete_id)$'
    LOOP
        PERFORM pg_temp.run('external_id', r.tbl, r.col,
            format('%I = ''x'' || left(md5(%I::text), 15)', r.col, r.col),
            format('%I IS NOT NULL', r.col));
    END LOOP;
END $$;

-- Email-like text columns → deterministic fake on non-owner rows (same input → same output,
-- so uniqueness and cross-table matches survive). jsonb email config → '{}'.
CREATE OR REPLACE FUNCTION pg_temp.fake_emails() RETURNS void
LANGUAGE plpgsql AS $$
DECLARE r record;
BEGIN
    FOR r IN
        SELECT c.table_name::text AS tbl, c.column_name::text AS col, c.data_type::text AS dtype
        FROM information_schema.columns c
        JOIN information_schema.tables t ON t.table_schema = c.table_schema AND t.table_name = c.table_name
        WHERE c.table_schema = 'public' AND t.table_type = 'BASE TABLE'
          AND c.data_type IN ('text', 'character varying', 'jsonb', 'json')
          AND c.column_name ~* 'email'
    LOOP
        IF r.dtype IN ('jsonb', 'json') THEN
            PERFORM pg_temp.scrub_col('email_json', r.tbl, r.col, format('''{}''::%s', r.dtype));
        ELSE
            PERFORM pg_temp.scrub_col('email', r.tbl, r.col,
                format('''dev+'' || left(md5(lower(%I)), 10) || ''@example.com''', r.col));
        END IF;
    END LOOP;
END $$;

-- Phone / street address / precise location columns → NULL on non-owner rows (nullable only).
CREATE OR REPLACE FUNCTION pg_temp.wipe_locations() RETURNS void
LANGUAGE plpgsql AS $$
DECLARE r record;
BEGIN
    FOR r IN
        SELECT c.table_name::text AS tbl, c.column_name::text AS col
        FROM information_schema.columns c
        JOIN information_schema.tables t ON t.table_schema = c.table_schema AND t.table_name = c.table_name
        WHERE c.table_schema = 'public' AND t.table_type = 'BASE TABLE'
          AND c.is_nullable = 'YES'
          AND c.column_name ~* '^(phone|.*_phone|address|street.*|zip(_code)?|postal(_code)?|lat|lng|lon|latitude|longitude|start_lat.*|start_lon.*|start_lng.*|end_lat.*|end_lon.*|end_lng.*|.*_latlng|approx_area|route_gpx|polyline|summary_polyline|geom|geometry|ip_address|ip)$'
    LOOP
        PERFORM pg_temp.scrub_col('location', r.tbl, r.col, 'NULL');
    END LOOP;
END $$;

-- Final audit. Raises (aborting the clone) on any HARD failure; prints SOFT findings for review.
CREATE OR REPLACE FUNCTION pg_temp.audit() RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    r record; n bigint; hard int := 0;
    ut text := current_setting('scrub.user_table');
BEGIN
    -- 1. any scrub step that errored
    FOR r IN SELECT * FROM scrub_log WHERE NOT ok LOOP
        RAISE WARNING 'HARD: scrub step % failed on %.% — %', r.step, r.tbl, r.col, r.detail;
        hard := hard + 1;
    END LOOP;

    -- 2. no non-owner user may keep a real-looking email
    EXECUTE format('SELECT count(*) FROM public.%I WHERE %s AND email IS NOT NULL AND email NOT LIKE ''%%@example.com''',
                   ut, pg_temp.not_owner(ut)) INTO n;
    IF n > 0 THEN
        RAISE WARNING 'HARD: % non-owner users still have real emails', n; hard := hard + 1;
    END IF;

    -- 3. no credential column may still hold an un-scrubbed value
    FOR r IN SELECT * FROM pg_temp.secret_columns() LOOP
        IF r.nullable THEN
            EXECUTE format('SELECT count(*) FROM public.%I WHERE %I IS NOT NULL', r.tbl, r.col) INTO n;
        ELSIF r.dtype IN ('text', 'character varying', 'character') THEN
            EXECUTE format('SELECT count(*) FROM public.%I WHERE %I NOT LIKE ''scrubbed\_%%''', r.tbl, r.col) INTO n;
        ELSE
            n := 0;
        END IF;
        IF n > 0 THEN
            RAISE WARNING 'HARD: %.% still has % unscrubbed values', r.tbl, r.col, n; hard := hard + 1;
        END IF;
    END LOOP;

    -- SOFT: free-text / name-like columns left intact on non-owner rows — review list
    FOR r IN
        SELECT c.table_name::text AS tbl, c.column_name::text AS col
        FROM information_schema.columns c
        JOIN information_schema.tables t ON t.table_schema = c.table_schema AND t.table_name = c.table_name
        WHERE c.table_schema = 'public' AND t.table_type = 'BASE TABLE'
          AND c.data_type IN ('text', 'character varying', 'jsonb')
          AND c.column_name ~* '(name|note|notes|content|message|bio|comment|feedback|response|description)'
          AND NOT EXISTS (SELECT 1 FROM scrub_log s WHERE s.tbl = c.table_name AND s.col = c.column_name AND s.ok)
        ORDER BY 1, 2
    LOOP
        CONTINUE WHEN pg_temp.not_owner(r.tbl) = 'true';  -- not user-scoped (e.g. recipe library)
        EXECUTE format('SELECT count(*) FROM public.%I WHERE %s AND %I IS NOT NULL',
                       r.tbl, pg_temp.not_owner(r.tbl), r.col) INTO n;
        IF n > 0 THEN
            RAISE NOTICE 'SOFT (kept, review): %.% — % non-owner rows', r.tbl, r.col, n;
        END IF;
    END LOOP;

    IF hard > 0 THEN
        RAISE EXCEPTION 'Scrub audit FAILED with % hard finding(s) — dev database NOT promoted', hard;
    END IF;
    RAISE NOTICE 'Scrub audit passed (% steps logged)', (SELECT count(*) FROM scrub_log);
END $$;
