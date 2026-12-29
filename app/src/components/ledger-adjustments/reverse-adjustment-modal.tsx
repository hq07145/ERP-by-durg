"use client";

import { useState, useEffect } from "react";
import { X, RotateCcw, AlertCircle, Loader2 } from "lucide-react";
import { reverseCustomerLedgerAdjustmentAction } from "@/lib/ledger-adjustments/actions";
import type {
  LedgerAdjustmentType,
  ReverseLedgerAdjustmentResult,
} from "@/types/ledger-adjustments";

interface ReverseAdjustmentModalProps {
  isOpen: boolean;
  onClose: () => void;
  onSuccess: (result: ReverseLedgerAdjustmentResult) => void;
  adjustment: {
    id: string;
    voucher_number: string;
    customer_name: string;
    adjustment_type: LedgerAdjustmentType;
    amount: number;
    adjustment_date: string;
    narration?: string | null;
  } | null;
}

function getTodayISTClient(): string {
  return new Intl.DateTimeFormat("en-CA", { timeZone: "Asia/Kolkata" }).format(new Date());
}

function formatINR(val: number): string {
  return `₹${Math.abs(Number(val || 0)).toLocaleString("en-IN", {
    minimumFractionDigits: 2,
    maximumFractionDigits: 2,
  })}`;
}

function makeIdempotencyKey(): string {
  if (typeof crypto !== "undefined" && typeof crypto.randomUUID === "function") {
    return `clar-${crypto.randomUUID()}`;
  }
  return `clar-${Date.now()}-${Math.random().toString(36).slice(2, 10)}`;
}

export function ReverseAdjustmentModal({
  isOpen,
  onClose,
  onSuccess,
  adjustment,
}: ReverseAdjustmentModalProps) {
  const [reason, setReason] = useState("");
  const [reversalDate, setReversalDate] = useState(getTodayISTClient());
  const [idempotencyKey, setIdempotencyKey] = useState("");
  const [isSubmitting, setIsSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    if (!isOpen) return;
    setReason("");
    setReversalDate(getTodayISTClient());
    setError(null);
    setIsSubmitting(false);
    setIdempotencyKey(makeIdempotencyKey());
  }, [isOpen, adjustment?.id]);

  if (!isOpen || !adjustment) return null;

  const flipDirection = adjustment.adjustment_type === "CREDIT" ? "DEBIT" : "CREDIT";

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    if (isSubmitting) return;
    setError(null);

    if (reason.trim().length < 3) {
      setError("Please enter a reversal reason (at least 3 characters).");
      return;
    }

    setIsSubmitting(true);
    try {
      const res = await reverseCustomerLedgerAdjustmentAction({
        adjustment_id: adjustment.id,
        reversal_reason: reason.trim(),
        reversal_date: reversalDate,
        idempotency_key: idempotencyKey,
      });

      if (!res.ok) {
        setError(res.message);
        setIsSubmitting(false);
        return;
      }

      onSuccess(res.data);
      onClose();
    } catch {
      setError("Unable to reverse adjustment right now. Please try again.");
      setIsSubmitting(false);
    }
  };

  return (
    <div className="fixed inset-0 z-50 flex items-center justify-center p-4 bg-black/50 backdrop-blur-xs">
      <div className="bg-white rounded-2xl shadow-2xl border border-slate-200 w-full max-w-md">
        <div className="flex items-center justify-between px-6 py-4 border-b border-slate-200">
          <div>
            <h3 className="text-lg font-bold text-slate-900 flex items-center gap-2">
              <RotateCcw className="w-5 h-5 text-rose-600" />
              <span>Reverse Adjustment</span>
            </h3>
            <p className="text-xs text-slate-500 mt-0.5 font-mono">{adjustment.voucher_number}</p>
          </div>
          <button
            type="button"
            onClick={onClose}
            disabled={isSubmitting}
            className="p-1.5 rounded-lg text-slate-400 hover:text-slate-700 hover:bg-slate-100 disabled:opacity-50"
          >
            <X className="w-5 h-5" />
          </button>
        </div>

        <form onSubmit={handleSubmit} className="p-6 space-y-4">
          {error && (
            <div className="p-3 rounded-xl bg-rose-50 border border-rose-200 text-rose-800 text-xs font-medium flex items-start gap-2">
              <AlertCircle className="w-4 h-4 text-rose-600 shrink-0 mt-0.5" />
              <span>{error}</span>
            </div>
          )}

          <div className="rounded-xl border border-slate-200 bg-slate-50 p-3.5 space-y-1.5 text-xs">
            <div className="flex justify-between">
              <span className="text-slate-500">Customer:</span>
              <strong className="text-slate-900">{adjustment.customer_name}</strong>
            </div>
            <div className="flex justify-between">
              <span className="text-slate-500">Original Entry:</span>
              <strong className="text-slate-900">
                {adjustment.adjustment_type === "CREDIT" ? "Credit / Discount" : "Debit Adjustment"}{" "}
                ({formatINR(adjustment.amount)})
              </strong>
            </div>
            <div className="flex justify-between">
              <span className="text-slate-500">Compensating Reversal:</span>
              <strong className="text-rose-700">
                {flipDirection === "DEBIT" ? "Debit (+ due)" : "Credit (− due)"}{" "}
                ({formatINR(adjustment.amount)})
              </strong>
            </div>
          </div>

          <div className="text-xs text-slate-600 bg-amber-50 border border-amber-200 rounded-xl p-3">
            The original voucher remains visible and unchanged financially. A separate reversal
            voucher will be posted to neutralize its balance impact.
          </div>

          <div>
            <label className="block text-xs font-semibold text-slate-700 mb-1">
              Reversal Date <span className="text-rose-500">*</span>
            </label>
            <input
              type="date"
              min={adjustment.adjustment_date}
              max={getTodayISTClient()}
              value={reversalDate}
              onChange={(e) => setReversalDate(e.target.value)}
              required
              className="w-full px-3 py-2 text-sm border border-slate-200 rounded-xl focus:outline-none focus:ring-2 focus:ring-rose-500"
            />
          </div>

          <div>
            <label className="block text-xs font-semibold text-slate-700 mb-1">
              Reversal Reason <span className="text-rose-500">*</span>
            </label>
            <textarea
              rows={3}
              maxLength={1000}
              value={reason}
              onChange={(e) => setReason(e.target.value)}
              placeholder="Explain why this posted adjustment is being reversed..."
              required
              className="w-full px-3 py-2 text-sm border border-slate-200 rounded-xl focus:outline-none focus:ring-2 focus:ring-rose-500 resize-none"
            />
          </div>

          <div className="flex justify-end gap-2 pt-2">
            <button
              type="button"
              onClick={onClose}
              disabled={isSubmitting}
              className="px-4 py-2 text-sm text-slate-600 hover:bg-slate-100 rounded-xl disabled:opacity-50"
            >
              Cancel
            </button>
            <button
              type="submit"
              disabled={isSubmitting}
              className="px-5 py-2 text-sm font-semibold bg-rose-600 hover:bg-rose-700 text-white rounded-xl disabled:opacity-50 flex items-center gap-2"
            >
              {isSubmitting && <Loader2 className="w-4 h-4 animate-spin" />}
              <span>{isSubmitting ? "Reversing..." : "Confirm Reversal"}</span>
            </button>
          </div>
        </form>
      </div>
    </div>
  );
}
