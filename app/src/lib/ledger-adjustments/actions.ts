"use server";

import Decimal from "decimal.js";
import { revalidatePath } from "next/cache";
import { getAuthContext, type AuthContext } from "@/lib/auth/context";
import { createServerSupabaseClient } from "@/lib/supabase/server";
import { getTodayIST } from "@/lib/financials/service";
import { generateAdjustmentVoucherPDF } from "@/lib/ledger-adjustments/voucher-pdf";
import type {
  ActionResult,
  CustomerLedgerAdjustmentRecord,
  LedgerAdjustmentCustomerOption,
  LedgerAdjustmentStatus,
  LedgerAdjustmentType,
  PostLedgerAdjustmentInput,
  PostLedgerAdjustmentResult,
  ReverseLedgerAdjustmentInput,
  ReverseLedgerAdjustmentResult,
} from "@/types/ledger-adjustments";

const ISO_DATE_RE = /^\d{4}-\d{2}-\d{2}$/;
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function isStrictSuperAdmin(context: AuthContext | null): context is AuthContext {
  return Boolean(context && context.roleKey === "super_admin");
}

function mapRpcError(rawMessage: string | undefined, rawCode?: string): { code: string; message: string } {
  const msg = rawMessage || "Operation failed.";
  const prefixMatch = msg.match(/^([A-Z_]+):\s*(.*)$/);
  const code = prefixMatch ? prefixMatch[1] : rawCode || "RPC_ERROR";
  const detail = prefixMatch ? prefixMatch[2] : msg;

  switch (code) {
    case "FORBIDDEN":
    case "AUTH_REQUIRED":
    case "42501":
      return { code: "FORBIDDEN", message: "Access denied. Only Super Admin can perform customer ledger adjustments." };
    case "INVALID_AMOUNT":
      return { code: code, message: "Adjustment amount must be greater than ₹0.00." };
    case "INVALID_AMOUNT_PRECISION":
      return { code: code, message: "Adjustment amount cannot have more than 2 decimal places." };
    case "INVALID_ADJUSTMENT_TYPE":
      return { code: code, message: "Select either Credit Adjustment / Discount or Debit Adjustment." };
    case "INVALID_DATE":
      return { code: code, message: "Please provide a valid adjustment date." };
    case "FUTURE_DATE_NOT_ALLOWED":
      return { code: code, message: "Adjustment date cannot be in the future (IST)." };
    case "ADJUSTMENT_DATE_BEFORE_OPENING_BALANCE":
      return { code: code, message: detail || "Adjustment date cannot precede the customer's opening balance date." };
    case "INVALID_NARRATION":
      return { code: code, message: "Please enter a clear reason / narration (at least 3 characters)." };
    case "INVALID_REVERSAL_REASON":
      return { code: code, message: "Please enter a reversal reason (at least 3 characters)." };
    case "INVALID_REVERSAL_DATE":
      return { code: code, message: detail || "Reversal date cannot be earlier than the original adjustment date." };
    case "CUSTOMER_NOT_FOUND":
      return { code: code, message: "Selected customer was not found in this business." };
    case "ADJUSTMENT_NOT_FOUND":
      return { code: code, message: "Adjustment voucher was not found in this business." };
    case "ALREADY_REVERSED":
      return { code: code, message: detail || "This adjustment voucher has already been reversed." };
    case "CANNOT_REVERSE_REVERSAL":
      return { code: code, message: "A reversal voucher cannot itself be reversed." };
    case "IMMUTABLE_VOUCHER":
      return { code: code, message: "Posted adjustment vouchers are immutable and cannot be edited or deleted." };
    case "IDEMPOTENCY_KEY_CONFLICT":
      return {
        code: "IDEMPOTENCY_KEY_CONFLICT",
        message: "This request key has already been used for a different ledger adjustment. Please refresh and try again.",
      };
    case "INVALID_IDEMPOTENCY_KEY":
      return {
        code: "INVALID_IDEMPOTENCY_KEY",
        message: "Invalid request idempotency key (maximum 128 characters).",
      };
    case "23505":
      return {
        code: "IDEMPOTENCY_KEY_CONFLICT",
        message: "A conflicting adjustment request already exists. Please refresh and try again.",
      };
    default:
      return { code, message: detail || "Unable to complete the ledger adjustment. Please try again." };
  }
}

