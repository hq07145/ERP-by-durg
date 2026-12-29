"use client";

import { useState, useMemo } from "react";
import Link from "next/link";
import { useRouter } from "next/navigation";
import {
  Plus,
  RotateCcw,
  Filter,
  CheckCircle2,
  AlertCircle,
  ArrowDownLeft,
  ArrowUpRight,
  ExternalLink,
  FileText,
  Loader2,
} from "lucide-react";
import { exportAdjustmentVoucherPdfAction } from "@/lib/ledger-adjustments/actions";
import { triggerDownload } from "@/lib/reports/export-client";
import { LedgerAdjustmentModal } from "./ledger-adjustment-modal";
import { ReverseAdjustmentModal } from "./reverse-adjustment-modal";
import type {
  CustomerLedgerAdjustmentRecord,
  LedgerAdjustmentCustomerOption,
  PostLedgerAdjustmentResult,
  ReverseLedgerAdjustmentResult,
} from "@/types/ledger-adjustments";

interface AdjustmentRegisterClientProps {
  initialRows: CustomerLedgerAdjustmentRecord[];
  initialError: string | null;
  customers: LedgerAdjustmentCustomerOption[];
  initialFilters: {
    customerId: string;
    startDate: string;
    endDate: string;
    adjustmentType: string;
    status: string;
  };
}

function formatINR(val: number): string {
  return `₹${Math.abs(Number(val || 0)).toLocaleString("en-IN", {
    minimumFractionDigits: 2,
    maximumFractionDigits: 2,
  })}`;
}

