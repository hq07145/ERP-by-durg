import { redirect } from "next/navigation";
import { getAuthContext } from "@/lib/auth/context";
import {
  listCustomerLedgerAdjustmentsAction,
  getAdjustmentCustomerOptionsAction,
} from "@/lib/ledger-adjustments/actions";
import { AdjustmentRegisterClient } from "@/components/ledger-adjustments/adjustment-register-client";
import type {
  LedgerAdjustmentStatus,
  LedgerAdjustmentType,
} from "@/types/ledger-adjustments";

export const dynamic = "force-dynamic";

export const metadata = {
  title: "Customer Ledger Adjustments - Super Admin Register",
};

interface PageProps {
  searchParams: Promise<{
    customerId?: string;
    startDate?: string;
    endDate?: string;
    adjustmentType?: string;
    status?: string;
  }>;
}

export default async function LedgerAdjustmentsPage({ searchParams }: PageProps) {
  const context = await getAuthContext();
  if (!context) redirect("/login?error=account_unavailable");

  // Strict Super Admin Only access
  if (context.roleKey !== "super_admin") {
    redirect("/dashboard?error=forbidden");
  }

  const params = await searchParams;
  const customerId = params.customerId || undefined;
  const startDate = params.startDate || undefined;
  const endDate = params.endDate || undefined;
  const adjustmentType =
    params.adjustmentType === "CREDIT" || params.adjustmentType === "DEBIT"
      ? (params.adjustmentType as LedgerAdjustmentType)
      : undefined;
  const status =
    params.status === "POSTED" || params.status === "REVERSED"
      ? (params.status as LedgerAdjustmentStatus)
      : undefined;

  const [listRes, customersRes] = await Promise.all([
    listCustomerLedgerAdjustmentsAction({
      customerId,
      startDate,
      endDate,
      adjustmentType,
      status,
      limit: 500,
      offset: 0,
    }),
    getAdjustmentCustomerOptionsAction(),
  ]);

  return (
    <div className="max-w-7xl mx-auto space-y-6">
      <div className="border-b border-slate-200 pb-4">
        <p className="text-xs font-semibold uppercase tracking-wider text-emerald-700">
          Super Admin Financial Control
        </p>
        <h1 className="text-2xl font-bold tracking-tight text-slate-900 mt-0.5">
          Customer Ledger Adjustments Register
        </h1>
        <p className="text-xs text-slate-500 mt-1">
          Post immutable credit adjustments / discounts and debit adjustments directly to the
          customer ledger. Corrections require a reversal voucher.
        </p>
      </div>

      <AdjustmentRegisterClient
        initialRows={listRes.ok ? listRes.data.rows : []}
        initialError={listRes.ok ? null : listRes.message}
        customers={customersRes.ok ? customersRes.data : []}
        initialFilters={{
          customerId: customerId || "",
          startDate: startDate || "",
          endDate: endDate || "",
          adjustmentType: adjustmentType || "",
          status: status || "",
        }}
      />
    </div>
  );
}
