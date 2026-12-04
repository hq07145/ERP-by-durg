-- ============================================================================
-- MIGRATION: 202612030002_delivery_atomicity_hardening.sql
-- Step 5.2.1: Delivery Transaction Atomicity Hardening & Legacy Partial Guard
--
-- Hardens (LOCAL-ONLY UNTIL APPROVED):
--   1. public.create_manual_delivery(...) — single ACID RPC replacing
--      non-atomic multi-step JS inserts, stock updates, and ledger posting.
--   2. public.pack_delivery(...) — permits delivery.update | delivery.dispatch
--      | delivery.create and persists notes atomically (eliminating TS fallback).
--   3. public.dispatch_delivery(...) — persists driver_phone and dispatched_at
--      inside the atomic transaction (eliminating post-RPC TS update).
--   4. public.cancel_delivery(...) & public.cancel_partial_delivery(...) —
--      enforces DELIVERED cancellation block, permission checks, idempotent
--      STOCK_IN restoration (only if delivery_dispatch STOCK_OUT occurred),
--      row locks, and order quantity / delivery_status recalculation.
--   5. public.post_delivery_to_customer_ledger(...) &
--      public.reverse_delivery_ledger_posting(...) — safely computes
--      unconsumed legacy order-level ledger credit so legacy partial orders
--      (e.g. ORD-000006 post-reconciliation) can post future remaining
--      deliveries without duplicate or missing debits.
-- ============================================================================

BEGIN;

