-- ============================================================================
-- Step 5.3: Financial Reports Reconciliation Migration
--
-- Fixes (local migration only — do NOT apply remotely without explicit approval):
-- 1. get_customer_outstanding_report:
--    - Defaults p_end_date to current IST date ((NOW() AT TIME ZONE 'Asia/Kolkata')::date)
--      and caps p_end_date to current IST date via LEAST(..., v_today_ist) so
--      future-dated payments/ledger entries are NEVER included in current outstanding.
--    - Computes closing balance from permanent baseline opening balance
--      (COALESCE(initial_amount, amount)) plus ALL customer_ledger entries up to
--      v_effective_end_date, eliminating the cob.as_on_date > cutoff bug that
--      dropped pre-correction transactions on BALAJI IRRIGATION & MACHINERY while
--      preserving genuine opening balances intact.
--    - Includes ADJUSTMENT debits in period_debits_adjustments so period
--      movements tie exactly to net ledger balance changes.
-- 2. calculate_customer_balance_as_of:
--    - Uses identical permanent baseline + all ledger entries <= LEAST(as_of, today_ist)
--      logic, matching recalculate_customer_ledger and get_customer_outstanding_report.
-- 3. get_customer_summary:
--    - Excludes future-dated payments (> today_ist) from paid/advance/last_payment
--      totals so Customer Summary agrees 1:1 with Dashboard & Customer Due Report.
-- ============================================================================

CREATE OR REPLACE FUNCTION public.calculate_customer_balance_as_of(
  p_business_id uuid,
  p_customer_id uuid,
  p_as_of_date date DEFAULT NULL::date
) RETURNS numeric
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
DECLARE
  v_today_ist DATE := (NOW() AT TIME ZONE 'Asia/Kolkata')::date;
  v_as_of DATE;
  v_ob RECORD;
  v_base_balance NUMERIC := 0;
  v_base_amount NUMERIC := 0;
  v_base_type TEXT := NULL;
  v_tx_debits NUMERIC := 0;
  v_tx_credits NUMERIC := 0;
BEGIN
  IF auth.uid() IS NOT NULL THEN
    IF NOT public.is_business_member(p_business_id) OR NOT (
      public.has_business_permission(p_business_id, 'customers.view') OR
      public.has_business_permission(p_business_id, 'payments.view') OR
      public.has_business_permission(p_business_id, 'reports.view')
    ) THEN
      RAISE EXCEPTION 'FORBIDDEN: customers.view' USING ERRCODE = '42501';
    END IF;
  ELSIF current_user NOT IN ('postgres', 'supabase_admin', 'service_role')
    AND COALESCE(current_setting('request.jwt.claim.role', true), '') <> 'service_role' THEN
    RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE = '42501';
  END IF;

  v_as_of := LEAST(COALESCE(p_as_of_date, v_today_ist), v_today_ist);

  -- 1. Permanent opening balance baseline (matches recalculate_customer_ledger).
  -- Any post-creation opening balance edits already posted an ADJUSTMENT row
  -- into customer_ledger, so using COALESCE(initial_amount, amount) + ALL
  -- ledger entries up to v_as_of avoids dropping genuine prior transactions.
  SELECT * INTO v_ob
  FROM public.customer_opening_balances
  WHERE business_id = p_business_id
    AND customer_id = p_customer_id
  ORDER BY as_on_date DESC, created_at DESC
  LIMIT 1;

  IF FOUND THEN
    v_base_amount := COALESCE(v_ob.initial_amount, v_ob.amount, 0);
    v_base_type := COALESCE(v_ob.initial_balance_type, v_ob.balance_type);
    IF v_base_type = 'RECEIVABLE' THEN
      v_base_balance := v_base_amount;
    ELSIF v_base_type = 'PAYABLE' THEN
      v_base_balance := -v_base_amount;
    END IF;
  END IF;

  -- 2. Sum all ledger entries on or before v_as_of (excluding future-dated rows)
  SELECT
    COALESCE(SUM(debit), 0),
    COALESCE(SUM(credit), 0)
  INTO v_tx_debits, v_tx_credits
  FROM public.customer_ledger
  WHERE business_id = p_business_id
    AND customer_id = p_customer_id
    AND entry_date <= v_as_of;

  RETURN ROUND(v_base_balance + v_tx_debits - v_tx_credits, 2);
