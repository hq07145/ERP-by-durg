-- ====================================================================
-- MIGRATION: 202612030001_delivered_only_customer_ledger.sql
-- Step 5.1: Enforce Strictly DELIVERED-Only Customer Ledger Posting
--
-- Rules Enforced:
--   1. Order creation, confirmation, production, packing, dispatch,
--      and in-transit MUST NOT debit customer_ledger.
--   2. Only transition to DELIVERED (complete_delivery / explicit
--      DELIVERED creation) posts the actual delivered invoice value
--      (including applicable GST and discounts) and allocates advances.
--   3. Use actual delivery completion date (IST business calendar date)
--      for new ledger postings and advance allocations.
--   4. Delivery completion + ledger posting + advance allocation +
--      running balance recalculation execute atomically and idempotently.
--   5. Preserve legacy orders (is_legacy_ledger_posted) and previously
--      dispatched deliveries (is_ledger_posted) without duplicate debits.
--   6. Ensure atomic cancellation reversal without constraint errors.
-- ====================================================================

BEGIN;

-- --------------------------------------------------------------------
-- 1. Schema Guard: Prevent Duplicate Delivery Debits at DB Index Level
-- --------------------------------------------------------------------
CREATE UNIQUE INDEX IF NOT EXISTS customer_ledger_unique_delivery_invoice_idx
  ON public.customer_ledger (business_id, delivery_id)
  WHERE entry_type = 'INVOICE' AND delivery_id IS NOT NULL;

-- --------------------------------------------------------------------
-- 1b. Secure Internal Ledger Recalculation Helper + Permissioned Wrapper
--     (Resolves permissions without privilege escalation for delivery ops)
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
  WHERE business_id = p_business_id AND customer_id = p_customer_id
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