function validateAmount(input: string | number): { ok: true; value: string } | { ok: false; message: string } {
  const raw = String(input ?? "").trim().replace(/[₹,\s]/g, "");
  if (!raw || !/^\d+(\.\d+)?$/.test(raw)) {
    return { ok: false, message: "Enter a valid positive INR amount." };
  }
  try {
    const dec = new Decimal(raw);
    if (!dec.isFinite() || dec.lte(0)) {
      return { ok: false, message: "Adjustment amount must be greater than ₹0.00." };
    }
    if (dec.decimalPlaces() > 2) {
      return { ok: false, message: "Adjustment amount cannot have more than 2 decimal places." };
    }
    if (dec.gt("999999999999.99")) {
      return { ok: false, message: "Adjustment amount exceeds the maximum supported value." };
    }
    return { ok: true, value: dec.toFixed(2) };
  } catch {
    return { ok: false, message: "Enter a valid positive INR amount." };
  }
}

function revalidateAdjustmentPaths(customerId?: string) {
  revalidatePath("/ledger-adjustments");
  revalidatePath("/payments");
  revalidatePath("/dashboard");
  revalidatePath("/sales");
  revalidatePath("/reports/customer-due");
  if (customerId) {
    revalidatePath(`/customers/${customerId}`);
  }
}

export async function postCustomerLedgerAdjustmentAction(
  input: PostLedgerAdjustmentInput
): Promise<ActionResult<PostLedgerAdjustmentResult>> {
  try {
    const context = await getAuthContext();
    if (!isStrictSuperAdmin(context)) {
      return {
        ok: false,
        code: "FORBIDDEN",
        message: "Access denied. Only Super Admin can post customer ledger adjustments.",
      };
    }

    if (!input?.customer_id || !UUID_RE.test(input.customer_id)) {
      return { ok: false, code: "INVALID_CUSTOMER", message: "Please select a valid customer." };
    }

    const adjType = String(input.adjustment_type || "").toUpperCase();
    if (adjType !== "CREDIT" && adjType !== "DEBIT") {
      return {
        ok: false,
        code: "INVALID_ADJUSTMENT_TYPE",
        message: "Select either Credit Adjustment / Discount or Debit Adjustment.",
      };
    }

    const amtResult = validateAmount(input.amount);
    if (!amtResult.ok) {
      return { ok: false, code: "INVALID_AMOUNT", message: amtResult.message };
    }

    const adjDate = String(input.adjustment_date || "").trim();
    if (!ISO_DATE_RE.test(adjDate)) {
      return { ok: false, code: "INVALID_DATE", message: "Please select a valid adjustment date." };
    }
    const todayIST = getTodayIST();
    if (adjDate > todayIST) {
      return { ok: false, code: "FUTURE_DATE_NOT_ALLOWED", message: "Adjustment date cannot be in the future (IST)." };
    }

    const narration = String(input.narration || "").trim();
    if (narration.length < 3 || narration.length > 1000) {
      return {
        ok: false,
        code: "INVALID_NARRATION",
        message: "Reason / Narration is required (3 to 1000 characters).",
      };
    }

    const referenceNumber = input.reference_number ? String(input.reference_number).trim() : null;
    if (referenceNumber && referenceNumber.length > 128) {
      return {
        ok: false,
        code: "INVALID_REFERENCE",
        message: "Reference number cannot exceed 128 characters.",
      };
    }

    const idempotencyKey = input.idempotency_key ? String(input.idempotency_key).trim() : null;
    if (idempotencyKey && idempotencyKey.length > 128) {
      return {
        ok: false,
        code: "INVALID_IDEMPOTENCY_KEY",
        message: "Invalid request idempotency key (maximum 128 characters).",
      };
    }

    const supabase = await createServerSupabaseClient();
    if (!supabase) {
      console.error("postCustomerLedgerAdjustmentAction: Supabase server client unavailable.");
      return {
        ok: false,
        code: "SERVICE_UNAVAILABLE",
        message: "Server database client is unavailable. Please try again later.",
      };
    }

    const { data, error } = await supabase.rpc("post_customer_ledger_adjustment", {
      p_business_id: context.user.business_id,
      p_customer_id: input.customer_id,
      p_adjustment_type: adjType,
      p_amount: amtResult.value,
      p_adjustment_date: adjDate,
      p_narration: narration,
      p_reference_number: referenceNumber || null,
      p_idempotency_key: idempotencyKey,
    });

    if (error) {
      console.error("post_customer_ledger_adjustment RPC error:", {
        code: error.code,
        message: error.message,
        businessId: context.user.business_id,
        customerId: input.customer_id,
      });
      const mapped = mapRpcError(error.message, error.code);
      return { ok: false, code: mapped.code, message: mapped.message };
    }

    revalidateAdjustmentPaths(input.customer_id);

    const row = data as any;
    return {
      ok: true,
      data: {
        success: Boolean(row?.success),
        already_posted: Boolean(row?.already_posted),
        adjustment_id: String(row?.adjustment_id),
        voucher_number: String(row?.voucher_number),
        financial_year: String(row?.financial_year),
        customer_id: String(row?.customer_id),
        customer_name: row?.customer_name ? String(row.customer_name) : undefined,
        adjustment_type: row?.adjustment_type as LedgerAdjustmentType,
        amount: Number(row?.amount || 0),
        adjustment_date: String(row?.adjustment_date),
        narration: row?.narration ? String(row.narration) : undefined,
        reference_number: row?.reference_number ?? null,
        status: row?.status as LedgerAdjustmentStatus,
        ledger_entry_id: String(row?.ledger_entry_id),
        balance_before: row?.balance_before != null ? Number(row.balance_before) : undefined,
        balance_after: Number(row?.balance_after || 0),
      },
    };
  } catch (err: any) {
    console.error("postCustomerLedgerAdjustmentAction unexpected error:", err);
    return {
      ok: false,
      code: "UNEXPECTED_ERROR",
      message: "An unexpected error occurred while posting the adjustment.",
    };
  }
}

