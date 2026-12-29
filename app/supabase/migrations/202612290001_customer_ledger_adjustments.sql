-- ============================================================================
-- Migration: 202612290001_customer_ledger_adjustments.sql
-- Module: Super Admin Customer Ledger Adjustment Module (Additive Only)
--
-- Design Principles:
--   1. Independent table public.customer_ledger_adjustments + sequence table.
--   2. Additive nullable FK column customer_ledger.adjustment_id + unique index.
--      Zero existing rows in orders, deliveries, payments, opening balances,
--      or customer_ledger are modified.
--   3. Strictly Super Admin only (exact normalized role 'super_admin').
--   4. Immediate atomic posting (no Draft/Submit/Approve workflow).
--   5. Immutable posted vouchers; corrections strictly via reversal vouchers.
--   6. Order/delivery/payment/return FKs remain NULL on adjustment ledger rows
--      so sales, invoices, payments, and GST revenue remain completely untouched.
--   7. Compatible fix on get_customer_period_balance() to include ADJUSTMENT debits.
--   8. Additive extension on get_customer_ledger() for adjustment metadata.
-- ============================================================================

BEGIN;

-- ----------------------------------------------------------------------------
-- 1. Helper: Exact Business Super Admin Check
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

  -- Trusted server-side (service_role / postgres) invocation: require explicit actor UUID
  IF current_user NOT IN ('postgres', 'supabase_admin', 'service_role')
     AND COALESCE(current_setting('request.jwt.claim.role', true), '') <> 'service_role' THEN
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
-- 2. Helper: Indian Financial Year String (Apr 1 – Mar 31 => '2026-27')
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_indian_financial_year(p_date DATE)
RETURNS TEXT
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
  v_year INT;
  v_month INT;
  v_fy_start INT;
  v_fy_end_short TEXT;
BEGIN
  IF p_date IS NULL THEN
    RAISE EXCEPTION 'INVALID_DATE: Date cannot be null' USING ERRCODE = '23514';
  END IF;
  v_year := EXTRACT(YEAR FROM p_date)::INT;
  v_month := EXTRACT(MONTH FROM p_date)::INT;
  IF v_month >= 4 THEN
    v_fy_start := v_year;
  ELSE
    v_fy_start := v_year - 1;
  END IF;
  v_fy_end_short := LPAD(((v_fy_start + 1) % 100)::TEXT, 2, '0');
  RETURN v_fy_start::TEXT || '-' || v_fy_end_short;
END;
$$;

-- ----------------------------------------------------------------------------
-- 3. Sequence Table: Per Business & Indian Financial Year Voucher Counter
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.customer_ledger_adjustment_sequences (
  business_id UUID NOT NULL REFERENCES public.businesses(id) ON DELETE CASCADE,
  financial_year TEXT NOT NULL CHECK (financial_year ~ '^[0-9]{4}-[0-9]{2}$'),
  next_val BIGINT NOT NULL DEFAULT 1 CHECK (next_val >= 1),
  padding INT NOT NULL DEFAULT 6 CHECK (padding BETWEEN 4 AND 10),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  PRIMARY KEY (business_id, financial_year)
);

ALTER TABLE public.customer_ledger_adjustment_sequences ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.customer_ledger_adjustment_sequences FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.customer_ledger_adjustment_sequences TO service_role;

