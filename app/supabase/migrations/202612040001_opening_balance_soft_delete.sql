-- ====================================================================
-- MIGRATION: 202612040001_opening_balance_soft_delete.sql
-- Fix Opening Balance Deletion FK Error via Audited Soft Deletion
--
-- Rules Enforced:
--   1. NO cascade delete on customer_opening_balance_history_opening_balance_id_fkey
--      (ON DELETE RESTRICT preserved; history and original COB records preserved).
--   2. Soft-delete columns (deleted_at, deleted_by, deletion_reason) on
--      customer_opening_balances; active-only partial unique indexes allow clean
--      re-entry without colliding with soft-deleted audit records.
--   3. Strict tenant isolation + customers.delete permission enforcement.
--   4. preview_delete_customer_opening_balance RPC computes exact customer and
--      business before/after balances prior to confirmation.
--   5. soft_delete_customer_opening_balance RPC atomically:
--        - locks & soft-deletes COB (preserving original columns & history)
--        - offsets any prior Opening Balance Correction ledger adjustments
--          without deleting ledger rows
--        - appends a SOFT_DELETE record to customer_opening_balance_history
--        - recalculates affected customer_ledger running balances via
--          _recalculate_customer_ledger_core
--        - records CUSTOMER_OPENING_BALANCE_SOFT_DELETED in audit_logs
--   6. All active COB readers (ledger recalc, as-of balance, outstanding report,
--      customer summary, period statement, correction RPC) exclude deleted_at IS NOT NULL.
-- ====================================================================

BEGIN;

-- --------------------------------------------------------------------
-- 1. Schema Enhancements (Preserving ON DELETE RESTRICT FKs)
-- --------------------------------------------------------------------
ALTER TABLE public.customer_opening_balances
  ADD COLUMN IF NOT EXISTS deleted_at TIMESTAMPTZ NULL,
  ADD COLUMN IF NOT EXISTS deleted_by UUID NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS deletion_reason TEXT NULL;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'customer_opening_balances_deletion_reason_check'
      AND conrelid = 'public.customer_opening_balances'::regclass
  ) THEN
    ALTER TABLE public.customer_opening_balances
      ADD CONSTRAINT customer_opening_balances_deletion_reason_check
      CHECK (deletion_reason IS NULL OR (length(btrim(deletion_reason)) >= 3 AND length(deletion_reason) <= 2000));
  END IF;
END $$;

ALTER TABLE public.customer_opening_balance_history
  ADD COLUMN IF NOT EXISTS action_type TEXT NOT NULL DEFAULT 'CORRECTION';

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'customer_opening_balance_history_action_type_check'
      AND conrelid = 'public.customer_opening_balance_history'::regclass
  ) THEN
    ALTER TABLE public.customer_opening_balance_history
      ADD CONSTRAINT customer_opening_balance_history_action_type_check
      CHECK (action_type IN ('CORRECTION', 'SOFT_DELETE'));
  END IF;
END $$;

-- Replace full-table unique constraints with active-only partial unique indexes
ALTER TABLE public.customer_opening_balances
  DROP CONSTRAINT IF EXISTS customer_opening_balances_biz_cust_date_uniq,
  DROP CONSTRAINT IF EXISTS customer_opening_balances_cust_date_uniq;

CREATE UNIQUE INDEX IF NOT EXISTS customer_opening_balances_active_biz_cust_date_uniq
  ON public.customer_opening_balances (business_id, customer_id, as_on_date)
  WHERE deleted_at IS NULL;

CREATE UNIQUE INDEX IF NOT EXISTS customer_opening_balances_active_cust_date_uniq
  ON public.customer_opening_balances (customer_id, as_on_date)
  WHERE deleted_at IS NULL;

CREATE INDEX IF NOT EXISTS customer_opening_balances_active_idx
  ON public.customer_opening_balances (business_id, customer_id, as_on_date DESC)
  WHERE deleted_at IS NULL;

-- Disallow direct physical DELETE from client roles via RLS (soft delete via RPC only)
DROP POLICY IF EXISTS customer_opening_balances_delete_policy ON public.customer_opening_balances;
CREATE POLICY customer_opening_balances_delete_policy
  ON public.customer_opening_balances
  FOR DELETE
  USING (FALSE);

-- --------------------------------------------------------------------
-- 2. Update Audit Trigger to Avoid Duplicate Soft-Delete Audit Rows
-- --------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.log_customer_opening_balance_audit()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
  v_user_id UUID := NULL;