END;
$$;

REVOKE ALL ON FUNCTION public.calculate_customer_balance_as_of(uuid, uuid, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.calculate_customer_balance_as_of(uuid, uuid, date) TO authenticated, service_role;


CREATE OR REPLACE FUNCTION public.get_customer_outstanding_report(
  p_business_id uuid,
  p_start_date date DEFAULT NULL::date,
  p_end_date date DEFAULT NULL::date,
  p_customer_id uuid DEFAULT NULL::uuid,
  p_min_due numeric DEFAULT NULL::numeric,
  p_limit integer DEFAULT 10000,
  p_offset integer DEFAULT 0
) RETURNS TABLE(
  customer_id uuid,
  customer_name text,
  customer_company text,
  customer_phone text,
  customer_email text,
  credit_limit numeric,
  payment_terms text,
  opening_balance numeric,
  opening_balance_type text,
  opening_receivable numeric,
  opening_credit numeric,
  period_sales numeric,
  period_payments numeric,
  period_credits_adjustments numeric,
  period_debits_adjustments numeric,
  closing_balance numeric,
  closing_balance_type text,
  closing_receivable numeric,
  closing_advance numeric,
  last_payment_date date,
  last_payment_amount numeric,
  total_count bigint
)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
DECLARE
  v_today_ist DATE := (NOW() AT TIME ZONE 'Asia/Kolkata')::date;
  v_effective_end_date DATE := LEAST(COALESCE(p_end_date, v_today_ist), v_today_ist);
  v_safe_limit INT := CASE WHEN p_limit IS NULL THEN NULL ELSE GREATEST(1, LEAST(p_limit, 100000)) END;
  v_safe_offset INT := GREATEST(0, COALESCE(p_offset, 0));
BEGIN
  IF auth.uid() IS NOT NULL THEN
    IF NOT public.is_business_member(p_business_id) OR NOT public.has_business_permission(p_business_id, 'customers.view') THEN
      RAISE EXCEPTION 'FORBIDDEN: customers.view' USING ERRCODE = '42501';
    END IF;
  ELSIF current_user NOT IN ('postgres', 'supabase_admin', 'service_role')
    AND COALESCE(current_setting('request.jwt.claim.role', true), '') <> 'service_role' THEN
    RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE = '42501';
  END IF;

  RETURN QUERY
  WITH target_customers AS (
    SELECT
      c.id AS c_id,
      c.name::text AS c_name,
      c.company_name::text AS c_company,
      c.phone::text AS c_phone,
      c.email::text AS c_email,
      COALESCE(c.credit_limit, 0) AS c_credit_limit,
      c.payment_terms::text AS c_payment_terms
    FROM public.customers c
    WHERE c.business_id = p_business_id
      AND c.status = 'ACTIVE'
      AND (p_customer_id IS NULL OR c.id = p_customer_id)
  ),
  customer_permanent_cob AS (
    -- Permanent baseline opening balance (does not suppress pre-correction ledger entries)
    SELECT DISTINCT ON (cob.customer_id)
      cob.customer_id,
      COALESCE(cob.initial_amount, cob.amount, 0) AS initial_amount,
      COALESCE(cob.initial_balance_type, cob.balance_type, 'NONE') AS initial_balance_type,
      COALESCE(cob.initial_as_on_date, cob.as_on_date) AS initial_as_on_date,
      CASE
        WHEN COALESCE(cob.initial_balance_type, cob.balance_type) = 'RECEIVABLE'
          THEN COALESCE(cob.initial_amount, cob.amount, 0)
        ELSE 0
      END AS permanent_receivable,
      CASE
        WHEN COALESCE(cob.initial_balance_type, cob.balance_type) = 'PAYABLE'
          THEN COALESCE(cob.initial_amount, cob.amount, 0)
        ELSE 0
      END AS permanent_credit,
      CASE
        WHEN COALESCE(cob.initial_balance_type, cob.balance_type) = 'RECEIVABLE'
          THEN COALESCE(cob.initial_amount, cob.amount, 0)
        WHEN COALESCE(cob.initial_balance_type, cob.balance_type) = 'PAYABLE'
          THEN -COALESCE(cob.initial_amount, cob.amount, 0)
        ELSE 0
      END AS permanent_signed_amount
    FROM public.customer_opening_balances cob
    WHERE cob.business_id = p_business_id
    ORDER BY cob.customer_id, cob.as_on_date DESC, cob.created_at DESC
  ),
  customer_closing_tx AS (
    -- All ledger transactions up to v_effective_end_date (excluding future-dated entries).
    -- Matches recalculate_customer_ledger: all ledger entries apply on top of permanent baseline.
    SELECT
      cl.customer_id,
      COALESCE(SUM(cl.debit), 0) - COALESCE(SUM(cl.credit), 0) AS net_ledger
    FROM public.customer_ledger cl
    WHERE cl.business_id = p_business_id
      AND cl.entry_date <= v_effective_end_date
    GROUP BY cl.customer_id
  ),
  customer_period_tx AS (
    -- Transactions within [p_start_date, v_effective_end_date]
    SELECT
      cl.customer_id,
      GREATEST(0,
        COALESCE(SUM(CASE WHEN cl.entry_type = 'INVOICE' THEN cl.debit ELSE 0 END), 0) -
        COALESCE(SUM(CASE WHEN cl.entry_type = 'ADJUSTMENT' AND (cl.order_id IS NOT NULL OR cl.delivery_id IS NOT NULL) THEN cl.credit ELSE 0 END), 0)
      ) AS period_sales,
      COALESCE(SUM(CASE WHEN cl.entry_type IN ('DEBIT_NOTE', 'ADJUSTMENT') THEN cl.debit ELSE 0 END), 0) AS period_debits_adj,
      COALESCE(SUM(CASE WHEN cl.entry_type = 'PAYMENT' THEN cl.credit ELSE 0 END), 0) AS period_payments,
      COALESCE(SUM(CASE WHEN cl.entry_type = 'CREDIT_NOTE' OR (cl.entry_type = 'ADJUSTMENT' AND cl.order_id IS NULL AND cl.delivery_id IS NULL) THEN cl.credit ELSE 0 END), 0)
      + CASE
          WHEN COALESCE(SUM(CASE WHEN cl.entry_type = 'ADJUSTMENT' AND (cl.order_id IS NOT NULL OR cl.delivery_id IS NOT NULL) THEN cl.credit ELSE 0 END), 0) >
               COALESCE(SUM(CASE WHEN cl.entry_type = 'INVOICE' THEN cl.debit ELSE 0 END), 0)
          THEN COALESCE(SUM(CASE WHEN cl.entry_type = 'ADJUSTMENT' AND (cl.order_id IS NOT NULL OR cl.delivery_id IS NOT NULL) THEN cl.credit ELSE 0 END), 0) -
               COALESCE(SUM(CASE WHEN cl.entry_type = 'INVOICE' THEN cl.debit ELSE 0 END), 0)
          ELSE 0
        END AS period_credits_adj
    FROM public.customer_ledger cl
    WHERE cl.business_id = p_business_id
      AND (p_start_date IS NULL OR cl.entry_date >= p_start_date)
      AND cl.entry_date <= v_effective_end_date
    GROUP BY cl.customer_id
  ),
  customer_last_pmt AS (
    SELECT DISTINCT ON (p.customer_id)
      p.customer_id,
      p.payment_date,
      p.amount
    FROM public.payments p
    WHERE p.business_id = p_business_id
      AND p.status = 'SUCCESS'
      AND p.payment_date <= v_effective_end_date
    ORDER BY p.customer_id, p.payment_date DESC, p.created_at DESC
  ),
  calculated_rows AS (
    SELECT
      tc.c_id AS customer_id,
      tc.c_name AS customer_name,
      tc.c_company AS customer_company,
      tc.c_phone AS customer_phone,
      tc.c_email AS customer_email,
      tc.c_credit_limit AS credit_limit,
      tc.c_payment_terms AS payment_terms,
      ROUND(COALESCE(cob.initial_amount, 0), 2) AS opening_balance,
      COALESCE(cob.initial_balance_type, 'NONE')::text AS opening_balance_type,
      ROUND(COALESCE(cob.permanent_receivable, 0), 2) AS opening_receivable,
      ROUND(COALESCE(cob.permanent_credit, 0), 2) AS opening_credit,
      ROUND(COALESCE(ptx.period_sales, 0), 2) AS period_sales,
      ROUND(COALESCE(ptx.period_payments, 0), 2) AS period_payments,
      ROUND(COALESCE(ptx.period_credits_adj, 0), 2) AS period_credits_adjustments,
      ROUND(COALESCE(ptx.period_debits_adj, 0), 2) AS period_debits_adjustments,
      ROUND(COALESCE(cob.permanent_signed_amount, 0) + COALESCE(ctx.net_ledger, 0), 2) AS closing_balance,
      lpmt.payment_date AS last_payment_date,
      ROUND(COALESCE(lpmt.amount, 0), 2) AS last_payment_amount
    FROM target_customers tc
    LEFT JOIN customer_permanent_cob cob ON cob.customer_id = tc.c_id
    LEFT JOIN customer_closing_tx ctx ON ctx.customer_id = tc.c_id
    LEFT JOIN customer_period_tx ptx ON ptx.customer_id = tc.c_id
    LEFT JOIN customer_last_pmt lpmt ON lpmt.customer_id = tc.c_id
  ),
  final_filtered AS (
    SELECT
      cr.customer_id,
      cr.customer_name,
      cr.customer_company,
      cr.customer_phone,
      cr.customer_email,
      cr.credit_limit,
      cr.payment_terms,
      cr.opening_balance,
      cr.opening_balance_type,
      cr.opening_receivable,
      cr.opening_credit,
      cr.period_sales,
      cr.period_payments,
      cr.period_credits_adjustments,
      cr.period_debits_adjustments,
      cr.closing_balance,
      (CASE
        WHEN cr.closing_balance > 0 THEN 'RECEIVABLE'
        WHEN cr.closing_balance < 0 THEN 'PAYABLE'
        ELSE 'NONE'
      END)::text AS closing_balance_type,
      CASE WHEN cr.closing_balance > 0 THEN cr.closing_balance ELSE 0 END AS closing_receivable,
      CASE WHEN cr.closing_balance < 0 THEN ABS(cr.closing_balance) ELSE 0 END AS closing_advance,
      cr.last_payment_date,
      cr.last_payment_amount,
      COUNT(*) OVER() AS total_count
    FROM calculated_rows cr
    WHERE (p_min_due IS NULL OR (CASE WHEN cr.closing_balance > 0 THEN cr.closing_balance ELSE 0 END) >= p_min_due)
  )
  SELECT * FROM final_filtered
  ORDER BY customer_name ASC
  LIMIT v_safe_limit OFFSET v_safe_offset;
END;
$$;


CREATE OR REPLACE FUNCTION public.get_customer_summary(
  p_business_id uuid,
  p_customer_id uuid
) RETURNS TABLE(
  customer_id uuid,
  customer_name text,
  customer_company text,
  total_purchases numeric,
  total_paid numeric,
  total_due numeric,
  available_advance numeric,
  total_advance_received numeric,
  total_advance_allocated numeric,
  opening_balance_amount numeric,
  opening_balance_type text,
  opening_balance_date date,
  reconciliation_warning text,
  last_payment_date date,
  last_payment_amount numeric,
  initial_opening_balance_amount numeric,
  initial_opening_balance_type text,
  initial_opening_balance_date date,
  effective_opening_balance_amount numeric,
  effective_opening_balance_type text,
  effective_opening_balance_date date,
  is_opening_balance_corrected boolean
)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
#variable_conflict use_column
DECLARE
  v_today_ist DATE := (NOW() AT TIME ZONE 'Asia/Kolkata')::date;
  v_name TEXT;
  v_company TEXT;
  v_purchases NUMERIC := 0;
  v_paid NUMERIC := 0;
  v_due NUMERIC := 0;
  v_avail_adv NUMERIC := 0;
  v_adv_received NUMERIC := 0;
  v_adv_allocated NUMERIC := 0;
  v_warning TEXT := NULL;
  v_last_date DATE;
  v_last_amount NUMERIC;
  v_ob RECORD;
  v_init_ob_amount NUMERIC := 0;
  v_init_ob_type TEXT := NULL;
  v_init_ob_date DATE := NULL;
  v_eff_ob_amount NUMERIC := 0;
  v_eff_ob_type TEXT := NULL;
  v_eff_ob_date DATE := NULL;
  v_is_corrected BOOLEAN := FALSE;
  v_net_closing NUMERIC := 0;
  v_paid_payments NUMERIC := 0;
  v_paid_unlinked NUMERIC := 0;
  v_adv_payments NUMERIC := 0;
  v_adv_unlinked NUMERIC := 0;
  v_last_ledger_date DATE;
  v_last_ledger_amount NUMERIC;
BEGIN
  IF auth.uid() IS NOT NULL THEN
    IF NOT public.is_business_member(p_business_id) OR NOT public.has_business_permission(p_business_id, 'payments.view') THEN
      RAISE EXCEPTION 'FORBIDDEN: payments.view' USING ERRCODE = '42501';
    END IF;
  ELSIF current_user NOT IN ('postgres', 'supabase_admin', 'service_role')
    AND COALESCE(current_setting('request.jwt.claim.role', true), '') <> 'service_role' THEN
    RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE = '42501';
  END IF;

  SELECT c.name, c.company_name INTO v_name, v_company
  FROM public.customers c
  WHERE c.id = p_customer_id AND c.business_id = p_business_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'CUSTOMER_NOT_FOUND';
  END IF;

  -- 1. Retrieve Opening Balance record (Original baseline & Effective corrected)
  SELECT * INTO v_ob
  FROM public.customer_opening_balances
  WHERE business_id = p_business_id
    AND customer_id = p_customer_id
  ORDER BY as_on_date DESC, created_at DESC
  LIMIT 1;

  IF FOUND THEN
    v_init_ob_amount := COALESCE(v_ob.initial_amount, v_ob.amount);
    v_init_ob_type   := COALESCE(v_ob.initial_balance_type, v_ob.balance_type);
    v_init_ob_date   := COALESCE(v_ob.initial_as_on_date, v_ob.as_on_date);

    v_eff_ob_amount  := v_ob.amount;
    v_eff_ob_type    := v_ob.balance_type;
    v_eff_ob_date    := v_ob.as_on_date;
    v_is_corrected   := COALESCE(v_ob.is_corrected, FALSE);
  END IF;

  -- 2. Total Invoiced Purchases from Ledger up to today IST
  SELECT GREATEST(0, COALESCE(
    SUM(CASE WHEN cl.entry_type = 'INVOICE' THEN cl.debit ELSE 0 END) -
    SUM(CASE WHEN cl.entry_type = 'ADJUSTMENT' AND (cl.order_id IS NOT NULL OR cl.delivery_id IS NOT NULL) THEN cl.credit ELSE 0 END),
    0
  )) INTO v_purchases
  FROM public.customer_ledger cl
  WHERE cl.business_id = p_business_id
    AND cl.customer_id = p_customer_id
    AND cl.entry_date <= v_today_ist;

  -- 3. Total Cleared Payments Received up to today IST
  SELECT COALESCE(SUM(p.amount), 0) INTO v_paid_payments
  FROM public.payments p
  WHERE p.business_id = p_business_id
    AND p.customer_id = p_customer_id
    AND p.status = 'SUCCESS'
    AND p.payment_date <= v_today_ist;

  SELECT COALESCE(SUM(cl.credit), 0) INTO v_paid_unlinked
  FROM public.customer_ledger cl
  WHERE cl.business_id = p_business_id
    AND cl.customer_id = p_customer_id
    AND cl.entry_type = 'PAYMENT'
    AND cl.payment_id IS NULL
    AND cl.entry_date <= v_today_ist;

  v_paid := v_paid_payments + v_paid_unlinked;

  -- 4. Advance calculations from payments up to today IST
  SELECT COALESCE(SUM(p.amount), 0) INTO v_adv_payments
  FROM public.payments p
  WHERE p.business_id = p_business_id
    AND p.customer_id = p_customer_id
    AND p.status = 'SUCCESS'
    AND p.order_id IS NULL
    AND p.payment_date <= v_today_ist;

  SELECT COALESCE(SUM(cl.credit), 0) INTO v_adv_unlinked
  FROM public.customer_ledger cl
  WHERE cl.business_id = p_business_id
    AND cl.customer_id = p_customer_id
    AND cl.entry_type = 'PAYMENT'
    AND cl.payment_id IS NULL
    AND cl.order_id IS NULL
    AND cl.entry_date <= v_today_ist;

  v_adv_received := v_adv_payments + v_adv_unlinked;

  SELECT COALESCE(SUM(caa.allocated_amount), 0) INTO v_adv_allocated
  FROM public.customer_advance_allocations caa
  LEFT JOIN public.payments p ON p.id = caa.payment_id
  WHERE caa.business_id = p_business_id
    AND caa.customer_id = p_customer_id
    AND caa.status = 'ACTIVE'
    AND (p.id IS NULL OR p.payment_date <= v_today_ist);

  -- 5. Net closing ledger balance as of today IST (Closing Receivable vs Available Advance)
  v_net_closing := public.calculate_customer_balance_as_of(p_business_id, p_customer_id, v_today_ist);

  IF v_net_closing > 0 THEN
    v_due := v_net_closing;
    v_avail_adv := 0;
  ELSIF v_net_closing < 0 THEN
    v_due := 0;
    v_avail_adv := ABS(v_net_closing);
  ELSE
    v_due := 0;
    v_avail_adv := 0;
  END IF;

  -- 6. Last payment info up to today IST
  SELECT p.payment_date, p.amount INTO v_last_date, v_last_amount
  FROM public.payments p
  WHERE p.business_id = p_business_id
    AND p.customer_id = p_customer_id
    AND p.status = 'SUCCESS'
    AND p.payment_date <= v_today_ist
  ORDER BY p.payment_date DESC, p.created_at DESC
  LIMIT 1;

  SELECT cl.entry_date, cl.credit INTO v_last_ledger_date, v_last_ledger_amount
  FROM public.customer_ledger cl
  WHERE cl.business_id = p_business_id
    AND cl.customer_id = p_customer_id
    AND cl.entry_type = 'PAYMENT'
    AND cl.entry_date <= v_today_ist
  ORDER BY cl.entry_date DESC, cl.created_at DESC
  LIMIT 1;

  IF v_last_ledger_date IS NOT NULL AND (v_last_date IS NULL OR v_last_ledger_date > v_last_date) THEN
    v_last_date := v_last_ledger_date;
    v_last_amount := v_last_ledger_amount;
  END IF;

  RETURN QUERY SELECT
    p_customer_id,
    v_name::text,
    v_company::text,
    v_purchases,
    v_paid,
    v_due,
    v_avail_adv,
    v_adv_received,
    v_adv_allocated,
    v_init_ob_amount,
    v_init_ob_type,
    v_init_ob_date,
    v_warning,
    v_last_date,
    v_last_amount,
    v_init_ob_amount,
    v_init_ob_type,
    v_init_ob_date,
    v_eff_ob_amount,
    v_eff_ob_type,
    v_eff_ob_date,
    v_is_corrected;
END;
$$;

REVOKE ALL ON FUNCTION public.get_customer_outstanding_report(uuid, date, date, uuid, numeric, integer, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_customer_outstanding_report(uuid, date, date, uuid, numeric, integer, integer) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.get_customer_summary(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_customer_summary(uuid, uuid) TO authenticated, service_role;