-- ----------------------------------------------------------------------------
-- 4. Independent Table: public.customer_ledger_adjustments
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.customer_ledger_adjustments (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  business_id UUID NOT NULL REFERENCES public.businesses(id) ON DELETE RESTRICT,
  customer_id UUID NOT NULL,
  voucher_number TEXT NOT NULL CHECK (
    voucher_number = upper(btrim(voucher_number))
    AND length(voucher_number) BETWEEN 1 AND 64
  ),
  financial_year TEXT NOT NULL CHECK (financial_year ~ '^[0-9]{4}-[0-9]{2}$'),
  adjustment_type TEXT NOT NULL CHECK (adjustment_type IN ('CREDIT', 'DEBIT')),
  currency TEXT NOT NULL DEFAULT 'INR' CHECK (currency = 'INR'),
  amount NUMERIC(14, 2) NOT NULL CHECK (amount > 0),
  adjustment_date DATE NOT NULL,
  narration TEXT NOT NULL CHECK (length(btrim(narration)) BETWEEN 3 AND 1000),
  reference_number TEXT CHECK (
    reference_number IS NULL OR length(btrim(reference_number)) <= 128
  ),
  status TEXT NOT NULL DEFAULT 'POSTED' CHECK (status IN ('POSTED', 'REVERSED')),

  -- Reversal tracking
  is_reversal BOOLEAN NOT NULL DEFAULT FALSE,
  reverses_adjustment_id UUID REFERENCES public.customer_ledger_adjustments(id) ON DELETE RESTRICT,
  reversed_by_adjustment_id UUID REFERENCES public.customer_ledger_adjustments(id) ON DELETE RESTRICT,
  reversal_reason TEXT CHECK (
    reversal_reason IS NULL OR length(btrim(reversal_reason)) BETWEEN 3 AND 1000
  ),

  -- Direct link to the single immutable customer_ledger row
  ledger_entry_id UUID NOT NULL,

  -- Optional client idempotency key for duplicate click / retry safety
  idempotency_key TEXT CHECK (
    idempotency_key IS NULL OR length(btrim(idempotency_key)) BETWEEN 1 AND 128
  ),

  -- Audit metadata
  created_by UUID NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  posted_by UUID NOT NULL,
  posted_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

  -- Composite tenant-safe foreign keys
  CONSTRAINT cla_customer_business_fk
    FOREIGN KEY (customer_id, business_id)
    REFERENCES public.customers(id, business_id) ON DELETE RESTRICT,
  CONSTRAINT cla_created_by_business_fk
    FOREIGN KEY (created_by, business_id)
    REFERENCES public.users(id, business_id) ON DELETE RESTRICT,
  CONSTRAINT cla_posted_by_business_fk
    FOREIGN KEY (posted_by, business_id)
    REFERENCES public.users(id, business_id) ON DELETE RESTRICT,

  -- Deferrable FK so both voucher and ledger row can be inserted atomically without NULL window
  CONSTRAINT cla_ledger_entry_fk
    FOREIGN KEY (ledger_entry_id)
    REFERENCES public.customer_ledger(id) ON DELETE RESTRICT
    DEFERRABLE INITIALLY DEFERRED,

  -- Unique voucher per business & financial year
  CONSTRAINT cla_business_fy_voucher_unique UNIQUE (business_id, financial_year, voucher_number),
  CONSTRAINT cla_business_voucher_unique UNIQUE (business_id, voucher_number),

  -- Self-reference guards & reversal integrity
  CONSTRAINT cla_no_self_reversal CHECK (reverses_adjustment_id IS NULL OR reverses_adjustment_id <> id),
  CONSTRAINT cla_reversal_fields_valid CHECK (
    (is_reversal = FALSE AND reverses_adjustment_id IS NULL)
    OR (
      is_reversal = TRUE
      AND reverses_adjustment_id IS NOT NULL
      AND reversal_reason IS NOT NULL
      AND length(btrim(reversal_reason)) >= 3
    )
  ),
  CONSTRAINT cla_reversed_status_consistency CHECK (
    (status = 'POSTED' AND reversed_by_adjustment_id IS NULL)
    OR (status = 'REVERSED' AND reversed_by_adjustment_id IS NOT NULL)
  )
);

-- Uniqueness & reporting indexes
CREATE UNIQUE INDEX IF NOT EXISTS uq_cla_idempotency_key
  ON public.customer_ledger_adjustments (business_id, idempotency_key)
  WHERE idempotency_key IS NOT NULL;

CREATE UNIQUE INDEX IF NOT EXISTS uq_cla_reverses_adjustment_id
  ON public.customer_ledger_adjustments (reverses_adjustment_id)
  WHERE reverses_adjustment_id IS NOT NULL;

CREATE UNIQUE INDEX IF NOT EXISTS uq_cla_ledger_entry_id
  ON public.customer_ledger_adjustments (ledger_entry_id);