BEGIN
  IF auth.uid() IS NOT NULL THEN
    SELECT id INTO v_user_id
    FROM public.users
    WHERE auth_user_id = auth.uid()
    LIMIT 1;
  END IF;

  IF TG_OP = 'INSERT' THEN
    IF v_user_id IS NULL THEN
      v_user_id := NEW.created_by;
    END IF;
    INSERT INTO public.audit_logs (business_id, user_id, action, entity_type, entity_id, new_data)
    VALUES (
      NEW.business_id,
      v_user_id,
      'CUSTOMER_OPENING_BALANCE_CREATED',
      'customer_opening_balances',
      NEW.id,
      jsonb_build_object(
        'customer_id', NEW.customer_id,
        'amount', NEW.amount,
        'balance_type', NEW.balance_type,
        'as_on_date', NEW.as_on_date,
        'notes', NEW.notes
      )
    );
    RETURN NEW;
  ELSIF TG_OP = 'UPDATE' THEN
    -- Rich soft-delete audit entry is logged directly by soft_delete_customer_opening_balance RPC
    IF OLD.deleted_at IS NULL AND NEW.deleted_at IS NOT NULL THEN
      RETURN NEW;
    END IF;
    IF v_user_id IS NULL THEN
      v_user_id := NEW.created_by;
    END IF;
    INSERT INTO public.audit_logs (business_id, user_id, action, entity_type, entity_id, old_data, new_data)
    VALUES (
      NEW.business_id,
      v_user_id,
      'CUSTOMER_OPENING_BALANCE_UPDATED',
      'customer_opening_balances',
      NEW.id,
      jsonb_build_object(
        'customer_id', OLD.customer_id,
        'amount', OLD.amount,
        'balance_type', OLD.balance_type,
        'as_on_date', OLD.as_on_date,
        'notes', OLD.notes
      ),
      jsonb_build_object(
        'customer_id', NEW.customer_id,
        'amount', NEW.amount,
        'balance_type', NEW.balance_type,
        'as_on_date', NEW.as_on_date,
        'notes', NEW.notes
      )
    );
    RETURN NEW;
  ELSIF TG_OP = 'DELETE' THEN
    IF v_user_id IS NULL THEN
      v_user_id := OLD.created_by;
    END IF;
    INSERT INTO public.audit_logs (business_id, user_id, action, entity_type, entity_id, old_data)
    VALUES (
      OLD.business_id,
      v_user_id,
      'CUSTOMER_OPENING_BALANCE_DELETED',
      'customer_opening_balances',
      OLD.id,
      jsonb_build_object(
        'customer_id', OLD.customer_id,
        'amount', OLD.amount,
        'balance_type', OLD.balance_type,
        'as_on_date', OLD.as_on_date
      )
    );
    RETURN OLD;
  END IF;

  RETURN NULL;
END;
$$;

