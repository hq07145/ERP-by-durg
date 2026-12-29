-- ============================================================================
-- Migration: 202612300001_mask_adj_desc_and_harden_definer_guards.sql
-- Purpose:   Additive remediation for PR #15 final review findings M-1 and M-2.
--
-- Changes (CREATE OR REPLACE FUNCTION only; zero table/data changes):
--   M-1:
--     - public.get_customer_ledger(): mask cl.description to generic
--       'Ledger Adjustment' when cl.adjustment_id IS NOT NULL and caller is
--       not Super Admin. Preserve full descriptions for Super Admin and all
--       normal invoice/payment/credit-note/debit-note/delivery/return and
--       legacy adjustment (adjustment_id IS NULL) rows.
--
--   M-2:
--     - Replace dead current_user privilege checks inside SECURITY DEFINER
--       fallback branches with explicit JWT role + session_user guards
--       matching migration 202612290005:
--         * public.is_business_super_admin(UUID, UUID)
--         * public._generate_next_ledger_adjustment_number(UUID, DATE, BOOLEAN)
--           (also permits auth.uid() IS NOT NULL when caller is verified
--            business Super Admin so internal RPC calls from post/reverse work)
--         * public.get_customer_period_balance(UUID, UUID, DATE, DATE)
--
-- Preserves:
--   - Exact function signatures, return types, accounting calculations,
--     immutability, RLS policies, and intended ACL grants.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. M-2: public.is_business_super_admin(UUID, UUID)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.is_business_super_admin(
  p_business_id UUID,
  p_user_id UUID DEFAULT NULL
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
DECLARE
  v_user_id UUID;
  v_claims_raw TEXT := NULLIF(current_setting('request.jwt.claims', true), '');
  v_jwt_role TEXT := COALESCE(NULLIF(current_setting('request.jwt.claim.role', true), ''), '');
BEGIN
  IF p_business_id IS NULL THEN
    RETURN FALSE;
  END IF;

  IF auth.uid() IS NOT NULL THEN
    -- Authenticated request: strictly ignore p_user_id and verify JWT subject
    RETURN EXISTS (
      SELECT 1
      FROM public.users u
      JOIN public.user_roles ur ON ur.user_id = u.id
      JOIN public.roles r ON r.id = ur.role_id
      WHERE u.auth_user_id = auth.uid()
        AND u.business_id = p_business_id
        AND u.status = 'ACTIVE'
        AND r.business_id = p_business_id
        AND replace(replace(lower(trim(r.name)), ' ', '_'), '-', '_') = 'super_admin'
    );
  END IF;

  -- Derive JWT role defensively without unsafe current_user checks
  IF v_jwt_role = '' AND v_claims_raw IS NOT NULL THEN
    BEGIN
      v_jwt_role := COALESCE(v_claims_raw::jsonb ->> 'role', '');
    EXCEPTION WHEN OTHERS THEN
      v_jwt_role := '';
    END;
  END IF;

  -- Trusted server-side (service_role JWT) or direct DBA session only
  IF v_jwt_role <> 'service_role'
     AND NOT (v_jwt_role = '' AND session_user IN ('postgres', 'supabase_admin')) THEN
    RETURN FALSE;
  END IF;

  v_user_id := p_user_id;
  IF v_user_id IS NULL THEN
    RETURN FALSE;
  END IF;

  RETURN EXISTS (
    SELECT 1
    FROM public.users u
    JOIN public.user_roles ur ON ur.user_id = u.id
    JOIN public.roles r ON r.id = ur.role_id
    WHERE u.id = v_user_id
      AND u.business_id = p_business_id
      AND u.status = 'ACTIVE'
      AND r.business_id = p_business_id
      AND replace(replace(lower(trim(r.name)), ' ', '_'), '-', '_') = 'super_admin'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.is_business_super_admin(UUID, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_business_super_admin(UUID, UUID) TO authenticated, service_role;

-- ----------------------------------------------------------------------------
-- 2. M-2: public._generate_next_ledger_adjustment_number(UUID, DATE, BOOLEAN)
--    Internal helper invoked by post/reverse RPCs (which run under an
--    authenticated Super Admin JWT or trusted service_role / DBA session).
--    Direct EXECUTE remains revoked from PUBLIC, anon, and authenticated.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._generate_next_ledger_adjustment_number(
  p_business_id UUID,
  p_date DATE,
  p_is_reversal BOOLEAN DEFAULT FALSE
)
RETURNS TABLE(voucher_number TEXT, financial_year TEXT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
  v_claims_raw TEXT := NULLIF(current_setting('request.jwt.claims', true), '');
  v_jwt_role TEXT := COALESCE(NULLIF(current_setting('request.jwt.claim.role', true), ''), '');
  v_fy TEXT;
  v_prefix TEXT;
  v_seq RECORD;
  v_num BIGINT;
  v_padding INT := 6;
  v_result TEXT;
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
    -- Preserve internal calls made on behalf of an authenticated Super Admin RPC
    IF NOT public.is_business_super_admin(p_business_id) THEN
      RAISE EXCEPTION 'FORBIDDEN: internal helper' USING ERRCODE = '42501';
    END IF;
  ELSIF v_jwt_role = 'service_role' THEN
    NULL;
  ELSIF v_jwt_role = '' AND session_user IN ('postgres', 'supabase_admin') THEN
    -- Direct trusted owner/DBA SQL session only (PostgREST uses session_user = 'authenticator')
    NULL;
  ELSE
    RAISE EXCEPTION 'FORBIDDEN: internal helper' USING ERRCODE = '42501';
  END IF;

  v_fy := public.get_indian_financial_year(p_date);
  v_prefix := CASE WHEN p_is_reversal THEN 'RADJ-' ELSE 'ADJ-' END;

  -- Ensure sequence row exists then lock it
  INSERT INTO public.customer_ledger_adjustment_sequences (business_id, financial_year, next_val, padding, updated_at)
  VALUES (p_business_id, v_fy, 1, 6, NOW())
  ON CONFLICT (business_id, financial_year) DO NOTHING;

  SELECT * INTO v_seq
  FROM public.customer_ledger_adjustment_sequences
  WHERE business_id = p_business_id AND financial_year = v_fy
  FOR UPDATE;

  v_num := v_seq.next_val;
  v_padding := COALESCE(v_seq.padding, 6);

  -- Collision guard
  LOOP
    v_result := v_prefix || v_fy || '-' || LPAD(v_num::TEXT, v_padding, '0');
    IF NOT EXISTS (
      SELECT 1 FROM public.customer_ledger_adjustments
      WHERE business_id = p_business_id
        AND financial_year = v_fy
        AND customer_ledger_adjustments.voucher_number = v_result
    ) THEN
      EXIT;
    END IF;
    v_num := v_num + 1;
  END LOOP;

  UPDATE public.customer_ledger_adjustment_sequences
  SET next_val = v_num + 1, updated_at = NOW()
  WHERE business_id = p_business_id AND financial_year = v_fy;

  RETURN QUERY SELECT v_result, v_fy;
END;
$$;

REVOKE ALL ON FUNCTION public._generate_next_ledger_adjustment_number(UUID, DATE, BOOLEAN) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._generate_next_ledger_adjustment_number(UUID, DATE, BOOLEAN) TO service_role;

-- ----------------------------------------------------------------------------
-- 3. M-2: public.get_customer_period_balance(uuid, uuid, date, date)
--    Accounting calculations preserved verbatim from 202612290001.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_customer_period_balance(
  p_business_id uuid,
  p_customer_id uuid,
  p_start_date date,
  p_end_date date
) RETURNS TABLE(
  customer_id uuid,
  period_start_date date,
  period_end_date date,
  day_before_start date,
  opening_balance numeric,
  opening_balance_type text,
  period_sales numeric,
  period_payments numeric,
  period_credits_adjustments numeric,
  period_debits_adjustments numeric,
  period_net_change numeric,
  closing_balance numeric,
  closing_balance_type text,
  closing_due numeric,
  closing_advance numeric
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
#variable_conflict use_column
DECLARE
  v_claims_raw TEXT := NULLIF(current_setting('request.jwt.claims', true), '');
  v_jwt_role TEXT := COALESCE(NULLIF(current_setting('request.jwt.claim.role', true), ''), '');
  v_today_ist DATE := (NOW() AT TIME ZONE 'Asia/Kolkata')::date;
  v_effective_end DATE;
  v_day_before DATE;
  v_bal_before NUMERIC := 0;
  v_opening NUMERIC := 0;
  v_ob RECORD;
  v_inv_debits NUMERIC := 0;
  v_inv_reversals NUMERIC := 0;
  v_sales NUMERIC := 0;
  v_excess_reversals NUMERIC := 0;
  v_payments NUMERIC := 0;
  v_other_credits NUMERIC := 0;
  v_credit_adj NUMERIC := 0;
  v_debit_adj NUMERIC := 0;
  v_closing NUMERIC := 0;
  v_closing_due NUMERIC := 0;
  v_closing_adv NUMERIC := 0;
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
    IF NOT public.is_business_member(p_business_id) OR NOT (
      public.has_business_permission(p_business_id, 'customers.view') OR
      public.has_business_permission(p_business_id, 'payments.view')
    ) THEN
      RAISE EXCEPTION 'FORBIDDEN: customers.view' USING ERRCODE = '42501';
    END IF;
  ELSIF v_jwt_role = 'service_role' THEN
    NULL;
  ELSIF v_jwt_role = '' AND session_user IN ('postgres', 'supabase_admin') THEN
    -- Direct trusted owner/DBA SQL session only (PostgREST uses session_user = 'authenticator')
    NULL;
  ELSE
    RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE = '42501';
  END IF;

  IF p_start_date > p_end_date THEN
    RAISE EXCEPTION 'INVALID_DATE_RANGE: start_date cannot be greater than end_date';
  END IF;

  v_effective_end := LEAST(p_end_date, v_today_ist);
  v_day_before := p_start_date - 1;
  v_bal_before := public.calculate_customer_balance_as_of(p_business_id, p_customer_id, v_day_before);

  IF v_bal_before != 0 THEN
    v_opening := v_bal_before;
  ELSE
    SELECT * INTO v_ob
    FROM public.customer_opening_balances
    WHERE business_id = p_business_id
      AND customer_id = p_customer_id
      AND deleted_at IS NULL
      AND as_on_date >= p_start_date
      AND as_on_date <= v_effective_end
    ORDER BY as_on_date ASC, created_at ASC
    LIMIT 1;

    IF FOUND THEN
      v_opening := CASE
        WHEN COALESCE(v_ob.initial_balance_type, v_ob.balance_type) = 'RECEIVABLE'
          THEN COALESCE(v_ob.initial_amount, v_ob.amount)
        ELSE
          -COALESCE(v_ob.initial_amount, v_ob.amount)
      END;
    ELSE
      v_opening := 0;
    END IF;
  END IF;

  SELECT COALESCE(SUM(debit), 0) INTO v_inv_debits
  FROM public.customer_ledger
  WHERE business_id = p_business_id
    AND customer_id = p_customer_id
    AND entry_date >= p_start_date
    AND entry_date <= v_effective_end
    AND entry_type = 'INVOICE';

  SELECT COALESCE(SUM(credit), 0) INTO v_inv_reversals
  FROM public.customer_ledger
  WHERE business_id = p_business_id
    AND customer_id = p_customer_id
    AND entry_date >= p_start_date
    AND entry_date <= v_effective_end
    AND entry_type = 'ADJUSTMENT'
    AND (order_id IS NOT NULL OR delivery_id IS NOT NULL);

  IF v_inv_debits >= v_inv_reversals THEN
    v_sales := v_inv_debits - v_inv_reversals;
    v_excess_reversals := 0;
  ELSE
    v_sales := 0;
    v_excess_reversals := v_inv_reversals - v_inv_debits;
  END IF;

  SELECT COALESCE(SUM(credit), 0) INTO v_payments
  FROM public.customer_ledger
  WHERE business_id = p_business_id
    AND customer_id = p_customer_id
    AND entry_date >= p_start_date
    AND entry_date <= v_effective_end
    AND entry_type = 'PAYMENT';

  SELECT COALESCE(SUM(credit), 0) INTO v_other_credits
  FROM public.customer_ledger cl
  WHERE cl.business_id = p_business_id
    AND cl.customer_id = p_customer_id
    AND cl.entry_date >= p_start_date
    AND cl.entry_date <= v_effective_end
    AND (
      cl.entry_type = 'CREDIT_NOTE'
      OR (cl.entry_type = 'ADJUSTMENT' AND cl.order_id IS NULL AND cl.delivery_id IS NULL)
    );

  v_credit_adj := v_other_credits + v_excess_reversals;

  -- Include ADJUSTMENT debits (Debit Adjustments & Credit Reversals)
  SELECT COALESCE(SUM(debit), 0) INTO v_debit_adj
  FROM public.customer_ledger cl
  WHERE cl.business_id = p_business_id
    AND cl.customer_id = p_customer_id
    AND cl.entry_date >= p_start_date
    AND cl.entry_date <= v_effective_end
    AND (
      cl.entry_type = 'DEBIT_NOTE'
      OR (cl.entry_type = 'ADJUSTMENT' AND cl.debit > 0)
    );

  v_closing := public.calculate_customer_balance_as_of(p_business_id, p_customer_id, v_effective_end);

  IF v_closing > 0 THEN
    v_closing_due := v_closing;
    v_closing_adv := 0;
  ELSIF v_closing < 0 THEN
    v_closing_due := 0;
    v_closing_adv := ABS(v_closing);
  ELSE
    v_closing_due := 0;
    v_closing_adv := 0;
  END IF;

  RETURN QUERY SELECT
    p_customer_id,
    p_start_date,
    v_effective_end,
    v_day_before,
    ABS(v_opening),
    (CASE WHEN v_opening >= 0 THEN 'RECEIVABLE' ELSE 'PAYABLE' END)::TEXT,
    v_sales,
    v_payments,
    v_credit_adj,
    v_debit_adj,
    (v_sales + v_debit_adj - v_payments - v_credit_adj),
    v_closing,
    (CASE WHEN v_closing >= 0 THEN 'RECEIVABLE' ELSE 'PAYABLE' END)::TEXT,
    v_closing_due,
    v_closing_adv;
END;
$$;

REVOKE ALL ON FUNCTION public.get_customer_period_balance(uuid, uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_customer_period_balance(uuid, uuid, date, date) TO authenticated, service_role;

-- ----------------------------------------------------------------------------
-- 4. M-1: public.get_customer_ledger(UUID, UUID, INTEGER, INTEGER)
--    Mask cl.description for linked adjustment rows (adjustment_id IS NOT NULL)
--    when caller is not Super Admin. Preserves 202612290005 guard & ACLs.
-- ----------------------------------------------------------------------------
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
    CASE
      WHEN cl.adjustment_id IS NOT NULL AND NOT v_is_super THEN 'Ledger Adjustment'::text
      ELSE cl.description::text
    END AS description,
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
