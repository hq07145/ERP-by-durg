"use client";

import { useState, useEffect, useMemo } from "react";
import Decimal from "decimal.js";
import {
  X,
  ArrowDownLeft,
  ArrowUpRight,
  AlertCircle,
  CheckCircle2,
  Loader2,
  ShieldCheck,
  Search,
} from "lucide-react";
import {
  postCustomerLedgerAdjustmentAction,
  getAdjustmentCustomerOptionsAction,
  getCustomerCurrentBalanceForAdjustmentAction,
} from "@/lib/ledger-adjustments/actions";
import type {
  LedgerAdjustmentCustomerOption,
  LedgerAdjustmentType,
  PostLedgerAdjustmentResult,
} from "@/types/ledger-adjustments";

interface LedgerAdjustmentModalProps {
  isOpen: boolean;
  onClose: () => void;
  onSuccess: (result: PostLedgerAdjustmentResult) => void;
  /** When opened from a specific Customer Ledger page, lock customer selection */
  presetCustomer?: {
    id: string;
    name: string;
    company_name?: string | null;
    current_balance: number;
  };
}

function getTodayISTClient(): string {
  return new Intl.DateTimeFormat("en-CA", { timeZone: "Asia/Kolkata" }).format(new Date());
}

function formatINR(val: number): string {
  const num = Number(val || 0);
  const absFormatted = Math.abs(num).toLocaleString("en-IN", {
    minimumFractionDigits: 2,
    maximumFractionDigits: 2,
  });
  return `₹${absFormatted}`;
}

function formatBalanceLabel(val: number): string {
  if (val > 0) return `${formatINR(val)} Dr (Due)`;
  if (val < 0) return `${formatINR(val)} Cr (Advance)`;
  return "₹0.00 (Settled)";
}

function makeIdempotencyKey(): string {
  if (typeof crypto !== "undefined" && typeof crypto.randomUUID === "function") {
    return `cla-${crypto.randomUUID()}`;
  }
  return `cla-${Date.now()}-${Math.random().toString(36).slice(2, 10)}`;
}