-- --------------------------------------------------------------------
-- 1. Harden pack_delivery(): align permissions + atomic notes persistence
-- --------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.pack_delivery(
  p_business_id UUID,
  p_delivery_id UUID,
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
BEGIN
  IF auth.uid() IS NOT NULL THEN
    IF NOT public.is_business_member(p_business_id) OR NOT (
      public.has_business_permission(p_business_id, 'delivery.update')
      OR public.has_business_permission(p_business_id, 'delivery.dispatch')
      OR public.has_business_permission(p_business_id, 'delivery.create')
    ) THEN
      RAISE EXCEPTION 'FORBIDDEN: delivery.update' USING ERRCODE = '42501';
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

  IF delivery_rec.status != 'READY' THEN
    RAISE EXCEPTION 'INVALID_STATUS: Can only pack READY deliveries, current: %', delivery_rec.status
      USING ERRCODE = '23514';
  END IF;

  UPDATE public.deliveries
  SET status = 'PACKED',
      notes = COALESCE(NULLIF(TRIM(p_notes), ''), delivery_rec.notes),
      updated_at = NOW()
  WHERE id = p_delivery_id AND business_id = p_business_id;

  INSERT INTO public.delivery_status_history (
    business_id, delivery_id, old_status, new_status, changed_by, reason
  ) VALUES (
    p_business_id, p_delivery_id, 'READY', 'PACKED', actor_id, p_notes
  );

  INSERT INTO public.audit_logs (
    business_id, user_id, action, entity_type, entity_id, old_data, new_data
  ) VALUES (
    p_business_id,
    actor_id,
    'DELIVERY_STATUS_CHANGED',
    'delivery',
    p_delivery_id,
    jsonb_build_object('old_status', 'READY', 'notes', delivery_rec.notes),
    jsonb_build_object('new_status', 'PACKED', 'notes', p_notes)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.pack_delivery(UUID, UUID, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.pack_delivery(UUID, UUID, TEXT) TO authenticated, service_role;

-- --------------------------------------------------------------------
-- 2. Harden dispatch_delivery(): include driver_phone & dispatched_at
--    atomically (replaces 6-arg signature cleanly with 8-arg defaults)
-- --------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.dispatch_delivery(UUID, UUID, TEXT, TEXT, TEXT, TEXT);

CREATE OR REPLACE FUNCTION public.dispatch_delivery(
  p_business_id UUID,
  p_delivery_id UUID,
  p_vehicle TEXT DEFAULT NULL,
  p_driver TEXT DEFAULT NULL,
  p_tracking_number TEXT DEFAULT NULL,
  p_notes TEXT DEFAULT NULL,
  p_driver_phone TEXT DEFAULT NULL,
  p_dispatched_at TIMESTAMPTZ DEFAULT NULL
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
  v_dispatch_ts TIMESTAMPTZ := COALESCE(p_dispatched_at, NOW());
BEGIN
  -- 1. Authorization
  IF auth.uid() IS NOT NULL THEN
    IF NOT public.is_business_member(p_business_id) OR NOT public.has_business_permission(p_business_id, 'delivery.dispatch') THEN
      RAISE EXCEPTION 'FORBIDDEN: delivery.dispatch' USING ERRCODE = '42501';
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

  -- 2. Lock delivery row
  SELECT * INTO delivery_rec
  FROM public.deliveries
  WHERE id = p_delivery_id AND business_id = p_business_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'DELIVERY_NOT_FOUND' USING ERRCODE = 'P0002';
  END IF;

  IF delivery_rec.status NOT IN ('PACKED', 'READY', 'DRAFT') THEN
    RAISE EXCEPTION 'INVALID_STATUS: Can only dispatch PACKED or READY deliveries, current: %', delivery_rec.status
      USING ERRCODE = '23514';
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
    ORDER BY di.product_id, di.id
    FOR UPDATE OF di
  LOOP
    v_prev_dispatched := 0;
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
    WHERE id = item_rec.delivery_item_id AND business_id = p_business_id;

    -- F. Update order item delivered and dispatched quantities
    IF item_rec.order_item_id IS NOT NULL THEN
      UPDATE public.order_items
      SET delivered_quantity = v_prev_dispatched + v_dispatch_qty,
          dispatched_quantity = v_prev_dispatched + v_dispatch_qty,
          updated_at = NOW()
      WHERE id = item_rec.order_item_id AND business_id = p_business_id;
    END IF;
  END LOOP;

  -- 4. Update delivery status to DISPATCHED (NO customer_ledger debit on dispatch)
  UPDATE public.deliveries
  SET status = 'DISPATCHED',
      dispatched_at = v_dispatch_ts,
      vehicle = COALESCE(p_vehicle, delivery_rec.vehicle),
      driver = COALESCE(p_driver, delivery_rec.driver),
      driver_phone = COALESCE(p_driver_phone, delivery_rec.driver_phone),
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
    jsonb_build_object(
      'new_status', 'DISPATCHED',
      'dispatched_at', v_dispatch_ts,
      'vehicle', COALESCE(p_vehicle, delivery_rec.vehicle),
      'driver', COALESCE(p_driver, delivery_rec.driver),
      'driver_phone', COALESCE(p_driver_phone, delivery_rec.driver_phone)
    )
  );

  -- 7. Update overall order delivery status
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

REVOKE ALL ON FUNCTION public.dispatch_delivery(UUID, UUID, TEXT, TEXT, TEXT, TEXT, TEXT, TIMESTAMPTZ) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.dispatch_delivery(UUID, UUID, TEXT, TEXT, TEXT, TEXT, TEXT, TIMESTAMPTZ) TO authenticated, service_role;

-- --------------------------------------------------------------------
-- 3. Harden post_delivery_to_customer_ledger(): Legacy Partial Orders
--    Can Post Remaining Future Deliveries Without Duplicate or Missing Debits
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
  v_order_level_net_debit NUMERIC(14, 2) := 0;
  v_other_legacy_del_total NUMERIC(14, 2) := 0;
  v_unconsumed_legacy_pool NUMERIC(14, 2) := 0;
  v_debit_to_post NUMERIC(14, 2) := 0;
  v_avail_adv NUMERIC(14, 2) := 0;
  v_adv_to_apply NUMERIC(14, 2) := 0;
  v_pay RECORD;
  v_pay_allocated NUMERIC(14, 2);
  v_pay_avail NUMERIC(14, 2);
  v_this_alloc NUMERIC(14, 2);
  v_needed NUMERIC(14, 2);
  v_alloc_count INT := 0;
BEGIN
  -- 1. Authorization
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

  IF v_del.is_ledger_reversed IS TRUE THEN
    RETURN jsonb_build_object(
      'success', true,
      'already_reversed', true,
      'delivery_id', p_delivery_id,
      'delivery_number', v_del.delivery_number
    );
  END IF;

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

  -- 4. Compute line-level financial amounts & snapshot onto delivery_items + deliveries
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
      AND di.business_id = p_business_id
      AND oi.business_id = p_business_id
  LOOP
    IF v_item.delivered_quantity > 0 THEN
      v_line_taxable := ROUND(v_item.delivered_quantity * v_item.unit_price * (1 - v_item.discount_rate / 100), 2);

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

  UPDATE public.deliveries
  SET subtotal = v_del_subtotal,
      tax_amount = v_del_tax,
      total_amount = v_del_total,
      customer_id = COALESCE(customer_id, v_customer_id)
  WHERE id = p_delivery_id;

  -- 5. Legacy Partial Protection: Determine how much of this delivery is still
  --    unposted after accounting for order-level (delivery_id IS NULL) legacy
  --    postings & adjustments net of previously delivered legacy dispatches.
  v_debit_to_post := v_del_total;

  IF v_order.is_legacy_ledger_posted IS TRUE THEN
    SELECT COALESCE(SUM(
      CASE
        WHEN cl.entry_type = 'INVOICE' THEN cl.debit
        WHEN cl.entry_type = 'DEBIT_NOTE' THEN cl.debit
        WHEN cl.entry_type IN ('ADJUSTMENT', 'CREDIT_NOTE') THEN -cl.credit
        ELSE 0
      END
    ), 0) INTO v_order_level_net_debit
    FROM public.customer_ledger cl
    WHERE cl.business_id = p_business_id
      AND cl.order_id = v_order.id
      AND cl.delivery_id IS NULL;

    SELECT COALESCE(SUM(COALESCE(NULLIF(d2.total_amount, 0), sub.calc_total)), 0)
    INTO v_other_legacy_del_total
    FROM public.deliveries d2
    LEFT JOIN LATERAL (
      SELECT COALESCE(SUM(
        CASE
          WHEN v_order.tax_type = 'INTER_STATE' THEN
            ROUND(di2.delivered_quantity * oi2.unit_price * (1 - COALESCE(oi2.discount_rate, 0) / 100), 2)
            + ROUND(ROUND(di2.delivered_quantity * oi2.unit_price * (1 - COALESCE(oi2.discount_rate, 0) / 100), 2) * (COALESCE(oi2.tax_rate, 0) / 100), 2)
          ELSE
            ROUND(di2.delivered_quantity * oi2.unit_price * (1 - COALESCE(oi2.discount_rate, 0) / 100), 2)
            + 2 * ROUND(ROUND(di2.delivered_quantity * oi2.unit_price * (1 - COALESCE(oi2.discount_rate, 0) / 100), 2) * (COALESCE(oi2.tax_rate, 0) / 200), 2)
        END
      ), 0) AS calc_total
      FROM public.delivery_items di2
      JOIN public.order_items oi2 ON oi2.id = di2.order_item_id
      WHERE di2.delivery_id = d2.id
    ) sub ON TRUE
    WHERE d2.business_id = p_business_id
      AND d2.order_id = v_order.id
      AND d2.id <> p_delivery_id
      AND d2.status = 'DELIVERED'
      AND NOT EXISTS (
        SELECT 1 FROM public.customer_ledger cl2
        WHERE cl2.business_id = p_business_id
          AND cl2.delivery_id = d2.id
          AND cl2.entry_type = 'INVOICE'
      );

    v_unconsumed_legacy_pool := GREATEST(0, ROUND(v_order_level_net_debit - v_other_legacy_del_total, 2));
    v_debit_to_post := GREATEST(0, ROUND(v_del_total - v_unconsumed_legacy_pool, 2));

    -- Absorb fractional per-split GST rounding variance (<= 0.10) when legacy pool covers the delivery
    IF v_unconsumed_legacy_pool > 0 AND v_debit_to_post <= 0.10 THEN
      v_debit_to_post := 0;
    END IF;

    IF v_debit_to_post <= 0 THEN
      UPDATE public.deliveries
      SET is_ledger_posted = TRUE,
          ledger_posted_at = NOW(),
          customer_id = COALESCE(customer_id, v_customer_id)
      WHERE id = p_delivery_id;

      RETURN jsonb_build_object(
        'success', true,
        'legacy_order_bypassed', true,
        'covered_by_legacy_pool', v_del_total,
        'delivery_id', p_delivery_id,
        'delivery_number', v_del.delivery_number,
        'total_amount', v_del_total
      );
    END IF;
  END IF;

  -- 6. Insert Delivery Debit into customer_ledger (dated at actual delivery completion date)
  IF v_debit_to_post > 0 THEN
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
      v_debit_to_post,
      0,
      0, -- Recalculated below
      v_effective_date,
      v_actor_id,
      NOW()
    );

    -- 7. FIFO Customer Advance Auto-Allocation against posted receivable
    --    Strictly exclude future-dated advance payments (> LEAST(delivery_date, today IST))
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

    v_adv_to_apply := LEAST(COALESCE(v_avail_adv, 0), v_debit_to_post);

    IF v_adv_to_apply > 0 THEN
      v_needed := v_adv_to_apply;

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

      UPDATE public.deliveries
      SET advance_adjusted = v_adv_to_apply
      WHERE id = p_delivery_id;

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
    'posted_debit', v_debit_to_post,
    'advance_adjusted', v_adv_to_apply,
    'receivable_due', v_debit_to_post - v_adv_to_apply,
    'allocations_count', v_alloc_count,
    'entry_date', v_effective_date
  );
END;
$$;

REVOKE ALL ON FUNCTION public.post_delivery_to_customer_ledger(UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.post_delivery_to_customer_ledger(UUID, UUID, UUID) TO service_role;

-- --------------------------------------------------------------------
-- 4. Harden reverse_delivery_ledger_posting(): Reverse Actual Delivery
--    INVOICE Debit Even on Legacy Partial Orders with Own Delivery Debit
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
  v_posted_del_debit NUMERIC(14, 2) := 0;
BEGIN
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

  SELECT * INTO v_del
  FROM public.deliveries
  WHERE id = p_delivery_id AND business_id = p_business_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'DELIVERY_NOT_FOUND' USING ERRCODE = 'P0002';
  END IF;

  IF v_del.is_ledger_posted IS NOT TRUE OR v_del.is_ledger_reversed IS TRUE THEN
    RETURN jsonb_build_object(
      'success', true,
      'nothing_to_reverse', true,
      'already_reversed', COALESCE(v_del.is_ledger_reversed, false),
      'is_ledger_posted', v_del.is_ledger_posted,
      'is_ledger_reversed', v_del.is_ledger_reversed
    );
  END IF;

  SELECT * INTO v_order
  FROM public.orders
  WHERE id = v_del.order_id AND business_id = p_business_id
  FOR UPDATE;

  v_customer_id := COALESCE(v_order.customer_id, v_del.customer_id);

  SELECT COALESCE(SUM(debit), 0) INTO v_posted_del_debit
  FROM public.customer_ledger
  WHERE business_id = p_business_id
    AND delivery_id = p_delivery_id
    AND entry_type = 'INVOICE';

  -- Only bypass legacy orders if this specific delivery did NOT post its own INVOICE row
  IF v_order.is_legacy_ledger_posted IS TRUE AND v_posted_del_debit <= 0 THEN
    UPDATE public.deliveries
    SET is_ledger_reversed = TRUE,
        ledger_reversed_at = NOW()
    WHERE id = p_delivery_id;

    RETURN jsonb_build_object('success', true, 'legacy_bypassed', true);
  END IF;

  v_reversal_date := (NOW() AT TIME ZONE 'Asia/Kolkata')::date;

  IF v_posted_del_debit > 0 THEN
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
      v_posted_del_debit,
      0,
      v_reversal_date,
      v_actor_id,
      NOW()
    );
  END IF;

  IF COALESCE(v_del.advance_adjusted, 0) > 0 THEN
    UPDATE public.customer_advance_allocations
    SET status = 'REVERSED',
        notes = COALESCE(notes, '') || ' [REVERSED: ' || COALESCE(NULLIF(TRIM(p_reason), ''), 'Cancelled') || ']',
        updated_at = NOW()
    WHERE business_id = p_business_id AND delivery_id = p_delivery_id AND status = 'ACTIVE';

    UPDATE public.orders
    SET advance_applied = GREATEST(0, advance_applied - v_del.advance_adjusted),
        paid_amount = GREATEST(0, paid_amount - v_del.advance_adjusted),
        due_amount = LEAST(total_amount, GREATEST(0, total_amount - GREATEST(0, paid_amount - v_del.advance_adjusted))),
        updated_at = NOW()
    WHERE id = v_del.order_id AND business_id = p_business_id;
  END IF;

  UPDATE public.deliveries
  SET is_ledger_reversed = TRUE,
      ledger_reversed_at = NOW()
  WHERE id = p_delivery_id AND business_id = p_business_id;

  PERFORM public._recalculate_customer_ledger_core(p_business_id, v_customer_id);

  RETURN jsonb_build_object(
    'success', true,
    'reversed_delivery_id', p_delivery_id,
    'reversed_amount', v_posted_del_debit,
    'restored_advance', v_del.advance_adjusted
  );
END;
$$;

REVOKE ALL ON FUNCTION public.reverse_delivery_ledger_posting(UUID, UUID, TEXT, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reverse_delivery_ledger_posting(UUID, UUID, TEXT, UUID) TO service_role;

-- --------------------------------------------------------------------
-- 5. Harden cancel_delivery() & cancel_partial_delivery(): Strict Guards,
--    Idempotent Stock Return, and Order Quantity/Status Sync
-- --------------------------------------------------------------------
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
  v_has_stock_out BOOLEAN := FALSE;
  v_already_restored BOOLEAN := FALSE;
  v_clean_reason TEXT := COALESCE(NULLIF(TRIM(p_reason), ''), 'Cancelled');
BEGIN
  IF auth.uid() IS NOT NULL THEN
    IF NOT public.is_business_member(p_business_id) OR NOT public.has_business_permission(p_business_id, 'delivery.cancel') THEN
      RAISE EXCEPTION 'FORBIDDEN: delivery.cancel' USING ERRCODE = '42501';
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

  IF delivery_rec.status IN ('DELIVERED', 'CANCELLED') THEN
    RAISE EXCEPTION 'CANNOT_CANCEL: Status is %', delivery_rec.status USING ERRCODE = '23514';
  END IF;

  -- Idempotency check on stock return: only return stock if previously dispatched/in_transit
  -- AND not already restored for this delivery.
  SELECT EXISTS (
    SELECT 1 FROM public.inventory_transactions
    WHERE business_id = p_business_id
      AND reference_id = p_delivery_id
      AND reference_type = 'delivery_dispatch'
      AND transaction_type = 'STOCK_OUT'
  ) INTO v_has_stock_out;

  SELECT EXISTS (
    SELECT 1 FROM public.inventory_transactions
    WHERE business_id = p_business_id
      AND reference_id = p_delivery_id
      AND reference_type = 'delivery_cancellation'
      AND transaction_type = 'STOCK_IN'
  ) INTO v_already_restored;

  IF delivery_rec.status IN ('DISPATCHED', 'IN_TRANSIT') AND v_has_stock_out AND NOT v_already_restored THEN
    FOR item_rec IN
      SELECT di.id AS di_id, di.product_id, di.delivered_quantity
      FROM public.delivery_items di
      WHERE di.delivery_id = p_delivery_id AND di.business_id = p_business_id
        AND di.delivered_quantity > 0
      ORDER BY di.product_id, di.id
    LOOP
      -- Lock inventory row before incrementing
      PERFORM id FROM public.inventory
      WHERE business_id = p_business_id AND item_type = 'finished_good' AND item_id = item_rec.product_id
      FOR UPDATE;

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
        'Finished goods returned from cancelled delivery ' || delivery_rec.delivery_number || ': ' || v_clean_reason,
        actor_id
      );

      UPDATE public.delivery_items
      SET delivered_quantity = 0, updated_at = NOW()
      WHERE id = item_rec.di_id AND business_id = p_business_id;
    END LOOP;
  END IF;

  -- Atomically reverse ledger posting if posted & not yet reversed
  IF delivery_rec.is_ledger_posted IS TRUE AND delivery_rec.is_ledger_reversed IS NOT TRUE THEN
    PERFORM public.reverse_delivery_ledger_posting(p_business_id, p_delivery_id, v_clean_reason, actor_id);
  END IF;

  UPDATE public.deliveries
  SET status = 'CANCELLED',
      notes = COALESCE(delivery_rec.notes, '') || CASE WHEN delivery_rec.notes IS NOT NULL THEN ' | ' ELSE '' END || 'CANCELLED: ' || v_clean_reason,
      updated_at = NOW()
  WHERE id = p_delivery_id AND business_id = p_business_id;

  IF delivery_rec.order_id IS NOT NULL THEN
    PERFORM public.recalculate_order_delivery_status(delivery_rec.order_id);
  END IF;

  INSERT INTO public.delivery_status_history (
    business_id, delivery_id, old_status, new_status, changed_by, reason
  ) VALUES (
    p_business_id, p_delivery_id, delivery_rec.status, 'CANCELLED', actor_id, v_clean_reason
  );

  INSERT INTO public.audit_logs (
    business_id, user_id, action, entity_type, entity_id, old_data, new_data
  ) VALUES (
    p_business_id, actor_id, 'DELIVERY_CANCELLED', 'delivery', p_delivery_id,
    jsonb_build_object('old_status', delivery_rec.status, 'delivery_number', delivery_rec.delivery_number),
    jsonb_build_object('new_status', 'CANCELLED', 'reason', v_clean_reason)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.cancel_delivery(UUID, UUID, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.cancel_delivery(UUID, UUID, TEXT) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.cancel_partial_delivery(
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
  v_actor_id UUID := NULL;
  v_order_status TEXT;
  v_reverse_res JSONB;
  v_has_stock_out BOOLEAN := FALSE;
  v_already_restored BOOLEAN := FALSE;
  item_rec RECORD;
BEGIN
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

  IF p_reason IS NULL OR LENGTH(TRIM(p_reason)) < 3 THEN
    RAISE EXCEPTION 'REASON_REQUIRED: A valid cancellation reason of at least 3 characters is required' USING ERRCODE = '23514';
  END IF;

  SELECT * INTO v_del
  FROM public.deliveries
  WHERE id = p_delivery_id AND business_id = p_business_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'DELIVERY_NOT_FOUND' USING ERRCODE = 'P0002';
  END IF;

  IF v_del.status = 'CANCELLED' THEN
    RETURN jsonb_build_object(
      'success', TRUE,
      'already_cancelled', TRUE,
      'delivery_id', p_delivery_id,
      'order_id', v_del.order_id,
      'message', 'Delivery is already cancelled'
    );
  END IF;

  IF v_del.status = 'DELIVERED' THEN
    RAISE EXCEPTION 'CANNOT_CANCEL: Delivered deliveries cannot be cancelled without an authorized return/reversal workflow'
      USING ERRCODE = '23514';
  END IF;

  -- Restore stock ONLY if this delivery actually deducted stock via delivery_dispatch
  SELECT EXISTS (
    SELECT 1 FROM public.inventory_transactions
    WHERE business_id = p_business_id
      AND reference_id = p_delivery_id
      AND reference_type = 'delivery_dispatch'
      AND transaction_type = 'STOCK_OUT'
  ) INTO v_has_stock_out;

  SELECT EXISTS (
    SELECT 1 FROM public.inventory_transactions
    WHERE business_id = p_business_id
      AND reference_id = p_delivery_id
      AND reference_type = 'delivery_cancellation'
      AND transaction_type = 'STOCK_IN'
  ) INTO v_already_restored;

  IF v_del.status IN ('DISPATCHED', 'IN_TRANSIT') AND v_has_stock_out AND NOT v_already_restored THEN
    FOR item_rec IN
      SELECT di.id AS di_id, di.product_id, di.delivered_quantity
      FROM public.delivery_items di
      WHERE di.delivery_id = p_delivery_id AND di.business_id = p_business_id
        AND di.delivered_quantity > 0
      ORDER BY di.product_id, di.id
    LOOP
      PERFORM id FROM public.inventory
      WHERE business_id = p_business_id AND item_type = 'finished_good' AND item_id = item_rec.product_id
      FOR UPDATE;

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
        'Finished goods returned from cancelled delivery ' || v_del.delivery_number || ': ' || TRIM(p_reason),
        v_actor_id
      );

      UPDATE public.delivery_items
      SET delivered_quantity = 0, updated_at = NOW()
      WHERE id = item_rec.di_id AND business_id = p_business_id;
    END LOOP;
  END IF;

  IF v_del.is_ledger_posted IS TRUE AND v_del.is_ledger_reversed IS NOT TRUE THEN
    v_reverse_res := public.reverse_delivery_ledger_posting(p_business_id, p_delivery_id, p_reason, v_actor_id);
  END IF;

  UPDATE public.deliveries
  SET status = 'CANCELLED',
      notes = CASE
        WHEN notes IS NULL OR notes = '' THEN 'CANCELLED: ' || TRIM(p_reason)
        ELSE notes || ' | CANCELLED: ' || TRIM(p_reason)
      END,
      updated_at = NOW()
  WHERE id = p_delivery_id AND business_id = p_business_id;

  v_order_status := public.recalculate_order_delivery_status(v_del.order_id);

  INSERT INTO public.delivery_status_history (
    business_id, delivery_id, old_status, new_status, changed_by, reason, created_at
  ) VALUES (
    p_business_id, p_delivery_id, v_del.status, 'CANCELLED', v_actor_id, TRIM(p_reason), NOW()
  );

  INSERT INTO public.audit_logs (
    business_id, user_id, action, entity_type, entity_id, new_data
  ) VALUES (
    p_business_id,
    v_actor_id,
    'DELIVERY_CANCELLED',
    'delivery',
    p_delivery_id,
    jsonb_build_object(
      'delivery_number', v_del.delivery_number,
      'order_id', v_del.order_id,
      'previous_status', v_del.status,
      'reason', TRIM(p_reason),
      'order_delivery_status', v_order_status,
      'ledger_reversal', v_reverse_res
    )
  );

  RETURN jsonb_build_object(
    'success', TRUE,
    'already_cancelled', FALSE,
    'delivery_id', p_delivery_id,
    'delivery_number', v_del.delivery_number,
    'order_id', v_del.order_id,
    'order_delivery_status', v_order_status,
    'message', 'Delivery cancelled and order quantities restored.'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.cancel_partial_delivery(UUID, UUID, TEXT, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.cancel_partial_delivery(UUID, UUID, TEXT, UUID) TO authenticated, service_role;

-- --------------------------------------------------------------------
-- 6. New Atomic RPC: public.create_manual_delivery(...)
--    Single ACID transaction for manual DELIVERED entry:
--    Locks order/items/inventory -> checks production & physical stock ->
--    deducts stock & releases reservations -> inserts delivery & items ->
--    updates order_items & order status -> posts customer ledger & advance.
-- --------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.create_manual_delivery(
  p_business_id UUID,
  p_customer_id UUID,
  p_order_id UUID,
  p_delivery_date DATE,
  p_vehicle TEXT,
  p_invoice_number TEXT,
  p_driver_name TEXT DEFAULT NULL,
  p_driver_phone TEXT DEFAULT NULL,
  p_notes TEXT DEFAULT NULL,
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
  v_active_del RECORD;
  v_actor_id UUID := NULL;
  v_item RECORD;
  v_inv RECORD;
  v_prod_name TEXT;
  v_prod_sku TEXT;
  v_completed_po_qty NUMERIC := 0;
  v_all_pos_done BOOLEAN := FALSE;
  v_po_count INT := 0;
  v_has_enough BOOLEAN := FALSE;
  v_active_reservation NUMERIC := 0;
  v_reserved_portion NUMERIC := 0;
  v_new_current NUMERIC := 0;
  v_new_reserved NUMERIC := 0;
  v_new_available NUMERIC := 0;
  v_incomplete_reasons TEXT[] := ARRAY[]::TEXT[];
  v_item_count INT := 0;
  v_del_number TEXT;
  v_delivery_id UUID;
  v_del_ts TIMESTAMPTZ;
  v_ledger_res JSONB;
BEGIN
  -- 1. Authorization (requires delivery.create; if acting in authenticated session derive actor strictly from auth.uid())
  IF auth.uid() IS NOT NULL THEN
    IF NOT public.is_business_member(p_business_id) OR NOT public.has_business_permission(p_business_id, 'delivery.create') THEN
      RAISE EXCEPTION 'FORBIDDEN: delivery.create permission required to create delivery records.' USING ERRCODE = '42501';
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

  -- Verify customer belongs to business
  PERFORM 1 FROM public.customers WHERE id = p_customer_id AND business_id = p_business_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Customer not found or does not belong to your business.' USING ERRCODE = 'P0002';
  END IF;

  -- 2. Lock parent order (serializes concurrent manual delivery attempts on same order)
  SELECT * INTO v_order
  FROM public.orders
  WHERE id = p_order_id AND business_id = p_business_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Order not found or does not belong to your business.' USING ERRCODE = 'P0002';
  END IF;

  IF v_order.customer_id <> p_customer_id THEN
    RAISE EXCEPTION 'Selected order does not belong to the selected customer.' USING ERRCODE = '23514';
  END IF;

  IF v_order.status = 'CANCELLED' THEN
    RAISE EXCEPTION 'Cannot deliver order %: the order is CANCELLED.', v_order.order_number USING ERRCODE = '23514';
  END IF;

  IF v_order.delivery_status = 'DELIVERED' THEN
    RAISE EXCEPTION 'Cannot deliver order %: the order has already been marked as DELIVERED.', v_order.order_number USING ERRCODE = '23514';
  END IF;

  SELECT id, delivery_number, status INTO v_active_del
  FROM public.deliveries
  WHERE order_id = p_order_id
    AND business_id = p_business_id
    AND status <> 'CANCELLED'
  LIMIT 1;

  IF FOUND THEN
    RAISE EXCEPTION 'An active delivery (%, status: %) already exists for this order.', v_active_del.delivery_number, v_active_del.status
      USING ERRCODE = '23505';
  END IF;

  -- 3. Generate unique delivery number & timestamp (noon UTC on business date, matching existing behavior)
  v_del_number := public.generate_next_delivery_number(p_business_id, EXTRACT(YEAR FROM p_delivery_date)::INT);
  v_del_ts := (p_delivery_date::TEXT || 'T12:00:00Z')::TIMESTAMPTZ;

  -- 4. Insert delivery header in DELIVERED status (rolled back automatically if any validation below raises)
  INSERT INTO public.deliveries (
    business_id,
    order_id,
    customer_id,
    delivery_number,
    invoice_number,
    delivery_date,
    status,
    expected_delivery_date,
    vehicle,
    driver,
    driver_phone,
    dispatched_at,
    delivered_at,
    notes,
    created_by,
    created_at,
    updated_at
  ) VALUES (
    p_business_id,
    p_order_id,
    p_customer_id,
    v_del_number,
    p_invoice_number,
    p_delivery_date,
    'DELIVERED',
    COALESCE(v_order.expected_delivery_date, p_delivery_date),
    p_vehicle,
    NULLIF(TRIM(p_driver_name), ''),
    NULLIF(TRIM(p_driver_phone), ''),
    v_del_ts,
    v_del_ts,
    NULLIF(TRIM(p_notes), ''),
    v_actor_id,
    NOW(),
    NOW()
  ) RETURNING id INTO v_delivery_id;

  -- 5. Lock order items & inventory deterministically, validate readiness/stock, deduct inventory, create delivery items
  FOR v_item IN
    SELECT oi.*, p.name AS p_name, p.sku AS p_sku
    FROM public.order_items oi
    LEFT JOIN public.products p ON p.id = oi.product_id
    WHERE oi.order_id = p_order_id AND oi.business_id = p_business_id
    ORDER BY oi.product_id, oi.id
    FOR UPDATE OF oi
  LOOP
    v_item_count := v_item_count + 1;
    v_prod_name := COALESCE(v_item.p_name, v_item.product_id::TEXT);
    v_prod_sku := COALESCE(v_item.p_sku, '');

    SELECT
      COALESCE(SUM(po.completed_quantity), 0),
      COALESCE(BOOL_AND(po.status IN ('COMPLETED', 'READY_FOR_DISPATCH')), FALSE),
      COUNT(*)
    INTO v_completed_po_qty, v_all_pos_done, v_po_count
    FROM public.production_orders po
    WHERE po.business_id = p_business_id
      AND po.order_id = p_order_id
      AND (po.order_item_id = v_item.id OR (po.order_item_id IS NULL AND po.product_id = v_item.product_id));

    SELECT * INTO v_inv
    FROM public.inventory
    WHERE business_id = p_business_id
      AND item_type = 'finished_good'
      AND item_id = v_item.product_id
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Inventory record not found for finished good "%".', v_prod_name USING ERRCODE = 'P0002';
    END IF;

    v_has_enough := (v_po_count > 0 AND v_all_pos_done AND v_completed_po_qty >= v_item.quantity)
                    OR (COALESCE(v_inv.current_stock, 0) >= v_item.quantity);

    IF NOT v_has_enough THEN
      v_incomplete_reasons := array_append(
        v_incomplete_reasons,
        format('%s %s: completed %s/%s in production, physical stock %s/%s',
          v_prod_name,
          CASE WHEN v_prod_sku <> '' THEN '(' || v_prod_sku || ')' ELSE '' END,
          v_completed_po_qty, v_item.quantity, COALESCE(v_inv.current_stock, 0), v_item.quantity)
      );
    ELSIF COALESCE(v_inv.current_stock, 0) < v_item.quantity THEN
      v_incomplete_reasons := array_append(
        v_incomplete_reasons,
        format('Insufficient warehouse stock for "%s": current physical stock is %s, required %s.',
          v_prod_name, COALESCE(v_inv.current_stock, 0), v_item.quantity)
      );
    END IF;

    IF COALESCE(array_length(v_incomplete_reasons, 1), 0) > 0 THEN
      CONTINUE;
    END IF;

    -- Active reservation calculation inside lock
    SELECT GREATEST(0, COALESCE(SUM(
      CASE
        WHEN reference_type = 'ORDER_RESERVATION' THEN quantity
        WHEN reference_type IN ('ORDER_DISPATCH_RELEASE', 'ORDER_CANCELLATION_RELEASE') THEN -quantity
        ELSE 0
      END
    ), 0))
    INTO v_active_reservation
    FROM public.inventory_transactions
    WHERE business_id = p_business_id
      AND reference_id = p_order_id
      AND item_id = v_item.product_id
      AND item_type = 'finished_good';

    v_reserved_portion := LEAST(v_item.quantity, v_active_reservation);
    v_new_current := GREATEST(0, COALESCE(v_inv.current_stock, 0) - v_item.quantity);
    v_new_reserved := GREATEST(0, COALESCE(v_inv.reserved_stock, 0) - v_reserved_portion);
    v_new_available := GREATEST(0, v_new_current - v_new_reserved);

    UPDATE public.inventory
    SET current_stock = v_new_current,
        reserved_stock = v_new_reserved,
        available_stock = v_new_available,
        updated_at = NOW()
    WHERE id = v_inv.id;

    INSERT INTO public.inventory_transactions (
      business_id, item_type, item_id, transaction_type, quantity,
      reference_type, reference_id, notes, created_by
    ) VALUES (
      p_business_id, 'finished_good', v_item.product_id, 'STOCK_OUT', v_item.quantity,
      'delivery_dispatch', v_delivery_id,
      format('Delivered via %s for Order %s', v_del_number, v_order.order_number),
      v_actor_id
    );

    IF v_reserved_portion > 0 THEN
      INSERT INTO public.inventory_transactions (
        business_id, item_type, item_id, transaction_type, quantity,
        reference_type, reference_id, notes, created_by
      ) VALUES (
        p_business_id, 'finished_good', v_item.product_id, 'ADJUSTMENT', v_reserved_portion,
        'ORDER_DISPATCH_RELEASE', p_order_id,
        format('Released reservation of %s units upon delivery %s', v_reserved_portion, v_del_number),
        v_actor_id
      );
    END IF;

    INSERT INTO public.delivery_items (
      business_id, delivery_id, order_item_id, product_id,
      ordered_quantity, delivered_quantity, created_at, updated_at
    ) VALUES (
      p_business_id, v_delivery_id, v_item.id, v_item.product_id,
      v_item.quantity, v_item.quantity, NOW(), NOW()
    );

    UPDATE public.order_items
    SET dispatched_quantity = v_item.quantity,
        delivered_quantity = v_item.quantity,
        updated_at = NOW()
    WHERE id = v_item.id;
  END LOOP;

  IF v_item_count = 0 THEN
    RAISE EXCEPTION 'Cannot create delivery: the order has no items.' USING ERRCODE = '23514';
  END IF;

  IF array_length(v_incomplete_reasons, 1) > 0 THEN
    RAISE EXCEPTION 'Cannot mark order as fully Delivered: all required items must be ready or production-complete. Incomplete items: %',
      array_to_string(v_incomplete_reasons, '; ') USING ERRCODE = '23514';
  END IF;

  -- 6. Mark order DELIVERED & post customer ledger inside same transaction
  UPDATE public.orders
  SET delivery_status = 'DELIVERED',
      updated_at = NOW()
  WHERE id = p_order_id AND business_id = p_business_id;

  v_ledger_res := public.post_delivery_to_customer_ledger(p_business_id, v_delivery_id, v_actor_id);

  -- 7. Status history & Audit log
  INSERT INTO public.delivery_status_history (
    business_id, delivery_id, old_status, new_status, changed_by, reason
  ) VALUES (
    p_business_id, v_delivery_id, NULL, 'DELIVERED', v_actor_id,
    COALESCE(NULLIF(TRIM(p_notes), ''), 'Manual delivery entry recorded')
  );

  INSERT INTO public.audit_logs (
    business_id, user_id, action, entity_type, entity_id, new_data
  ) VALUES (
    p_business_id,
    v_actor_id,
    'MANUAL_DELIVERY_CREATED',
    'delivery',
    v_delivery_id,
    jsonb_build_object(
      'delivery_number', v_del_number,
      'invoice_number', p_invoice_number,
      'order_number', v_order.order_number,
      'order_id', p_order_id,
      'customer_id', p_customer_id,
      'delivery_date', p_delivery_date,
      'vehicle', p_vehicle,
      'driver', NULLIF(TRIM(p_driver_name), ''),
      'driver_phone', NULLIF(TRIM(p_driver_phone), ''),
      'status', 'DELIVERED',
      'ledger_post', v_ledger_res
    )
  );

  RETURN jsonb_build_object(
    'success', TRUE,
    'delivery_id', v_delivery_id,
    'delivery_number', v_del_number,
    'order_number', v_order.order_number,
    'ledger_post', v_ledger_res
  );
END;
$$;

REVOKE ALL ON FUNCTION public.create_manual_delivery(UUID, UUID, UUID, DATE, TEXT, TEXT, TEXT, TEXT, TEXT, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_manual_delivery(UUID, UUID, UUID, DATE, TEXT, TEXT, TEXT, TEXT, TEXT, UUID) TO authenticated, service_role;

-- --------------------------------------------------------------------
-- 7. Harden Internal Delivery Helpers (Revoke PUBLIC/anon/authenticated)
-- --------------------------------------------------------------------
REVOKE ALL ON FUNCTION public.generate_next_delivery_number(UUID, INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.generate_next_delivery_number(UUID, INTEGER) TO service_role;

REVOKE ALL ON FUNCTION public.recalculate_order_delivery_status(UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.recalculate_order_delivery_status(UUID) TO service_role;

COMMIT;