export async function reverseCustomerLedgerAdjustmentAction(
  input: ReverseLedgerAdjustmentInput
): Promise<ActionResult<ReverseLedgerAdjustmentResult>> {
  try {
    const context = await getAuthContext();
    if (!isStrictSuperAdmin(context)) {
      return {
        ok: false,
        code: "FORBIDDEN",
        message: "Access denied. Only Super Admin can reverse customer ledger adjustments.",
      };
    }

    if (!input?.adjustment_id || !UUID_RE.test(input.adjustment_id)) {
      return { ok: false, code: "INVALID_ADJUSTMENT", message: "Invalid adjustment voucher ID." };
    }

    const reason = String(input.reversal_reason || "").trim();
    if (reason.length < 3 || reason.length > 1000) {
      return {
        ok: false,
        code: "INVALID_REVERSAL_REASON",
        message: "Reversal reason is required (3 to 1000 characters).",
      };
    }

    const reversalDate = input.reversal_date ? String(input.reversal_date).trim() : getTodayIST();
    if (!ISO_DATE_RE.test(reversalDate)) {
      return { ok: false, code: "INVALID_DATE", message: "Please provide a valid reversal date." };
    }

    const idempotencyKey = input.idempotency_key ? String(input.idempotency_key).trim() : null;
    if (idempotencyKey && idempotencyKey.length > 128) {
      return {
        ok: false,
        code: "INVALID_IDEMPOTENCY_KEY",
        message: "Invalid request idempotency key (maximum 128 characters).",
      };
    }

    const supabase = await createServerSupabaseClient();
    if (!supabase) {
      console.error("reverseCustomerLedgerAdjustmentAction: Supabase server client unavailable.");
      return {
        ok: false,
        code: "SERVICE_UNAVAILABLE",
        message: "Server database client is unavailable. Please try again later.",
      };
    }

    const { data, error } = await supabase.rpc("reverse_customer_ledger_adjustment", {
      p_business_id: context.user.business_id,
      p_adjustment_id: input.adjustment_id,
      p_reversal_reason: reason,
      p_reversal_date: reversalDate,
      p_idempotency_key: idempotencyKey,
    });

    if (error) {
      console.error("reverse_customer_ledger_adjustment RPC error:", {
        code: error.code,
        message: error.message,
        businessId: context.user.business_id,
        adjustmentId: input.adjustment_id,
      });
      const mapped = mapRpcError(error.message, error.code);
      return { ok: false, code: mapped.code, message: mapped.message };
    }

    const row = data as any;

    // Revalidate the customer ledger page as well
    const { data: adjRow } = await supabase
      .from("customer_ledger_adjustments")
      .select("customer_id")
      .eq("id", input.adjustment_id)
      .eq("business_id", context.user.business_id)
      .maybeSingle();

    revalidateAdjustmentPaths(adjRow?.customer_id);

    return {
      ok: true,
      data: {
        success: Boolean(row?.success),
        already_reversed: Boolean(row?.already_reversed),
        original_adjustment_id: String(row?.original_adjustment_id),
        original_voucher_number: String(row?.original_voucher_number),
        reversal_adjustment_id: String(row?.reversal_adjustment_id),
        reversal_voucher_number: String(row?.reversal_voucher_number),
        reversal_type: row?.reversal_type as LedgerAdjustmentType | undefined,
        amount: Number(row?.amount || 0),
        reversal_date: row?.reversal_date ? String(row.reversal_date) : undefined,
        reversal_ledger_entry_id: row?.reversal_ledger_entry_id ? String(row.reversal_ledger_entry_id) : undefined,
        balance_before: row?.balance_before != null ? Number(row.balance_before) : undefined,
        balance_after: Number(row?.balance_after || 0),
      },
    };
  } catch (err: any) {
    console.error("reverseCustomerLedgerAdjustmentAction unexpected error:", err);
    return {
      ok: false,
      code: "UNEXPECTED_ERROR",
      message: "An unexpected error occurred while reversing the adjustment.",
    };
  }
}

