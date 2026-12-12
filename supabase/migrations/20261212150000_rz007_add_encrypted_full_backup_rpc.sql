-- RZ-007: encrypted, read-only export of every public v2_* and ai_* table.
-- The backup Auth user is allow-listed separately after the owner creates it.
-- No table data is changed by this migration.

CREATE SCHEMA IF NOT EXISTS backup_private;
ALTER SCHEMA backup_private OWNER TO postgres;
REVOKE ALL ON SCHEMA backup_private FROM PUBLIC, anon, authenticated;

CREATE TABLE IF NOT EXISTS backup_private.authorized_users (
  user_id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE backup_private.authorized_users OWNER TO postgres;
ALTER TABLE backup_private.authorized_users ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE backup_private.authorized_users FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.v2_export_full_backup(p_passphrase text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, extensions, backup_private
AS $function$
DECLARE
  v_uid uuid;
  v_union_sql text;
  v_sql text;
  v_data jsonb;
  v_manifest jsonb;
  v_payload jsonb;
  v_cipher bytea;
  v_payload_sha256 text;
  v_table_count bigint;
  v_total_rows bigint;
  r record;
BEGIN
  v_uid := auth.uid();

  IF v_uid IS NULL OR NOT EXISTS (
    SELECT 1
    FROM backup_private.authorized_users au
    WHERE au.user_id = v_uid
  ) THEN
    RAISE EXCEPTION 'Backup export is not authorized.'
      USING ERRCODE = '42501';
  END IF;

  IF p_passphrase IS NULL OR length(p_passphrase) < 32 THEN
    RAISE EXCEPTION 'Backup encryption passphrase must contain at least 32 characters.'
      USING ERRCODE = '22023';
  END IF;

  -- One SQL statement gives all table data, counts and hashes one MVCC snapshot.
  FOR r IN
    SELECT c.relname
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public'
      AND c.relkind IN ('r', 'p')
      AND NOT c.relispartition
      AND (left(c.relname, 3) = 'v2_' OR left(c.relname, 3) = 'ai_')
    ORDER BY c.relname
  LOOP
    v_union_sql := pg_catalog.concat_ws(
      E'\nUNION ALL\n',
      v_union_sql,
      pg_catalog.format(
        'SELECT %L::text AS table_name,
                x.table_data,
                pg_catalog.jsonb_array_length(x.table_data)::bigint AS row_count,
                pg_catalog.encode(
                  extensions.digest(
                    pg_catalog.convert_to(x.table_data::text, ''UTF8''),
                    ''sha256''
                  ),
                  ''hex''
                ) AS sha256
         FROM (
           SELECT COALESCE(
             pg_catalog.jsonb_agg(
               pg_catalog.to_jsonb(t) ORDER BY pg_catalog.to_jsonb(t)::text
             ),
             ''[]''::jsonb
           ) AS table_data
           FROM public.%I AS t
         ) AS x',
        r.relname,
        r.relname
      )
    );
  END LOOP;

  IF v_union_sql IS NULL THEN
    RAISE EXCEPTION 'No public v2_* or ai_* tables were found.';
  END IF;

  v_sql := pg_catalog.format(
    'WITH table_data AS MATERIALIZED (%s)
     SELECT pg_catalog.jsonb_build_object(
       ''tables'',
       COALESCE(
         (SELECT pg_catalog.jsonb_object_agg(table_name, table_data) FROM table_data),
         ''{}''::jsonb
       ),
       ''table_manifest'',
       COALESCE(
         (SELECT pg_catalog.jsonb_object_agg(
           table_name,
           pg_catalog.jsonb_build_object(
             ''row_count'', row_count,
             ''sha256'', sha256
           )
         ) FROM table_data),
         ''{}''::jsonb
       ),
       ''auth_user_ids'',
       COALESCE(
         (SELECT pg_catalog.jsonb_agg(u.id::text ORDER BY u.id) FROM auth.users u),
         ''[]''::jsonb
       )
     )',
    v_union_sql
  );

  EXECUTE v_sql INTO v_data;

  SELECT
    count(*)::bigint,
    COALESCE(sum((e.value ->> 'row_count')::bigint), 0)::bigint
  INTO v_table_count, v_total_rows
  FROM pg_catalog.jsonb_each(v_data -> 'table_manifest') AS e(key, value);

  v_manifest := pg_catalog.jsonb_build_object(
    'format_version', 1,
    'source_project_ref', 'ueimhsrfsegjqzxkxbjc',
    'exported_at_utc', pg_catalog.to_char(
      pg_catalog.clock_timestamp() AT TIME ZONE 'UTC',
      'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'
    ),
    'table_count', v_table_count,
    'total_rows', v_total_rows,
    'tables', v_data -> 'table_manifest',
    'auth_user_ids', v_data -> 'auth_user_ids'
  );

  v_payload := pg_catalog.jsonb_build_object(
    'format', 'r0zklad-full-backup',
    'manifest', v_manifest,
    'tables', v_data -> 'tables'
  );

  v_payload_sha256 := pg_catalog.encode(
    extensions.digest(
      pg_catalog.convert_to(v_payload::text, 'UTF8'),
      'sha256'
    ),
    'hex'
  );

  v_cipher := extensions.pgp_sym_encrypt(
    v_payload::text,
    p_passphrase,
    'cipher-algo=aes256,compress-algo=1'
  );

  RETURN pg_catalog.jsonb_build_object(
    'format', 'r0zklad-encrypted-backup',
    'format_version', 1,
    'algorithm', 'OpenPGP AES-256 via pgcrypto',
    'payload_base64', pg_catalog.replace(
      pg_catalog.encode(v_cipher, 'base64'),
      E'\n',
      ''
    ),
    'payload_sha256', v_payload_sha256,
    'manifest', v_manifest
  );
END;
$function$;

ALTER FUNCTION public.v2_export_full_backup(text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.v2_export_full_backup(text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.v2_export_full_backup(text) FROM anon, authenticated;
GRANT EXECUTE ON FUNCTION public.v2_export_full_backup(text) TO authenticated;

COMMENT ON FUNCTION public.v2_export_full_backup(text) IS
'RZ-007. Read-only encrypted export of all public v2_* and ai_* tables. Callable only by Auth users explicitly allow-listed in backup_private.authorized_users. Passphrase is supplied per call and is never stored in the database.';