CREATE OR REPLACE FUNCTION public.recalculate_customer_ledger(
  p_business_id UUID,
  p_customer_id UUID
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF auth.uid() IS NOT NULL THEN
    IF NOT public.is_business_member(p_business_id) OR NOT public.has_business_permission(p_business_id, 'payments.edit') THEN
      RAISE EXCEPTION 'FORBIDDEN: payments.edit' USING ERRCODE = '42501';
    END IF;
  ELSIF current_user NOT IN ('postgres', 'supabase_admin', 'service_role')
    AND COALESCE(current_setting('request.jwt.claim.role', true), '') <> 'service_role' THEN
    RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE = '42501';
  END IF;

  PERFORM public._recalculate_customer_ledger_core(p_business_id, p_customer_id);
END;
$$;

REVOKE ALL ON FUNCTION public.recalculate_customer_ledger(UUID, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.recalculate_customer_ledger(UUID, UUID) TO authenticated, service_role;

-- --------------------------------------------------------------------
-- 1c. Harden get_customer_advance_balance(): Exclude Future Advances
--     (payment_date > today IST) & Enforce Tenant/RPC Permissions
-- --------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_customer_advance_balance(
  p_business_id UUID,
  p_customer_id UUID
)
RETURNS TABLE(
  available_advance NUMERIC,
  total_advance_received NUMERIC,
  total_advance_allocated NUMERIC
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
  v_today_ist DATE := (NOW() AT TIME ZONE 'Asia/Kolkata')::date;
  v_received NUMERIC := 0;
  v_allocated NUMERIC := 0;
BEGIN
  IF auth.uid() IS NOT NULL THEN
    IF NOT public.is_business_member(p_business_id) OR NOT (
      public.has_business_permission(p_business_id, 'customers.view')
      OR public.has_business_permission(p_business_id, 'payments.view')
      OR public.has_business_permission(p_business_id, 'delivery.complete')
      OR public.has_business_permission(p_business_id, 'delivery.create')
      OR public.has_business_permission(p_business_id, 'orders.view')
    ) THEN
      RAISE EXCEPTION 'FORBIDDEN: insufficient permissions to read customer advance balance' USING ERRCODE = '42501';
    END IF;
  ELSIF current_user NOT IN ('postgres', 'supabase_admin', 'service_role')
    AND COALESCE(current_setting('request.jwt.claim.role', true), '') <> 'service_role' THEN
    RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE = '42501';
  END IF;

  SELECT COALESCE(SUM(p.amount), 0) INTO v_received
  FROM public.payments p
  WHERE p.business_id = p_business_id
    AND p.customer_id = p_customer_id
    AND p.order_id IS NULL
    AND p.status = 'SUCCESS'
    AND p.payment_date <= v_today_ist;

  SELECT COALESCE(SUM(caa.allocated_amount), 0) INTO v_allocated
  FROM public.customer_advance_allocations caa
  LEFT JOIN public.payments p ON p.id = caa.payment_id
  WHERE caa.business_id = p_business_id
    AND caa.customer_id = p_customer_id
    AND caa.status = 'ACTIVE'
    AND (p.id IS NULL OR p.payment_date <= v_today_ist);

  RETURN QUERY SELECT
    GREATEST(0, v_received - v_allocated) AS available_advance,
    v_received AS total_advance_received,
    v_allocated AS total_advance_allocated;
END;
$$;

REVOKE ALL ON FUNCTION public.get_customer_advance_balance(UUID, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_customer_advance_balance(UUID, UUID) TO authenticated, service_role;

-- --------------------------------------------------------------------
-- 1d. Fix guard_order_permissions(): Exclude advance_applied alongside
--     paid_amount/due_amount so delivery/payment operators without
--     orders.edit can post/reverse advance allocations cleanly.
-- --------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.guard_order_permissions()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN NEW;
  END IF;

  IF OLD.id IS DISTINCT FROM NEW.id OR OLD.business_id IS DISTINCT FROM NEW.business_id OR OLD.created_at IS DISTINCT FROM NEW.created_at THEN
    RAISE EXCEPTION 'ORDER_IDENTITY_IMMUTABLE' USING ERRCODE = '42501';
  END IF;

  IF (to_jsonb(OLD)
      - 'status' - 'priority' - 'paid_amount' - 'due_amount' - 'advance_applied' - 'updated_at'
      - 'earliest_delivery_date' - 'latest_delivery_date' - 'expected_delivery_date'
      - 'delivery_status' - 'delivery_calculated_at' - 'delivery_calculation_version'
     ) IS DISTINCT FROM
     (to_jsonb(NEW)
      - 'status' - 'priority' - 'paid_amount' - 'due_amount' - 'advance_applied' - 'updated_at'
      - 'earliest_delivery_date' - 'latest_delivery_date' - 'expected_delivery_date'
      - 'delivery_status' - 'delivery_calculated_at' - 'delivery_calculation_version'
     )
     AND NOT public.has_business_permission(OLD.business_id, 'orders.edit') THEN
    RAISE EXCEPTION 'FORBIDDEN: orders.edit' USING ERRCODE = '42501';
  END IF;

  IF OLD.status IS DISTINCT FROM NEW.status THEN
    IF NEW.status = 'CANCELLED' AND NOT public.has_business_permission(OLD.business_id, 'orders.cancel') THEN
      RAISE EXCEPTION 'FORBIDDEN: orders.cancel' USING ERRCODE = '42501';
    END IF;
    IF NEW.status = 'CONFIRMED' AND NOT public.has_business_permission(OLD.business_id, 'orders.approve') THEN
      RAISE EXCEPTION 'FORBIDDEN: orders.approve' USING ERRCODE = '42501';
    END IF;
    IF NEW.status = 'DRAFT' AND NOT public.has_business_permission(OLD.business_id, 'orders.edit') THEN
      RAISE EXCEPTION 'FORBIDDEN: orders.edit' USING ERRCODE = '42501';
    END IF;
  END IF;

  IF OLD.priority IS DISTINCT FROM NEW.priority AND NOT public.has_business_permission(OLD.business_id, 'orders.change_priority') THEN
    RAISE EXCEPTION 'FORBIDDEN: orders.change_priority' USING ERRCODE = '42501';
  END IF;

  RETURN NEW;
END;
$$;

-- --------------------------------------------------------------------
-- 2. Harden post_delivery_to_customer_ledger(): Strictly DELIVERED-only
-- --------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.post_delivery_to_customer_ledger(
  p_business_id UUID,
  p_delivery_id UUID,
  p_operator_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
  v_del RECORD;
  v_order RECORD;
  v_item RECORD;
  v_actor_id UUID := NULL;
  v_customer_id UUID;
  v_effective_date DATE;
  v_today_ist DATE := (NOW() AT TIME ZONE 'Asia/Kolkata')::date;
  v_eligible_pay_cutoff DATE;
  v_line_taxable NUMERIC(14, 2);
  v_line_cgst NUMERIC(14, 2);
  v_line_sgst NUMERIC(14, 2);
  v_line_igst NUMERIC(14, 2);
  v_line_total NUMERIC(14, 2);
  v_del_subtotal NUMERIC(14, 2) := 0;
  v_del_tax NUMERIC(14, 2) := 0;
  v_del_total NUMERIC(14, 2) := 0;
  v_avail_adv NUMERIC(14, 2) := 0;
  v_adv_to_apply NUMERIC(14, 2) := 0;
  v_pay RECORD;
  v_pay_allocated NUMERIC(14, 2);
  v_pay_avail NUMERIC(14, 2);
  v_this_alloc NUMERIC(14, 2);
  v_needed NUMERIC(14, 2);
  v_alloc_count INT := 0;
BEGIN
  -- 1. Authorization (internal helper: strictly trusted SECURITY DEFINER / service_role / authorized delivery operator)
  IF auth.uid() IS NOT NULL THEN
    IF NOT public.is_business_member(p_business_id) OR NOT (
      public.has_business_permission(p_business_id, 'delivery.complete')
      OR public.has_business_permission(p_business_id, 'delivery.create')
    ) THEN
      RAISE EXCEPTION 'FORBIDDEN: delivery.complete' USING ERRCODE = '42501';
    END IF;
    SELECT id INTO v_actor_id
    FROM public.users
    WHERE auth_user_id = auth.uid() AND business_id = p_business_id AND status = 'ACTIVE';
    IF v_actor_id IS NULL THEN
      RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE = '42501';
    END IF;
  ELSIF current_user IN ('postgres', 'supabase_admin', 'service_role')
    OR COALESCE(current_setting('request.jwt.claim.role', true), '') = 'service_role' THEN
    IF p_operator_id IS NOT NULL THEN
      SELECT id INTO v_actor_id
      FROM public.users
      WHERE id = p_operator_id AND business_id = p_business_id AND status = 'ACTIVE';
    END IF;
    IF v_actor_id IS NULL THEN
      SELECT id INTO v_actor_id
      FROM public.users
      WHERE business_id = p_business_id AND status = 'ACTIVE'
      ORDER BY created_at ASC
      LIMIT 1;
    END IF;
    IF v_actor_id IS NULL THEN
      RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE = '42501';
    END IF;
  ELSE
    RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE = '42501';
  END IF;

  -- 2. Lock and validate delivery
  SELECT * INTO v_del
  FROM public.deliveries
  WHERE id = p_delivery_id AND business_id = p_business_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'DELIVERY_NOT_FOUND' USING ERRCODE = 'P0002';
  END IF;

  -- Do not repost a reversed delivery
  IF v_del.is_ledger_reversed IS TRUE THEN
    RETURN jsonb_build_object(
      'success', true,
      'already_reversed', true,
      'delivery_id', p_delivery_id,
      'delivery_number', v_del.delivery_number
    );
  END IF;

  -- Idempotency check: Already posted (also protects previously dispatched deliveries from duplicate debit on completion)
  IF v_del.is_ledger_posted IS TRUE THEN
    RETURN jsonb_build_object(
      'success', true,
      'already_posted', true,
      'delivery_id', p_delivery_id,
      'delivery_number', v_del.delivery_number,
      'total_amount', v_del.total_amount,
      'advance_adjusted', v_del.advance_adjusted
    );
  END IF;

  -- Strict State Check: ONLY DELIVERED status may post customer receivable debits
  IF v_del.status <> 'DELIVERED' THEN
    RAISE EXCEPTION 'DELIVERY_NOT_DELIVERED: Customer ledger debit requires DELIVERED status, current status is %', v_del.status
      USING ERRCODE = '23514';
  END IF;

  -- 3. Lock and validate parent order
  SELECT * INTO v_order
  FROM public.orders
  WHERE id = v_del.order_id AND business_id = p_business_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ORDER_NOT_FOUND' USING ERRCODE = 'P0002';
  END IF;

  v_customer_id := COALESCE(v_order.customer_id, v_del.customer_id);

  -- 4. Legacy Protection: If order was already posted under legacy scheme, avoid double debit
  IF v_order.is_legacy_ledger_posted IS TRUE THEN
    UPDATE public.deliveries
    SET is_ledger_posted = TRUE,
        ledger_posted_at = NOW(),
        customer_id = COALESCE(customer_id, v_customer_id)
    WHERE id = p_delivery_id;

    RETURN jsonb_build_object(
      'success', true,
      'legacy_order_bypassed', true,
      'delivery_id', p_delivery_id,
      'delivery_number', v_del.delivery_number
    );
  END IF;

  -- Secondary Idempotency Guard: Ensure no INVOICE row already exists for this delivery
  IF EXISTS (
    SELECT 1 FROM public.customer_ledger
    WHERE business_id = p_business_id
      AND delivery_id = p_delivery_id
      AND entry_type = 'INVOICE'
  ) THEN
    UPDATE public.deliveries
    SET is_ledger_posted = TRUE,
        ledger_posted_at = COALESCE(ledger_posted_at, NOW()),
        customer_id = COALESCE(customer_id, v_customer_id)
    WHERE id = p_delivery_id;

    RETURN jsonb_build_object(
      'success', true,
      'already_posted', true,
      'delivery_id', p_delivery_id,
      'delivery_number', v_del.delivery_number,
      'total_amount', v_del.total_amount,
      'advance_adjusted', v_del.advance_adjusted
    );
  END IF;

  -- Determine effective accounting date from actual delivery completion timestamp (IST business calendar)
  v_effective_date := (COALESCE(v_del.delivered_at, NOW()) AT TIME ZONE 'Asia/Kolkata')::date;

  -- 5. Calculate Line-Level Financial Amounts (incl. discounts & GST) and Snapshot onto delivery_items
  FOR v_item IN
    SELECT
      di.id AS di_id,
      di.delivered_quantity,
      oi.unit_price,
      COALESCE(oi.tax_rate, 0) AS tax_rate,
      COALESCE(oi.discount_rate, 0) AS discount_rate
    FROM public.delivery_items di
    JOIN public.order_items oi ON di.order_item_id = oi.id
    WHERE di.delivery_id = p_delivery_id
  LOOP
    IF v_item.delivered_quantity > 0 THEN
      -- Taxable base after line discount
      v_line_taxable := ROUND(v_item.delivered_quantity * v_item.unit_price * (1 - v_item.discount_rate / 100), 2);

      -- Tax split based on tax regime
      IF v_order.tax_type = 'INTER_STATE' THEN
        v_line_igst := ROUND(v_line_taxable * (v_item.tax_rate / 100), 2);
        v_line_cgst := 0;
        v_line_sgst := 0;
      ELSE
        v_line_cgst := ROUND(v_line_taxable * (v_item.tax_rate / 200), 2);
        v_line_sgst := ROUND(v_line_taxable * (v_item.tax_rate / 200), 2);
        v_line_igst := 0;
      END IF;

      v_line_total := v_line_taxable + v_line_cgst + v_line_sgst + v_line_igst;

      -- Update delivery item financial snapshot
      UPDATE public.delivery_items
      SET unit_price = v_item.unit_price,
          tax_rate = v_item.tax_rate,
          discount_rate = v_item.discount_rate,
          taxable_amount = v_line_taxable,
          cgst_amount = v_line_cgst,
          sgst_amount = v_line_sgst,
          igst_amount = v_line_igst,
          line_total = v_line_total,
          updated_at = NOW()
      WHERE id = v_item.di_id;

      v_del_subtotal := v_del_subtotal + v_line_taxable;
      v_del_tax := v_del_tax + v_line_cgst + v_line_sgst + v_line_igst;
      v_del_total := v_del_total + v_line_total;
    END IF;
  END LOOP;

  -- Update delivery financial snapshot
  UPDATE public.deliveries
  SET subtotal = v_del_subtotal,
      tax_amount = v_del_tax,
      total_amount = v_del_total,
      customer_id = COALESCE(customer_id, v_customer_id)
  WHERE id = p_delivery_id;

  -- 6. Insert Delivery Debit into customer_ledger (dated at actual delivery completion date)
  IF v_del_total > 0 THEN
    INSERT INTO public.customer_ledger (
      business_id,
      customer_id,
      order_id,
      delivery_id,
      entry_type,
      description,
      debit,
      credit,
      balance,
      entry_date,
      created_by,
      created_at
    ) VALUES (
      p_business_id,
      v_customer_id,
      v_del.order_id,
      p_delivery_id,
      'INVOICE',
      'Goods delivered against Order ' || v_order.order_number || ' (' || v_del.delivery_number || ')',
      v_del_total,
      0,
      0, -- recalculated below
      v_effective_date,
      v_actor_id,
      NOW()
    );

    -- 7. Automatic Advance Adjustment: Allocate MIN(Eligible Advance <= delivery/today IST, Delivered Total)
    v_eligible_pay_cutoff := LEAST(v_effective_date, v_today_ist);

    SELECT GREATEST(0,
      COALESCE((
        SELECT SUM(p.amount)
        FROM public.payments p
        WHERE p.business_id = p_business_id
          AND p.customer_id = v_customer_id
          AND p.order_id IS NULL
          AND p.status = 'SUCCESS'
          AND p.payment_date <= v_eligible_pay_cutoff
      ), 0)
      -
      COALESCE((
        SELECT SUM(caa.allocated_amount)
        FROM public.customer_advance_allocations caa
        LEFT JOIN public.payments p ON p.id = caa.payment_id
        WHERE caa.business_id = p_business_id
          AND caa.customer_id = v_customer_id
          AND caa.status = 'ACTIVE'
          AND (p.id IS NULL OR p.payment_date <= v_eligible_pay_cutoff)
      ), 0)
    ) INTO v_avail_adv;

    v_adv_to_apply := LEAST(COALESCE(v_avail_adv, 0), v_del_total);

    IF v_adv_to_apply > 0 THEN
      v_needed := v_adv_to_apply;

      -- Allocate from unallocated payments in FIFO order (strictly <= v_eligible_pay_cutoff)
      FOR v_pay IN
        SELECT p.id, p.amount
        FROM public.payments p
        WHERE p.business_id = p_business_id
          AND p.customer_id = v_customer_id
          AND p.order_id IS NULL
          AND p.status = 'SUCCESS'
          AND p.payment_date <= v_eligible_pay_cutoff
        ORDER BY p.payment_date ASC, p.created_at ASC
        FOR UPDATE OF p
      LOOP
        SELECT COALESCE(SUM(allocated_amount), 0) INTO v_pay_allocated
        FROM public.customer_advance_allocations
        WHERE business_id = p_business_id AND payment_id = v_pay.id AND status = 'ACTIVE';

        v_pay_avail := GREATEST(0, v_pay.amount - v_pay_allocated);

        IF v_pay_avail > 0 THEN
          v_this_alloc := LEAST(v_needed, v_pay_avail);

          INSERT INTO public.customer_advance_allocations (
            business_id,
            customer_id,
            order_id,
            delivery_id,
            payment_id,
            allocated_amount,
            allocation_date,
            status,
            notes,
            created_by
          ) VALUES (
            p_business_id,
            v_customer_id,
            v_del.order_id,
            p_delivery_id,
            v_pay.id,
            v_this_alloc,
            v_effective_date,
            'ACTIVE',
            'Advance adjusted against Delivery ' || v_del.delivery_number,
            v_actor_id
          );

          v_alloc_count := v_alloc_count + 1;
          v_needed := v_needed - v_this_alloc;

          IF v_needed <= 0 THEN
            EXIT;
          END IF;
        END IF;
      END LOOP;

      -- Update delivery advance_adjusted
      UPDATE public.deliveries
      SET advance_adjusted = v_adv_to_apply
      WHERE id = p_delivery_id;

      -- Update order paid & advance applied
      UPDATE public.orders
      SET advance_applied = advance_applied + v_adv_to_apply,
          paid_amount = paid_amount + v_adv_to_apply,
          due_amount = GREATEST(0, total_amount - (paid_amount + v_adv_to_apply)),
          updated_at = NOW()
      WHERE id = v_del.order_id;
    END IF;
  END IF;

  -- 8. Mark delivery as ledger-posted
  UPDATE public.deliveries
  SET is_ledger_posted = TRUE,
      ledger_posted_at = NOW()
  WHERE id = p_delivery_id;

  -- 9. Recalculate customer running balance (via non-escalating internal helper)
  PERFORM public._recalculate_customer_ledger_core(p_business_id, v_customer_id);

  RETURN jsonb_build_object(
    'success', true,
    'delivery_id', p_delivery_id,
    'delivery_number', v_del.delivery_number,
    'total_amount', v_del_total,
    'advance_adjusted', v_adv_to_apply,
    'receivable_due', v_del_total - v_adv_to_apply,
    'allocations_count', v_alloc_count,
    'entry_date', v_effective_date
  );
END;
$$;

REVOKE ALL ON FUNCTION public.post_delivery_to_customer_ledger(UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.post_delivery_to_customer_ledger(UUID, UUID, UUID) TO service_role;

-- --------------------------------------------------------------------
-- 3. Update complete_delivery(): Atomically Post Ledger Debit on DELIVERED
-- --------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.complete_delivery(
  p_business_id UUID,
  p_delivery_id UUID,
  p_proof_document_url TEXT DEFAULT NULL,
  p_notes TEXT DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  delivery_rec RECORD;
  actor_id UUID;
  order_rec RECORD;
  v_ledger_post_res JSONB;
  v_has_pending_deliveries BOOLEAN;
  v_has_remaining_qty BOOLEAN;
BEGIN
  IF auth.uid() IS NOT NULL THEN
    IF NOT public.is_business_member(p_business_id) OR NOT public.has_business_permission(p_business_id, 'delivery.complete') THEN
      RAISE EXCEPTION 'FORBIDDEN: delivery.complete' USING ERRCODE = '42501';
    END IF;
    SELECT id INTO actor_id
    FROM public.users
    WHERE auth_user_id = auth.uid() AND business_id = p_business_id AND status = 'ACTIVE';
    IF actor_id IS NULL THEN
      RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE = '42501';
    END IF;
  ELSIF current_user IN ('postgres', 'supabase_admin', 'service_role')
    OR COALESCE(current_setting('request.jwt.claim.role', true), '') = 'service_role' THEN
    SELECT id INTO actor_id
    FROM public.users
    WHERE business_id = p_business_id AND status = 'ACTIVE'
    ORDER BY created_at ASC
    LIMIT 1;
    IF actor_id IS NULL THEN
      RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE = '42501';
    END IF;
  ELSE
    RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO delivery_rec
  FROM public.deliveries
  WHERE id = p_delivery_id AND business_id = p_business_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'DELIVERY_NOT_FOUND' USING ERRCODE = 'P0002';
  END IF;

  IF delivery_rec.status NOT IN ('DISPATCHED', 'IN_TRANSIT') THEN
    RAISE EXCEPTION 'INVALID_STATUS: Can only complete DISPATCHED or IN_TRANSIT deliveries, current: %', delivery_rec.status USING ERRCODE = '23514';
  END IF;

  -- Prevent duplicate delivery
  IF delivery_rec.delivered_at IS NOT NULL THEN
    RAISE EXCEPTION 'ALREADY_DELIVERED' USING ERRCODE = '23514';
  END IF;

  UPDATE public.deliveries
  SET status = 'DELIVERED',
      delivered_at = NOW(),
      proof_document_url = p_proof_document_url,
      notes = COALESCE(p_notes, delivery_rec.notes),
      updated_at = NOW()
  WHERE id = p_delivery_id AND business_id = p_business_id;

  INSERT INTO public.delivery_status_history (business_id, delivery_id, old_status, new_status, changed_by, reason)
  VALUES (p_business_id, p_delivery_id, delivery_rec.status, 'DELIVERED', actor_id, p_notes);

  -- Atomically post delivery debit, allocate customer advance, and recalculate running balance
  v_ledger_post_res := public.post_delivery_to_customer_ledger(p_business_id, p_delivery_id, actor_id);

  -- Update order delivery status if all active deliveries are DELIVERED and all order quantities are fulfilled
  SELECT * INTO order_rec
  FROM public.orders
  WHERE id = delivery_rec.order_id AND business_id = p_business_id
  FOR UPDATE;

  IF FOUND THEN
    SELECT EXISTS (
      SELECT 1 FROM public.deliveries
      WHERE order_id = delivery_rec.order_id
        AND business_id = p_business_id
        AND status NOT IN ('DELIVERED', 'CANCELLED')
    ) INTO v_has_pending_deliveries;

    SELECT EXISTS (
      SELECT 1 FROM public.order_items oi
      WHERE oi.order_id = delivery_rec.order_id
        AND oi.business_id = p_business_id
        AND (oi.quantity - COALESCE(oi.delivered_quantity, 0)) > 0
    ) INTO v_has_remaining_qty;

    IF NOT v_has_pending_deliveries AND NOT v_has_remaining_qty THEN
      UPDATE public.orders
      SET delivery_status = 'DELIVERED',
          updated_at = NOW()
      WHERE id = delivery_rec.order_id AND business_id = p_business_id;
    END IF;
  END IF;

  INSERT INTO public.audit_logs (business_id, user_id, action, entity_type, entity_id, old_data, new_data)
  VALUES (
    p_business_id,
    actor_id,
    'DELIVERY_COMPLETED',
    'delivery',
    p_delivery_id,
    jsonb_build_object('old_status', delivery_rec.status, 'proof_url', p_proof_document_url, 'notes', p_notes),
    jsonb_build_object(
      'new_status', 'DELIVERED',
      'delivered_at', NOW(),
      'proof_url', p_proof_document_url,
      'ledger_post', v_ledger_post_res
    )
  );
END;
$$;

REVOKE ALL ON FUNCTION public.complete_delivery(UUID, UUID, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.complete_delivery(UUID, UUID, TEXT, TEXT) TO authenticated, service_role;

-- --------------------------------------------------------------------
-- 4. Update dispatch_delivery(): Remove Premature Ledger Posting
-- --------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.dispatch_delivery(
  p_business_id UUID,
  p_delivery_id UUID,
  p_vehicle TEXT DEFAULT NULL,
  p_driver TEXT DEFAULT NULL,
  p_tracking_number TEXT DEFAULT NULL,
  p_notes TEXT DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  delivery_rec RECORD;
  item_rec RECORD;
  actor_id UUID;
  v_available_stock NUMERIC;
  v_prev_dispatched NUMERIC;
  v_remaining_order_qty NUMERIC;
  v_dispatch_qty NUMERIC;
  v_all_order_items_dispatched BOOLEAN;
BEGIN
  -- 1. Authorization
  IF auth.uid() IS NOT NULL THEN
    IF NOT public.is_business_member(p_business_id) OR NOT public.has_business_permission(p_business_id, 'delivery.dispatch') THEN
      RAISE EXCEPTION 'FORBIDDEN: delivery.dispatch' USING ERRCODE = '42501';
    END IF;
    SELECT id INTO actor_id FROM public.users
    WHERE auth_user_id = auth.uid() AND business_id = p_business_id AND status = 'ACTIVE';
    IF actor_id IS NULL THEN
      RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE = '42501';
    END IF;
  ELSIF current_user IN ('postgres', 'supabase_admin', 'service_role')
    OR COALESCE(current_setting('request.jwt.claim.role', true), '') = 'service_role' THEN
    SELECT id INTO actor_id FROM public.users
    WHERE business_id = p_business_id AND status = 'ACTIVE'
    ORDER BY created_at ASC
    LIMIT 1;
    IF actor_id IS NULL THEN
      RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE = '42501';
    END IF;
  ELSE
    RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE = '42501';
  END IF;

  -- 2. Lock delivery row
  SELECT * INTO delivery_rec
  FROM public.deliveries
  WHERE id = p_delivery_id AND business_id = p_business_id
  FOR UPDATE;

  IF NOT FOUND THEN RAISE EXCEPTION 'DELIVERY_NOT_FOUND' USING ERRCODE = '23503'; END IF;

  IF delivery_rec.status NOT IN ('PACKED', 'READY', 'DRAFT') THEN
    RAISE EXCEPTION 'INVALID_STATUS: Can only dispatch PACKED or READY deliveries, current: %', delivery_rec.status USING ERRCODE = '23514';
  END IF;

  IF delivery_rec.dispatched_at IS NOT NULL OR delivery_rec.status IN ('DISPATCHED', 'IN_TRANSIT', 'DELIVERED') THEN
    RAISE EXCEPTION 'ALREADY_DISPATCHED' USING ERRCODE = '23514';
  END IF;

  -- 3. Lock and validate each delivery line item against available stock & remaining order
  FOR item_rec IN
    SELECT
      di.id AS delivery_item_id,
      di.product_id,
      di.order_item_id,
      di.ordered_quantity,
      di.delivered_quantity,
      p.name AS product_name,
      p.unit,
      oi.quantity AS order_line_qty,
      oi.order_id
    FROM public.delivery_items di
    JOIN public.products p ON p.id = di.product_id
    LEFT JOIN public.order_items oi ON oi.id = di.order_item_id
    WHERE di.delivery_id = p_delivery_id AND di.business_id = p_business_id
    FOR UPDATE OF di
  LOOP
    v_dispatch_qty := CASE
      WHEN item_rec.delivered_quantity > 0 THEN item_rec.delivered_quantity
      ELSE item_rec.ordered_quantity
    END;

    IF v_dispatch_qty <= 0 THEN
      CONTINUE;
    END IF;

    -- A. Validate Available Manual Ready Stock with row lock
    SELECT available_stock INTO v_available_stock
    FROM public.inventory
    WHERE business_id = p_business_id AND item_type = 'finished_good' AND item_id = item_rec.product_id
    FOR UPDATE;

    IF v_available_stock IS NULL OR v_available_stock < v_dispatch_qty THEN
      RAISE EXCEPTION 'INSUFFICIENT_STOCK: Item "%" requires % %, but available manual ready stock is % %',
        item_rec.product_name, v_dispatch_qty, item_rec.unit, COALESCE(v_available_stock, 0), item_rec.unit
        USING ERRCODE = '23514';
    END IF;

    -- B. Validate Remaining Order Quantity
    IF item_rec.order_item_id IS NOT NULL AND item_rec.order_line_qty IS NOT NULL THEN
      SELECT COALESCE(SUM(prev_di.delivered_quantity), 0) INTO v_prev_dispatched
      FROM public.delivery_items prev_di
      JOIN public.deliveries prev_d ON prev_d.id = prev_di.delivery_id
      WHERE prev_di.order_item_id = item_rec.order_item_id
        AND prev_d.status IN ('DISPATCHED', 'IN_TRANSIT', 'DELIVERED')
        AND prev_d.id != p_delivery_id;

      v_remaining_order_qty := GREATEST(0, item_rec.order_line_qty - v_prev_dispatched);

      IF v_dispatch_qty > v_remaining_order_qty THEN
        RAISE EXCEPTION 'OVER_DISPATCH: Item "%" requested dispatch quantity % % exceeds remaining order quantity % %',
          item_rec.product_name, v_dispatch_qty, item_rec.unit, v_remaining_order_qty, item_rec.unit
          USING ERRCODE = '23514';
      END IF;
    END IF;

    -- C. Deduct stock atomically
    UPDATE public.inventory
    SET current_stock = current_stock - v_dispatch_qty,
        available_stock = available_stock - v_dispatch_qty,
        updated_at = NOW()
    WHERE business_id = p_business_id AND item_type = 'finished_good' AND item_id = item_rec.product_id;

    -- D. Record inventory transaction (STOCK_OUT)
    INSERT INTO public.inventory_transactions (
      business_id, item_type, item_id, transaction_type, quantity,
      reference_type, reference_id, notes, created_by
    ) VALUES (
      p_business_id, 'finished_good', item_rec.product_id, 'STOCK_OUT',
      v_dispatch_qty, 'delivery_dispatch', p_delivery_id,
      'Dispatched for delivery ' || delivery_rec.delivery_number, actor_id
    );

    -- E. Update delivery item
    UPDATE public.delivery_items
    SET delivered_quantity = v_dispatch_qty,
        updated_at = NOW()
    WHERE id = item_rec.delivery_item_id;

    -- F. Update order item delivered and dispatched quantities
    IF item_rec.order_item_id IS NOT NULL THEN
      UPDATE public.order_items
      SET delivered_quantity = v_prev_dispatched + v_dispatch_qty,
          dispatched_quantity = v_prev_dispatched + v_dispatch_qty,
          updated_at = NOW()
      WHERE id = item_rec.order_item_id;
    END IF;
  END LOOP;

  -- 4. Update delivery status to DISPATCHED (NO customer_ledger debit on dispatch)
  UPDATE public.deliveries
  SET status = 'DISPATCHED',
      dispatched_at = NOW(),
      vehicle = COALESCE(p_vehicle, delivery_rec.vehicle),
      driver = COALESCE(p_driver, delivery_rec.driver),
      tracking_number = COALESCE(p_tracking_number, delivery_rec.tracking_number),
      notes = COALESCE(p_notes, delivery_rec.notes),
      updated_at = NOW()
  WHERE id = p_delivery_id AND business_id = p_business_id;

  -- 5. Delivery status history
  INSERT INTO public.delivery_status_history (
    business_id, delivery_id, old_status, new_status, changed_by, reason
  ) VALUES (
    p_business_id, p_delivery_id, delivery_rec.status, 'DISPATCHED', actor_id, p_notes
  );

  -- 6. Audit log
  INSERT INTO public.audit_logs (
    business_id, user_id, action, entity_type, entity_id, old_data, new_data
  ) VALUES (
    p_business_id, actor_id, 'DELIVERY_DISPATCHED', 'delivery', p_delivery_id,
    jsonb_build_object('old_status', delivery_rec.status, 'vehicle', delivery_rec.vehicle, 'driver', delivery_rec.driver),
    jsonb_build_object('new_status', 'DISPATCHED', 'dispatched_at', NOW(), 'vehicle', p_vehicle, 'driver', p_driver)
  );

  -- 7. Update overall order delivery status to FULLY_DISPATCHED / PARTIALLY_DISPATCHED
  IF delivery_rec.order_id IS NOT NULL THEN
    SELECT (COUNT(*) = 0) INTO v_all_order_items_dispatched
    FROM public.order_items oi
    WHERE oi.order_id = delivery_rec.order_id
      AND oi.business_id = p_business_id
      AND (oi.quantity - COALESCE(oi.dispatched_quantity, 0)) > 0;

    UPDATE public.orders
    SET delivery_status = CASE WHEN v_all_order_items_dispatched THEN 'FULLY_DISPATCHED' ELSE 'PARTIALLY_DISPATCHED' END,
        updated_at = NOW()
    WHERE id = delivery_rec.order_id AND business_id = p_business_id;
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.dispatch_delivery(UUID, UUID, TEXT, TEXT, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.dispatch_delivery(UUID, UUID, TEXT, TEXT, TEXT, TEXT) TO authenticated, service_role;

-- --------------------------------------------------------------------
-- 5. Update create_partial_delivery(): Post Ledger ONLY if p_status = 'DELIVERED'
-- --------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.create_partial_delivery(
  p_business_id UUID,
  p_order_id UUID,
  p_delivery_items JSONB,
  p_delivery_date DATE DEFAULT CURRENT_DATE,
  p_delivery_number TEXT DEFAULT NULL,
  p_vehicle TEXT DEFAULT NULL,
  p_driver TEXT DEFAULT NULL,
  p_driver_phone TEXT DEFAULT NULL,
  p_tracking_number TEXT DEFAULT NULL,
  p_invoice_number TEXT DEFAULT NULL,
  p_notes TEXT DEFAULT NULL,
  p_status TEXT DEFAULT 'DISPATCHED',
  p_allow_override BOOLEAN DEFAULT FALSE,
  p_override_reason TEXT DEFAULT NULL,
  p_operator_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
  v_order RECORD;
  v_actor_id UUID;
  v_del_number TEXT;
  v_delivery_id UUID;
  v_item JSONB;
  v_oi_id UUID;
  v_qty NUMERIC;
  v_oi RECORD;
  v_prev_dispatched NUMERIC;
  v_remaining NUMERIC;
  v_has_excess BOOLEAN := FALSE;
  v_order_status TEXT;
  v_positive_items_count INT := 0;
  v_total_ordered NUMERIC := 0;
  v_total_dispatched NUMERIC := 0;
  v_total_remaining NUMERIC := 0;
  v_ledger_post_res JSONB := NULL;
BEGIN
  -- 0. Tenant, Permission & Status Guards
  IF auth.uid() IS NOT NULL THEN
    IF NOT public.is_business_member(p_business_id) OR NOT public.has_business_permission(p_business_id, 'delivery.create') THEN
      RAISE EXCEPTION 'FORBIDDEN: delivery.create' USING ERRCODE = '42501';
    END IF;
    IF p_status = 'DELIVERED' AND NOT public.has_business_permission(p_business_id, 'delivery.complete') THEN
      RAISE EXCEPTION 'FORBIDDEN: delivery.complete' USING ERRCODE = '42501';
    END IF;
    SELECT id INTO v_actor_id
    FROM public.users
    WHERE auth_user_id = auth.uid() AND business_id = p_business_id AND status = 'ACTIVE';
    IF v_actor_id IS NULL THEN
      RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE = '42501';
    END IF;
  ELSIF current_user IN ('postgres', 'supabase_admin', 'service_role')
    OR COALESCE(current_setting('request.jwt.claim.role', true), '') = 'service_role' THEN
    IF p_operator_id IS NOT NULL THEN
      SELECT id INTO v_actor_id
      FROM public.users
      WHERE id = p_operator_id AND business_id = p_business_id AND status = 'ACTIVE';
    END IF;
    IF v_actor_id IS NULL THEN
      SELECT u.id INTO v_actor_id
      FROM public.users u
      JOIN public.user_roles ur ON u.id = ur.user_id
      JOIN public.roles r ON ur.role_id = r.id
      WHERE u.business_id = p_business_id AND u.status = 'ACTIVE' AND lower(r.name) LIKE '%super%'
      LIMIT 1;
    END IF;
    IF v_actor_id IS NULL THEN
      SELECT id INTO v_actor_id FROM public.users WHERE business_id = p_business_id AND status = 'ACTIVE' ORDER BY created_at ASC LIMIT 1;
    END IF;
    IF v_actor_id IS NULL THEN
      RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE = '42501';
    END IF;
  ELSE
    RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE = '42501';
  END IF;

  IF p_status NOT IN ('PENDING', 'READY', 'PACKED', 'DISPATCHED', 'IN_TRANSIT', 'DELIVERED') THEN
    RAISE EXCEPTION 'INVALID_STATUS: Unsupported partial delivery status %', p_status USING ERRCODE = '23514';
  END IF;

  -- 1. Lock the order row
  SELECT * INTO v_order
  FROM public.orders
  WHERE id = p_order_id AND business_id = p_business_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ORDER_NOT_FOUND' USING ERRCODE = 'P0002';
  END IF;

  IF v_order.status = 'CANCELLED' THEN
    RAISE EXCEPTION 'CANNOT_DELIVER_CANCELLED_ORDER' USING ERRCODE = '23514';
  END IF;

  -- 3. Resolve atomic sequential delivery number
  IF p_delivery_number IS NULL OR TRIM(p_delivery_number) = '' OR p_delivery_number = 'AUTO' THEN
    v_del_number := public.generate_next_delivery_number(p_business_id, EXTRACT(YEAR FROM p_delivery_date)::INT);
  ELSE
    v_del_number := UPPER(TRIM(p_delivery_number));
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.deliveries
    WHERE business_id = p_business_id AND delivery_number = v_del_number
  ) THEN
    RAISE EXCEPTION 'DUPLICATE_DELIVERY_NUMBER: Delivery % already exists', v_del_number USING ERRCODE = '23505';
  END IF;

  -- 4. Validate items
  IF p_delivery_items IS NULL OR jsonb_array_length(p_delivery_items) = 0 THEN
    RAISE EXCEPTION 'EMPTY_DELIVERY_ITEMS: At least one item with quantity > 0 must be specified' USING ERRCODE = '23514';
  END IF;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_delivery_items)
  LOOP
    v_oi_id := (v_item->>'order_item_id')::UUID;
    v_qty := (v_item->>'quantity')::NUMERIC;

    IF v_qty < 0 THEN
      RAISE EXCEPTION 'NEGATIVE_QUANTITY: Dispatched quantity cannot be negative for order item %', v_oi_id USING ERRCODE = '23514';
    END IF;

    IF v_qty = 0 THEN
      CONTINUE;
    END IF;

    v_positive_items_count := v_positive_items_count + 1;

    SELECT * INTO v_oi
    FROM public.order_items
    WHERE id = v_oi_id AND order_id = p_order_id AND business_id = p_business_id
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'INVALID_ORDER_ITEM: Order item % does not belong to order %', v_oi_id, p_order_id USING ERRCODE = 'P0002';
    END IF;

    SELECT COALESCE(SUM(di.delivered_quantity), 0) INTO v_prev_dispatched
    FROM public.delivery_items di
    JOIN public.deliveries d ON di.delivery_id = d.id
    WHERE di.order_item_id = v_oi.id
      AND d.order_id = p_order_id
      AND d.status NOT IN ('CANCELLED');

    v_remaining := GREATEST(0, v_oi.quantity - v_prev_dispatched);

    IF v_qty > v_remaining THEN
      IF p_allow_override IS TRUE THEN
        IF p_override_reason IS NULL OR LENGTH(TRIM(p_override_reason)) < 5 THEN
          RAISE EXCEPTION 'OVERRIDE_REASON_REQUIRED: A valid reason of at least 5 characters is required for excess dispatch' USING ERRCODE = '23514';
        END IF;
        v_has_excess := TRUE;
      ELSE
        RAISE EXCEPTION 'EXCESS_QUANTITY: Dispatched quantity % exceeds remaining quantity % for order item %', v_qty, v_remaining, v_oi_id USING ERRCODE = '23514';
      END IF;
    END IF;
  END LOOP;

  IF v_positive_items_count = 0 THEN
    RAISE EXCEPTION 'EMPTY_DELIVERY_ITEMS: At least one item with quantity > 0 must be specified' USING ERRCODE = '23514';
  END IF;

  -- 5. Insert into deliveries table
  INSERT INTO public.deliveries (
    business_id,
    order_id,
    customer_id,
    delivery_number,
    delivery_date,
    expected_delivery_date,
    status,
    vehicle,
    driver,
    driver_phone,
    tracking_number,
    invoice_number,
    notes,
    created_by,
    dispatched_at,
    delivered_at,
    created_at,
    updated_at
  ) VALUES (
    p_business_id,
    p_order_id,
    v_order.customer_id,
    v_del_number,
    p_delivery_date,
    v_order.expected_delivery_date,
    p_status,
    p_vehicle,
    p_driver,
    p_driver_phone,
    p_tracking_number,
    p_invoice_number,
    p_notes,
    v_actor_id,
    CASE WHEN p_status IN ('DISPATCHED', 'IN_TRANSIT', 'DELIVERED', 'FULLY_DISPATCHED') THEN NOW() ELSE NULL END,
    CASE WHEN p_status = 'DELIVERED' THEN NOW() ELSE NULL END,
    NOW(),
    NOW()
  ) RETURNING id INTO v_delivery_id;

  -- 6. Insert delivery items
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_delivery_items)
  LOOP
    v_oi_id := (v_item->>'order_item_id')::UUID;
    v_qty := (v_item->>'quantity')::NUMERIC;

    IF v_qty <= 0 THEN
      CONTINUE;
    END IF;

    SELECT * INTO v_oi FROM public.order_items WHERE id = v_oi_id AND order_id = p_order_id AND business_id = p_business_id;

    INSERT INTO public.delivery_items (
      business_id,
      delivery_id,
      order_item_id,
      product_id,
      ordered_quantity,
      delivered_quantity,
      created_at,
      updated_at
    ) VALUES (
      p_business_id,
      v_delivery_id,
      v_oi.id,
      v_oi.product_id,
      v_oi.quantity,
      v_qty,
      NOW(),
      NOW()
    );
  END LOOP;

  -- 7. Recalculate order delivery status and item dispatched quantities
  v_order_status := public.recalculate_order_delivery_status(p_order_id);

  -- 8. DELIVERED-ONLY Rule: Post to customer ledger ONLY if explicitly created in DELIVERED status
  IF p_status = 'DELIVERED' THEN
    v_ledger_post_res := public.post_delivery_to_customer_ledger(p_business_id, v_delivery_id, v_actor_id);
  END IF;

  -- 9. Status history
  INSERT INTO public.delivery_status_history (
    business_id, delivery_id, old_status, new_status, changed_by, reason, created_at
  ) VALUES (
    p_business_id, v_delivery_id, NULL, p_status, v_actor_id, p_notes, NOW()
  );

  -- 10. Audit log
  INSERT INTO public.audit_logs (
    business_id, user_id, action, entity_type, entity_id, new_data
  ) VALUES (
    p_business_id,
    v_actor_id,
    CASE WHEN v_has_excess THEN 'DELIVERY_OVERRIDE_EXCESS' ELSE 'DELIVERY_CREATED' END,
    'delivery',
    v_delivery_id,
    jsonb_build_object(
      'delivery_number', v_del_number,
      'order_id', p_order_id,
      'status', p_status,
      'order_delivery_status', v_order_status,
      'is_override', v_has_excess,
      'override_reason', p_override_reason,
      'ledger_post', v_ledger_post_res
    )
  );

  -- 11. Compute totals for return payload
  SELECT
    SUM(oi.quantity),
    SUM(oi.dispatched_quantity),
    SUM(GREATEST(0, oi.quantity - oi.dispatched_quantity))
  INTO v_total_ordered, v_total_dispatched, v_total_remaining
  FROM public.order_items oi
  WHERE oi.order_id = p_order_id;

  RETURN jsonb_build_object(
    'success', TRUE,
    'delivery_id', v_delivery_id,
    'delivery_number', v_del_number,
    'order_id', p_order_id,
    'order_number', v_order.order_number,
    'order_delivery_status', v_order_status,
    'total_ordered', v_total_ordered,
    'total_dispatched', v_total_dispatched,
    'total_remaining', v_total_remaining,
    'ledger_post', v_ledger_post_res
  );
END;
$$;

REVOKE ALL ON FUNCTION public.create_partial_delivery(UUID, UUID, JSONB, DATE, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, BOOLEAN, TEXT, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_partial_delivery(UUID, UUID, JSONB, DATE, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, BOOLEAN, TEXT, UUID) TO authenticated, service_role;

-- --------------------------------------------------------------------
-- 6. Harden reverse_delivery_ledger_posting() & cancel_delivery()
-- --------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.reverse_delivery_ledger_posting(
  p_business_id UUID,
  p_delivery_id UUID,
  p_reason TEXT,
  p_operator_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
  v_del RECORD;
  v_order RECORD;
  v_actor_id UUID := NULL;
  v_customer_id UUID;
  v_reversal_date DATE;
BEGIN
  -- 1. Authorization (internal helper: trusted SECURITY DEFINER / service_role / authorized delivery.cancel)
  IF auth.uid() IS NOT NULL THEN
    IF NOT public.is_business_member(p_business_id) OR NOT public.has_business_permission(p_business_id, 'delivery.cancel') THEN
      RAISE EXCEPTION 'FORBIDDEN: delivery.cancel' USING ERRCODE = '42501';
    END IF;
    SELECT id INTO v_actor_id
    FROM public.users
    WHERE auth_user_id = auth.uid() AND business_id = p_business_id AND status = 'ACTIVE';
    IF v_actor_id IS NULL THEN
      RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE = '42501';
    END IF;
  ELSIF current_user IN ('postgres', 'supabase_admin', 'service_role')
    OR COALESCE(current_setting('request.jwt.claim.role', true), '') = 'service_role' THEN
    IF p_operator_id IS NOT NULL THEN
      SELECT id INTO v_actor_id
      FROM public.users
      WHERE id = p_operator_id AND business_id = p_business_id AND status = 'ACTIVE';
    END IF;
    IF v_actor_id IS NULL THEN
      SELECT id INTO v_actor_id
      FROM public.users
      WHERE business_id = p_business_id AND status = 'ACTIVE'
      ORDER BY created_at ASC
      LIMIT 1;
    END IF;
    IF v_actor_id IS NULL THEN
      RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE = '42501';
    END IF;
  ELSE
    RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE = '42501';
  END IF;

  -- 2. Lock delivery
  SELECT * INTO v_del
  FROM public.deliveries
  WHERE id = p_delivery_id AND business_id = p_business_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'DELIVERY_NOT_FOUND' USING ERRCODE = 'P0002';
  END IF;

  -- Check if already reversed or was never posted
  IF v_del.is_ledger_posted IS NOT TRUE OR v_del.is_ledger_reversed IS TRUE THEN
    RETURN jsonb_build_object(
      'success', true,
      'nothing_to_reverse', true,
      'already_reversed', COALESCE(v_del.is_ledger_reversed, false),
      'is_ledger_posted', v_del.is_ledger_posted,
      'is_ledger_reversed', v_del.is_ledger_reversed
    );
  END IF;

  -- 3. Lock order
  SELECT * INTO v_order
  FROM public.orders
  WHERE id = v_del.order_id AND business_id = p_business_id
  FOR UPDATE;

  v_customer_id := COALESCE(v_order.customer_id, v_del.customer_id);

  IF v_order.is_legacy_ledger_posted IS TRUE THEN
    UPDATE public.deliveries
    SET is_ledger_reversed = TRUE,
        ledger_reversed_at = NOW()
    WHERE id = p_delivery_id;

    RETURN jsonb_build_object('success', true, 'legacy_bypassed', true);
  END IF;

  v_reversal_date := (NOW() AT TIME ZONE 'Asia/Kolkata')::date;

  -- 4. Reverse delivery debit with compensating credit in customer_ledger (if debit > 0)
  IF COALESCE(v_del.total_amount, 0) > 0 THEN
    INSERT INTO public.customer_ledger (
      business_id,
      customer_id,
      order_id,
      delivery_id,
      entry_type,
      description,
      debit,
      credit,
      balance,
      entry_date,
      created_by,
      created_at
    ) VALUES (
      p_business_id,
      v_customer_id,
      v_del.order_id,
      p_delivery_id,
      'ADJUSTMENT',
      'Reversal of Delivery ' || v_del.delivery_number || ': ' || COALESCE(p_reason, 'Cancelled'),
      0,
      v_del.total_amount,
      0,
      v_reversal_date,
      v_actor_id,
      NOW()
    );
  END IF;

  -- 5. If advance was adjusted, reverse advance allocations and update order safely
  IF COALESCE(v_del.advance_adjusted, 0) > 0 THEN
    UPDATE public.customer_advance_allocations
    SET status = 'REVERSED',
        notes = COALESCE(notes, '') || ' [REVERSED: ' || COALESCE(p_reason, 'Cancelled') || ']',
        updated_at = NOW()
    WHERE delivery_id = p_delivery_id AND status = 'ACTIVE';

    UPDATE public.orders
    SET advance_applied = GREATEST(0, advance_applied - v_del.advance_adjusted),
        paid_amount = GREATEST(0, paid_amount - v_del.advance_adjusted),
        due_amount = LEAST(total_amount, GREATEST(0, total_amount - GREATEST(0, paid_amount - v_del.advance_adjusted))),
        updated_at = NOW()
    WHERE id = v_del.order_id;
  END IF;

  -- 6. Mark delivery as reversed
  UPDATE public.deliveries
  SET is_ledger_reversed = TRUE,
      ledger_reversed_at = NOW()
  WHERE id = p_delivery_id;

  -- 7. Recalculate customer running balance
  PERFORM public._recalculate_customer_ledger_core(p_business_id, v_customer_id);

  RETURN jsonb_build_object(
    'success', true,
    'reversed_delivery_id', p_delivery_id,
    'reversed_amount', v_del.total_amount,
    'restored_advance', v_del.advance_adjusted
  );
END;
$$;

REVOKE ALL ON FUNCTION public.reverse_delivery_ledger_posting(UUID, UUID, TEXT, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reverse_delivery_ledger_posting(UUID, UUID, TEXT, UUID) TO service_role;

CREATE OR REPLACE FUNCTION public.cancel_delivery(
  p_business_id UUID,
  p_delivery_id UUID,
  p_reason TEXT
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  delivery_rec RECORD;
  actor_id UUID;
  item_rec RECORD;
  v_new_delivered NUMERIC;
BEGIN
  IF auth.uid() IS NOT NULL THEN
    IF NOT public.is_business_member(p_business_id) OR NOT public.has_business_permission(p_business_id, 'delivery.cancel') THEN
      RAISE EXCEPTION 'FORBIDDEN: delivery.cancel' USING ERRCODE = '42501';
    END IF;
    SELECT id INTO actor_id FROM public.users
    WHERE auth_user_id = auth.uid() AND business_id = p_business_id AND status = 'ACTIVE';
    IF actor_id IS NULL THEN RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE = '42501'; END IF;
  ELSIF current_user IN ('postgres', 'supabase_admin', 'service_role')
    OR COALESCE(current_setting('request.jwt.claim.role', true), '') = 'service_role' THEN
    SELECT id INTO actor_id FROM public.users
    WHERE business_id = p_business_id AND status = 'ACTIVE'
    ORDER BY created_at ASC
    LIMIT 1;
    IF actor_id IS NULL THEN RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE = '42501'; END IF;
  ELSE
    RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO delivery_rec
  FROM public.deliveries
  WHERE id = p_delivery_id AND business_id = p_business_id
  FOR UPDATE;

  IF NOT FOUND THEN RAISE EXCEPTION 'DELIVERY_NOT_FOUND' USING ERRCODE = 'P0002'; END IF;

  IF delivery_rec.status IN ('DELIVERED', 'CANCELLED') THEN
    RAISE EXCEPTION 'CANNOT_CANCEL: Status is %', delivery_rec.status USING ERRCODE = '23514';
  END IF;

  -- Return inventory and restore order quantities if previously dispatched
  IF delivery_rec.status IN ('DISPATCHED', 'IN_TRANSIT') THEN
    FOR item_rec IN
      SELECT di.product_id, di.delivered_quantity, di.order_item_id
      FROM public.delivery_items di
      WHERE di.delivery_id = p_delivery_id AND di.business_id = p_business_id
        AND di.delivered_quantity > 0
    LOOP
      UPDATE public.inventory
      SET current_stock = current_stock + item_rec.delivered_quantity,
          available_stock = available_stock + item_rec.delivered_quantity,
          updated_at = NOW()
      WHERE business_id = p_business_id AND item_type = 'finished_good' AND item_id = item_rec.product_id;

      INSERT INTO public.inventory_transactions (
        business_id, item_type, item_id, transaction_type, quantity,
        reference_type, reference_id, notes, created_by
      ) VALUES (
        p_business_id, 'finished_good', item_rec.product_id, 'STOCK_IN',
        item_rec.delivered_quantity, 'delivery_cancellation', p_delivery_id,
        'Finished goods returned from cancelled delivery ' || delivery_rec.delivery_number || ': ' || p_reason,
        actor_id
      );

      IF item_rec.order_item_id IS NOT NULL THEN
        SELECT COALESCE(SUM(other_di.delivered_quantity), 0) INTO v_new_delivered
        FROM public.delivery_items other_di
        JOIN public.deliveries other_d ON other_d.id = other_di.delivery_id
        WHERE other_di.order_item_id = item_rec.order_item_id
          AND other_d.status IN ('DISPATCHED', 'IN_TRANSIT', 'DELIVERED')
          AND other_d.id != p_delivery_id;

        UPDATE public.order_items
        SET delivered_quantity = v_new_delivered,
            dispatched_quantity = v_new_delivered,
            updated_at = NOW()
        WHERE id = item_rec.order_item_id;
      END IF;
    END LOOP;
  END IF;

  -- Atomically reverse ledger posting ONLY if delivery was previously posted (e.g., legacy/pre-5.1 dispatch) and not yet reversed
  IF delivery_rec.is_ledger_posted IS TRUE AND delivery_rec.is_ledger_reversed IS NOT TRUE THEN
    PERFORM public.reverse_delivery_ledger_posting(p_business_id, p_delivery_id, p_reason, actor_id);
  END IF;

  UPDATE public.deliveries
  SET status = 'CANCELLED',
      notes = COALESCE(delivery_rec.notes, '') || CASE WHEN delivery_rec.notes IS NOT NULL THEN ' | ' ELSE '' END || 'CANCELLED: ' || p_reason,
      updated_at = NOW()
  WHERE id = p_delivery_id AND business_id = p_business_id;

  INSERT INTO public.delivery_status_history (
    business_id, delivery_id, old_status, new_status, changed_by, reason
  ) VALUES (
    p_business_id, p_delivery_id, delivery_rec.status, 'CANCELLED', actor_id, p_reason
  );

  INSERT INTO public.audit_logs (
    business_id, user_id, action, entity_type, entity_id, old_data, new_data
  ) VALUES (
    p_business_id, actor_id, 'DELIVERY_CANCELLED', 'delivery', p_delivery_id,
    jsonb_build_object('old_status', delivery_rec.status, 'delivery_number', delivery_rec.delivery_number),
    jsonb_build_object('new_status', 'CANCELLED', 'reason', p_reason)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.cancel_delivery(UUID, UUID, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.cancel_delivery(UUID, UUID, TEXT) TO authenticated, service_role;

COMMIT;
