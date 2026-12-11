-- RZ-001: grant the student-facing token-alias resolver to the intended client roles.
-- Target: r0zklad-dev (project ueimhsrfsegjqzxkxbjc).
-- This migration was already applied to r0zklad-dev as version 20261211130456.
-- It changes function privileges only; it does not change the function body,
-- table data, RLS configuration, or table-level grants.

REVOKE ALL ON FUNCTION public.v2_resolve_token_alias(uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.v2_resolve_token_alias(uuid)
  TO anon, authenticated;
