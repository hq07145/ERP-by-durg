-- ============================================================================
-- Migration: 202612290005_harden_get_customer_ledger_anon_acl.sql
-- Purpose:   Fix Critical Finding C-1 in public.get_customer_ledger().
--
-- Vulnerability fixed:
--   In 202612290001_customer_ledger_adjustments.sql, get_customer_ledger()
--   revoked EXECUTE from PUBLIC only (omitting Supabase's default direct grant
--   to anon) and set v_is_super := TRUE unconditionally when auth.uid() IS NULL.
--   That allowed unauthenticated PostgREST anon callers to read customer ledger
--   rows and Super Admin-only adjustment metadata.
--
-- Hardening applied (additive replacement only):
--   1. Preserve exact signature, return columns, and authenticated behavior.
--   2. When auth.uid() IS NULL, never inspect current_user (which is always
--      the function owner inside SECURITY DEFINER). Allow only:
--        - JWT claim role = 'service_role', OR
--        - Empty JWT claim role in a direct trusted DBA session
--          (session_user IN ('postgres', 'supabase_admin')).
--      Reject all other unauthenticated / anon callers with AUTH_REQUIRED (42501).
--   3. Explicitly REVOKE ALL EXECUTE from PUBLIC and anon; GRANT only to
--      authenticated and service_role.
-- ============================================================================

CREATE OR REPLACE FUNCTION public.get_customer_ledger(
  p_business_id UUID,
  p_customer_id UUID,
  p_limit INTEGER DEFAULT 100,
  p_offset INTEGER DEFAULT 0
)
RETURNS TABLE (
  id UUID,
  business_id UUID,
  customer_id UUID,
  customer_name TEXT,
  order_id UUID,
  order_number TEXT,
  payment_id UUID,
  payment_number TEXT,
  delivery_id UUID,
  delivery_number TEXT,
  entry_type TEXT,
  description TEXT,
  debit NUMERIC,
  credit NUMERIC,
  balance NUMERIC,
  entry_date DATE,
  created_at TIMESTAMPTZ,
  created_by UUID,
  adjustment_id UUID,
  adjustment_voucher_number TEXT,
  adjustment_type TEXT,
  adjustment_status TEXT,
  adjustment_is_reversal BOOLEAN,
  adjustment_narration TEXT,
  adjustment_reference_number TEXT,
  adjustment_posted_by_name TEXT,
  reverses_voucher_number TEXT,
  reversed_by_voucher_number TEXT
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_is_super BOOLEAN := FALSE;
  v_claims_raw TEXT := NULLIF(current_setting('request.jwt.claims', true), '');
  v_jwt_role TEXT := COALESCE(NULLIF(current_setting('request.jwt.claim.role', true), ''), '');
BEGIN
  -- Derive JWT role defensively without unsafe current_user checks
  IF v_jwt_role = '' AND v_claims_raw IS NOT NULL THEN
    BEGIN
      v_jwt_role := COALESCE(v_claims_raw::jsonb ->> 'role', '');
    EXCEPTION WHEN OTHERS THEN
      v_jwt_role := '';
    END;
  END IF;

  IF auth.uid() IS NOT NULL THEN
    IF NOT public.is_business_member(p_business_id)
       OR NOT public.has_business_permission(p_business_id, 'payments.view') THEN
      RAISE EXCEPTION 'FORBIDDEN: payments.view' USING ERRCODE = '42501';
    END IF;
    v_is_super := public.is_business_super_admin(p_business_id);
  ELSIF v_jwt_role = 'service_role' THEN
    v_is_super := TRUE;
  ELSIF v_jwt_role = '' AND session_user IN ('postgres', 'supabase_admin') THEN
    -- Direct trusted owner/DBA SQL session only (PostgREST uses session_user = 'authenticator')
    v_is_super := TRUE;
  ELSE
    RAISE EXCEPTION 'AUTH_REQUIRED: Authentication required to access customer ledger.'
      USING ERRCODE = '42501';
  END IF;

  RETURN QUERY
  SELECT
    cl.id,
    cl.business_id,
    cl.customer_id,
    c.name::text AS customer_name,
    cl.order_id,
    o.order_number::text,
    cl.payment_id,
    p.payment_number::text,
    cl.delivery_id,
    del.delivery_number::text,
    cl.entry_type::text,
    cl.description::text,
    cl.debit,
    cl.credit,
    cl.balance,
    cl.entry_date,
    cl.created_at,
    cl.created_by,
    CASE WHEN v_is_super THEN cl.adjustment_id ELSE NULL END AS adjustment_id,
    CASE WHEN v_is_super THEN adj.voucher_number::text ELSE NULL END AS adjustment_voucher_number,
    CASE WHEN v_is_super THEN adj.adjustment_type::text ELSE NULL END AS adjustment_type,
    CASE WHEN v_is_super THEN adj.status::text ELSE NULL END AS adjustment_status,
    CASE WHEN v_is_super THEN adj.is_reversal ELSE NULL END AS adjustment_is_reversal,
    CASE WHEN v_is_super THEN adj.narration::text ELSE NULL END AS adjustment_narration,
    CASE WHEN v_is_super THEN adj.reference_number::text ELSE NULL END AS adjustment_reference_number,
    CASE WHEN v_is_super THEN COALESCE(apu.name, apu.email)::text ELSE NULL END AS adjustment_posted_by_name,
    CASE WHEN v_is_super THEN orig_adj.voucher_number::text ELSE NULL END AS reverses_voucher_number,
    CASE WHEN v_is_super THEN rev_adj.voucher_number::text ELSE NULL END AS reversed_by_voucher_number
  FROM public.customer_ledger cl
  JOIN public.customers c ON c.id = cl.customer_id AND c.business_id = p_business_id
  LEFT JOIN public.orders o ON o.id = cl.order_id AND o.business_id = p_business_id
  LEFT JOIN public.payments p ON p.id = cl.payment_id AND p.business_id = p_business_id
  LEFT JOIN public.deliveries del ON del.id = cl.delivery_id AND del.business_id = p_business_id
  LEFT JOIN public.customer_ledger_adjustments adj ON adj.id = cl.adjustment_id AND adj.business_id = p_business_id
  LEFT JOIN public.users apu ON apu.id = adj.posted_by
  LEFT JOIN public.customer_ledger_adjustments orig_adj ON orig_adj.id = adj.reverses_adjustment_id AND orig_adj.business_id = p_business_id
  LEFT JOIN public.customer_ledger_adjustments rev_adj ON rev_adj.id = adj.reversed_by_adjustment_id AND rev_adj.business_id = p_business_id
  WHERE cl.business_id = p_business_id
    AND cl.customer_id = p_customer_id
  ORDER BY cl.entry_date DESC, cl.created_at DESC, cl.id DESC
  LIMIT p_limit OFFSET p_offset;
END;
$$;

REVOKE ALL ON FUNCTION public.get_customer_ledger(UUID, UUID, INTEGER, INTEGER) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_customer_ledger(UUID, UUID, INTEGER, INTEGER) TO authenticated, service_role;