CREATE INDEX IF NOT EXISTS idx_cla_business_customer_date
  ON public.customer_ledger_adjustments (business_id, customer_id, adjustment_date DESC, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_cla_business_date
  ON public.customer_ledger_adjustments (business_id, adjustment_date DESC, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_cla_business_status
  ON public.customer_ledger_adjustments (business_id, status);

CREATE INDEX IF NOT EXISTS idx_cla_business_type
  ON public.customer_ledger_adjustments (business_id, adjustment_type);

-- ----------------------------------------------------------------------------
-- 5. Additive Linkage Column on Existing public.customer_ledger
--    (Zero historical rows modified)
-- ----------------------------------------------------------------------------
ALTER TABLE public.customer_ledger
  ADD COLUMN IF NOT EXISTS adjustment_id UUID NULL
    REFERENCES public.customer_ledger_adjustments(id) ON DELETE RESTRICT;

CREATE UNIQUE INDEX IF NOT EXISTS uq_customer_ledger_adjustment_id
  ON public.customer_ledger (business_id, adjustment_id)
  WHERE adjustment_id IS NOT NULL;

-- ----------------------------------------------------------------------------
-- 6. Immutability Trigger on public.customer_ledger_adjustments
--    Blocks DELETE unconditionally and blocks all UPDATEs except the single
--    controlled POSTED -> REVERSED back-pointer transition.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.protect_customer_ledger_adjustment_immutability()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'IMMUTABLE_VOUCHER: Posted customer ledger adjustments cannot be deleted. Use a reversal voucher.'
      USING ERRCODE = '23514';
  END IF;

  IF TG_OP = 'UPDATE' THEN
    -- Block any modification of financial, identity, or audit fields
    IF NEW.id IS DISTINCT FROM OLD.id
       OR NEW.business_id IS DISTINCT FROM OLD.business_id
       OR NEW.customer_id IS DISTINCT FROM OLD.customer_id
       OR NEW.voucher_number IS DISTINCT FROM OLD.voucher_number
       OR NEW.financial_year IS DISTINCT FROM OLD.financial_year
       OR NEW.adjustment_type IS DISTINCT FROM OLD.adjustment_type
       OR NEW.currency IS DISTINCT FROM OLD.currency
       OR NEW.amount IS DISTINCT FROM OLD.amount
       OR NEW.adjustment_date IS DISTINCT FROM OLD.adjustment_date
       OR NEW.narration IS DISTINCT FROM OLD.narration
       OR NEW.reference_number IS DISTINCT FROM OLD.reference_number
       OR NEW.is_reversal IS DISTINCT FROM OLD.is_reversal
       OR NEW.reverses_adjustment_id IS DISTINCT FROM OLD.reverses_adjustment_id
       OR NEW.ledger_entry_id IS DISTINCT FROM OLD.ledger_entry_id
       OR NEW.idempotency_key IS DISTINCT FROM OLD.idempotency_key
       OR NEW.created_by IS DISTINCT FROM OLD.created_by
       OR NEW.created_at IS DISTINCT FROM OLD.created_at
       OR NEW.posted_by IS DISTINCT FROM OLD.posted_by
       OR NEW.posted_at IS DISTINCT FROM OLD.posted_at THEN
      RAISE EXCEPTION 'IMMUTABLE_VOUCHER: Financial and audit fields of a posted adjustment cannot be modified.'
        USING ERRCODE = '23514';
    END IF;

    -- Allow ONLY the one-time POSTED -> REVERSED transition with back-pointer
    IF OLD.status = 'POSTED'
       AND NEW.status = 'REVERSED'
       AND OLD.reversed_by_adjustment_id IS NULL
       AND NEW.reversed_by_adjustment_id IS NOT NULL THEN
      RETURN NEW;
    END IF;

    RAISE EXCEPTION 'IMMUTABLE_VOUCHER: Invalid state transition from % to %.', OLD.status, NEW.status
      USING ERRCODE = '23514';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_protect_customer_ledger_adjustments ON public.customer_ledger_adjustments;
CREATE TRIGGER trg_protect_customer_ledger_adjustments
  BEFORE UPDATE OR DELETE ON public.customer_ledger_adjustments
  FOR EACH ROW
  EXECUTE FUNCTION public.protect_customer_ledger_adjustment_immutability();

-- ----------------------------------------------------------------------------
-- 7. Row-Level Security (Super Admin Read-Only; Mutations via RPC Only)
-- ----------------------------------------------------------------------------
ALTER TABLE public.customer_ledger_adjustments ENABLE ROW LEVEL SECURITY;

REVOKE INSERT, UPDATE, DELETE ON TABLE public.customer_ledger_adjustments FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.customer_ledger_adjustments TO authenticated;
GRANT ALL ON TABLE public.customer_ledger_adjustments TO service_role;

DROP POLICY IF EXISTS cla_select_super_admin_only ON public.customer_ledger_adjustments;
CREATE POLICY cla_select_super_admin_only ON public.customer_ledger_adjustments
  FOR SELECT
  TO authenticated
  USING (
    public.is_business_member(business_id)
    AND public.is_business_super_admin(business_id)
  );

-- ----------------------------------------------------------------------------
-- 8. Internal Atomic Voucher Number Generator (Per Business & FY)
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
  v_fy TEXT;
  v_prefix TEXT;
  v_seq RECORD;
  v_num BIGINT;
  v_padding INT := 6;
  v_result TEXT;
BEGIN
  IF current_user NOT IN ('postgres', 'supabase_admin', 'service_role')
     AND COALESCE(current_setting('request.jwt.claim.role', true), '') <> 'service_role' THEN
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
-- 9. Atomic RPC: Post Immediate Super Admin Customer Ledger Adjustment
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

  -- 3. Lock customer row to serialize concurrent postings for the same customer
  SELECT * INTO v_cust
  FROM public.customers
  WHERE id = p_customer_id AND business_id = p_business_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'CUSTOMER_NOT_FOUND: Customer does not belong to this business.'
      USING ERRCODE = 'P0002';
  END IF;

  -- 4. Idempotency check (after customer lock to avoid race duplicates)
  IF v_idem_key IS NOT NULL THEN
    SELECT * INTO v_existing
    FROM public.customer_ledger_adjustments
    WHERE business_id = p_business_id
      AND idempotency_key = v_idem_key;

    IF FOUND THEN
      RETURN jsonb_build_object(
        'success', TRUE,
        'already_posted', TRUE,
        'adjustment_id', v_existing.id,
        'voucher_number', v_existing.voucher_number,
        'financial_year', v_existing.financial_year,
        'customer_id', v_existing.customer_id,
        'adjustment_type', v_existing.adjustment_type,
        'amount', v_existing.amount,
        'adjustment_date', v_existing.adjustment_date,
        'status', v_existing.status,
        'ledger_entry_id', v_existing.ledger_entry_id,
        'balance_after', public.calculate_customer_balance_as_of(p_business_id, v_existing.customer_id, v_today_ist)
      );
    END IF;
  END IF;

  -- 5. Guard against backdating prior to customer's active initial opening balance date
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

  -- 6. Capture balance before posting using authoritative engine
  v_bal_before := public.calculate_customer_balance_as_of(p_business_id, p_customer_id, v_today_ist);

  -- 7. Allocate unique FY-scoped voucher number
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

  -- 8. Insert immutable adjustment voucher (FK to customer_ledger is deferrable)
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

  -- 9. Insert exactly ONE linked entry into existing public.customer_ledger
  --    Keep order_id, delivery_id, payment_id, return_id strictly NULL
  INSERT INTO public.customer_ledger (
    id, business_id, customer_id, order_id, payment_id, delivery_id, return_id,
    adjustment_id, entry_type, description, debit, credit, balance,
    entry_date, created_by, created_at
  ) VALUES (
    v_ledger_id, p_business_id, p_customer_id, NULL, NULL, NULL, NULL,
    v_adj_id, 'ADJUSTMENT', v_desc, v_debit, v_credit, v_bal_before + v_debit - v_credit,
    p_adjustment_date, v_actor_id, NOW()
  );

  -- 10. Recalculate authoritative running ledger balance
  PERFORM public._recalculate_customer_ledger_core(p_business_id, p_customer_id);

  v_bal_after := public.calculate_customer_balance_as_of(p_business_id, p_customer_id, v_today_ist);

  -- 11. Audit log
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
-- 10. Atomic RPC: Reverse a Posted Customer Ledger Adjustment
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

  -- 3. Lock original adjustment voucher
  SELECT * INTO v_orig
  FROM public.customer_ledger_adjustments
  WHERE id = p_adjustment_id AND business_id = p_business_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ADJUSTMENT_NOT_FOUND: Adjustment voucher not found in this business.'
      USING ERRCODE = 'P0002';
  END IF;

  -- 4. Idempotency check
  IF v_idem_key IS NOT NULL THEN
    SELECT * INTO v_existing
    FROM public.customer_ledger_adjustments
    WHERE business_id = p_business_id
      AND idempotency_key = v_idem_key;

    IF FOUND THEN
      RETURN jsonb_build_object(
        'success', TRUE,
        'already_reversed', TRUE,
        'original_adjustment_id', v_orig.id,
        'original_voucher_number', v_orig.voucher_number,
        'reversal_adjustment_id', v_existing.id,
        'reversal_voucher_number', v_existing.voucher_number,
        'amount', v_existing.amount,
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

  -- 5. Lock customer row for balance recalculation consistency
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

  -- 6. Insert reversal voucher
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

  -- 7. Insert compensating entry into existing public.customer_ledger
  INSERT INTO public.customer_ledger (
    id, business_id, customer_id, order_id, payment_id, delivery_id, return_id,
    adjustment_id, entry_type, description, debit, credit, balance,
    entry_date, created_by, created_at
  ) VALUES (
    v_rev_ledger_id, p_business_id, v_orig.customer_id, NULL, NULL, NULL, NULL,
    v_rev_id, 'ADJUSTMENT', v_desc, v_debit, v_credit, v_bal_before + v_debit - v_credit,
    v_rev_date, v_actor_id, NOW()
  );

  -- 8. Mark original voucher REVERSED (only allowed transition in immutability trigger)
  UPDATE public.customer_ledger_adjustments
  SET status = 'REVERSED',
      reversed_by_adjustment_id = v_rev_id,
      reversal_reason = v_reason,
      updated_at = NOW()
  WHERE id = v_orig.id AND business_id = p_business_id;

  -- 9. Recalculate authoritative running ledger balance
  PERFORM public._recalculate_customer_ledger_core(p_business_id, v_orig.customer_id);

  v_bal_after := public.calculate_customer_balance_as_of(p_business_id, v_orig.customer_id, v_today_ist);

  -- 10. Audit log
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

-- ----------------------------------------------------------------------------
-- 11. Super Admin Adjustment Register RPC
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.list_customer_ledger_adjustments(
  p_business_id UUID,
  p_customer_id UUID DEFAULT NULL,
  p_start_date DATE DEFAULT NULL,
  p_end_date DATE DEFAULT NULL,
  p_adjustment_type TEXT DEFAULT NULL,
  p_status TEXT DEFAULT NULL,
  p_limit INTEGER DEFAULT 100,
  p_offset INTEGER DEFAULT 0,
  p_operator_id UUID DEFAULT NULL
)
RETURNS TABLE (
  id UUID,
  business_id UUID,
  customer_id UUID,
  customer_name TEXT,
  customer_company TEXT,
  voucher_number TEXT,
  financial_year TEXT,
  adjustment_type TEXT,
  currency TEXT,
  amount NUMERIC,
  adjustment_date DATE,
  narration TEXT,
  reference_number TEXT,
  status TEXT,
  is_reversal BOOLEAN,
  reverses_adjustment_id UUID,
  reverses_voucher_number TEXT,
  reversed_by_adjustment_id UUID,
  reversed_by_voucher_number TEXT,
  reversal_reason TEXT,
  ledger_entry_id UUID,
  created_by UUID,
  created_by_name TEXT,
  created_at TIMESTAMPTZ,
  posted_by UUID,
  posted_by_name TEXT,
  posted_at TIMESTAMPTZ,
  total_count BIGINT
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_safe_limit INT := GREATEST(1, LEAST(COALESCE(p_limit, 100), 10000));
  v_safe_offset INT := GREATEST(0, COALESCE(p_offset, 0));
BEGIN
  IF NOT public.is_business_super_admin(p_business_id, p_operator_id) THEN
    RAISE EXCEPTION 'FORBIDDEN: Only Super Admin can view customer ledger adjustments.'
      USING ERRCODE = '42501';
  END IF;

  RETURN QUERY
  SELECT
    a.id,
    a.business_id,
    a.customer_id,
    c.name::TEXT AS customer_name,
    c.company_name::TEXT AS customer_company,
    a.voucher_number::TEXT,
    a.financial_year::TEXT,
    a.adjustment_type::TEXT,
    a.currency::TEXT,
    a.amount,
    a.adjustment_date,
    a.narration::TEXT,
    a.reference_number::TEXT,
    a.status::TEXT,
    a.is_reversal,
    a.reverses_adjustment_id,
    orig.voucher_number::TEXT AS reverses_voucher_number,
    a.reversed_by_adjustment_id,
    rev.voucher_number::TEXT AS reversed_by_voucher_number,
    a.reversal_reason::TEXT,
    a.ledger_entry_id,
    a.created_by,
    COALESCE(cu.name, cu.email, 'Super Admin')::TEXT AS created_by_name,
    a.created_at,
    a.posted_by,
    COALESCE(pu.name, pu.email, 'Super Admin')::TEXT AS posted_by_name,
    a.posted_at,
    COUNT(*) OVER() AS total_count
  FROM public.customer_ledger_adjustments a
  JOIN public.customers c ON c.id = a.customer_id AND c.business_id = p_business_id
  LEFT JOIN public.users cu ON cu.id = a.created_by
  LEFT JOIN public.users pu ON pu.id = a.posted_by
  LEFT JOIN public.customer_ledger_adjustments orig ON orig.id = a.reverses_adjustment_id AND orig.business_id = p_business_id
  LEFT JOIN public.customer_ledger_adjustments rev ON rev.id = a.reversed_by_adjustment_id AND rev.business_id = p_business_id
  WHERE a.business_id = p_business_id
    AND (p_customer_id IS NULL OR a.customer_id = p_customer_id)
    AND (p_start_date IS NULL OR a.adjustment_date >= p_start_date)
    AND (p_end_date IS NULL OR a.adjustment_date <= p_end_date)
    AND (p_adjustment_type IS NULL OR a.adjustment_type = UPPER(p_adjustment_type))
    AND (p_status IS NULL OR a.status = UPPER(p_status))
  ORDER BY a.adjustment_date DESC, a.created_at DESC, a.id DESC
  LIMIT v_safe_limit OFFSET v_safe_offset;
END;
$$;

REVOKE ALL ON FUNCTION public.list_customer_ledger_adjustments(UUID, UUID, DATE, DATE, TEXT, TEXT, INTEGER, INTEGER, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_customer_ledger_adjustments(UUID, UUID, DATE, DATE, TEXT, TEXT, INTEGER, INTEGER, UUID) TO authenticated, service_role;

-- ----------------------------------------------------------------------------
-- 12. Compatible Fix: public.get_customer_period_balance()
--     Fixes period_debits_adjustments so ADJUSTMENT debits (Debit Adjustments)
--     are included and opening + period_net_change = closing holds strictly.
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

  -- COMPATIBILITY FIX: Include ADJUSTMENT debits (Debit Adjustments & Credit Reversals)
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
-- 13. Additive Extension: public.get_customer_ledger()
--     Returns adjustment linkage & metadata (Super Admin metadata exposed only
--     when caller is Super Admin; ledger amounts & balances stay consistent).
-- ----------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.get_customer_ledger(UUID, UUID, INTEGER, INTEGER);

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
BEGIN
  IF auth.uid() IS NOT NULL THEN
    IF NOT public.is_business_member(p_business_id) OR NOT public.has_business_permission(p_business_id, 'payments.view') THEN
      RAISE EXCEPTION 'FORBIDDEN: payments.view' USING ERRCODE = '42501';
    END IF;
    v_is_super := public.is_business_super_admin(p_business_id);
  ELSE
    v_is_super := TRUE;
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

REVOKE ALL ON FUNCTION public.get_customer_ledger(uuid, uuid, integer, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_customer_ledger(uuid, uuid, integer, integer) TO authenticated, service_role;

COMMIT;