export async function listCustomerLedgerAdjustmentsAction(filters?: {
  customerId?: string;
  startDate?: string;
  endDate?: string;
  adjustmentType?: LedgerAdjustmentType;
  status?: LedgerAdjustmentStatus;
  limit?: number;
  offset?: number;
}): Promise<ActionResult<{ rows: CustomerLedgerAdjustmentRecord[]; totalCount: number }>> {
  try {
    const context = await getAuthContext();
    if (!isStrictSuperAdmin(context)) {
      return {
        ok: false,
        code: "FORBIDDEN",
        message: "Access denied. Only Super Admin can view customer ledger adjustments.",
      };
    }

    const supabase = await createServerSupabaseClient();
    if (!supabase) {
      return {
        ok: false,
        code: "SERVICE_UNAVAILABLE",
        message: "Server database client is unavailable.",
      };
    }

    const { data, error } = await supabase.rpc("list_customer_ledger_adjustments", {
      p_business_id: context.user.business_id,
      p_customer_id: filters?.customerId || null,
      p_start_date: filters?.startDate || null,
      p_end_date: filters?.endDate || null,
      p_adjustment_type: filters?.adjustmentType || null,
      p_status: filters?.status || null,
      p_limit: filters?.limit ?? 200,
      p_offset: filters?.offset ?? 0,
    });

    if (error) {
      console.error("list_customer_ledger_adjustments RPC error:", error);
      const mapped = mapRpcError(error.message, error.code);
      return { ok: false, code: mapped.code, message: mapped.message };
    }

    const rows: CustomerLedgerAdjustmentRecord[] = (data || []).map((r: any) => ({
      id: r.id,
      business_id: r.business_id,
      customer_id: r.customer_id,
      customer_name: r.customer_name,
      customer_company: r.customer_company ?? null,
      voucher_number: r.voucher_number,
      financial_year: r.financial_year,
      adjustment_type: r.adjustment_type as LedgerAdjustmentType,
      currency: r.currency || "INR",
      amount: Number(r.amount || 0),
      adjustment_date: String(r.adjustment_date).split("T")[0],
      narration: r.narration,
      reference_number: r.reference_number ?? null,
      status: r.status as LedgerAdjustmentStatus,
      is_reversal: Boolean(r.is_reversal),
      reverses_adjustment_id: r.reverses_adjustment_id ?? null,
      reverses_voucher_number: r.reverses_voucher_number ?? null,
      reversed_by_adjustment_id: r.reversed_by_adjustment_id ?? null,
      reversed_by_voucher_number: r.reversed_by_voucher_number ?? null,
      reversal_reason: r.reversal_reason ?? null,
      ledger_entry_id: r.ledger_entry_id,
      created_by: r.created_by,
      created_by_name: r.created_by_name || "Super Admin",
      created_at: r.created_at,
      posted_by: r.posted_by,
      posted_by_name: r.posted_by_name || "Super Admin",
      posted_at: r.posted_at,
      total_count: r.total_count != null ? Number(r.total_count) : undefined,
    }));

    const totalCount = rows.length > 0 && rows[0].total_count != null ? rows[0].total_count : rows.length;
    return { ok: true, data: { rows, totalCount } };
  } catch (err: any) {
    console.error("listCustomerLedgerAdjustmentsAction unexpected error:", err);
    return {
      ok: false,
      code: "UNEXPECTED_ERROR",
      message: "Failed to load ledger adjustments.",
    };
  }
}

