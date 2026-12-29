-- ============================================================================
-- Migration: 202612290004_get_my_auth_context_rpc.sql
-- Purpose:   Least-privilege auth-context resolver RPC compatible with
--            202610070005_security_hardening.sql RLS policies on public.roles,
--            public.role_permissions, and public.user_permissions.
--
-- Security Properties:
--   - Zero input parameters (cannot query another user or business).
--   - Strictly anchored to auth.uid(); returns NULL if unauthenticated,
--     inactive user, inactive business, or missing role.
--   - Exact permission override precedence matching has_business_permission():
--     role_permissions minus user_permissions(allowed = FALSE)
--     union user_permissions(allowed = TRUE).
--   - SECURITY DEFINER with fixed search_path = public.
--   - EXECUTE revoked from PUBLIC and anon; granted to authenticated only.
--   - Does NOT weaken or modify any existing RLS policy.
-- ============================================================================

CREATE OR REPLACE FUNCTION public.get_my_auth_context()
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_auth_uid UUID := auth.uid();
  v_user RECORD;
  v_business RECORD;
  v_role RECORD;
  v_permissions TEXT[];
BEGIN
  IF v_auth_uid IS NULL THEN
    RETURN NULL;
  END IF;

  SELECT
    u.id,
    u.business_id,
    u.auth_user_id,
    u.name,
    u.email,
    u.phone,
    u.status,
    u.created_at,
    u.updated_at
  INTO v_user
  FROM public.users u
  WHERE u.auth_user_id = v_auth_uid
    AND u.status = 'ACTIVE'
  ORDER BY u.created_at ASC, u.id ASC
  LIMIT 1;

  IF NOT FOUND THEN
    RETURN NULL;
  END IF;

  SELECT
    b.id,
    b.status,
    b.name,
    b.legal_name
  INTO v_business
  FROM public.businesses b
  WHERE b.id = v_user.business_id
    AND b.status = 'ACTIVE'
  LIMIT 1;

  IF NOT FOUND THEN
    RETURN NULL;
  END IF;

  SELECT
    r.id,
    r.business_id,
    r.name,
    r.description,
    r.created_at,
    r.updated_at
  INTO v_role
  FROM public.user_roles ur
  JOIN public.roles r
    ON r.id = ur.role_id
   AND r.business_id = v_user.business_id
  WHERE ur.user_id = v_user.id
    AND ur.business_id = v_user.business_id
  ORDER BY ur.created_at ASC, r.id ASC
  LIMIT 1;

  IF NOT FOUND THEN
    RETURN NULL;
  END IF;

  SELECT COALESCE(ARRAY_AGG(DISTINCT perm_key ORDER BY perm_key), ARRAY[]::TEXT[])
  INTO v_permissions
  FROM (
    SELECT (p.module || '.' || p.action) AS perm_key
    FROM public.role_permissions rp
    JOIN public.permissions p ON p.id = rp.permission_id
    WHERE rp.role_id = v_role.id
      AND NOT EXISTS (
        SELECT 1
        FROM public.user_permissions up
        WHERE up.user_id = v_user.id
          AND up.permission_id = rp.permission_id
          AND up.allowed = FALSE
      )
    UNION
    SELECT (p.module || '.' || p.action) AS perm_key
    FROM public.user_permissions up
    JOIN public.permissions p ON p.id = up.permission_id
    WHERE up.user_id = v_user.id
      AND up.allowed = TRUE
  ) effective_perms;

  RETURN jsonb_build_object(
    'authUserId', v_auth_uid,
    'user', jsonb_build_object(
      'id', v_user.id,
      'business_id', v_user.business_id,
      'auth_user_id', v_user.auth_user_id,
      'name', v_user.name,
      'email', v_user.email,
      'phone', v_user.phone,
      'status', v_user.status,
      'created_at', v_user.created_at,
      'updated_at', v_user.updated_at
    ),
    'role', jsonb_build_object(
      'id', v_role.id,
      'business_id', v_role.business_id,
      'name', v_role.name,
      'description', v_role.description,
      'created_at', v_role.created_at,
      'updated_at', v_role.updated_at
    ),
    'roleKey', replace(replace(lower(trim(v_role.name)), ' ', '_'), '-', '_'),
    'permissions', to_jsonb(v_permissions),
    'businessName', COALESCE(
      NULLIF(trim(v_business.legal_name), ''),
      NULLIF(trim(v_business.name), ''),
      'SANKALP IRRIGATION'
    )
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_my_auth_context() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_my_auth_context() TO authenticated;
