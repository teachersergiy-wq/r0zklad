-- RZ-007: verify a stored encrypted backup without returning plaintext.
CREATE OR REPLACE FUNCTION public.v2_verify_full_backup(
  p_payload_base64 text,
  p_expected_sha256 text,
  p_passphrase text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, extensions, backup_private
AS $function$
DECLARE
  v_uid uuid;
  v_cipher bytea;
  v_plain text;
  v_payload jsonb;
  v_tables jsonb;
  v_manifest_tables jsonb;
  v_entry jsonb;
  v_table_data jsonb;
  v_table_name text;
  v_actual_hash text;
  v_actual_count bigint;
  v_table_count bigint := 0;
  v_total_rows bigint := 0;
  v_expected_total bigint;
  v_actual_payload_hash text;
BEGIN
  v_uid := auth.uid();

  IF v_uid IS NULL OR NOT EXISTS (
    SELECT 1 FROM backup_private.authorized_users au
    WHERE au.user_id = v_uid
  ) THEN
    RAISE EXCEPTION 'Backup verification is not authorized.'
      USING ERRCODE = '42501';
  END IF;

  IF p_passphrase IS NULL OR length(p_passphrase) < 32 THEN
    RAISE EXCEPTION 'Backup encryption passphrase must contain at least 32 characters.'
      USING ERRCODE = '22023';
  END IF;

  IF p_payload_base64 IS NULL OR length(p_payload_base64) = 0
     OR length(p_payload_base64) > 30000000
     OR p_expected_sha256 !~ '^[0-9a-f]{64}$' THEN
    RETURN jsonb_build_object('valid', false, 'reason', 'invalid_input');
  END IF;

  BEGIN
    v_cipher := decode(regexp_replace(p_payload_base64, E'\\s', '', 'g'), 'base64');
    v_plain := pgp_sym_decrypt(v_cipher, p_passphrase);
    v_payload := v_plain::jsonb;
  EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object('valid', false, 'reason', 'decrypt_or_parse_failed');
  END;

  v_actual_payload_hash := encode(
    digest(convert_to(v_payload::text, 'UTF8'), 'sha256'),
    'hex'
  );

  IF v_actual_payload_hash <> p_expected_sha256 THEN
    RETURN jsonb_build_object('valid', false, 'reason', 'payload_hash_mismatch');
  END IF;

  IF v_payload ->> 'format' <> 'r0zklad-full-backup'
     OR (v_payload -> 'manifest' ->> 'format_version')::integer <> 1
     OR v_payload -> 'manifest' ->> 'source_project_ref' <> 'ueimhsrfsegjqzxkxbjc'
     OR jsonb_typeof(v_payload -> 'tables') <> 'object'
     OR jsonb_typeof(v_payload -> 'manifest' -> 'tables') <> 'object' THEN
    RETURN jsonb_build_object('valid', false, 'reason', 'unexpected_payload_structure');
  END IF;

  v_tables := v_payload -> 'tables';
  v_manifest_tables := v_payload -> 'manifest' -> 'tables';

  IF (SELECT count(*) FROM jsonb_object_keys(v_tables))
     <> (SELECT count(*) FROM jsonb_object_keys(v_manifest_tables)) THEN
    RETURN jsonb_build_object('valid', false, 'reason', 'table_manifest_mismatch');
  END IF;

  FOR v_table_name, v_entry IN
    SELECT key, value FROM jsonb_each(v_manifest_tables)
  LOOP
    v_table_data := v_tables -> v_table_name;

    IF v_table_data IS NULL OR jsonb_typeof(v_table_data) <> 'array' THEN
      RETURN jsonb_build_object('valid', false, 'reason', 'missing_table_data');
    END IF;

    v_actual_count := jsonb_array_length(v_table_data);
    v_actual_hash := encode(
      digest(convert_to(v_table_data::text, 'UTF8'), 'sha256'),
      'hex'
    );

    IF v_actual_count <> (v_entry ->> 'row_count')::bigint
       OR v_actual_hash <> v_entry ->> 'sha256' THEN
      RETURN jsonb_build_object('valid', false, 'reason', 'table_integrity_mismatch');
    END IF;

    v_table_count := v_table_count + 1;
    v_total_rows := v_total_rows + v_actual_count;
  END LOOP;

  v_expected_total := (v_payload -> 'manifest' ->> 'total_rows')::bigint;

  IF v_table_count <> (v_payload -> 'manifest' ->> 'table_count')::bigint
     OR v_total_rows <> v_expected_total THEN
    RETURN jsonb_build_object('valid', false, 'reason', 'manifest_totals_mismatch');
  END IF;

  RETURN jsonb_build_object(
    'valid', true,
    'source_project_ref', v_payload -> 'manifest' ->> 'source_project_ref',
    'exported_at_utc', v_payload -> 'manifest' ->> 'exported_at_utc',
    'table_count', v_table_count,
    'total_rows', v_total_rows,
    'payload_sha256', v_actual_payload_hash,
    'table_hashes_verified', true
  );
END;
$function$;

ALTER FUNCTION public.v2_verify_full_backup(text, text, text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.v2_verify_full_backup(text, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.v2_verify_full_backup(text, text, text) FROM anon, authenticated;
GRANT EXECUTE ON FUNCTION public.v2_verify_full_backup(text, text, text) TO authenticated;

COMMENT ON FUNCTION public.v2_verify_full_backup(text, text, text) IS
'RZ-007. Decrypts and verifies a supplied encrypted backup for an allow-listed backup Auth user. Returns only validation metadata, never plaintext or table contents.';
