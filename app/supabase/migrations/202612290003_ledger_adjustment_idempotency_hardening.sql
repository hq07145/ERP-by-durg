-- ============================================================================
-- Migration: 202612290003_ledger_adjustment_idempotency_hardening.sql
-- Purpose:   Additive idempotency security hardening for Customer Ledger
--            Adjustment RPCs without altering historical migration files.
--
-- Changes:
--   1. Enforce <= 128 character idempotency-key validation in both
--      post_customer_ledger_adjustment and reverse_customer_ledger_adjustment.
--   2. Serialize requests sharing (business_id, idempotency_key) via
--      transaction-scoped advisory locks before row locks to prevent
--      cross-customer / cross-voucher 23505 race errors and deadlocks.
--   3. post_customer_ledger_adjustment: verify existing row matches
--      is_reversal = FALSE, customer_id, adjustment_type, amount, and
--      adjustment_date; otherwise raise IDEMPOTENCY_KEY_CONFLICT (23505).
--   4. reverse_customer_ledger_adjustment: verify existing row matches
--      is_reversal = TRUE and reverses_adjustment_id = requested original
--      voucher; otherwise raise IDEMPOTENCY_KEY_CONFLICT (23505).
--   5. Harmonize replay JSON response keys with initial write responses
--      without inventing historical balance_before values (returned as NULL).
--   6. Preserve SECURITY DEFINER, search_path, RLS, immutability, and ACLs.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Hardened RPC: Post Immediate Super Admin Customer Ledger Adjustment
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.post_customer_ledger_adjustment(
  p_business_id UUID,
  p_customer_id UUID,
  p_adjustment_type TEXT,
  p_amount NUMERIC,
  p_adjustment_date DATE,
  p_narration TEXT,
  p_reference_number TEXT DEFAULT NULL,
  p_idempotency_key TEXT DEFAULT NULL,
  p_operator_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_today_ist DATE := (NOW() AT TIME ZONE 'Asia/Kolkata')::date;
  v_actor_id UUID;
  v_adj_type TEXT;
  v_amount NUMERIC(14, 2);
  v_narration TEXT;
  v_ref_no TEXT;
  v_idem_key TEXT;
  v_cust RECORD;
  v_ob RECORD;
  v_existing RECORD;
  v_adj_id UUID;
  v_ledger_id UUID;
  v_voucher RECORD;
  v_debit NUMERIC(14, 2) := 0;
  v_credit NUMERIC(14, 2) := 0;
  v_bal_before NUMERIC(14, 2) := 0;
  v_bal_after NUMERIC(14, 2) := 0;
  v_desc TEXT;
BEGIN
  -- 1. Strict Super Admin authorization
  IF NOT public.is_business_super_admin(p_business_id, p_operator_id) THEN
    RAISE EXCEPTION 'FORBIDDEN: Only Super Admin can post customer ledger adjustments.'
      USING ERRCODE = '42501';
  END IF;

  -- Resolve trusted actor ID
  IF auth.uid() IS NOT NULL THEN
    SELECT id INTO v_actor_id
    FROM public.users
    WHERE auth_user_id = auth.uid()
      AND business_id = p_business_id
      AND status = 'ACTIVE'
    LIMIT 1;
  ELSE
    v_actor_id := p_operator_id;
  END IF;

  IF v_actor_id IS NULL THEN
    RAISE EXCEPTION 'AUTH_REQUIRED: Unable to resolve active Super Admin actor.'
      USING ERRCODE = '42501';
  END IF;

  -- 2. Normalize & validate inputs
  v_adj_type := UPPER(btrim(COALESCE(p_adjustment_type, '')));
  IF v_adj_type NOT IN ('CREDIT', 'DEBIT') THEN
    RAISE EXCEPTION 'INVALID_ADJUSTMENT_TYPE: Must be CREDIT or DEBIT.'
      USING ERRCODE = '23514';
  END IF;

  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: Adjustment amount must be greater than zero.'
      USING ERRCODE = '23514';
  END IF;

  IF p_amount <> ROUND(p_amount, 2) THEN
    RAISE EXCEPTION 'INVALID_AMOUNT_PRECISION: Amount cannot have more than 2 decimal places.'
      USING ERRCODE = '23514';
  END IF;
  v_amount := ROUND(p_amount, 2);

  IF p_adjustment_date IS NULL THEN
    RAISE EXCEPTION 'INVALID_DATE: Adjustment date is required.'
      USING ERRCODE = '23514';
  END IF;

  IF p_adjustment_date > v_today_ist THEN
    RAISE EXCEPTION 'FUTURE_DATE_NOT_ALLOWED: Adjustment date cannot be in the future (IST).'
      USING ERRCODE = '23514';
  END IF;

  v_narration := btrim(COALESCE(p_narration, ''));
  IF length(v_narration) < 3 OR length(v_narration) > 1000 THEN
    RAISE EXCEPTION 'INVALID_NARRATION: Reason / Narration must be between 3 and 1000 characters.'
      USING ERRCODE = '23514';
  END IF;

  v_ref_no := NULLIF(btrim(COALESCE(p_reference_number, '')), '');
  IF v_ref_no IS NOT NULL AND length(v_ref_no) > 128 THEN
    RAISE EXCEPTION 'INVALID_REFERENCE: Reference number cannot exceed 128 characters.'
      USING ERRCODE = '23514';
  END IF;

  v_idem_key := NULLIF(btrim(COALESCE(p_idempotency_key, '')), '');
  IF v_idem_key IS NOT NULL AND length(v_idem_key) > 128 THEN
    RAISE EXCEPTION 'INVALID_IDEMPOTENCY_KEY: Key cannot exceed 128 characters.'
      USING ERRCODE = '23514';
  END IF;

  -- 3. Transaction-scoped advisory lock per (business_id, idempotency_key)
  --    Acquired BEFORE row locks to keep global lock ordering acyclic:
  --    advisory(business_id, idem_key) -> customer_ledger_adjustments -> customers
  IF v_idem_key IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(
      hashtextextended(p_business_id::text || ':cla_idem:' || v_idem_key, 0)
    );
  END IF;

  -- 4. Lock customer row to serialize concurrent postings for the same customer
  SELECT * INTO v_cust
  FROM public.customers
  WHERE id = p_customer_id AND business_id = p_business_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'CUSTOMER_NOT_FOUND: Customer does not belong to this business.'
      USING ERRCODE = 'P0002';
  END IF;

  -- 5. Strict idempotency check (after advisory + customer locks)
  IF v_idem_key IS NOT NULL THEN
    SELECT * INTO v_existing
    FROM public.customer_ledger_adjustments
    WHERE business_id = p_business_id
      AND idempotency_key = v_idem_key;

    IF FOUND THEN
      IF v_existing.is_reversal IS DISTINCT FROM FALSE
         OR v_existing.customer_id IS DISTINCT FROM p_customer_id
         OR v_existing.adjustment_type IS DISTINCT FROM v_adj_type
         OR v_existing.amount IS DISTINCT FROM v_amount
         OR v_existing.adjustment_date IS DISTINCT FROM p_adjustment_date
      THEN
        RAISE EXCEPTION 'IDEMPOTENCY_KEY_CONFLICT: Idempotency key has already been used for a different adjustment request.'
          USING ERRCODE = '23505';
      END IF;

      -- Harmonized replay payload (balance_before is not stored on the row, so NULL)
      RETURN jsonb_build_object(
        'success', TRUE,
        'already_posted', TRUE,
        'adjustment_id', v_existing.id,
        'voucher_number', v_existing.voucher_number,
        'financial_year', v_existing.financial_year,
        'customer_id', v_existing.customer_id,
        'customer_name', v_cust.name,
        'adjustment_type', v_existing.adjustment_type,
        'amount', v_existing.amount,
        'adjustment_date', v_existing.adjustment_date,
        'narration', v_existing.narration,
        'reference_number', v_existing.reference_number,
        'status', v_existing.status,
        'ledger_entry_id', v_existing.ledger_entry_id,
        'balance_before', NULL,
        'balance_after', public.calculate_customer_balance_as_of(p_business_id, v_existing.customer_id, v_today_ist)
      );
    END IF;
  END IF;

  -- 6. Guard against backdating prior to customer's active initial opening balance date
  SELECT * INTO v_ob
  FROM public.customer_opening_balances
  WHERE business_id = p_business_id
    AND customer_id = p_customer_id
    AND deleted_at IS NULL
  ORDER BY as_on_date DESC, created_at DESC
  LIMIT 1;

  IF FOUND AND p_adjustment_date < COALESCE(v_ob.initial_as_on_date, v_ob.as_on_date) THEN
    RAISE EXCEPTION 'ADJUSTMENT_DATE_BEFORE_OPENING_BALANCE: Date cannot be earlier than customer opening balance date (%).',
      COALESCE(v_ob.initial_as_on_date, v_ob.as_on_date)
      USING ERRCODE = '23514';
  END IF;

  -- 7. Capture balance before posting using authoritative engine
  v_bal_before := public.calculate_customer_balance_as_of(p_business_id, p_customer_id, v_today_ist);

  -- 8. Allocate unique FY-scoped voucher number
  SELECT * INTO v_voucher
  FROM public._generate_next_ledger_adjustment_number(p_business_id, p_adjustment_date, FALSE);

  v_adj_id := gen_random_uuid();
  v_ledger_id := gen_random_uuid();

  IF v_adj_type = 'DEBIT' THEN
    v_debit := v_amount;
    v_credit := 0;
    v_desc := 'Debit Adjustment (' || v_voucher.voucher_number || '): ' || v_narration;
  ELSE
    v_debit := 0;
    v_credit := v_amount;
    v_desc := 'Credit Adjustment / Discount (' || v_voucher.voucher_number || '): ' || v_narration;
  END IF;

  -- 9. Insert immutable adjustment voucher (FK to customer_ledger is deferrable)
  INSERT INTO public.customer_ledger_adjustments (
    id, business_id, customer_id, voucher_number, financial_year,
    adjustment_type, currency, amount, adjustment_date, narration,
    reference_number, status, is_reversal, ledger_entry_id,
    idempotency_key, created_by, created_at, posted_by, posted_at, updated_at
  ) VALUES (
    v_adj_id, p_business_id, p_customer_id, v_voucher.voucher_number, v_voucher.financial_year,
    v_adj_type, 'INR', v_amount, p_adjustment_date, v_narration,
    v_ref_no, 'POSTED', FALSE, v_ledger_id,
    v_idem_key, v_actor_id, NOW(), v_actor_id, NOW(), NOW()
  );

  -- 10. Insert exactly ONE linked entry into existing public.customer_ledger
  --     Keep order_id, delivery_id, payment_id, return_id strictly NULL
  INSERT INTO public.customer_ledger (
    id, business_id, customer_id, order_id, payment_id, delivery_id, return_id,
    adjustment_id, entry_type, description, debit, credit, balance,
    entry_date, created_by, created_at
  ) VALUES (
    v_ledger_id, p_business_id, p_customer_id, NULL, NULL, NULL, NULL,
    v_adj_id, 'ADJUSTMENT', v_desc, v_debit, v_credit, v_bal_before + v_debit - v_credit,
    p_adjustment_date, v_actor_id, NOW()
  );

  -- 11. Recalculate authoritative running ledger balance
  PERFORM public._recalculate_customer_ledger_core(p_business_id, p_customer_id);

  v_bal_after := public.calculate_customer_balance_as_of(p_business_id, p_customer_id, v_today_ist);

  -- 12. Audit log
  INSERT INTO public.audit_logs (
    business_id, user_id, action, entity_type, entity_id, old_data, new_data
  ) VALUES (
    p_business_id, v_actor_id, 'CUSTOMER_LEDGER_ADJUSTMENT_POSTED',
    'customer_ledger_adjustments', v_adj_id,
    NULL,
    jsonb_build_object(
      'voucher_number', v_voucher.voucher_number,
      'financial_year', v_voucher.financial_year,
      'customer_id', p_customer_id,
      'customer_name', v_cust.name,
      'adjustment_type', v_adj_type,
      'amount', v_amount,
      'currency', 'INR',
      'adjustment_date', p_adjustment_date,
      'narration', v_narration,
      'reference_number', v_ref_no,
      'ledger_entry_id', v_ledger_id,
      'balance_before', v_bal_before,
      'balance_after', v_bal_after
    )
  );

  RETURN jsonb_build_object(
    'success', TRUE,
    'already_posted', FALSE,
    'adjustment_id', v_adj_id,
    'voucher_number', v_voucher.voucher_number,
    'financial_year', v_voucher.financial_year,
    'customer_id', p_customer_id,
    'customer_name', v_cust.name,
    'adjustment_type', v_adj_type,
    'amount', v_amount,
    'adjustment_date', p_adjustment_date,
    'narration', v_narration,
    'reference_number', v_ref_no,
    'status', 'POSTED',
    'ledger_entry_id', v_ledger_id,
    'balance_before', v_bal_before,
    'balance_after', v_bal_after
  );
END;
$$;

REVOKE ALL ON FUNCTION public.post_customer_ledger_adjustment(UUID, UUID, TEXT, NUMERIC, DATE, TEXT, TEXT, TEXT, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_customer_ledger_adjustment(UUID, UUID, TEXT, NUMERIC, DATE, TEXT, TEXT, TEXT, UUID) TO authenticated, service_role;

-- ----------------------------------------------------------------------------
-- 2. Hardened RPC: Reverse a Posted Customer Ledger Adjustment
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.reverse_customer_ledger_adjustment(
  p_business_id UUID,
  p_adjustment_id UUID,
  p_reversal_reason TEXT,
  p_reversal_date DATE DEFAULT NULL,
  p_idempotency_key TEXT DEFAULT NULL,
  p_operator_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_today_ist DATE := (NOW() AT TIME ZONE 'Asia/Kolkata')::date;
  v_actor_id UUID;
  v_orig RECORD;
  v_cust RECORD;
  v_existing RECORD;
  v_reason TEXT;
  v_rev_date DATE;
  v_idem_key TEXT;
  v_rev_type TEXT;
  v_rev_id UUID;
  v_rev_ledger_id UUID;
  v_voucher RECORD;
  v_debit NUMERIC(14, 2) := 0;
  v_credit NUMERIC(14, 2) := 0;
  v_bal_before NUMERIC(14, 2) := 0;
  v_bal_after NUMERIC(14, 2) := 0;
  v_desc TEXT;
BEGIN
  -- 1. Strict Super Admin authorization
  IF NOT public.is_business_super_admin(p_business_id, p_operator_id) THEN
    RAISE EXCEPTION 'FORBIDDEN: Only Super Admin can reverse customer ledger adjustments.'
      USING ERRCODE = '42501';
  END IF;

  IF auth.uid() IS NOT NULL THEN
    SELECT id INTO v_actor_id
    FROM public.users
    WHERE auth_user_id = auth.uid()
      AND business_id = p_business_id
      AND status = 'ACTIVE'
    LIMIT 1;
  ELSE
    v_actor_id := p_operator_id;
  END IF;

  IF v_actor_id IS NULL THEN
    RAISE EXCEPTION 'AUTH_REQUIRED: Unable to resolve active Super Admin actor.'
      USING ERRCODE = '42501';
  END IF;

  -- 2. Validate inputs
  v_reason := btrim(COALESCE(p_reversal_reason, ''));
  IF length(v_reason) < 3 OR length(v_reason) > 1000 THEN
    RAISE EXCEPTION 'INVALID_REVERSAL_REASON: Reversal reason must be between 3 and 1000 characters.'
      USING ERRCODE = '23514';
  END IF;

  v_rev_date := COALESCE(p_reversal_date, v_today_ist);
  IF v_rev_date > v_today_ist THEN
    RAISE EXCEPTION 'FUTURE_DATE_NOT_ALLOWED: Reversal date cannot be in the future (IST).'
      USING ERRCODE = '23514';
  END IF;

  v_idem_key := NULLIF(btrim(COALESCE(p_idempotency_key, '')), '');
  IF v_idem_key IS NOT NULL AND length(v_idem_key) > 128 THEN
    RAISE EXCEPTION 'INVALID_IDEMPOTENCY_KEY: Key cannot exceed 128 characters.'
      USING ERRCODE = '23514';
  END IF;

  -- 3. Transaction-scoped advisory lock per (business_id, idempotency_key)
  --    Acquired BEFORE row locks to keep global lock ordering acyclic:
  --    advisory(business_id, idem_key) -> customer_ledger_adjustments -> customers
  IF v_idem_key IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(
      hashtextextended(p_business_id::text || ':cla_idem:' || v_idem_key, 0)
    );
  END IF;

  -- 4. Lock original adjustment voucher
  SELECT * INTO v_orig
  FROM public.customer_ledger_adjustments
  WHERE id = p_adjustment_id AND business_id = p_business_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ADJUSTMENT_NOT_FOUND: Adjustment voucher not found in this business.'
      USING ERRCODE = 'P0002';
  END IF;

  -- 5. Strict idempotency check (after advisory + original voucher locks)
  IF v_idem_key IS NOT NULL THEN
    SELECT * INTO v_existing
    FROM public.customer_ledger_adjustments
    WHERE business_id = p_business_id
      AND idempotency_key = v_idem_key;

    IF FOUND THEN
      IF v_existing.is_reversal IS DISTINCT FROM TRUE
         OR v_existing.reverses_adjustment_id IS DISTINCT FROM v_orig.id
      THEN
        RAISE EXCEPTION 'IDEMPOTENCY_KEY_CONFLICT: Idempotency key has already been used for a different voucher.'
          USING ERRCODE = '23505';
      END IF;

      -- Harmonized replay payload (balance_before is not stored on the row, so NULL)
      RETURN jsonb_build_object(
        'success', TRUE,
        'already_reversed', TRUE,
        'original_adjustment_id', v_orig.id,
        'original_voucher_number', v_orig.voucher_number,
        'reversal_adjustment_id', v_existing.id,
        'reversal_voucher_number', v_existing.voucher_number,
        'reversal_type', v_existing.adjustment_type,
        'amount', v_existing.amount,
        'reversal_date', v_existing.adjustment_date,
        'reversal_ledger_entry_id', v_existing.ledger_entry_id,
        'balance_before', NULL,
        'balance_after', public.calculate_customer_balance_as_of(p_business_id, v_orig.customer_id, v_today_ist)
      );
    END IF;
  END IF;

  IF v_orig.is_reversal THEN
    RAISE EXCEPTION 'CANNOT_REVERSE_REVERSAL: A reversal voucher cannot itself be reversed.'
      USING ERRCODE = '23514';
  END IF;

  IF v_orig.status = 'REVERSED' OR v_orig.reversed_by_adjustment_id IS NOT NULL THEN
    RAISE EXCEPTION 'ALREADY_REVERSED: Voucher % has already been reversed.', v_orig.voucher_number
      USING ERRCODE = '23514';
  END IF;

  IF v_rev_date < v_orig.adjustment_date THEN
    RAISE EXCEPTION 'INVALID_REVERSAL_DATE: Reversal date cannot precede original adjustment date (%).',
      v_orig.adjustment_date
      USING ERRCODE = '23514';
  END IF;

  -- 6. Lock customer row for balance recalculation consistency
  SELECT * INTO v_cust
  FROM public.customers
  WHERE id = v_orig.customer_id AND business_id = p_business_id
  FOR UPDATE;

  v_bal_before := public.calculate_customer_balance_as_of(p_business_id, v_orig.customer_id, v_today_ist);

  -- Flip direction to cancel out original entry
  IF v_orig.adjustment_type = 'CREDIT' THEN
    v_rev_type := 'DEBIT';
    v_debit := v_orig.amount;
    v_credit := 0;
  ELSE
    v_rev_type := 'CREDIT';
    v_debit := 0;
    v_credit := v_orig.amount;
  END IF;

  SELECT * INTO v_voucher
  FROM public._generate_next_ledger_adjustment_number(p_business_id, v_rev_date, TRUE);

  v_rev_id := gen_random_uuid();
  v_rev_ledger_id := gen_random_uuid();
  v_desc := 'Reversal of ' || v_orig.voucher_number || ' (' || v_voucher.voucher_number || '): ' || v_reason;

  -- 7. Insert reversal voucher
  INSERT INTO public.customer_ledger_adjustments (
    id, business_id, customer_id, voucher_number, financial_year,
    adjustment_type, currency, amount, adjustment_date, narration,
    reference_number, status, is_reversal, reverses_adjustment_id, reversal_reason,
    ledger_entry_id, idempotency_key,
    created_by, created_at, posted_by, posted_at, updated_at
  ) VALUES (
    v_rev_id, p_business_id, v_orig.customer_id, v_voucher.voucher_number, v_voucher.financial_year,
    v_rev_type, 'INR', v_orig.amount, v_rev_date,
    'Reversal of ' || v_orig.voucher_number || ': ' || v_reason,
    v_orig.voucher_number, 'POSTED', TRUE, v_orig.id, v_reason,
    v_rev_ledger_id, v_idem_key,
    v_actor_id, NOW(), v_actor_id, NOW(), NOW()
  );

  -- 8. Insert compensating entry into existing public.customer_ledger
  INSERT INTO public.customer_ledger (
    id, business_id, customer_id, order_id, payment_id, delivery_id, return_id,
    adjustment_id, entry_type, description, debit, credit, balance,
    entry_date, created_by, created_at
  ) VALUES (
    v_rev_ledger_id, p_business_id, v_orig.customer_id, NULL, NULL, NULL, NULL,
    v_rev_id, 'ADJUSTMENT', v_desc, v_debit, v_credit, v_bal_before + v_debit - v_credit,
    v_rev_date, v_actor_id, NOW()
  );

  -- 9. Mark original voucher REVERSED (only allowed transition in immutability trigger)
  UPDATE public.customer_ledger_adjustments
  SET status = 'REVERSED',
      reversed_by_adjustment_id = v_rev_id,
      reversal_reason = v_reason,
      updated_at = NOW()
  WHERE id = v_orig.id AND business_id = p_business_id;

  -- 10. Recalculate authoritative running ledger balance
  PERFORM public._recalculate_customer_ledger_core(p_business_id, v_orig.customer_id);

  v_bal_after := public.calculate_customer_balance_as_of(p_business_id, v_orig.customer_id, v_today_ist);

  -- 11. Audit log
  INSERT INTO public.audit_logs (
    business_id, user_id, action, entity_type, entity_id, old_data, new_data
  ) VALUES (
    p_business_id, v_actor_id, 'CUSTOMER_LEDGER_ADJUSTMENT_REVERSED',
    'customer_ledger_adjustments', v_orig.id,
    jsonb_build_object(
      'status', 'POSTED',
      'voucher_number', v_orig.voucher_number
    ),
    jsonb_build_object(
      'status', 'REVERSED',
      'voucher_number', v_orig.voucher_number,
      'reversal_adjustment_id', v_rev_id,
      'reversal_voucher_number', v_voucher.voucher_number,
      'reversal_type', v_rev_type,
      'amount', v_orig.amount,
      'reversal_date', v_rev_date,
      'reversal_reason', v_reason,
      'reversal_ledger_entry_id', v_rev_ledger_id,
      'balance_before', v_bal_before,
      'balance_after', v_bal_after
    )
  );

  RETURN jsonb_build_object(
    'success', TRUE,
    'already_reversed', FALSE,
    'original_adjustment_id', v_orig.id,
    'original_voucher_number', v_orig.voucher_number,
    'reversal_adjustment_id', v_rev_id,
    'reversal_voucher_number', v_voucher.voucher_number,
    'reversal_type', v_rev_type,
    'amount', v_orig.amount,
    'reversal_date', v_rev_date,
    'reversal_ledger_entry_id', v_rev_ledger_id,
    'balance_before', v_bal_before,
    'balance_after', v_bal_after
  );
END;
$$;

REVOKE ALL ON FUNCTION public.reverse_customer_ledger_adjustment(UUID, UUID, TEXT, DATE, TEXT, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reverse_customer_ledger_adjustment(UUID, UUID, TEXT, DATE, TEXT, UUID) TO authenticated, service_role;