export function LedgerAdjustmentModal({
  isOpen,
  onClose,
  onSuccess,
  presetCustomer,
}: LedgerAdjustmentModalProps) {
  const [step, setStep] = useState<"form" | "confirm">("form");
  const [customerId, setCustomerId] = useState<string>(presetCustomer?.id || "");
  const [customerName, setCustomerName] = useState<string>(presetCustomer?.name || "");
  const [currentBalance, setCurrentBalance] = useState<number>(presetCustomer?.current_balance || 0);
  const [customers, setCustomers] = useState<LedgerAdjustmentCustomerOption[]>([]);
  const [customerSearch, setCustomerSearch] = useState("");
  const [isLoadingCustomers, setIsLoadingCustomers] = useState(false);
  const [isLoadingBalance, setIsLoadingBalance] = useState(false);

  const [adjustmentType, setAdjustmentType] = useState<LedgerAdjustmentType>("CREDIT");
  const [amountInput, setAmountInput] = useState<string>("");
  const [adjustmentDate, setAdjustmentDate] = useState<string>(getTodayISTClient());
  const [narration, setNarration] = useState<string>("");
  const [referenceNumber, setReferenceNumber] = useState<string>("");
  const [idempotencyKey, setIdempotencyKey] = useState<string>("");

  const [isSubmitting, setIsSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    if (!isOpen) return;

    setStep("form");
    setAdjustmentType("CREDIT");
    setAmountInput("");
    setAdjustmentDate(getTodayISTClient());
    setNarration("");
    setReferenceNumber("");
    setError(null);
    setIsSubmitting(false);
    setIdempotencyKey(makeIdempotencyKey());
    setCustomerSearch("");

    if (presetCustomer) {
      setCustomerId(presetCustomer.id);
      setCustomerName(presetCustomer.name);
      setCurrentBalance(presetCustomer.current_balance);
      setIsLoadingBalance(true);
      getCustomerCurrentBalanceForAdjustmentAction(presetCustomer.id)
        .then((res) => {
          if (res.ok) setCurrentBalance(res.data.balance);
        })
        .finally(() => setIsLoadingBalance(false));
    } else {
      setCustomerId("");
      setCustomerName("");
      setCurrentBalance(0);
      setIsLoadingCustomers(true);
      getAdjustmentCustomerOptionsAction()
        .then((res) => {
          if (res.ok) {
            setCustomers(res.data);
          } else {
            setError(res.message);
          }
        })
        .finally(() => setIsLoadingCustomers(false));
    }
  }, [isOpen, presetCustomer]);

  const filteredCustomers = useMemo(() => {
    const q = customerSearch.trim().toLowerCase();
    if (!q) return customers;
    return customers.filter(
      (c) =>
        c.name.toLowerCase().includes(q) ||
        (c.company_name && c.company_name.toLowerCase().includes(q))
    );
  }, [customers, customerSearch]);

  const parsedAmount = useMemo(() => {
    const raw = amountInput.trim().replace(/[₹,\s]/g, "");
    if (!raw || !/^\d+(\.\d+)?$/.test(raw)) return null;
    try {
      const dec = new Decimal(raw);
      if (!dec.isFinite() || dec.lte(0) || dec.decimalPlaces() > 2) return null;
      return dec;
    } catch {
      return null;
    }
  }, [amountInput]);

  const expectedBalance = useMemo(() => {
    const base = new Decimal(Number.isFinite(currentBalance) ? currentBalance : 0);
    if (!parsedAmount) return base.toNumber();
    return adjustmentType === "CREDIT"
      ? base.minus(parsedAmount).toDecimalPlaces(2).toNumber()
      : base.plus(parsedAmount).toDecimalPlaces(2).toNumber();
  }, [currentBalance, parsedAmount, adjustmentType]);

  const handleSelectCustomer = (opt: LedgerAdjustmentCustomerOption) => {
    setCustomerId(opt.id);
    setCustomerName(opt.name);
    setCurrentBalance(opt.current_balance);
    setError(null);
    setIsLoadingBalance(true);
    getCustomerCurrentBalanceForAdjustmentAction(opt.id)
      .then((res) => {
        if (res.ok) setCurrentBalance(res.data.balance);
      })
      .finally(() => setIsLoadingBalance(false));
  };

  const handleReview = (e: React.FormEvent) => {
    e.preventDefault();
    setError(null);

    if (!customerId) {
      setError("Please select a customer.");
      return;
    }
    if (!parsedAmount) {
      setError("Enter a valid positive INR amount with up to 2 decimal places.");
      return;
    }
    if (!adjustmentDate) {
      setError("Please select an adjustment date.");
      return;
    }
    if (adjustmentDate > getTodayISTClient()) {
      setError("Adjustment date cannot be in the future (IST).");
      return;
    }
    if (narration.trim().length < 3) {
      setError("Please enter a clear reason / narration (at least 3 characters).");
      return;
    }

    setStep("confirm");
  };

  const handleConfirmAndPost = async () => {
    if (isSubmitting || !parsedAmount) return;
    setError(null);
    setIsSubmitting(true);

    try {
      const res = await postCustomerLedgerAdjustmentAction({
        customer_id: customerId,
        adjustment_type: adjustmentType,
        amount: parsedAmount.toFixed(2),
        adjustment_date: adjustmentDate,
        narration: narration.trim(),
        reference_number: referenceNumber.trim() || null,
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
      setError("Unable to post adjustment right now. Please try again.");
      setIsSubmitting(false);
    }
  };

  if (!isOpen) return null;

  return (
    <div className="fixed inset-0 z-50 flex items-center justify-center p-4 bg-black/50 backdrop-blur-xs">
      <div className="bg-white rounded-2xl shadow-2xl border border-slate-200 w-full max-w-lg max-h-[92vh] overflow-y-auto">
        <div className="flex items-center justify-between px-6 py-4 border-b border-slate-200">
          <div>
            <h3 className="text-lg font-bold text-slate-900 flex items-center gap-2">
              <ShieldCheck className="w-5 h-5 text-emerald-600" />
              <span>{step === "form" ? "Add Ledger Adjustment" : "Confirm & Post Adjustment"}</span>
            </h3>
            <p className="text-xs text-slate-500 mt-0.5">
              Super Admin Only • Posts immediately as an immutable voucher
            </p>
          </div>
          <button
            type="button"
            onClick={onClose}
            disabled={isSubmitting}
            className="p-1.5 rounded-lg text-slate-400 hover:text-slate-700 hover:bg-slate-100 disabled:opacity-50"
            aria-label="Close modal"
          >
            <X className="w-5 h-5" />
          </button>
        </div>

        <div className="p-6 space-y-5">
          {error && (
            <div className="p-3 rounded-xl bg-rose-50 border border-rose-200 text-rose-800 text-xs font-medium flex items-start gap-2">
              <AlertCircle className="w-4 h-4 text-rose-600 shrink-0 mt-0.5" />
              <span>{error}</span>
            </div>
          )}

          {step === "form" ? (
            <form onSubmit={handleReview} className="space-y-4">
              {/* Customer Field */}
              <div>
                <label className="block text-xs font-semibold text-slate-700 mb-1">
                  Customer <span className="text-rose-500">*</span>
                </label>
                {presetCustomer ? (
                  <div className="px-3.5 py-2.5 rounded-xl border border-slate-200 bg-slate-50 flex items-center justify-between gap-2">
                    <div>
                      <div className="text-sm font-semibold text-slate-900">{presetCustomer.name}</div>
                      {presetCustomer.company_name && (
                        <div className="text-xs text-slate-500">{presetCustomer.company_name}</div>
                      )}
                    </div>
                    <div className="text-right">
                      <div className="text-[10px] uppercase tracking-wider text-slate-500 font-semibold">
                        Current Balance
                      </div>
                      <div className="text-xs font-mono font-bold text-slate-800">
                        {isLoadingBalance ? "Loading..." : formatBalanceLabel(currentBalance)}
                      </div>
                    </div>
                  </div>
                ) : (
                  <div className="space-y-2">
                    <div className="relative">
                      <Search className="w-4 h-4 text-slate-400 absolute left-3 top-2.5" />
                      <input
                        type="text"
                        value={customerSearch}
                        onChange={(e) => setCustomerSearch(e.target.value)}
                        placeholder="Search customer by name or company..."
                        className="w-full pl-9 pr-3 py-2 text-sm border border-slate-200 rounded-xl focus:outline-none focus:ring-2 focus:ring-emerald-500"
                      />
                    </div>
                    <div className="max-h-40 overflow-y-auto border border-slate-200 rounded-xl divide-y divide-slate-100">
                      {isLoadingCustomers ? (
                        <div className="p-3 text-xs text-slate-500 text-center">Loading customers...</div>
                      ) : filteredCustomers.length === 0 ? (
                        <div className="p-3 text-xs text-slate-500 text-center">No matching customers</div>
                      ) : (
                        filteredCustomers.slice(0, 50).map((opt) => (
                          <button
                            key={opt.id}
                            type="button"
                            onClick={() => handleSelectCustomer(opt)}
                            className={`w-full px-3 py-2 text-left flex items-center justify-between hover:bg-slate-50 transition-colors ${
                              customerId === opt.id ? "bg-emerald-50 border-l-2 border-emerald-600" : ""
                            }`}
                          >
                            <div>
                              <div className="text-xs font-semibold text-slate-900">{opt.name}</div>
                              {opt.company_name && (
                                <div className="text-[11px] text-slate-500">{opt.company_name}</div>
                              )}
                            </div>
                            <span className="text-[11px] font-mono text-slate-700">
                              {formatBalanceLabel(opt.current_balance)}
                            </span>
                          </button>
                        ))
                      )}
                    </div>
                  </div>
                )}
              </div>

              {/* Adjustment Type */}
              <div>
                <label className="block text-xs font-semibold text-slate-700 mb-1.5">
                  Adjustment Type <span className="text-rose-500">*</span>
                </label>
                <div className="grid grid-cols-2 gap-2.5">
                  <button
                    type="button"
                    onClick={() => setAdjustmentType("CREDIT")}
                    className={`p-3 rounded-xl border text-left transition-all ${
                      adjustmentType === "CREDIT"
                        ? "border-emerald-600 bg-emerald-50 ring-1 ring-emerald-600"
                        : "border-slate-200 hover:bg-slate-50"
                    }`}
                  >
                    <div className="flex items-center gap-1.5 text-xs font-bold text-emerald-800">
                      <ArrowDownLeft className="w-4 h-4" />
                      <span>Credit / Discount</span>
                    </div>
                    <p className="text-[11px] text-emerald-700/80 mt-0.5">
                      Reduces customer due
                    </p>
                  </button>

                  <button
                    type="button"
                    onClick={() => setAdjustmentType("DEBIT")}
                    className={`p-3 rounded-xl border text-left transition-all ${
                      adjustmentType === "DEBIT"
                        ? "border-orange-600 bg-orange-50 ring-1 ring-orange-600"
                        : "border-slate-200 hover:bg-slate-50"
                    }`}
                  >
                    <div className="flex items-center gap-1.5 text-xs font-bold text-orange-800">
                      <ArrowUpRight className="w-4 h-4" />
                      <span>Debit Adjustment</span>
                    </div>
                    <p className="text-[11px] text-orange-700/80 mt-0.5">
                      Increases customer due
                    </p>
                  </button>
                </div>
              </div>

              {/* Amount & Date */}
              <div className="grid grid-cols-2 gap-3">
                <div>
                  <label className="block text-xs font-semibold text-slate-700 mb-1">
                    Amount (₹ INR) <span className="text-rose-500">*</span>
                  </label>
                  <input
                    type="number"
                    step="0.01"
                    min="0.01"
                    value={amountInput}
                    onChange={(e) => setAmountInput(e.target.value)}
                    placeholder="e.g. 2000.00"
                    required
                    className="w-full px-3 py-2 text-sm font-mono border border-slate-200 rounded-xl focus:outline-none focus:ring-2 focus:ring-emerald-500"
                  />
                </div>
                <div>
                  <label className="block text-xs font-semibold text-slate-700 mb-1">
                    Adjustment Date <span className="text-rose-500">*</span>
                  </label>
                  <input
                    type="date"
                    max={getTodayISTClient()}
                    value={adjustmentDate}
                    onChange={(e) => setAdjustmentDate(e.target.value)}
                    required
                    className="w-full px-3 py-2 text-sm border border-slate-200 rounded-xl focus:outline-none focus:ring-2 focus:ring-emerald-500"
                  />
                </div>
              </div>

              {/* Narration */}
              <div>
                <label className="block text-xs font-semibold text-slate-700 mb-1">
                  Reason / Narration <span className="text-rose-500">*</span>
                </label>
                <textarea
                  rows={2}
                  maxLength={1000}
                  value={narration}
                  onChange={(e) => setNarration(e.target.value)}
                  placeholder="e.g. Cash discount / round-off settlement approved by management..."
                  required
                  className="w-full px-3 py-2 text-sm border border-slate-200 rounded-xl focus:outline-none focus:ring-2 focus:ring-emerald-500 resize-none"
                />
              </div>

              {/* Reference Number */}
              <div>
                <label className="block text-xs font-semibold text-slate-700 mb-1">
                  Reference Number <span className="text-slate-400 font-normal">(Optional)</span>
                </label>
                <input
                  type="text"
                  maxLength={128}
                  value={referenceNumber}
                  onChange={(e) => setReferenceNumber(e.target.value)}
                  placeholder="e.g. Memo # / Email Ref"
                  className="w-full px-3 py-2 text-sm border border-slate-200 rounded-xl focus:outline-none focus:ring-2 focus:ring-emerald-500"
                />
              </div>

              {/* Live Preview Box */}
              {customerId && (
                <div className="rounded-xl border border-slate-200 bg-slate-50 p-3.5 space-y-1.5 text-xs">
                  <div className="text-[10px] font-bold uppercase tracking-wider text-slate-500 mb-1">
                    Balance Preview
                  </div>
                  <div className="flex justify-between">
                    <span className="text-slate-600">Current Balance:</span>
                    <span className="font-mono font-semibold text-slate-900">
                      {isLoadingBalance ? "Loading..." : formatBalanceLabel(currentBalance)}
                    </span>
                  </div>
                  <div className="flex justify-between">
                    <span className="text-slate-600">
                      {adjustmentType === "CREDIT" ? "Credit Adjustment (−):" : "Debit Adjustment (+):"}
                    </span>
                    <span
                      className={`font-mono font-semibold ${
                        adjustmentType === "CREDIT" ? "text-emerald-700" : "text-orange-700"
                      }`}
                    >
                      {parsedAmount
                        ? `${adjustmentType === "CREDIT" ? "−" : "+"}${formatINR(parsedAmount.toNumber())}`
                        : "₹0.00"}
                    </span>
                  </div>
                  <div className="flex justify-between pt-1.5 border-t border-slate-200">
                    <span className="font-semibold text-slate-800">New Expected Balance:</span>
                    <span
                      className={`font-mono font-bold ${
                        expectedBalance > 0
                          ? "text-red-700"
                          : expectedBalance < 0
                          ? "text-teal-700"
                          : "text-emerald-700"
                      }`}
                    >
                      {formatBalanceLabel(expectedBalance)}
                    </span>
                  </div>
                </div>
              )}

              <div className="flex justify-end gap-2 pt-2">
                <button
                  type="button"
                  onClick={onClose}
                  className="px-4 py-2 text-sm text-slate-600 hover:bg-slate-100 rounded-xl"
                >
                  Cancel
                </button>
                <button
                  type="submit"
                  className="px-5 py-2 text-sm font-semibold bg-slate-900 hover:bg-slate-800 text-white rounded-xl"
                >
                  Review & Confirm
                </button>
              </div>
            </form>
          ) : (
            <div className="space-y-4">
              <div className="rounded-xl border border-amber-200 bg-amber-50 p-3.5 text-xs text-amber-900">
                <strong>Final Confirmation:</strong> Once posted, this voucher becomes{" "}
                <strong>immutable</strong> and updates the customer ledger immediately. Any future
                correction requires a reversal voucher.
              </div>

              <div className="rounded-xl border border-slate-200 bg-slate-50 p-4 space-y-2 text-xs">
                <div className="flex justify-between">
                  <span className="text-slate-500">Customer:</span>
                  <strong className="text-slate-900">{customerName}</strong>
                </div>
                <div className="flex justify-between">
                  <span className="text-slate-500">Adjustment Type:</span>
                  <strong
                    className={adjustmentType === "CREDIT" ? "text-emerald-700" : "text-orange-700"}
                  >
                    {adjustmentType === "CREDIT"
                      ? "Credit Adjustment / Discount"
                      : "Debit Adjustment"}
                  </strong>
                </div>
                <div className="flex justify-between">
                  <span className="text-slate-500">Date:</span>
                  <strong className="text-slate-900">{adjustmentDate}</strong>
                </div>
                {referenceNumber.trim() && (
                  <div className="flex justify-between">
                    <span className="text-slate-500">Reference #:</span>
                    <strong className="font-mono text-slate-900">{referenceNumber.trim()}</strong>
                  </div>
                )}
                <div className="pt-2 border-t border-slate-200">
                  <span className="text-slate-500 block mb-0.5">Reason / Narration:</span>
                  <p className="text-slate-900 font-medium">{narration.trim()}</p>
                </div>
              </div>

              <div className="rounded-xl border border-slate-200 bg-white p-4 space-y-2 text-xs">
                <div className="flex justify-between">
                  <span className="text-slate-600">Current Balance:</span>
                  <span className="font-mono font-semibold text-slate-900">
                    {formatBalanceLabel(currentBalance)}
                  </span>
                </div>
                <div className="flex justify-between">
                  <span className="text-slate-600">Adjustment Amount:</span>
                  <span
                    className={`font-mono font-bold ${
                      adjustmentType === "CREDIT" ? "text-emerald-700" : "text-orange-700"
                    }`}
                  >
                    {parsedAmount
                      ? `${adjustmentType === "CREDIT" ? "−" : "+"}${formatINR(parsedAmount.toNumber())}`
                      : "₹0.00"}
                  </span>
                </div>
                <div className="flex justify-between pt-2 border-t border-slate-200 text-sm">
                  <span className="font-bold text-slate-900">New Expected Balance:</span>
                  <span className="font-mono font-bold text-slate-900">
                    {formatBalanceLabel(expectedBalance)}
                  </span>
                </div>
              </div>

              <div className="flex justify-end gap-2 pt-2">
                <button
                  type="button"
                  onClick={() => setStep("form")}
                  disabled={isSubmitting}
                  className="px-4 py-2 text-sm text-slate-600 hover:bg-slate-100 rounded-xl disabled:opacity-50"
                >
                  Back
                </button>
                <button
                  type="button"
                  onClick={handleConfirmAndPost}
                  disabled={isSubmitting}
                  className="px-5 py-2 text-sm font-semibold bg-emerald-600 hover:bg-emerald-700 text-white rounded-xl disabled:opacity-50 flex items-center gap-2"
                >
                  {isSubmitting ? (
                    <Loader2 className="w-4 h-4 animate-spin" />
                  ) : (
                    <CheckCircle2 className="w-4 h-4" />
                  )}
                  <span>{isSubmitting ? "Posting..." : "Save & Post Adjustment"}</span>
                </button>
              </div>
            </div>
          )}
        </div>
      </div>
    </div>
  );
}
