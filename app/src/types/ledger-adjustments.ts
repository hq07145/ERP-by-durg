export type LedgerAdjustmentType = "CREDIT" | "DEBIT";
export type LedgerAdjustmentStatus = "POSTED" | "REVERSED";

export interface CustomerLedgerAdjustmentRecord {
  id: string;
  business_id: string;
  customer_id: string;
  customer_name: string;
  customer_company: string | null;
  voucher_number: string;
  financial_year: string;
  adjustment_type: LedgerAdjustmentType;
  currency: string;
  amount: number;
  adjustment_date: string;
  narration: string;
  reference_number: string | null;
  status: LedgerAdjustmentStatus;
  is_reversal: boolean;
  reverses_adjustment_id: string | null;
  reverses_voucher_number: string | null;
  reversed_by_adjustment_id: string | null;
  reversed_by_voucher_number: string | null;
  reversal_reason: string | null;
  ledger_entry_id: string;
  created_by: string;
  created_by_name: string;
  created_at: string;
  posted_by: string;
  posted_by_name: string;
  posted_at: string;
  total_count?: number;
}

export interface PostLedgerAdjustmentInput {
  customer_id: string;
  adjustment_type: LedgerAdjustmentType;
  amount: string | number;
  adjustment_date: string;
  narration: string;
  reference_number?: string | null;
  idempotency_key?: string | null;
}

export interface ReverseLedgerAdjustmentInput {
  adjustment_id: string;
  reversal_reason: string;
  reversal_date?: string | null;
  idempotency_key?: string | null;
}

export interface PostLedgerAdjustmentResult {
  success: boolean;
  already_posted: boolean;
  adjustment_id: string;
  voucher_number: string;
  financial_year: string;
  customer_id: string;
  customer_name?: string;
  adjustment_type: LedgerAdjustmentType;
  amount: number;
  adjustment_date: string;
  narration?: string;
  reference_number?: string | null;
  status: LedgerAdjustmentStatus;
  ledger_entry_id: string;
  balance_before?: number;
  balance_after: number;
}

export interface ReverseLedgerAdjustmentResult {
  success: boolean;
  already_reversed: boolean;
  original_adjustment_id: string;
  original_voucher_number: string;
  reversal_adjustment_id: string;
  reversal_voucher_number: string;
  reversal_type?: LedgerAdjustmentType;
  amount: number;
  reversal_date?: string;
  reversal_ledger_entry_id?: string;
  balance_before?: number;
  balance_after: number;
}

export type ActionResult<T> =
  | { ok: true; data: T }
  | { ok: false; code: string; message: string };

export interface LedgerAdjustmentCustomerOption {
  id: string;
  name: string;
  company_name: string | null;
  current_balance: number;
}

export const ADJUSTMENT_TYPE_DISPLAY: Record<LedgerAdjustmentType, string> = {
  CREDIT: "Credit Adjustment / Discount",
  DEBIT: "Debit Adjustment",
};