export async function getAdjustmentCustomerOptionsAction(): Promise<
  ActionResult<LedgerAdjustmentCustomerOption[]>
> {
  try {
    const context = await getAuthContext();
    if (!isStrictSuperAdmin(context)) {
      return {
        ok: false,
        code: "FORBIDDEN",
        message: "Access denied. Only Super Admin can perform customer ledger adjustments.",
      };
    }

    const supabase = await createServerSupabaseClient();
    if (!supabase) {
      return { ok: false, code: "SERVICE_UNAVAILABLE", message: "Server database client is unavailable." };
    }

    const todayIST = getTodayIST();
    const { data, error } = await supabase.rpc("get_customer_outstanding_report", {
      p_business_id: context.user.business_id,
      p_start_date: null,
      p_end_date: todayIST,
      p_customer_id: null,
      p_min_due: null,
      p_limit: 5000,
      p_offset: 0,
    });

    if (error) {
      console.error("getAdjustmentCustomerOptionsAction RPC error:", error);
      return { ok: false, code: "RPC_ERROR", message: "Unable to load customer list." };
    }

    const options: LedgerAdjustmentCustomerOption[] = (data || []).map((r: any) => ({
      id: r.customer_id,
      name: r.customer_name,
      company_name: r.customer_company ?? null,
      current_balance: Number(r.closing_balance || 0),
    }));

    return { ok: true, data: options };
  } catch (err: any) {
    console.error("getAdjustmentCustomerOptionsAction unexpected error:", err);
    return { ok: false, code: "UNEXPECTED_ERROR", message: "Unable to load customer list." };
  }
}

export async function getCustomerCurrentBalanceForAdjustmentAction(
  customerId: string
): Promise<ActionResult<{ balance: number; asOfDate: string }>> {
  try {
    const context = await getAuthContext();
    if (!isStrictSuperAdmin(context)) {
      return {
        ok: false,
        code: "FORBIDDEN",
        message: "Access denied. Only Super Admin can perform customer ledger adjustments.",
      };
    }

    if (!customerId || !UUID_RE.test(customerId)) {
      return { ok: false, code: "INVALID_CUSTOMER", message: "Invalid customer ID." };
    }

    const supabase = await createServerSupabaseClient();
    if (!supabase) {
      return { ok: false, code: "SERVICE_UNAVAILABLE", message: "Server database client is unavailable." };
    }

    const todayIST = getTodayIST();
    const { data, error } = await supabase.rpc("calculate_customer_balance_as_of", {
      p_business_id: context.user.business_id,
      p_customer_id: customerId,
      p_as_of_date: todayIST,
    });

    if (error) {
      return { ok: false, code: "RPC_ERROR", message: "Unable to fetch current customer balance." };
    }

    return { ok: true, data: { balance: Number(data || 0), asOfDate: todayIST } };
  } catch (err: any) {
    console.error("getCustomerCurrentBalanceForAdjustmentAction error:", err);
    return { ok: false, code: "UNEXPECTED_ERROR", message: "Unable to fetch current customer balance." };
  }
}