export function AdjustmentRegisterClient({
  initialRows,
  initialError,
  customers,
  initialFilters,
}: AdjustmentRegisterClientProps) {
  const router = useRouter();
  const [customerId, setCustomerId] = useState(initialFilters.customerId);
  const [startDate, setStartDate] = useState(initialFilters.startDate);
  const [endDate, setEndDate] = useState(initialFilters.endDate);
  const [adjustmentType, setAdjustmentType] = useState(initialFilters.adjustmentType);
  const [status, setStatus] = useState(initialFilters.status);

  const [isAddOpen, setIsAddOpen] = useState(false);
  const [reversalTarget, setReversalTarget] = useState<CustomerLedgerAdjustmentRecord | null>(null);
  const [banner, setBanner] = useState<string | null>(null);
  const [actionError, setActionError] = useState<string | null>(null);
  const [downloadingId, setDownloadingId] = useState<string | null>(null);

  const handleDownloadPdf = async (id: string) => {
    setActionError(null);
    setDownloadingId(id);
    try {
      const res = await exportAdjustmentVoucherPdfAction(id);
      if (!res.ok) {
        setActionError(res.message);
        return;
      }
      triggerDownload(res.data.content, res.data.contentType, res.data.filename);
    } catch {
      setActionError("Failed to download adjustment voucher PDF.");
    } finally {
      setDownloadingId(null);
    }
  };

  const totals = useMemo(() => {
    let totalCredit = 0;
    let totalDebit = 0;
    let reversalCount = 0;

    for (const r of initialRows) {
      if (r.adjustment_type === "CREDIT") totalCredit += r.amount;
      if (r.adjustment_type === "DEBIT") totalDebit += r.amount;
      if (r.is_reversal) reversalCount += 1;
    }

    const netImpact = Math.round((totalDebit - totalCredit) * 100) / 100;
    return {
      totalCredit: Math.round(totalCredit * 100) / 100,
      totalDebit: Math.round(totalDebit * 100) / 100,
      netImpact,
      reversalCount,
    };
  }, [initialRows]);

  const applyFilters = (e: React.FormEvent) => {
    e.preventDefault();
    const qs = new URLSearchParams();
    if (customerId) qs.set("customerId", customerId);
    if (startDate) qs.set("startDate", startDate);
    if (endDate) qs.set("endDate", endDate);
    if (adjustmentType) qs.set("adjustmentType", adjustmentType);
    if (status) qs.set("status", status);
    const qStr = qs.toString();
    router.push(qStr ? `/ledger-adjustments?${qStr}` : "/ledger-adjustments");
  };

  const resetFilters = () => {
    setCustomerId("");
    setStartDate("");
    setEndDate("");
    setAdjustmentType("");
    setStatus("");
    router.push("/ledger-adjustments");
  };

  return (
    <div className="space-y-5">
      {(initialError || actionError) && (
        <div className="p-3.5 rounded-xl bg-rose-50 border border-rose-200 text-rose-800 text-xs font-medium flex items-center gap-2">
          <AlertCircle className="w-4 h-4 text-rose-600 shrink-0" />
          <span>{actionError || initialError}</span>
        </div>
      )}

      {banner && (
        <div className="p-3.5 rounded-xl bg-emerald-50 border border-emerald-200 text-emerald-900 text-xs font-medium flex items-center justify-between gap-2">
          <div className="flex items-center gap-2">
            <CheckCircle2 className="w-4 h-4 text-emerald-600 shrink-0" />
            <span>{banner}</span>
          </div>
          <button
            type="button"
            onClick={() => setBanner(null)}
            className="text-emerald-700 hover:text-emerald-900 font-semibold"
          >
            Dismiss
          </button>
        </div>
      )}

      {/* Summary Cards */}
      <div className="grid grid-cols-2 lg:grid-cols-4 gap-3.5">
        <div className="rounded-xl border border-emerald-200 bg-emerald-50/50 p-4">
          <div className="flex items-center justify-between text-xs font-medium text-emerald-800">
            <span>Total Credit / Discounts</span>
            <ArrowDownLeft className="w-4 h-4 text-emerald-600" />
          </div>
          <p className="text-xl font-bold font-mono text-emerald-950 mt-1">
            {formatINR(totals.totalCredit)}
          </p>
          <p className="text-[11px] text-emerald-700/80 mt-0.5">Decreases customer due</p>
        </div>

        <div className="rounded-xl border border-orange-200 bg-orange-50/50 p-4">
          <div className="flex items-center justify-between text-xs font-medium text-orange-800">
            <span>Total Debit Adjustments</span>
            <ArrowUpRight className="w-4 h-4 text-orange-600" />
          </div>
          <p className="text-xl font-bold font-mono text-orange-950 mt-1">
            {formatINR(totals.totalDebit)}
          </p>
          <p className="text-[11px] text-orange-700/80 mt-0.5">Increases customer due</p>
        </div>

        <div className="rounded-xl border border-slate-200 bg-white p-4">
          <div className="text-xs font-medium text-slate-600">Net Ledger Impact</div>
          <p
            className={`text-xl font-bold font-mono mt-1 ${
              totals.netImpact > 0
                ? "text-red-700"
                : totals.netImpact < 0
                ? "text-emerald-700"
                : "text-slate-700"
            }`}
          >
            {totals.netImpact > 0 ? "+" : totals.netImpact < 0 ? "−" : ""}
            {formatINR(totals.netImpact)}
          </p>
          <p className="text-[11px] text-slate-500 mt-0.5">
            {totals.netImpact > 0
              ? "Net increase in receivables"
              : totals.netImpact < 0
              ? "Net reduction in receivables"
              : "Neutral net impact"}
          </p>
        </div>

        <div className="rounded-xl border border-slate-200 bg-white p-4 flex flex-col justify-between">
          <div>
            <div className="text-xs font-medium text-slate-600">Vouchers Listed</div>
            <p className="text-xl font-bold font-mono text-slate-900 mt-1">{initialRows.length}</p>
            <p className="text-[11px] text-slate-500 mt-0.5">
              {totals.reversalCount} reversal voucher(s)
            </p>
          </div>
        </div>
      </div>

      {/* Filters & Action Bar */}
      <form
        onSubmit={applyFilters}
        className="rounded-xl border border-slate-200 bg-white p-4 shadow-xs flex flex-col lg:flex-row lg:items-end justify-between gap-3"
      >
        <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-5 gap-3 flex-1">
          <div>
            <label className="block text-[11px] font-semibold text-slate-600 mb-1">Customer</label>
            <select
              value={customerId}
              onChange={(e) => setCustomerId(e.target.value)}
              className="w-full px-2.5 py-1.5 text-xs border border-slate-200 rounded-lg bg-white"
            >
              <option value="">All Customers</option>
              {customers.map((c) => (
                <option key={c.id} value={c.id}>
                  {c.name}
                  {c.company_name ? ` (${c.company_name})` : ""}
                </option>
              ))}
            </select>
          </div>

          <div>
            <label className="block text-[11px] font-semibold text-slate-600 mb-1">From Date</label>
            <input
              type="date"
              value={startDate}
              onChange={(e) => setStartDate(e.target.value)}
              className="w-full px-2.5 py-1.5 text-xs border border-slate-200 rounded-lg bg-white"
            />
          </div>

          <div>
            <label className="block text-[11px] font-semibold text-slate-600 mb-1">To Date</label>
            <input
              type="date"
              value={endDate}
              onChange={(e) => setEndDate(e.target.value)}
              className="w-full px-2.5 py-1.5 text-xs border border-slate-200 rounded-lg bg-white"
            />
          </div>

          <div>
            <label className="block text-[11px] font-semibold text-slate-600 mb-1">Type</label>
            <select
              value={adjustmentType}
              onChange={(e) => setAdjustmentType(e.target.value)}
              className="w-full px-2.5 py-1.5 text-xs border border-slate-200 rounded-lg bg-white"
            >
              <option value="">All Types</option>
              <option value="CREDIT">Credit / Discount</option>
              <option value="DEBIT">Debit Adjustment</option>
            </select>
          </div>

          <div>
            <label className="block text-[11px] font-semibold text-slate-600 mb-1">Status</label>
            <select
              value={status}
              onChange={(e) => setStatus(e.target.value)}
              className="w-full px-2.5 py-1.5 text-xs border border-slate-200 rounded-lg bg-white"
            >
              <option value="">All Statuses</option>
              <option value="POSTED">Posted</option>
              <option value="REVERSED">Reversed</option>
            </select>
          </div>
        </div>

        <div className="flex flex-wrap items-center gap-2">
          <button
            type="submit"
            className="inline-flex items-center gap-1.5 px-3 py-1.5 bg-slate-800 text-white rounded-lg text-xs font-semibold hover:bg-slate-700"
          >
            <Filter className="w-3.5 h-3.5" />
            Apply
          </button>
          <button
            type="button"
            onClick={resetFilters}
            className="inline-flex items-center gap-1 px-2.5 py-1.5 border border-slate-200 text-slate-600 rounded-lg text-xs font-medium hover:bg-slate-50"
          >
            <RotateCcw className="w-3.5 h-3.5" />
            Reset
          </button>
          <button
            type="button"
            onClick={() => {
              setBanner(null);
              setIsAddOpen(true);
            }}
            className="inline-flex items-center gap-1.5 px-3.5 py-1.5 bg-emerald-600 text-white rounded-lg text-xs font-semibold hover:bg-emerald-700 shadow-xs"
          >
            <Plus className="w-3.5 h-3.5" />
            Add Adjustment
          </button>
        </div>
      </form>

      {/* Register Table */}
      <div className="rounded-xl border border-slate-200 bg-white shadow-xs overflow-hidden">
        <div className="overflow-x-auto">
          <table className="w-full text-left border-collapse">
            <thead className="bg-slate-50 border-b border-slate-200 text-[11px] font-bold text-slate-600 uppercase">
              <tr>
                <th className="px-4 py-3">Voucher #</th>
                <th className="px-4 py-3">Date</th>
                <th className="px-4 py-3">Customer</th>
                <th className="px-4 py-3">Adjustment Type</th>
                <th className="px-4 py-3 text-right">Amount (₹)</th>
                <th className="px-4 py-3">Narration</th>
                <th className="px-4 py-3">Posted By</th>
                <th className="px-4 py-3">Status</th>
                <th className="px-4 py-3">Reversal Ref</th>
                <th className="px-4 py-3 text-right">Action</th>
              </tr>
            </thead>
            <tbody className="divide-y divide-slate-100 text-xs">
              {initialRows.length === 0 ? (
                <tr>
                  <td colSpan={10} className="px-4 py-12 text-center text-slate-500">
                    No customer ledger adjustments found matching the selected filters.
                  </td>
                </tr>
              ) : (
                initialRows.map((row) => (
                  <tr key={row.id} className="hover:bg-slate-50/80">
                    <td className="px-4 py-3 font-mono font-semibold text-slate-900 whitespace-nowrap">
                      {row.voucher_number}
                      {row.reference_number && (
                        <div className="text-[10px] font-normal text-slate-500">
                          Ref: {row.reference_number}
                        </div>
                      )}
                    </td>
                    <td className="px-4 py-3 whitespace-nowrap text-slate-700">
                      {row.adjustment_date}
                    </td>
                    <td className="px-4 py-3">
                      <Link
                        href={`/customers/${row.customer_id}`}
                        className="font-semibold text-slate-900 hover:text-emerald-700 hover:underline inline-flex items-center gap-1"
                      >
                        {row.customer_name}
                        <ExternalLink className="w-3 h-3 text-slate-400" />
                      </Link>
                      {row.customer_company && (
                        <div className="text-[11px] text-slate-500">{row.customer_company}</div>
                      )}
                    </td>
                    <td className="px-4 py-3 whitespace-nowrap">
                      {row.is_reversal ? (
                        <span className="inline-flex items-center px-2 py-0.5 rounded text-[10px] font-semibold bg-rose-100 text-rose-800 border border-rose-200">
                          Reversal ({row.adjustment_type})
                        </span>
                      ) : row.adjustment_type === "CREDIT" ? (
                        <span className="inline-flex items-center px-2 py-0.5 rounded text-[10px] font-semibold bg-emerald-100 text-emerald-800 border border-emerald-200">
                          Credit Adjustment / Discount
                        </span>
                      ) : (
                        <span className="inline-flex items-center px-2 py-0.5 rounded text-[10px] font-semibold bg-orange-100 text-orange-800 border border-orange-200">
                          Debit Adjustment
                        </span>
                      )}
                    </td>
                    <td
                      className={`px-4 py-3 text-right font-mono font-bold whitespace-nowrap ${
                        row.adjustment_type === "CREDIT" ? "text-emerald-800" : "text-orange-800"
                      }`}
                    >
                      {row.adjustment_type === "CREDIT" ? "−" : "+"}
                      {formatINR(row.amount)}
                    </td>
                    <td className="px-4 py-3 max-w-xs text-slate-700">
                      <div className="line-clamp-2" title={row.narration}>
                        {row.narration}
                      </div>
                    </td>
                    <td className="px-4 py-3 whitespace-nowrap text-slate-600">
                      <div>{row.posted_by_name}</div>
                      <div className="text-[10px] text-slate-400">
                        {new Date(row.posted_at).toLocaleString()}
                      </div>
                    </td>
                    <td className="px-4 py-3 whitespace-nowrap">
                      {row.status === "REVERSED" ? (
                        <span className="inline-flex items-center px-2 py-0.5 rounded-full text-[10px] font-bold bg-slate-200 text-slate-700">
                          REVERSED
                        </span>
                      ) : (
                        <span className="inline-flex items-center px-2 py-0.5 rounded-full text-[10px] font-bold bg-emerald-100 text-emerald-800">
                          POSTED
                        </span>
                      )}
                    </td>
                    <td className="px-4 py-3 font-mono text-[11px] whitespace-nowrap">
                      {row.reversed_by_voucher_number ? (
                        <span className="text-rose-700" title="Reversed by">
                          Rev by: {row.reversed_by_voucher_number}
                        </span>
                      ) : row.reverses_voucher_number ? (
                        <span className="text-slate-600" title="Original voucher reversed">
                          Orig: {row.reverses_voucher_number}
                        </span>
                      ) : (
                        <span className="text-slate-400">—</span>
                      )}
                    </td>
                    <td className="px-4 py-3 text-right whitespace-nowrap">
                      <div className="inline-flex items-center gap-1.5 justify-end">
                        <button
                          type="button"
                          onClick={() => handleDownloadPdf(row.id)}
                          disabled={downloadingId === row.id}
                          className="inline-flex items-center gap-1 px-2 py-1 rounded-lg border border-slate-200 bg-white text-slate-700 hover:bg-slate-50 text-[11px] font-semibold disabled:opacity-50"
                          title="Download Printable Voucher PDF"
                        >
                          {downloadingId === row.id ? (
                            <Loader2 className="w-3 h-3 animate-spin" />
                          ) : (
                            <FileText className="w-3 h-3" />
                          )}
                          PDF
                        </button>
                        {!row.is_reversal && row.status === "POSTED" && (
                          <button
                            type="button"
                            onClick={() => setReversalTarget(row)}
                            className="inline-flex items-center gap-1 px-2.5 py-1 rounded-lg border border-rose-200 bg-rose-50 text-rose-700 hover:bg-rose-100 text-[11px] font-semibold"
                          >
                            <RotateCcw className="w-3 h-3" />
                            Reverse
                          </button>
                        )}
                      </div>
                    </td>
                  </tr>
                ))
              )}
            </tbody>
          </table>
        </div>
      </div>

      <LedgerAdjustmentModal
        isOpen={isAddOpen}
        onClose={() => setIsAddOpen(false)}
        onSuccess={(res: PostLedgerAdjustmentResult) => {
          const verb = res.already_posted ? "already posted" : "posted successfully";
          setBanner(
            `Voucher ${res.voucher_number} (${
              res.adjustment_type === "CREDIT"
                ? "Credit Adjustment / Discount"
                : "Debit Adjustment"
            } of ${formatINR(res.amount)}) ${verb}.`
          );
          router.refresh();
        }}
      />

      <ReverseAdjustmentModal
        isOpen={Boolean(reversalTarget)}
        onClose={() => setReversalTarget(null)}
        adjustment={
          reversalTarget
            ? {
                id: reversalTarget.id,
                voucher_number: reversalTarget.voucher_number,
                customer_name: reversalTarget.customer_name,
                adjustment_type: reversalTarget.adjustment_type,
                amount: reversalTarget.amount,
                adjustment_date: reversalTarget.adjustment_date,
                narration: reversalTarget.narration,
              }
            : null
        }
        onSuccess={(res: ReverseLedgerAdjustmentResult) => {
          setBanner(
            `Reversal ${res.reversal_voucher_number} posted for ${res.original_voucher_number} (${formatINR(
              res.amount
            )}).`
          );
          router.refresh();
        }}
      />
    </div>
  );
}