-- --------------------------------------------------------------------
-- 3. Update Active Opening Balance Readers (Filter deleted_at IS NULL)
-- --------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._recalculate_customer_ledger_core(
  p_business_id UUID,
  p_customer_id UUID
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  ledger_rec RECORD;
  running_balance NUMERIC := 0;
  v_ob RECORD;
BEGIN
  IF current_user NOT IN ('postgres', 'supabase_admin', 'service_role')
    AND COALESCE(current_setting('request.jwt.claim.role', true), '') <> 'service_role' THEN
    RAISE EXCEPTION 'FORBIDDEN: internal helper' USING ERRCODE = '42501';
  END IF;

  PERFORM 1 FROM public.customers WHERE id = p_customer_id AND business_id = p_business_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'CUSTOMER_NOT_FOUND' USING ERRCODE = 'P0002';
  END IF;

  SELECT * INTO v_ob
  FROM public.customer_opening_balances
  WHERE business_id = p_business_id
    AND customer_id = p_customer_id
    AND deleted_at IS NULL
  ORDER BY as_on_date DESC, created_at DESC
  LIMIT 1;

  IF FOUND THEN
    IF v_ob.initial_amount IS NOT NULL THEN
      running_balance := CASE WHEN v_ob.initial_balance_type = 'RECEIVABLE' THEN v_ob.initial_amount ELSE -v_ob.initial_amount END;
    ELSE
      running_balance := CASE WHEN v_ob.balance_type = 'RECEIVABLE' THEN v_ob.amount ELSE -v_ob.amount END;
    END IF;
  END IF;

  FOR ledger_rec IN
    SELECT id, entry_type, debit, credit
    FROM public.customer_ledger
    WHERE business_id = p_business_id
      AND customer_id = p_customer_id
    ORDER BY entry_date ASC, created_at ASC, id ASC
  LOOP
    running_balance := running_balance + ledger_rec.debit - ledger_rec.credit;

    UPDATE public.customer_ledger
    SET balance = running_balance
    WHERE id = ledger_rec.id AND business_id = p_business_id;
  END LOOP;
END;
$$;

REVOKE ALL ON FUNCTION public._recalculate_customer_ledger_core(UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._recalculate_customer_ledger_core(UUID, UUID) TO service_role;

CREATE OR REPLACE FUNCTION public.calculate_customer_balance_as_of(
  p_business_id uuid,
  p_customer_id uuid,
  p_as_of_date date DEFAULT NULL::date
) RETURNS numeric
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
  v_today_ist DATE := (NOW() AT TIME ZONE 'Asia/Kolkata')::date;
  v_as_of DATE;
  v_ob RECORD;
  v_base_amount NUMERIC := 0;
  v_base_type TEXT := NULL;
  v_base_balance NUMERIC := 0;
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

  SELECT * INTO v_ob
  FROM public.customer_opening_balances
  WHERE business_id = p_business_id
    AND customer_id = p_customer_id
    AND deleted_at IS NULL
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
LANGUAGE plpgsql
SECURITY DEFINER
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
      AND cob.deleted_at IS NULL
    ORDER BY cob.customer_id, cob.as_on_date DESC, cob.created_at DESC
  ),
  customer_closing_tx AS (
    SELECT
      cl.customer_id,
      COALESCE(SUM(cl.debit), 0) - COALESCE(SUM(cl.credit), 0) AS net_ledger
    FROM public.customer_ledger cl
    WHERE cl.business_id = p_business_id
      AND cl.entry_date <= v_effective_end_date
    GROUP BY cl.customer_id
  ),
  customer_period_tx AS (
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

REVOKE ALL ON FUNCTION public.get_customer_outstanding_report(uuid, date, date, uuid, numeric, integer, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_customer_outstanding_report(uuid, date, date, uuid, numeric, integer, integer) TO authenticated, service_role;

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
LANGUAGE plpgsql
SECURITY DEFINER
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

  SELECT * INTO v_ob
  FROM public.customer_opening_balances
  WHERE business_id = p_business_id
    AND customer_id = p_customer_id
    AND deleted_at IS NULL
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

  SELECT GREATEST(0, COALESCE(
    SUM(CASE WHEN cl.entry_type = 'INVOICE' THEN cl.debit ELSE 0 END) -
    SUM(CASE WHEN cl.entry_type = 'ADJUSTMENT' AND (cl.order_id IS NOT NULL OR cl.delivery_id IS NOT NULL) THEN cl.credit ELSE 0 END),
    0
  )) INTO v_purchases
  FROM public.customer_ledger cl
  WHERE cl.business_id = p_business_id
    AND cl.customer_id = p_customer_id
    AND cl.entry_date <= v_today_ist;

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

REVOKE ALL ON FUNCTION public.get_customer_summary(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_customer_summary(uuid, uuid) TO authenticated, service_role;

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
  IF auth.uid() IS NOT NULL THEN
    IF NOT public.is_business_member(p_business_id) OR NOT (
      public.has_business_permission(p_business_id, 'customers.view') OR
      public.has_business_permission(p_business_id, 'payments.view')
    ) THEN
      RAISE EXCEPTION 'FORBIDDEN: customers.view' USING ERRCODE = '42501';
    END IF;
  ELSIF current_user NOT IN ('postgres', 'supabase_admin', 'service_role')
    AND COALESCE(current_setting('request.jwt.claim.role', true), '') <> 'service_role' THEN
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

  SELECT COALESCE(SUM(debit), 0) INTO v_debit_adj
  FROM public.customer_ledger cl
  WHERE cl.business_id = p_business_id
    AND cl.customer_id = p_customer_id
    AND cl.entry_date >= p_start_date
    AND cl.entry_date <= v_effective_end
    AND cl.entry_type = 'DEBIT_NOTE';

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

CREATE OR REPLACE FUNCTION public.correct_customer_opening_balance(
  p_business_id uuid,
  p_customer_id uuid,
  p_new_amount numeric,
  p_new_balance_type text,
  p_new_as_on_date date,
  p_reason text
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
  actor_id UUID;
  v_ob RECORD;
  v_clean_reason TEXT;
  v_old_signed NUMERIC;
  v_new_signed NUMERIC;
  v_delta NUMERIC;
  v_adj_type TEXT;
  v_adj_amount NUMERIC;
  v_debit NUMERIC := 0;
  v_credit NUMERIC := 0;
  v_ledger_id UUID := NULL;
  v_history_id UUID;
  v_new_running NUMERIC := 0;
  v_desc TEXT;
BEGIN
  IF auth.uid() IS NOT NULL THEN
    IF NOT public.is_business_member(p_business_id) THEN
      RAISE EXCEPTION 'FORBIDDEN: business access denied' USING ERRCODE = '42501';
    END IF;

    IF NOT (
      public.has_business_permission(p_business_id, 'customers.edit')
      OR EXISTS (
        SELECT 1
        FROM public.users u
        JOIN public.user_roles ur ON ur.user_id = u.id
        JOIN public.roles r ON r.id = ur.role_id
        WHERE u.auth_user_id = auth.uid()
          AND u.business_id = p_business_id
          AND (lower(r.name) LIKE '%admin%' OR lower(r.name) LIKE '%super%')
      )
    ) THEN
      RAISE EXCEPTION 'FORBIDDEN: only Admin or Super Admin can correct customer opening balance' USING ERRCODE = '42501';
    END IF;
  ELSIF current_user NOT IN ('postgres', 'supabase_admin', 'service_role')
    AND COALESCE(current_setting('request.jwt.claim.role', true), '') <> 'service_role' THEN
    RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE = '42501';
  END IF;

  IF auth.uid() IS NOT NULL THEN
    SELECT id INTO actor_id
    FROM public.users
    WHERE auth_user_id = auth.uid() AND business_id = p_business_id AND status = 'ACTIVE';
  END IF;

  IF actor_id IS NULL THEN
    SELECT id INTO actor_id
    FROM public.users
    WHERE business_id = p_business_id AND status = 'ACTIVE'
    ORDER BY created_at ASC
    LIMIT 1;
    IF actor_id IS NULL THEN
      RAISE EXCEPTION 'AUTH_REQUIRED: no active user found in business' USING ERRCODE = '42501';
    END IF;
  END IF;

  IF p_new_amount IS NULL OR p_new_amount < 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: Opening balance amount must be non-negative, got %', p_new_amount USING ERRCODE = '23514';
  END IF;

  IF p_new_balance_type NOT IN ('RECEIVABLE', 'PAYABLE') THEN
    RAISE EXCEPTION 'INVALID_BALANCE_TYPE: Must be RECEIVABLE or PAYABLE, got %', p_new_balance_type USING ERRCODE = '23514';
  END IF;

  IF p_new_as_on_date IS NULL THEN
    RAISE EXCEPTION 'INVALID_DATE: as_on_date is required' USING ERRCODE = '23514';
  END IF;

  v_clean_reason := NULLIF(TRIM(p_reason), '');
  IF v_clean_reason IS NULL OR LENGTH(v_clean_reason) < 3 THEN
    RAISE EXCEPTION 'MANDATORY_REASON_REQUIRED: A valid correction reason of at least 3 characters is mandatory' USING ERRCODE = '23514';
  END IF;

  SELECT * INTO v_ob
  FROM public.customer_opening_balances
  WHERE business_id = p_business_id
    AND customer_id = p_customer_id
    AND deleted_at IS NULL
  ORDER BY as_on_date DESC, created_at DESC
  LIMIT 1
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'OPENING_BALANCE_NOT_FOUND: Customer does not have an active opening balance record to correct' USING ERRCODE = 'P0002';
  END IF;

  IF v_ob.amount = p_new_amount AND v_ob.balance_type = p_new_balance_type AND v_ob.as_on_date = p_new_as_on_date THEN
    RETURN jsonb_build_object(
      'success', true,
      'no_change', true,
      'message', 'Opening balance values are identical to current effective values. No adjustment posted.',
      'customer_id', p_customer_id,
      'effective_amount', v_ob.amount,
      'effective_balance_type', v_ob.balance_type,
      'as_on_date', v_ob.as_on_date
    );
  END IF;

  v_old_signed := CASE WHEN v_ob.balance_type = 'RECEIVABLE' THEN v_ob.amount ELSE -v_ob.amount END;
  v_new_signed := CASE WHEN p_new_balance_type = 'RECEIVABLE' THEN p_new_amount ELSE -p_new_amount END;
  v_delta := v_new_signed - v_old_signed;

  IF v_delta > 0 THEN
    v_adj_type := 'DEBIT';
    v_adj_amount := v_delta;
    v_debit := v_delta;
    v_credit := 0;
  ELSIF v_delta < 0 THEN
    v_adj_type := 'CREDIT';
    v_adj_amount := ABS(v_delta);
    v_debit := 0;
    v_credit := ABS(v_delta);
  ELSE
    v_adj_type := 'NONE';
    v_adj_amount := 0;
    v_debit := 0;
    v_credit := 0;
  END IF;

  IF v_adj_amount > 0 THEN
    v_desc := 'Opening Balance Correction: ' || v_clean_reason || ' (Adjusted from ₹' ||
              TO_CHAR(v_ob.amount, 'FM999,999,990.00') || ' ' || v_ob.balance_type || ' to ₹' ||
              TO_CHAR(p_new_amount, 'FM999,999,990.00') || ' ' || p_new_balance_type || ')';

    INSERT INTO public.customer_ledger (
      business_id, customer_id, entry_type, description,
      debit, credit, balance, entry_date, created_by, created_at
    ) VALUES (
      p_business_id, p_customer_id, 'ADJUSTMENT', v_desc,
      v_debit, v_credit, 0, p_new_as_on_date, actor_id, NOW()
    )
    RETURNING id INTO v_ledger_id;
  END IF;

  INSERT INTO public.customer_opening_balance_history (
    business_id, customer_id, opening_balance_id,
    old_amount, old_balance_type, old_as_on_date,
    new_amount, new_balance_type, new_as_on_date,
    difference_amount, adjustment_type, adjustment_amount,
    ledger_entry_id, reason, corrected_by, action_type, created_at
  ) VALUES (
    p_business_id, p_customer_id, v_ob.id,
    v_ob.amount, v_ob.balance_type, v_ob.as_on_date,
    p_new_amount, p_new_balance_type, p_new_as_on_date,
    v_delta, v_adj_type, v_adj_amount,
    v_ledger_id, v_clean_reason, actor_id, 'CORRECTION', NOW()
  )
  RETURNING id INTO v_history_id;

  UPDATE public.customer_opening_balances
  SET amount = p_new_amount,
      balance_type = p_new_balance_type,
      as_on_date = p_new_as_on_date,
      initial_amount = COALESCE(v_ob.initial_amount, v_ob.amount),
      initial_balance_type = COALESCE(v_ob.initial_balance_type, v_ob.balance_type),
      initial_as_on_date = COALESCE(v_ob.initial_as_on_date, v_ob.as_on_date),
      is_corrected = TRUE,
      correction_count = COALESCE(v_ob.correction_count, 0) + 1,
      notes = COALESCE(notes, '') || ' | Corrected on ' || CURRENT_DATE || ': ' || v_clean_reason,
      updated_at = NOW()
  WHERE id = v_ob.id AND business_id = p_business_id;

  PERFORM public._recalculate_customer_ledger_core(p_business_id, p_customer_id);

  SELECT balance INTO v_new_running
  FROM public.customer_ledger
  WHERE business_id = p_business_id AND customer_id = p_customer_id
  ORDER BY entry_date DESC, created_at DESC, id DESC
  LIMIT 1;

  IF v_new_running IS NULL THEN
    v_new_running := v_new_signed;
  END IF;

  INSERT INTO public.audit_logs (
    business_id, user_id, action, entity_type, entity_id, old_data, new_data
  ) VALUES (
    p_business_id, actor_id, 'CUSTOMER_OPENING_BALANCE_CORRECTED', 'customer_opening_balances', v_ob.id,
    jsonb_build_object('amount', v_ob.amount, 'balance_type', v_ob.balance_type, 'as_on_date', v_ob.as_on_date),
    jsonb_build_object(
      'amount', p_new_amount, 'balance_type', p_new_balance_type, 'as_on_date', p_new_as_on_date,
      'difference_amount', v_delta, 'adjustment_type', v_adj_type, 'adjustment_amount', v_adj_amount,
      'reason', v_clean_reason, 'ledger_entry_id', v_ledger_id, 'history_id', v_history_id
    )
  );

  RETURN jsonb_build_object(
    'success', true,
    'history_id', v_history_id,
    'ledger_entry_id', v_ledger_id,
    'customer_id', p_customer_id,
    'old_amount', v_ob.amount,
    'old_balance_type', v_ob.balance_type,
    'old_as_on_date', v_ob.as_on_date,
    'new_amount', p_new_amount,
    'new_balance_type', p_new_balance_type,
    'new_as_on_date', p_new_as_on_date,
    'difference_amount', v_delta,
    'adjustment_type', v_adj_type,
    'adjustment_amount', v_adj_amount,
    'effective_opening_balance', p_new_amount,
    'effective_opening_type', p_new_balance_type,
    'new_closing_balance', v_new_running
  );
END;
$$;

REVOKE ALL ON FUNCTION public.correct_customer_opening_balance(uuid, uuid, numeric, text, date, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.correct_customer_opening_balance(uuid, uuid, numeric, text, date, text) TO authenticated, service_role;

DROP FUNCTION IF EXISTS public.get_customer_opening_balance_history(uuid, uuid);

CREATE FUNCTION public.get_customer_opening_balance_history(
  p_business_id uuid,
  p_customer_id uuid DEFAULT NULL::uuid
) RETURNS TABLE(
  history_id uuid,
  business_id uuid,
  customer_id uuid,
  customer_name text,
  customer_company text,
  opening_balance_id uuid,
  old_amount numeric,
  old_balance_type text,
  old_as_on_date date,
  new_amount numeric,
  new_balance_type text,
  new_as_on_date date,
  difference_amount numeric,
  adjustment_type text,
  adjustment_amount numeric,
  ledger_entry_id uuid,
  reason text,
  corrected_by uuid,
  corrected_by_name text,
  corrected_by_email text,
  created_at timestamp with time zone,
  action_type text
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
BEGIN
  IF auth.uid() IS NOT NULL THEN
    IF NOT public.is_business_member(p_business_id) OR NOT (
      public.has_business_permission(p_business_id, 'customers.view') OR
      public.has_business_permission(p_business_id, 'payments.view')
    ) THEN
      RAISE EXCEPTION 'FORBIDDEN: customers.view' USING ERRCODE = '42501';
    END IF;
  ELSIF current_user NOT IN ('postgres', 'supabase_admin', 'service_role')
    AND COALESCE(current_setting('request.jwt.claim.role', true), '') <> 'service_role' THEN
    RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE = '42501';
  END IF;

  RETURN QUERY
  SELECT
    h.id AS history_id,
    h.business_id,
    h.customer_id,
    c.name::TEXT AS customer_name,
    c.company_name::TEXT AS customer_company,
    h.opening_balance_id,
    h.old_amount,
    h.old_balance_type,
    h.old_as_on_date,
    h.new_amount,
    h.new_balance_type,
    h.new_as_on_date,
    h.difference_amount,
    h.adjustment_type,
    h.adjustment_amount,
    h.ledger_entry_id,
    h.reason,
    h.corrected_by,
    COALESCE(u.name, 'Admin')::TEXT AS corrected_by_name,
    u.email::TEXT AS corrected_by_email,
    h.created_at,
    h.action_type
  FROM public.customer_opening_balance_history h
  JOIN public.customers c ON c.id = h.customer_id
  LEFT JOIN public.users u ON u.id = h.corrected_by
  WHERE h.business_id = p_business_id
    AND (p_customer_id IS NULL OR h.customer_id = p_customer_id)
  ORDER BY h.created_at DESC;
END;
$$;

REVOKE ALL ON FUNCTION public.get_customer_opening_balance_history(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_customer_opening_balance_history(uuid, uuid) TO authenticated, service_role;

-- --------------------------------------------------------------------
-- 4. Before/After Preview RPC for Soft-Deletion
-- --------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.preview_delete_customer_opening_balance(
  p_business_id UUID,
  p_opening_balance_id UUID
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
  v_today_ist DATE := (NOW() AT TIME ZONE 'Asia/Kolkata')::date;
  v_ob RECORD;
  v_cust RECORD;
  v_history_count INT := 0;
  v_before_balance NUMERIC := 0;
  v_init_signed NUMERIC := 0;
  v_corr_ledger_net NUMERIC := 0;
  v_after_balance NUMERIC := 0;
  v_before_due NUMERIC := 0;
  v_before_adv NUMERIC := 0;
  v_after_due NUMERIC := 0;
  v_after_adv NUMERIC := 0;
  v_biz_before_due NUMERIC := 0;
  v_biz_before_adv NUMERIC := 0;
BEGIN
  IF auth.uid() IS NOT NULL THEN
    IF NOT public.is_business_member(p_business_id) THEN
      RAISE EXCEPTION 'FORBIDDEN: business access denied' USING ERRCODE = '42501';
    END IF;
    IF NOT public.has_business_permission(p_business_id, 'customers.delete') THEN
      RAISE EXCEPTION 'FORBIDDEN: customers.delete permission required' USING ERRCODE = '42501';
    END IF;
  ELSIF current_user NOT IN ('postgres', 'supabase_admin', 'service_role')
    AND COALESCE(current_setting('request.jwt.claim.role', true), '') <> 'service_role' THEN
    RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_ob
  FROM public.customer_opening_balances
  WHERE id = p_opening_balance_id
    AND business_id = p_business_id
    AND deleted_at IS NULL;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'OPENING_BALANCE_NOT_FOUND: Active opening balance record not found for this business' USING ERRCODE = 'P0002';
  END IF;

  SELECT id, name, company_name INTO v_cust
  FROM public.customers
  WHERE id = v_ob.customer_id AND business_id = p_business_id;

  SELECT COUNT(*)::int INTO v_history_count
  FROM public.customer_opening_balance_history
  WHERE opening_balance_id = v_ob.id AND business_id = p_business_id;

  v_before_balance := public.calculate_customer_balance_as_of(p_business_id, v_ob.customer_id, v_today_ist);

  v_init_signed := CASE
    WHEN COALESCE(v_ob.initial_balance_type, v_ob.balance_type) = 'RECEIVABLE'
      THEN COALESCE(v_ob.initial_amount, v_ob.amount)
    ELSE -COALESCE(v_ob.initial_amount, v_ob.amount)
  END;

  SELECT COALESCE(SUM(cl.debit - cl.credit), 0) INTO v_corr_ledger_net
  FROM public.customer_opening_balance_history h
  JOIN public.customer_ledger cl ON cl.id = h.ledger_entry_id
  WHERE h.opening_balance_id = v_ob.id
    AND cl.business_id = p_business_id
    AND cl.entry_date <= v_today_ist;

  v_after_balance := ROUND(v_before_balance - v_init_signed - v_corr_ledger_net, 2);

  v_before_due := GREATEST(v_before_balance, 0);
  v_before_adv := GREATEST(-v_before_balance, 0);
  v_after_due  := GREATEST(v_after_balance, 0);
  v_after_adv  := GREATEST(-v_after_balance, 0);

  SELECT
    COALESCE(SUM(closing_receivable), 0),
    COALESCE(SUM(closing_advance), 0)
  INTO v_biz_before_due, v_biz_before_adv
  FROM public.get_customer_outstanding_report(p_business_id, NULL, v_today_ist, NULL, NULL, 100000, 0);

  RETURN jsonb_build_object(
    'opening_balance_id', v_ob.id,
    'customer_id', v_ob.customer_id,
    'customer_name', COALESCE(v_cust.name, 'Customer'),
    'customer_company', v_cust.company_name,
    'opening_amount', v_ob.amount,
    'opening_balance_type', v_ob.balance_type,
    'as_on_date', v_ob.as_on_date,
    'initial_amount', COALESCE(v_ob.initial_amount, v_ob.amount),
    'initial_balance_type', COALESCE(v_ob.initial_balance_type, v_ob.balance_type),
    'is_corrected', COALESCE(v_ob.is_corrected, FALSE),
    'history_count', v_history_count,
    'before_balance', v_before_balance,
    'before_due', v_before_due,
    'before_advance', v_before_adv,
    'before_balance_type', CASE WHEN v_before_balance > 0 THEN 'RECEIVABLE' WHEN v_before_balance < 0 THEN 'PAYABLE' ELSE 'NONE' END,
    'after_balance', v_after_balance,
    'after_due', v_after_due,
    'after_advance', v_after_adv,
    'after_balance_type', CASE WHEN v_after_balance > 0 THEN 'RECEIVABLE' WHEN v_after_balance < 0 THEN 'PAYABLE' ELSE 'NONE' END,
    'net_change', ROUND(v_after_balance - v_before_balance, 2),
    'correction_offset_required', (ABS(v_corr_ledger_net) > 0.005),
    'correction_offset_amount', ROUND(ABS(v_corr_ledger_net), 2),
    'correction_offset_type', CASE WHEN (-v_corr_ledger_net) > 0 THEN 'DEBIT' WHEN (-v_corr_ledger_net) < 0 THEN 'CREDIT' ELSE 'NONE' END,
    'business_before_due', ROUND(v_biz_before_due, 2),
    'business_after_due', ROUND(v_biz_before_due - v_before_due + v_after_due, 2),
    'business_before_advance', ROUND(v_biz_before_adv, 2),
    'business_after_advance', ROUND(v_biz_before_adv - v_before_adv + v_after_adv, 2)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.preview_delete_customer_opening_balance(UUID, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.preview_delete_customer_opening_balance(UUID, UUID) TO authenticated, service_role;

-- --------------------------------------------------------------------
-- 5. Atomic Audited Soft-Delete RPC
-- --------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.soft_delete_customer_opening_balance(
  p_business_id UUID,
  p_opening_balance_id UUID,
  p_reason TEXT
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
  v_today_ist DATE := (NOW() AT TIME ZONE 'Asia/Kolkata')::date;
  actor_id UUID;
  v_clean_reason TEXT;
  v_ob RECORD;
  v_before_balance NUMERIC := 0;
  v_after_balance NUMERIC := 0;
  v_corr_ledger_net NUMERIC := 0;
  v_corr_max_date DATE := NULL;
  v_offset_signed NUMERIC := 0;
  v_ledger_id UUID := NULL;
  v_history_id UUID;
  v_eff_signed NUMERIC := 0;
  v_hist_diff NUMERIC := 0;
  v_hist_adj_type TEXT := 'NONE';
  v_hist_adj_amt NUMERIC := 0;
  v_entry_date DATE;
BEGIN
  -- 1. Enforce strict tenant isolation & delete permission
  IF auth.uid() IS NOT NULL THEN
    IF NOT public.is_business_member(p_business_id) THEN
      RAISE EXCEPTION 'FORBIDDEN: business access denied' USING ERRCODE = '42501';
    END IF;
    IF NOT public.has_business_permission(p_business_id, 'customers.delete') THEN
      RAISE EXCEPTION 'FORBIDDEN: customers.delete permission required to delete opening balances' USING ERRCODE = '42501';
    END IF;
  ELSIF current_user NOT IN ('postgres', 'supabase_admin', 'service_role')
    AND COALESCE(current_setting('request.jwt.claim.role', true), '') <> 'service_role' THEN
    RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE = '42501';
  END IF;

  -- Resolve operator
  IF auth.uid() IS NOT NULL THEN
    SELECT id INTO actor_id
    FROM public.users
    WHERE auth_user_id = auth.uid() AND business_id = p_business_id AND status = 'ACTIVE';
  END IF;

  IF actor_id IS NULL THEN
    SELECT id INTO actor_id
    FROM public.users
    WHERE business_id = p_business_id AND status = 'ACTIVE'
    ORDER BY created_at ASC
    LIMIT 1;
    IF actor_id IS NULL THEN
      RAISE EXCEPTION 'AUTH_REQUIRED: no active user found in business' USING ERRCODE = '42501';
    END IF;
  END IF;

  -- 2. Validate mandatory audit reason
  v_clean_reason := NULLIF(TRIM(COALESCE(p_reason, '')), '');
  IF v_clean_reason IS NULL OR LENGTH(v_clean_reason) < 3 OR LENGTH(v_clean_reason) > 2000 THEN
    RAISE EXCEPTION 'MANDATORY_REASON_REQUIRED: Deletion reason must be between 3 and 2000 characters' USING ERRCODE = '23514';
  END IF;

  -- 3. Lock target COB row strictly scoped to tenant
  SELECT * INTO v_ob
  FROM public.customer_opening_balances
  WHERE id = p_opening_balance_id
    AND business_id = p_business_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'OPENING_BALANCE_NOT_FOUND: Opening balance record not found for this business' USING ERRCODE = 'P0002';
  END IF;

  IF v_ob.deleted_at IS NOT NULL THEN
    RAISE EXCEPTION 'OPENING_BALANCE_ALREADY_DELETED: Opening balance record has already been deleted' USING ERRCODE = 'P0002';
  END IF;

  -- 4. Capture pre-deletion closing balance & any prior correction ledger entries
  v_before_balance := public.calculate_customer_balance_as_of(p_business_id, v_ob.customer_id, v_today_ist);

  SELECT
    COALESCE(SUM(cl.debit - cl.credit), 0),
    MAX(cl.entry_date)
  INTO v_corr_ledger_net, v_corr_max_date
  FROM public.customer_opening_balance_history h
  JOIN public.customer_ledger cl ON cl.id = h.ledger_entry_id
  WHERE h.opening_balance_id = v_ob.id
    AND cl.business_id = p_business_id;

  -- Offset prior correction adjustments in customer_ledger without deleting any ledger rows
  v_offset_signed := ROUND(-COALESCE(v_corr_ledger_net, 0), 2);
  IF ABS(v_offset_signed) > 0 THEN
    v_entry_date := LEAST(COALESCE(v_corr_max_date, v_ob.as_on_date), v_today_ist);
    INSERT INTO public.customer_ledger (
      business_id, customer_id, entry_type, description,
      debit, credit, balance, entry_date, created_by, created_at
    ) VALUES (
      p_business_id,
      v_ob.customer_id,
      'ADJUSTMENT',
      'Opening Balance Removed (Prior Correction Offset): ' || v_clean_reason,
      CASE WHEN v_offset_signed > 0 THEN v_offset_signed ELSE 0 END,
      CASE WHEN v_offset_signed < 0 THEN ABS(v_offset_signed) ELSE 0 END,
      0,
      v_entry_date,
      actor_id,
      NOW()
    )
    RETURNING id INTO v_ledger_id;
  END IF;

  -- 5. Soft-delete customer_opening_balances row (preserving original fields & FKs)
  UPDATE public.customer_opening_balances
  SET deleted_at = NOW(),
      deleted_by = actor_id,
      deletion_reason = v_clean_reason,
      updated_at = NOW()
  WHERE id = v_ob.id
    AND business_id = p_business_id;

  -- 6. Preserve & extend correction/change history with SOFT_DELETE entry
  v_eff_signed := CASE WHEN v_ob.balance_type = 'RECEIVABLE' THEN v_ob.amount ELSE -v_ob.amount END;
  v_hist_diff := ROUND(-v_eff_signed, 2);
  IF v_hist_diff > 0 THEN
    v_hist_adj_type := 'DEBIT';
    v_hist_adj_amt := v_hist_diff;
  ELSIF v_hist_diff < 0 THEN
    v_hist_adj_type := 'CREDIT';
    v_hist_adj_amt := ABS(v_hist_diff);
  ELSE
    v_hist_adj_type := 'NONE';
    v_hist_adj_amt := 0;
  END IF;

  INSERT INTO public.customer_opening_balance_history (
    business_id, customer_id, opening_balance_id,
    old_amount, old_balance_type, old_as_on_date,
    new_amount, new_balance_type, new_as_on_date,
    difference_amount, adjustment_type, adjustment_amount,
    ledger_entry_id, reason, corrected_by, action_type, created_at
  ) VALUES (
    p_business_id, v_ob.customer_id, v_ob.id,
    v_ob.amount, v_ob.balance_type, v_ob.as_on_date,
    0, v_ob.balance_type, v_ob.as_on_date,
    v_hist_diff, v_hist_adj_type, v_hist_adj_amt,
    v_ledger_id, v_clean_reason, actor_id, 'SOFT_DELETE', NOW()
  )
  RETURNING id INTO v_history_id;

  -- 7. Atomically recalculate customer_ledger running balances (active COB now excluded)
  PERFORM public._recalculate_customer_ledger_core(p_business_id, v_ob.customer_id);

  -- 8. Compute updated closing balance after soft-deletion
  v_after_balance := public.calculate_customer_balance_as_of(p_business_id, v_ob.customer_id, v_today_ist);

  -- 9. Insert immutable security audit log with before/after snapshot
  INSERT INTO public.audit_logs (
    business_id, user_id, action, entity_type, entity_id, old_data, new_data
  ) VALUES (
    p_business_id,
    actor_id,
    'CUSTOMER_OPENING_BALANCE_SOFT_DELETED',
    'customer_opening_balances',
    v_ob.id,
    jsonb_build_object(
      'customer_id', v_ob.customer_id,
      'amount', v_ob.amount,
      'balance_type', v_ob.balance_type,
      'as_on_date', v_ob.as_on_date,
      'initial_amount', v_ob.initial_amount,
      'initial_balance_type', v_ob.initial_balance_type,
      'is_corrected', v_ob.is_corrected,
      'before_balance', v_before_balance
    ),
    jsonb_build_object(
      'customer_id', v_ob.customer_id,
      'deleted_at', NOW(),
      'deleted_by', actor_id,
      'reason', v_clean_reason,
      'after_balance', v_after_balance,
      'adjustment_type', v_hist_adj_type,
      'adjustment_amount', v_hist_adj_amt,
      'history_id', v_history_id,
      'ledger_entry_id', v_ledger_id
    )
  );

  RETURN jsonb_build_object(
    'success', true,
    'opening_balance_id', v_ob.id,
    'customer_id', v_ob.customer_id,
    'before_balance', v_before_balance,
    'after_balance', v_after_balance,
    'history_id', v_history_id,
    'ledger_entry_id', v_ledger_id,
    'reason', v_clean_reason
  );
END;
$$;

REVOKE ALL ON FUNCTION public.soft_delete_customer_opening_balance(UUID, UUID, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.soft_delete_customer_opening_balance(UUID, UUID, TEXT) TO authenticated, service_role;

COMMIT;