export async function exportAdjustmentVoucherPdfAction(
  adjustmentId: string
): Promise<ActionResult<{ filename: string; contentType: string; content: string }>> {
  try {
    const context = await getAuthContext();
    if (!isStrictSuperAdmin(context)) {
      return {
        ok: false,
        code: "FORBIDDEN",
        message: "Access denied. Only Super Admin can export adjustment vouchers.",
      };
    }

    if (!adjustmentId || !UUID_RE.test(adjustmentId)) {
      return { ok: false, code: "INVALID_ADJUSTMENT", message: "Invalid adjustment voucher ID." };
    }

    const supabase = await createServerSupabaseClient();
    if (!supabase) {
      return { ok: false, code: "SERVICE_UNAVAILABLE", message: "Server database client is unavailable." };
    }

    const { data: row, error } = await supabase
      .from("customer_ledger_adjustments")
      .select(`
        id, business_id, customer_id, voucher_number, financial_year, adjustment_type,
        currency, amount, adjustment_date, narration, reference_number, status,
        is_reversal, reverses_adjustment_id, reversed_by_adjustment_id, reversal_reason,
        created_by, created_at, posted_by, posted_at,
        customers(name, company_name)
      `)
      .eq("id", adjustmentId)
      .eq("business_id", context.user.business_id)
      .maybeSingle();

    if (error || !row) {
      return { ok: false, code: "ADJUSTMENT_NOT_FOUND", message: "Adjustment voucher not found." };
    }

    // Fetch creator, poster, and linked original/reversal voucher numbers
    const userIds = Array.from(new Set([row.created_by, row.posted_by].filter(Boolean)));
    const relatedIds = Array.from(
      new Set([row.reverses_adjustment_id, row.reversed_by_adjustment_id].filter(Boolean))
    );

    const [usersRes, relatedRes] = await Promise.all([
      userIds.length > 0
        ? supabase.from("users").select("id, name, email").in("id", userIds)
        : Promise.resolve({ data: [] as any[] }),
      relatedIds.length > 0
        ? supabase
            .from("customer_ledger_adjustments")
            .select("id, voucher_number")
            .eq("business_id", context.user.business_id)
            .in("id", relatedIds)
        : Promise.resolve({ data: [] as any[] }),
    ]);

    const userMap = new Map(
      (usersRes.data || []).map((u: any) => [u.id, u.name || u.email || "Super Admin"])
    );
    const relMap = new Map((relatedRes.data || []).map((r: any) => [r.id, r.voucher_number]));
    const cust = Array.isArray((row as any).customers)
      ? (row as any).customers[0]
      : (row as any).customers;

    const base64 = generateAdjustmentVoucherPDF({
      companyName: context.businessName || "SANKALP IRRIGATION",
      voucherNumber: row.voucher_number,
      financialYear: row.financial_year,
      adjustmentDate: String(row.adjustment_date).split("T")[0],
      customerName: cust?.name || "Customer",
      customerCompany: cust?.company_name ?? null,
      adjustmentType: row.adjustment_type as LedgerAdjustmentType,
      amount: Number(row.amount || 0),
      currency: row.currency || "INR",
      narration: row.narration,
      referenceNumber: row.reference_number ?? null,
      status: row.status as LedgerAdjustmentStatus,
      isReversal: Boolean(row.is_reversal),
      reversesVoucherNumber: row.reverses_adjustment_id
        ? relMap.get(row.reverses_adjustment_id) ?? null
        : null,
      reversedByVoucherNumber: row.reversed_by_adjustment_id
        ? relMap.get(row.reversed_by_adjustment_id) ?? null
        : null,
      reversalReason: row.reversal_reason ?? null,
      createdByName: userMap.get(row.created_by) || "Super Admin",
      createdAt: row.created_at,
      postedByName: userMap.get(row.posted_by) || "Super Admin",
      postedAt: row.posted_at,
    });

    const safeVoucher = String(row.voucher_number).replace(/[^A-Za-z0-9-_]/g, "_");
    return {
      ok: true,
      data: {
        filename: `Ledger_Adjustment_Voucher_${safeVoucher}.pdf`,
        contentType: "application/pdf",
        content: base64,
      },
    };
  } catch (err: any) {
    console.error("exportAdjustmentVoucherPdfAction error:", err);
    return {
      ok: false,
      code: "UNEXPECTED_ERROR",
      message: "Unable to generate adjustment voucher PDF.",
    };
  }
}
