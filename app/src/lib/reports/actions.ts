"use server";

import { redirect } from "next/navigation";
import { getAuthContext } from "@/lib/auth/context";
import { hasPermission } from "@/lib/permissions/authorization";
import { createServerSupabaseClient } from "@/lib/supabase/server";
import type {
  ReportType,
  ExportFormat,
  ReportFilters,
  SalesReportFilters,
  OrdersReportFilters,
  PaymentsReportFilters,
  CustomerDueReportFilters,
  ExpensesReportFilters,
  ProfitReportFilters,
  ProductionReportFilters,
  InventoryReportFilters,
  DeliveryReportFilters,
  ReturnsReportFilters,
  SalesReportRow,
  OrdersReportRow,
  PaymentsReportRow,
  CustomerDueReportRow,
  InvoicePendingDueRow,
  ExpensesReportRow,
  ProfitReportRow,
  ProductionReportRow,
  InventoryReportRow,
  DeliveryReportRow,
  GoodsReturnReportRow,
  ReportRow,
  DistrictSalesSummaryItem,
} from "@/types/reports";
import { REPORT_CONFIGS } from "@/types/reports";
import { getProductQualityStandard, QUALITY_STANDARDS } from "@/types/product";
import {
  resolveFinancialDateRange,
  getProfitByPeriodFinancials,
  clampAsOfDateToTodayIST,
} from "@/lib/financials/service";
import { calculateReportTotals } from "@/lib/reports/totals";
import {
  matchesDistrict,
  resolveDistrictDisplayName,
  getIndianDistrictsDropdownOptions,
} from "@/lib/reports/indian-districts";
import {
  formatLedgerDate,
  formatIndianCurrency,
  generateLedgerPDF,
  generateLedgerExcel,
  generateLedgerCSV,
  generateSalesLedgerPDF,
  generateSalesLedgerExcel,
  generateSalesLedgerCSV,
  generateOperationalPDF,
  generateOperationalExcel,
  generateOperationalCSV,
  generateCustomerOutstandingReportPDF,
  generateCustomerOutstandingReportExcel,
  generateCustomerOutstandingReportCSV,
  type CustomerOutstandingReportData,
  formatINR,
  generateStateWiseGstCSV,
  generateStateWiseGstExcel,
  generateStateWiseGstPDF,
  generateSaleDetailsProductWiseCSV,
  generateSaleDetailsProductWiseExcel,
  generateSaleDetailsProductWisePDF,
  generateDetailedSalesCSV,
  generateDetailedSalesExcel,
  generateDetailedSalesPDF,
  generateDetailedSalesTableCSV,
  generateDetailedSalesTableXLSX,
  generateDetailedSalesTablePDF,
  type DetailedSalesTableData,
  type SaleDetailsProductWiseData,
  type LedgerEntryRow,
  type LedgerReportData,
  type OperationalReportData,
} from "@/lib/reports/ledger-formatter";

// ============================================
// HELPER: Resolve date range
// ============================================

function resolveDateRange(filters: ReportFilters): { startDate: string | null; endDate: string | null } {
  if ((filters.dateRange as string) === "all" || (filters as any).isAllTime || ((filters as any).isLedgerStatement && !filters.startDate && !filters.endDate)) {
    return { startDate: null, endDate: null };
  }
  const effectiveRange = filters.dateRange || (!filters.startDate && !filters.endDate ? "this_month" : undefined);
  return resolveFinancialDateRange({
    dateRange: effectiveRange,
    customStartDate: filters.startDate,
    customEndDate: filters.endDate,
  });
}

// ============================================
// AUDIT LOG HELPER
// ============================================

async function auditExport(
  context: Awaited<ReturnType<typeof getAuthContext>>,
  reportType: ReportType,
  filters: ReportFilters,
  format: ExportFormat,
  rowCount: number
) {
  if (!context) return;
  const supabase = await createServerSupabaseClient();
  if (!supabase) return;

  try {
    const { error } = await supabase.rpc("audit_export", {
      p_business_id: context.user.business_id,
      p_user_id: context.user.id,
      p_report_type: reportType,
      p_filters: filters as any,
      p_format: format,
      p_row_count: rowCount,
    });
    if (error) {
      console.warn("audit_export RPC warning, attempting direct insert:", error.message);
      await supabase.from("export_audit_log").insert({
        business_id: context.user.business_id,
        user_id: context.user.id,
        report_type: reportType,
        filters: filters as any,
        format,
        row_count: rowCount,
      });
    }
  } catch (err) {
    console.error("Failed to audit report export:", err);
  }
}

// ============================================
// FORMULA INJECTION SAFE EXPORT HELPERS
// ============================================

/**
 * Sanitizes a cell value to prevent CSV Formula Injection.
 * Prefixes strings starting with dangerous characters (=, +, -, @, \t, \r) with a single quote.
 */
function sanitizeCsvValue(val: any): string {
  if (val === null || val === undefined) return "";
  let str = String(val);

  // If numeric or clean number, don't prefix with quote unless starting with formula signs
  const isNumeric = typeof val === "number" || (!isNaN(Number(str)) && !str.startsWith("=") && !str.startsWith("@"));

  if (!isNumeric && /^[=+\-@\t\r]/.test(str)) {
    str = `'` + str;
  }

  if (str.includes(",") || str.includes('"') || str.includes("\n") || str.includes("\r")) {
    return `"${str.replace(/"/g, '""')}"`;
  }
  return str;
}

function toCSV(headers: string[], rows: any[][], totals?: any[]): string {
  // Prepend UTF-8 BOM so Excel opens currency symbols (₹) and non-ASCII chars cleanly
  const BOM = "\uFEFF";
  const headerLine = headers.map(sanitizeCsvValue).join(",");
  const dataLines = rows.map((row) => row.map(sanitizeCsvValue).join(",")).join("\n");

  let result = BOM + headerLine + "\n" + dataLines;
  if (totals && totals.length > 0) {
    const totalsLine = totals.map(sanitizeCsvValue).join(",");
    result += "\n" + totalsLine;
  }
  return result;
}

/**
 * Sanitizes a cell value for HTML Excel exports.
 */
function sanitizeExcelValue(val: any): string {
  if (val === null || val === undefined) return "";
  let str = String(val);

  const isNumeric = typeof val === "number" || (!isNaN(Number(str)) && !str.startsWith("=") && !str.startsWith("@"));
  if (!isNumeric && /^[=+\-@\t\r]/.test(str)) {
    str = `'` + str;
  }

  return str
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

function toExcel(headers: string[], rows: any[][], title: string, totals?: any[]): string {
  const BOM = "\uFEFF";
  let html = `${BOM}<html xmlns:o="urn:schemas-microsoft-com:office:office" xmlns:x="urn:schemas-microsoft-com:office:excel" xmlns="http://www.w3.org/TR/REC-html40">
<head>
  <meta charset="UTF-8">
  <!--[if gte mso 9]>
  <xml>
    <x:ExcelWorkbook>
      <x:ExcelWorksheets>
        <x:ExcelWorksheet>
          <x:Name>${sanitizeExcelValue(title)}</x:Name>
          <x:WorksheetOptions><x:DisplayGridlines/></x:WorksheetOptions>
        </x:ExcelWorksheet>
      </x:ExcelWorksheets>
    </x:ExcelWorkbook>
  </xml>
  <![endif]-->
  <style>
    th { background-color: #2563eb; color: #ffffff; font-weight: bold; text-align: left; padding: 6px; }
    td { padding: 4px; border: 1px solid #e5e7eb; }
    .totals { background-color: #f3f4f6; font-weight: bold; }
  </style>
</head>
<body>
  <h2>${sanitizeExcelValue(title)}</h2>
  <p>Generated: ${new Date().toLocaleString()}</p>
  <table border="1">
    <thead>
      <tr>${headers.map((h) => `<th>${sanitizeExcelValue(h)}</th>`).join("")}</tr>
    </thead>
    <tbody>`;

  for (const row of rows) {
    html += `<tr>${row.map((v) => `<td>${sanitizeExcelValue(v)}</td>`).join("")}</tr>`;
  }

  if (totals && totals.length > 0) {
    html += `<tr class="totals">${totals.map((v) => `<td>${sanitizeExcelValue(v)}</td>`).join("")}</tr>`;
  }

  html += `</tbody></table></body></html>`;
  return html;
}

/**
 * Generates a valid standard PDF 1.4 document in A4 Landscape.
 * Returns base64 encoded string safe for Next.js Server Action serialization.
 */
function toPDF(headers: string[], rows: any[][], title: string, totals?: any[]): string {
  const pageWidth = 842;
  const pageHeight = 595;
  const margin = 30;
  const usableWidth = pageWidth - margin * 2;
  const colCount = headers.length;
  const colWidth = usableWidth / colCount;
  const rowHeight = 16;
  const headerHeight = 20;
  const topMargin = 70;
  const bottomMargin = 40;
  const maxRowsPerPage = Math.floor((pageHeight - topMargin - bottomMargin - headerHeight) / rowHeight);

  const escapePdf = (str: any) =>
    String(str ?? "")
      .replace(/₹/g, "INR ")
      .slice(0, 30)
      .replace(/[()\\\\]/g, "\\$&");

  const allRows = [...rows];
  if (totals) allRows.push(totals);

  const pages: string[] = [];
  let rowIndex = 0;
  const totalPagesCount = Math.max(1, Math.ceil(allRows.length / maxRowsPerPage));
  let pageNum = 1;

  while (rowIndex < allRows.length || (rowIndex === 0 && allRows.length === 0)) {
    const pageRows = allRows.slice(rowIndex, rowIndex + maxRowsPerPage);
    rowIndex += maxRowsPerPage;

    let s = "";
    // Document Title
    s += "BT /F1 13 Tf " + margin + " " + (pageHeight - 35) + " Td (" + escapePdf(title) + ") Tj ET\n";
    s +=
      "BT /F2 8 Tf " +
      margin +
      " " +
      (pageHeight - 48) +
      " Td (Generated: " +
      new Date().toISOString().replace("T", " ").slice(0, 19) +
      " UTC | Page " +
      pageNum +
      " of " +
      totalPagesCount +
      ") Tj ET\n";

    // Table Header Box
    const tableTop = pageHeight - topMargin;
    s += "0.92 0.94 0.98 rg " + margin + " " + (tableTop - headerHeight) + " " + usableWidth + " " + headerHeight + " re f\n";
    s += "0.7 0.75 0.85 RG 0.75 w " + margin + " " + (tableTop - headerHeight) + " " + usableWidth + " " + headerHeight + " re S\n";

    // Header Text
    headers.forEach((h, i) => {
      const x = margin + i * colWidth + 4;
      const y = tableTop - 13;
      s += "0.1 0.15 0.3 rg BT /F1 7.5 Tf " + x + " " + y + " Td (" + escapePdf(h) + ") Tj ET\n";
    });

    // Row Data
    pageRows.forEach((r, idx) => {
      const isTotalsRow = totals && rowIndex >= allRows.length && idx === pageRows.length - 1;
      const y = tableTop - headerHeight - (idx + 1) * rowHeight;

      if (isTotalsRow) {
        s += "0.9 0.92 0.96 rg " + margin + " " + y + " " + usableWidth + " " + rowHeight + " re f\n";
        s += "0.4 0.5 0.7 RG 1 w " + margin + " " + (y + rowHeight) + " m " + (margin + usableWidth) + " " + (y + rowHeight) + " l S\n";
      } else if (idx % 2 === 1) {
        s += "0.98 0.98 0.99 rg " + margin + " " + y + " " + usableWidth + " " + rowHeight + " re f\n";
      }

      r.forEach((cell, cIdx) => {
        const x = margin + cIdx * colWidth + 4;
        const fontName = isTotalsRow ? "/F1" : "/F2";
        const fontSize = isTotalsRow ? "7.5" : "7";
        s += "0.1 0.1 0.1 rg BT " + fontName + " " + fontSize + " Tf " + x + " " + (y + 4) + " Td (" + escapePdf(cell) + ") Tj ET\n";
      });

      // Bottom border line
      s += "0.88 0.88 0.9 RG 0.5 w " + margin + " " + y + " m " + (margin + usableWidth) + " " + y + " l S\n";
    });

    pages.push(s);
    pageNum++;
  }

  let out = "%PDF-1.4\n";
  const offsets: number[] = [];
  let objCount = 1;
  const catalogObj = objCount++;
  const pagesObj = objCount++;
  const font1Obj = objCount++;
  const font2Obj = objCount++;

  const pageIds: number[] = [];
  const contentIds: number[] = [];
  for (let i = 0; i < pages.length; i++) {
    pageIds.push(objCount++);
    contentIds.push(objCount++);
  }

  function addObj(id: number, content: string) {
    offsets[id] = Buffer.byteLength(out, "utf8");
    out += id + " 0 obj\n" + content + "\nendobj\n";
  }

  addObj(catalogObj, "<< /Type /Catalog /Pages " + pagesObj + " 0 R >>");
  addObj(
    pagesObj,
    "<< /Type /Pages /Kids [" + pageIds.map((id) => id + " 0 R").join(" ") + "] /Count " + pages.length + " >>"
  );
  addObj(font1Obj, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold >>");
  addObj(font2Obj, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>");

  for (let i = 0; i < pages.length; i++) {
    addObj(
      pageIds[i],
      "<< /Type /Page /Parent " +
        pagesObj +
        " 0 R /MediaBox [0 0 " +
        pageWidth +
        " " +
        pageHeight +
        "] /Contents " +
        contentIds[i] +
        " 0 R /Resources << /Font << /F1 " +
        font1Obj +
        " 0 R /F2 " +
        font2Obj +
        " 0 R >> >> >>"
    );
    addObj(contentIds[i], "<< /Length " + Buffer.byteLength(pages[i], "utf8") + " >>\nstream\n" + pages[i] + "endstream");
  }

  const xrefOffset = Buffer.byteLength(out, "utf8");
  out += "xref\n0 " + objCount + "\n0000000000 65535 f \n";
  for (let i = 1; i < objCount; i++) {
    out += String(offsets[i]).padStart(10, "0") + " 00000 n \n";
  }
  out += "trailer\n<< /Size " + objCount + " /Root " + catalogObj + " 0 R >>\nstartxref\n" + xrefOffset + "\n%%EOF";

  return Buffer.from(out, "utf8").toString("base64");
}

function toSalesExcel(
  districtHeaders: string[],
  districtRows: any[][],
  districtTotals: any[],
  detailHeaders: string[],
  detailRows: any[][],
  detailTotals: any[] | undefined,
  title: string
): string {
  const BOM = "\uFEFF";
  let html = `${BOM}<html xmlns:o="urn:schemas-microsoft-com:office:office" xmlns:x="urn:schemas-microsoft-com:office:excel" xmlns="http://www.w3.org/TR/REC-html40">
<head>
  <meta charset="UTF-8">
  <style>
    body { font-family: Calibri, sans-serif; }
    h2 { color: #0F172A; }
    h3 { color: #0F766E; margin-top: 24px; margin-bottom: 8px; }
    table { border-collapse: collapse; margin-bottom: 30px; width: 100%; }
    th { background-color: #0F766E; color: #ffffff; font-weight: bold; text-align: left; padding: 6px 10px; border: 1px solid #cbd5e1; }
    td { padding: 5px 10px; border: 1px solid #e2e8f0; }
    .alt { background-color: #f8fafc; }
    .totals { background-color: #e2e8f0; font-weight: bold; }
  </style>
</head>
<body>
  <h2>${sanitizeExcelValue(title)}</h2>
  <p>Generated: ${new Date().toISOString().replace("T", " ").slice(0, 19)} UTC</p>
  
  <h3>District-Wise Sales Summary</h3>
  <table border="1">
    <thead>
      <tr>${districtHeaders.map((h) => `<th>${sanitizeExcelValue(h)}</th>`).join("")}</tr>
    </thead>
    <tbody>
      ${districtRows
        .map(
          (row, idx) =>
            `<tr class="${idx % 2 === 1 ? "alt" : ""}">${row
              .map((v) => `<td>${sanitizeExcelValue(v)}</td>`)
              .join("")}</tr>`
        )
        .join("")}
      <tr class="totals">${districtTotals.map((v) => `<td>${sanitizeExcelValue(v)}</td>`).join("")}</tr>
    </tbody>
  </table>

  <h3>Detailed Sales Transactions</h3>
  <table border="1">
    <thead>
      <tr>${detailHeaders.map((h) => `<th>${sanitizeExcelValue(h)}</th>`).join("")}</tr>
    </thead>
    <tbody>
      ${detailRows
        .map(
          (row, idx) =>
            `<tr class="${idx % 2 === 1 ? "alt" : ""}">${row
              .map((v) => `<td>${sanitizeExcelValue(v)}</td>`)
              .join("")}</tr>`
        )
        .join("")}
      ${
        detailTotals && detailTotals.length > 0
          ? `<tr class="totals">${detailTotals.map((v) => `<td>${sanitizeExcelValue(v)}</td>`).join("")}</tr>`
          : ""
      }
    </tbody>
  </table>
</body>
</html>`;
  return html;
}

function toSalesPDF(
  districtHeaders: string[],
  districtRows: any[][],
  districtTotals: any[],
  detailHeaders: string[],
  detailRows: any[][],
  detailTotals: any[] | undefined,
  title: string
): string {
  const pageWidth = 842;
  const pageHeight = 595;
  const margin = 25;
  const usableWidth = pageWidth - margin * 2;

  const escapePdf = (str: any) =>
    String(str ?? "")
      .replace(/₹/g, "INR ")
      .slice(0, 32)
      .replace(/[()\\\\]/g, "\\$&");

  const pages: string[] = [];

  // PAGE 1: DISTRICT-WISE SALES SUMMARY
  {
    let s = "";
    s += "BT /F1 14 Tf " + margin + " " + (pageHeight - 35) + " Td (" + escapePdf(title) + ") Tj ET\n";
    s +=
      "BT /F2 8 Tf " +
      margin +
      " " +
      (pageHeight - 48) +
      " Td (Generated: " +
      new Date().toISOString().replace("T", " ").slice(0, 19) +
      " UTC | Section 1: District-Wise Sales Summary) Tj ET\n";

    s += "BT /F1 10.5 Tf " + margin + " " + (pageHeight - 68) + " Td (1. District-Wise Sales Summary) Tj ET\n";

    const tableTop = pageHeight - 78;
    const headerHeight = 20;
    const rowHeight = 17;
    const colCount = districtHeaders.length;
    const colWidth = usableWidth / colCount;

    s += "0.06 0.46 0.43 rg " + margin + " " + (tableTop - headerHeight) + " " + usableWidth + " " + headerHeight + " re f\n";
    s += "0.05 0.40 0.37 RG 1 w " + margin + " " + (tableTop - headerHeight) + " " + usableWidth + " " + headerHeight + " re S\n";

    districtHeaders.forEach((h, i) => {
      const x = margin + i * colWidth + 4;
      const y = tableTop - 13;
      s += "1 1 1 rg BT /F1 7.5 Tf " + x + " " + y + " Td (" + escapePdf(h) + ") Tj ET\n";
    });

    const allDistRows = [...districtRows, districtTotals];
    allDistRows.forEach((r, idx) => {
      const isTotalsRow = idx === allDistRows.length - 1;
      const y = tableTop - headerHeight - (idx + 1) * rowHeight;

      if (isTotalsRow) {
        s += "0.9 0.94 0.96 rg " + margin + " " + y + " " + usableWidth + " " + rowHeight + " re f\n";
        s += "0.06 0.46 0.43 RG 1 w " + margin + " " + (y + rowHeight) + " m " + (margin + usableWidth) + " " + (y + rowHeight) + " l S\n";
      } else if (idx % 2 === 1) {
        s += "0.98 0.98 0.99 rg " + margin + " " + y + " " + usableWidth + " " + rowHeight + " re f\n";
      }

      r.forEach((cell, cIdx) => {
        const x = margin + cIdx * colWidth + 4;
        const fontName = isTotalsRow ? "/F1" : "/F2";
        const fontSize = isTotalsRow ? "7.5" : "7";
        const fontColor = isTotalsRow ? "0.06 0.46 0.43" : "0.1 0.1 0.1";
        s += fontColor + " rg BT " + fontName + " " + fontSize + " Tf " + x + " " + (y + 4) + " Td (" + escapePdf(cell) + ") Tj ET\n";
      });

      s += "0.88 0.88 0.9 RG 0.5 w " + margin + " " + y + " m " + (margin + usableWidth) + " " + y + " l S\n";
    });

    pages.push(s);
  }

  // PAGES 2+: DETAILED SALES TRANSACTIONS
  {
    const headerHeight = 20;
    const rowHeight = 15;
    const topMargin = 70;
    const bottomMargin = 40;
    const maxRowsPerPage = Math.floor((pageHeight - topMargin - bottomMargin - headerHeight) / rowHeight);

    const allDetailRows = [...detailRows];
    if (detailTotals) allDetailRows.push(detailTotals);

    const colCount = detailHeaders.length;
    const colWidth = usableWidth / colCount;

    let rowIndex = 0;
    const totalDetailPages = Math.max(1, Math.ceil(allDetailRows.length / maxRowsPerPage));
    let detailPageNum = 1;

    while (rowIndex < allDetailRows.length || (rowIndex === 0 && allDetailRows.length === 0)) {
      const pageRows = allDetailRows.slice(rowIndex, rowIndex + maxRowsPerPage);
      rowIndex += maxRowsPerPage;

      let s = "";
      s += "BT /F1 13 Tf " + margin + " " + (pageHeight - 35) + " Td (" + escapePdf(title) + ") Tj ET\n";
      s +=
        "BT /F2 8 Tf " +
        margin +
        " " +
        (pageHeight - 48) +
        " Td (Section 2: Detailed Sales Transactions | Detail Page " +
        detailPageNum +
        " of " +
        totalDetailPages +
        ") Tj ET\n";

      const tableTop = pageHeight - topMargin;
      s += "0.92 0.94 0.98 rg " + margin + " " + (tableTop - headerHeight) + " " + usableWidth + " " + headerHeight + " re f\n";
      s += "0.7 0.75 0.85 RG 0.75 w " + margin + " " + (tableTop - headerHeight) + " " + usableWidth + " " + headerHeight + " re S\n";

      detailHeaders.forEach((h, i) => {
        const x = margin + i * colWidth + 2;
        const y = tableTop - 13;
        s += "0.1 0.15 0.3 rg BT /F1 6.5 Tf " + x + " " + y + " Td (" + escapePdf(h) + ") Tj ET\n";
      });

      pageRows.forEach((r, idx) => {
        const isTotalsRow = detailTotals && rowIndex >= allDetailRows.length && idx === pageRows.length - 1;
        const y = tableTop - headerHeight - (idx + 1) * rowHeight;

        if (isTotalsRow) {
          s += "0.9 0.92 0.96 rg " + margin + " " + y + " " + usableWidth + " " + rowHeight + " re f\n";
          s += "0.4 0.5 0.7 RG 1 w " + margin + " " + (y + rowHeight) + " m " + (margin + usableWidth) + " " + (y + rowHeight) + " l S\n";
        } else if (idx % 2 === 1) {
          s += "0.98 0.98 0.99 rg " + margin + " " + y + " " + usableWidth + " " + rowHeight + " re f\n";
        }

        r.forEach((cell, cIdx) => {
          const x = margin + cIdx * colWidth + 2;
          const fontName = isTotalsRow ? "/F1" : "/F2";
          const fontSize = isTotalsRow ? "6.5" : "6";
          s += "0.1 0.1 0.1 rg BT " + fontName + " " + fontSize + " Tf " + x + " " + (y + 3) + " Td (" + escapePdf(cell) + ") Tj ET\n";
        });

        s += "0.88 0.88 0.9 RG 0.5 w " + margin + " " + y + " m " + (margin + usableWidth) + " " + y + " l S\n";
      });

      pages.push(s);
      detailPageNum++;
    }
  }

  let out = "%PDF-1.4\n";
  const offsets: number[] = [];
  let objCount = 1;
  const catalogObj = objCount++;
  const pagesObj = objCount++;
  const font1Obj = objCount++;
  const font2Obj = objCount++;

  const pageIds: number[] = [];
  const contentIds: number[] = [];
  for (let i = 0; i < pages.length; i++) {
    pageIds.push(objCount++);
    contentIds.push(objCount++);
  }

  function addObj(id: number, content: string) {
    offsets[id] = Buffer.byteLength(out, "utf8");
    out += id + " 0 obj\n" + content + "\nendobj\n";
  }

  addObj(catalogObj, "<< /Type /Catalog /Pages " + pagesObj + " 0 R >>");
  addObj(
    pagesObj,
    "<< /Type /Pages /Kids [" + pageIds.map((id) => id + " 0 R").join(" ") + "] /Count " + pages.length + " >>"
  );
  addObj(font1Obj, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold >>");
  addObj(font2Obj, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>");

  for (let i = 0; i < pages.length; i++) {
    addObj(
      pageIds[i],
      "<< /Type /Page /Parent " +
        pagesObj +
        " 0 R /MediaBox [0 0 " +
        pageWidth +
        " " +
        pageHeight +
        "] /Contents " +
        contentIds[i] +
        " 0 R /Resources << /Font << /F1 " +
        font1Obj +
        " 0 R /F2 " +
        font2Obj +
        " 0 R >> >> >>"
    );
    addObj(contentIds[i], "<< /Length " + Buffer.byteLength(pages[i], "utf8") + " >>\nstream\n" + pages[i] + "endstream");
  }

  const xrefOffset = Buffer.byteLength(out, "utf8");
  out += "xref\n0 " + objCount + "\n0000000000 65535 f \n";
  for (let i = 1; i < objCount; i++) {
    out += String(offsets[i]).padStart(10, "0") + " 00000 n \n";
  }
  out += "trailer\n<< /Size " + objCount + " /Root " + catalogObj + " 0 R >>\nstartxref\n" + xrefOffset + "\n%%EOF";

  return Buffer.from(out, "utf8").toString("base64");
}

// ============================================
// REPORT DATA FETCHING (QUERIES)
// ============================================

interface CustomerAddressQueryResult {
  district?: string | null;
  state?: string | null;
  address_type?: string;
}

interface CustomerQueryResult {
  id: string;
  name: string;
  company_name: string | null;
  phone: string | null;
  email: string | null;
  customer_addresses?: CustomerAddressQueryResult[] | null;
}

interface ProductQueryResult {
  id: string;
  name: string;
  sku: string | null;
  quality_standard?: string | null;
  qty_is_4985?: number | null;
  qty_is_12786?: number | null;
  qty_is_13487?: number | null;
  qty_is_13488?: number | null;
  qty_is_12785?: number | null;
}

interface OrderItemQueryResult {
  id: string;
  product_id: string;
  product_name?: string | null;
  quality_standard?: string | null;
  quantity: number;
  qty_is_4985?: number | null;
  qty_is_12786?: number | null;
  qty_is_13487?: number | null;
  qty_is_13488?: number | null;
  qty_is_12785?: number | null;
  unit_price: number;
  discount_rate: number;
  tax_rate: number;
  line_total: number;
  taxable_amount?: number | null;
  cgst_amount?: number | null;
  sgst_amount?: number | null;
  igst_amount?: number | null;
  product: ProductQueryResult | null;
}

interface OrderQueryResult {
  id: string;
  order_number: string;
  order_date: string;
  status: string;
  subtotal: number;
  discount_amount: number;
  tax_amount: number;
  cgst_amount?: number;
  sgst_amount?: number;
  igst_amount?: number;
  tax_type?: string;
  total_amount: number;
  paid_amount: number;
  due_amount: number;
  district?: string | null;
  place_of_supply?: string | null;
  customer_gstin?: string | null;
  business_gstin?: string | null;
  earliest_delivery_date: string | null;
  latest_delivery_date: string | null;
  expected_delivery_date: string | null;
  delivery_status: string;
  customer: CustomerQueryResult | null;
  items: OrderItemQueryResult[] | null;
}

interface OrderSimpleQueryResult {
  id: string;
  order_number: string;
  order_date: string;
  priority: string;
  status: string;
  subtotal: number;
  discount_amount: number;
  tax_amount: number;
  cgst_amount?: number;
  sgst_amount?: number;
  igst_amount?: number;
  tax_type?: string;
  total_amount: number;
  paid_amount: number;
  due_amount: number;
  earliest_delivery_date: string | null;
  latest_delivery_date: string | null;
  expected_delivery_date: string | null;
  delivery_status: string;
  customer: CustomerQueryResult | null;
}

interface PaymentQueryResult {
  id: string;
  payment_number: string;
  payment_date: string;
  amount: number;
  payment_method: string;
  reference: string | null;
  status: string;
  notes: string | null;
  customer: CustomerQueryResult | null;
  order: { id: string; order_number: string } | null;
}

interface LedgerEntryQueryResult {
  entry_type: string;
  debit: number | null;
  credit: number | null;
  entry_date: string;
}

interface CustomerWithLedgerQueryResult {
  id: string;
  name: string;
  company_name: string | null;
  phone: string | null;
  email: string | null;
  credit_limit: number;
  payment_terms: string | null;
  ledger: LedgerEntryQueryResult[] | null;
}

interface ExpenseQueryResult {
  id: string;
  category: string;
  amount: number;
  expense_date: string;
  description: string | null;
  reference: string | null;
  status: string;
  created_at: string;
  created_by_user: { name: string } | null;
}

interface ProductionOrderQueryResult {
  id: string;
  order_id: string;
  product_id: string;
  quantity: number;
  status: string;
  priority: string;
  scheduled_start_date: string | null;
  scheduled_end_date: string | null;
  actual_start_date: string | null;
  actual_end_date: string | null;
  created_at: string;
  order: { order_number: string; order_date?: string; customer: { name: string } | null } | null;
  product: { name: string; sku: string | null } | null;
}

interface InventoryQueryResult {
  id: string;
  item_id: string;
  current_stock: number;
  reserved_stock: number;
  available_stock: number;
  raw_material: {
    id: string;
    code: string | null;
    name: string;
    unit: string;
    reorder_level: number;
    min_stock: number;
    purchase_price: number;
  } | null;
}

interface DeliveryQueryResult {
  id: string;
  delivery_number: string;
  order_id: string;
  status: string;
  expected_delivery_date: string | null;
  tracking_number: string | null;
  vehicle: string | null;
  driver: string | null;
  dispatched_at: string | null;
  delivered_at: string | null;
  created_at: string;
  order: { order_number: string; customer: { name: string } | null } | null;
}

// ============================================
// 1. SALES REPORT & DISTRICT SUMMARY
// ============================================

export async function getSalesReportBundle(
  filters: SalesReportFilters,
  limit = 50,
  offset = 0
): Promise<{
  rows: SalesReportRow[];
  totalCount: number;
  summary: DistrictSalesSummaryItem[];
  totals: DistrictSalesSummaryItem;
}> {
  const context = await getAuthContext();
  if (!context) redirect("/login?error=account_unavailable");
  const isAdminOrSuper = context.roleKey === "admin" || context.roleKey === "super_admin";
  if (!isAdminOrSuper) {
    throw new Error("Forbidden: Sales report is restricted to Admin and Super Admin");
  }

  const supabase = await createServerSupabaseClient();
  if (!supabase) throw new Error("Supabase client not available");

  const { startDate, endDate } = resolveDateRange(filters);

  let query = supabase
    .from("orders")
    .select(
      `
      id, order_number, order_date, status, subtotal, discount_amount, tax_amount, cgst_amount, sgst_amount, igst_amount, tax_type, total_amount, paid_amount, due_amount, district, place_of_supply,
      earliest_delivery_date, latest_delivery_date, expected_delivery_date, delivery_status,
      customer:customers!inner(
        id, name, company_name, phone, email,
        customer_addresses(district, state, address_type)
      ),
      items:order_items(
        id, product_id, quantity, unit_price, discount_rate, tax_rate, line_total, taxable_amount, cgst_amount, sgst_amount, igst_amount,
        quality_standard, qty_is_4985, qty_is_12786, qty_is_13487, qty_is_13488, qty_is_12785,
        product:products!inner(id, name, sku, quality_standard, qty_is_4985, qty_is_12786, qty_is_13487, qty_is_13488, qty_is_12785)
      )
    `
    )
    .eq("business_id", context.user.business_id);

  if (filters.status) {
    query = query.eq("status", filters.status);
  } else {
    query = query.neq("status", "CANCELLED");
  }

  if (startDate) query = query.gte("order_date", startDate);
  if (endDate) query = query.lte("order_date", endDate);
  if (filters.customerId) query = query.eq("customer_id", filters.customerId);

  const { data, error } = await query.order("order_date", { ascending: false });
  if (error) throw error;

  const districtMap = new Map<
    string,
    {
      total_orders: number;
      total_quantity: number;
      taxable_sales: number;
      cgst: number;
      sgst: number;
      igst: number;
      total_sales: number;
      amount_received: number;
      outstanding_amount: number;
    }
  >();

  const allRows: SalesReportRow[] = [];

  for (const order of (data as unknown as OrderQueryResult[]) ?? []) {
    const addrs = order.customer?.customer_addresses as CustomerAddressQueryResult[] | undefined;
    const primaryAddr = addrs?.find((a) => a.address_type === "PRIMARY") ?? addrs?.[0];
    const rawDistrict = (order.district && order.district.trim()) || primaryAddr?.district?.trim() || null;
    const rawState = (order.place_of_supply && order.place_of_supply.trim()) || primaryAddr?.state?.trim() || null;

    if (!matchesDistrict(rawDistrict, rawState, filters.district)) {
      continue;
    }

    const districtName = resolveDistrictDisplayName(rawDistrict, rawState);

    const allItems = order.items ?? [];
    const matchingItems = filters.productId
      ? allItems.filter((it) => it.product_id === filters.productId)
      : allItems;

    if (matchingItems.length === 0) continue;

    let orderQty = 0;
    let orderTaxable = 0;
    let orderCgst = 0;
    let orderSgst = 0;
    let orderIgst = 0;
    let matchingLineTotal = 0;

    const orderPaidAmount = Number(order.paid_amount) || 0;
    const orderDueAmount = Number(order.due_amount) || 0;
    const orderTotalLines = matchingItems.reduce((acc, it) => acc + (Number(it.line_total) || 0), 0);

    for (const item of matchingItems) {
      const q = Number(item.quantity) || 0;
      const u = Number(item.unit_price) || 0;
      const discRate = Number(item.discount_rate) || 0;
      const taxRate = Number(item.tax_rate) || 0;
      const lineTotal = Number(item.line_total) || 0;
      const itemTaxable = Number(item.taxable_amount != null ? item.taxable_amount : q * u * (1 - discRate / 100));

      let c = 0;
      let s = 0;
      let i = 0;

      if (item.cgst_amount != null && Number(item.cgst_amount) > 0) {
        c = Number(item.cgst_amount);
        s = Number(item.sgst_amount || 0);
        i = Number(item.igst_amount || 0);
      } else if (taxRate > 0) {
        if (order.tax_type === "INTER_STATE") {
          i = Math.round(itemTaxable * (taxRate / 100) * 100) / 100;
        } else {
          c = Math.round(itemTaxable * (taxRate / 200) * 100) / 100;
          s = Math.round(itemTaxable * (taxRate / 200) * 100) / 100;
        }
      }

      orderQty += q;
      orderTaxable += itemTaxable;
      orderCgst += c;
      orderSgst += s;
      orderIgst += i;
      matchingLineTotal += lineTotal;

      let itemPaid = 0;
      let itemDue = 0;
      if (matchingItems.length === 1) {
        itemPaid = orderPaidAmount;
        itemDue = orderDueAmount;
      } else if (orderTotalLines > 0) {
        itemPaid = Math.round((lineTotal / orderTotalLines) * orderPaidAmount * 100) / 100;
        itemDue = Math.round((lineTotal / orderTotalLines) * orderDueAmount * 100) / 100;
      }

      allRows.push({
        order_id: order.id,
        order_number: order.order_number,
        order_date: order.order_date,
        customer_id: order.customer?.id ?? "",
        customer_name: order.customer?.name ?? "",
        customer_company: order.customer?.company_name ?? null,
        customer_district: districtName,
        product_id: item.product?.id ?? "",
        product_name: item.product?.name ?? "",
        product_sku: item.product?.sku ?? null,
        quality_standard: item.quality_standard || item.product?.quality_standard || getProductQualityStandard(item.product || undefined) || null,
        quantity: q,
        qty_is_4985: Number(item.qty_is_4985 != null ? item.qty_is_4985 : item.product?.qty_is_4985 ?? 0),
        qty_is_12786: Number(item.qty_is_12786 != null ? item.qty_is_12786 : item.product?.qty_is_12786 ?? 0),
        qty_is_13487: Number(item.qty_is_13487 != null ? item.qty_is_13487 : item.product?.qty_is_13487 ?? 0),
        qty_is_13488: Number(item.qty_is_13488 != null ? item.qty_is_13488 : item.product?.qty_is_13488 ?? 0),
        qty_is_12785: Number(item.qty_is_12785 != null ? item.qty_is_12785 : item.product?.qty_is_12785 ?? 0),
        unit_price: u,
        discount_rate: discRate,
        tax_rate: taxRate,
        line_total: lineTotal,
        gross_amount: itemTaxable,
        discount_amount: Math.round(q * u * (discRate / 100) * 100) / 100,
        tax_amount: Math.round((c + s + i) * 100) / 100,
        cgst_amount: c,
        sgst_amount: s,
        igst_amount: i,
        tax_type: order.tax_type ?? "INTRA_STATE",
        net_amount: lineTotal,
        paid_amount: itemPaid,
        outstanding_amount: itemDue,
        order_status: order.status as any,
      });
    }

    let orderSales = 0;
    let orderReceived = 0;
    let orderOutstanding = 0;

    const fullOrderTotal = Number(order.total_amount) || 0;
    const fullOrderPaid = Number(order.paid_amount) || 0;
    const fullOrderDue = Number(order.due_amount) || 0;

    if (!filters.productId) {
      orderSales = fullOrderTotal;
      orderReceived = fullOrderPaid;
      orderOutstanding = fullOrderDue;
    } else {
      orderSales = matchingLineTotal;
      const ratio = fullOrderTotal > 0 ? matchingLineTotal / fullOrderTotal : 0;
      orderReceived = Math.round(fullOrderPaid * ratio * 100) / 100;
      orderOutstanding = Math.round(fullOrderDue * ratio * 100) / 100;
    }

    const existing = districtMap.get(districtName) || {
      total_orders: 0,
      total_quantity: 0,
      taxable_sales: 0,
      cgst: 0,
      sgst: 0,
      igst: 0,
      total_sales: 0,
      amount_received: 0,
      outstanding_amount: 0,
    };

    existing.total_orders += 1;
    existing.total_quantity += orderQty;
    existing.taxable_sales += orderTaxable;
    existing.cgst += orderCgst;
    existing.sgst += orderSgst;
    existing.igst += orderIgst;
    existing.total_sales += orderSales;
    existing.amount_received += orderReceived;
    existing.outstanding_amount += orderOutstanding;

    districtMap.set(districtName, existing);
  }

  const summary: DistrictSalesSummaryItem[] = [];
  const totals: DistrictSalesSummaryItem = {
    district: "TOTALS",
    total_orders: 0,
    total_quantity: 0,
    taxable_sales: 0,
    cgst: 0,
    sgst: 0,
    igst: 0,
    total_sales: 0,
    amount_received: 0,
    outstanding_amount: 0,
  };

  const sortedKeys = Array.from(districtMap.keys()).sort((a, b) => {
    if (a === "Unknown District") return 1;
    if (b === "Unknown District") return -1;
    return a.localeCompare(b);
  });

  for (const d of sortedKeys) {
    const stats = districtMap.get(d)!;
    const item: DistrictSalesSummaryItem = {
      district: d,
      total_orders: stats.total_orders,
      total_quantity: Math.round(stats.total_quantity * 1000) / 1000,
      taxable_sales: Math.round(stats.taxable_sales * 100) / 100,
      cgst: Math.round(stats.cgst * 100) / 100,
      sgst: Math.round(stats.sgst * 100) / 100,
      igst: Math.round(stats.igst * 100) / 100,
      total_sales: Math.round(stats.total_sales * 100) / 100,
      amount_received: Math.round(stats.amount_received * 100) / 100,
      outstanding_amount: Math.round(stats.outstanding_amount * 100) / 100,
    };
    summary.push(item);

    totals.total_orders += item.total_orders;
    totals.total_quantity = Math.round((totals.total_quantity + item.total_quantity) * 1000) / 1000;
    totals.taxable_sales = Math.round((totals.taxable_sales + item.taxable_sales) * 100) / 100;
    totals.cgst = Math.round((totals.cgst + item.cgst) * 100) / 100;
    totals.sgst = Math.round((totals.sgst + item.sgst) * 100) / 100;
    totals.igst = Math.round((totals.igst + item.igst) * 100) / 100;
    totals.total_sales = Math.round((totals.total_sales + item.total_sales) * 100) / 100;
    totals.amount_received = Math.round((totals.amount_received + item.amount_received) * 100) / 100;
    totals.outstanding_amount = Math.round((totals.outstanding_amount + item.outstanding_amount) * 100) / 100;
  }

  return {
    rows: allRows.slice(offset, offset + limit),
    totalCount: allRows.length,
    summary,
    totals,
  };
}

export async function getDistrictSalesSummary(
  filters: SalesReportFilters
): Promise<{
  summary: DistrictSalesSummaryItem[];
  totals: DistrictSalesSummaryItem;
  totalLineItems: number;
}> {
  const bundle = await getSalesReportBundle(filters, 0, 0);
  return {
    summary: bundle.summary,
    totals: bundle.totals,
    totalLineItems: bundle.totalCount,
  };
}

export async function getSalesReport(
  filters: SalesReportFilters,
  limit = 10000,
  offset = 0
): Promise<SalesReportRow[]> {
  const bundle = await getSalesReportBundle(filters, limit, offset);
  return bundle.rows;
}

// ============================================
// 2. ORDERS REPORT
// ============================================

export async function getOrdersReport(
  filters: OrdersReportFilters,
  limit = 10000,
  offset = 0
): Promise<OrdersReportRow[]> {
  const context = await getAuthContext();
  if (!context) redirect("/login?error=account_unavailable");
  if (!hasPermission({ permissions: context.permissions }, "orders.view")) {
    throw new Error("Forbidden: orders.view");
  }

  const supabase = await createServerSupabaseClient();
  if (!supabase) throw new Error("Supabase client not available");

  const { startDate, endDate } = resolveDateRange(filters);

  let query = supabase
    .from("orders")
    .select(
      `
      id, order_number, order_date, priority, status, subtotal, discount_amount, tax_amount, cgst_amount, sgst_amount, igst_amount, tax_type, total_amount, paid_amount, due_amount,
      earliest_delivery_date, latest_delivery_date, expected_delivery_date, delivery_status,
      customer:customers!inner(id, name, company_name)
    `
    )
    .eq("business_id", context.user.business_id);

  if (startDate) query = query.gte("order_date", startDate);
  if (endDate) query = query.lte("order_date", endDate);
  if (filters.customerId) query = query.eq("customer_id", filters.customerId);
  if (filters.status) query = query.eq("status", filters.status);
  if (filters.priority) query = query.eq("priority", filters.priority);

  query = query.order("order_date", { ascending: false }).range(offset, offset + limit - 1);

  const { data, error } = await query;
  if (error) throw error;

  return ((data as unknown as OrderSimpleQueryResult[]) ?? []).map((o) => ({
    id: o.id,
    order_number: o.order_number,
    order_date: o.order_date,
    customer_id: o.customer?.id ?? "",
    customer_name: o.customer?.name ?? "",
    customer_company: o.customer?.company_name ?? null,
    priority: o.priority as any,
    status: o.status as any,
    subtotal: o.subtotal,
    discount_amount: o.discount_amount,
    tax_amount: o.tax_amount,
    cgst_amount: o.cgst_amount ?? 0,
    sgst_amount: o.sgst_amount ?? 0,
    igst_amount: o.igst_amount ?? 0,
    tax_type: o.tax_type ?? "INTRA_STATE",
    total_amount: o.total_amount,
    paid_amount: o.paid_amount,
    due_amount: o.due_amount,
    earliest_delivery_date: o.earliest_delivery_date,
    latest_delivery_date: o.latest_delivery_date,
    expected_delivery_date: o.expected_delivery_date,
    delivery_status: o.delivery_status,
  }));
}

// ============================================
// 3. PAYMENTS REPORT
// ============================================

export async function getPaymentsReport(
  filters: PaymentsReportFilters,
  limit = 10000,
  offset = 0
): Promise<PaymentsReportRow[]> {
  const context = await getAuthContext();
  if (!context) redirect("/login?error=account_unavailable");
  if (!hasPermission({ permissions: context.permissions }, "payments.view")) {
    throw new Error("Forbidden: payments.view");
  }

  const supabase = await createServerSupabaseClient();
  if (!supabase) throw new Error("Supabase client not available");

  const { startDate, endDate } = resolveDateRange(filters);

  let query = supabase
    .from("payments")
    .select(
      `
      id, payment_number, payment_date, amount, payment_method, reference, status, notes,
      customer:customers!inner(id, name, company_name),
      order:orders!left(id, order_number)
    `
    )
    .eq("business_id", context.user.business_id);

  if (startDate) query = query.gte("payment_date", startDate);
  if (endDate) query = query.lte("payment_date", endDate);
  if (filters.customerId) query = query.eq("customer_id", filters.customerId);
  if (filters.orderId) query = query.eq("order_id", filters.orderId);
  if (filters.status) query = query.eq("status", filters.status);
  if (filters.paymentMethod) query = query.eq("payment_method", filters.paymentMethod);

  query = query.order("payment_date", { ascending: false }).range(offset, offset + limit - 1);

  const { data, error } = await query;
  if (error) throw error;

  return ((data as unknown as PaymentQueryResult[]) ?? []).map((p) => ({
    id: p.id,
    payment_number: p.payment_number,
    payment_date: p.payment_date,
    customer_id: p.customer?.id ?? "",
    customer_name: p.customer?.name ?? "",
    customer_company: p.customer?.company_name ?? null,
    order_id: p.order?.id ?? null,
    order_number: p.order?.order_number ?? null,
    amount: p.amount,
    payment_method: p.payment_method as any,
    reference: p.reference,
    status: p.status as any,
    notes: p.notes,
  }));
}

// ============================================
// 4. CUSTOMER DUE REPORT
// ============================================

export async function getCustomerDueReport(
  filters: CustomerDueReportFilters,
  limit = 10000,
  offset = 0
): Promise<CustomerDueReportRow[]> {
  const context = await getAuthContext();
  if (!context) redirect("/login?error=account_unavailable");
  if (!hasPermission({ permissions: context.permissions }, "customers.view")) {
    throw new Error("Forbidden: customers.view");
  }

  const supabase = await createServerSupabaseClient();
  if (!supabase) throw new Error("Supabase client not available");

  const { startDate, endDate } = resolveDateRange(filters);
  const effectiveEndDate = clampAsOfDateToTodayIST(endDate);
  const minDue = filters.minDueAmount ? parseFloat(filters.minDueAmount) : null;

  const { data, error } = await supabase.rpc("get_customer_outstanding_report", {
    p_business_id: context.user.business_id,
    p_start_date: startDate || null,
    p_end_date: effectiveEndDate,
    p_customer_id: filters.customerId || null,
    p_min_due: !isNaN(minDue as number) ? minDue : null,
    p_limit: limit,
    p_offset: offset,
  });

  if (error) {
    console.error("get_customer_outstanding_report RPC error:", error);
    throw error;
  }

  return (data || []).map((r: any) => ({
    customer_id: r.customer_id,
    customer_name: r.customer_name,
    customer_company: r.customer_company,
    customer_phone: r.customer_phone,
    customer_email: r.customer_email,
    opening_balance: Math.abs(Number(r.opening_balance)) || 0,
    opening_balance_type: r.opening_balance_type,
    opening_receivable: Number(r.opening_receivable) || 0,
    opening_credit: Number(r.opening_credit) || 0,
    period_sales: Number(r.period_sales) || 0,
    period_payments: Number(r.period_payments) || 0,
    closing_receivable: Number(r.closing_receivable) || 0,
    closing_advance: Number(r.closing_advance) || 0,
    total_purchases: Number(r.period_sales) || 0,
    total_paid: Number(r.period_payments) || 0,
    total_due: Number(r.closing_receivable) || 0,
    last_payment_date: r.last_payment_date ? String(r.last_payment_date).split("T")[0] : null,
    last_payment_amount: Number(r.last_payment_amount) || 0,
    credit_limit: Number(r.credit_limit) || 0,
    payment_terms: r.payment_terms,
    total_count: r.total_count ? Number(r.total_count) : undefined,
  }));
}


export interface CustomerDueSummary {
  totalDueAmount: number;
  totalCustomerAdvance: number;
  customersWithDueCount: number;
  totalCustomersCount: number;
  asOfDate: string;
}

export async function getCustomerDueSummary(
  filters: CustomerDueReportFilters
): Promise<CustomerDueSummary> {
  const context = await getAuthContext();
  if (!context) redirect("/login?error=account_unavailable");
  if (!hasPermission({ permissions: context.permissions }, "customers.view")) {
    throw new Error("Forbidden: customers.view");
  }

  const supabase = await createServerSupabaseClient();
  if (!supabase) throw new Error("Supabase client not available");

  const { startDate, endDate } = resolveDateRange(filters);
  const effectiveEndDate = clampAsOfDateToTodayIST(endDate);
  const minDue = filters.minDueAmount ? parseFloat(filters.minDueAmount) : null;

  // Retrieve full dataset (p_limit: null, p_offset: 0) using the exact same effective as-of date as Dashboard
  const { data, error } = await supabase.rpc("get_customer_outstanding_report", {
    p_business_id: context.user.business_id,
    p_start_date: startDate || null,
    p_end_date: effectiveEndDate,
    p_customer_id: filters.customerId || null,
    p_min_due: !isNaN(minDue as number) ? minDue : null,
    p_limit: null,
    p_offset: 0,
  });

  if (error) {
    console.error("getCustomerDueSummary error:", error);
    throw error;
  }

  let totalDue = 0;
  let totalAdvance = 0;
  let customersWithDue = 0;

  for (const r of data || []) {
    const due = Number(r.closing_receivable ?? r.total_due ?? 0);
    const advance = Number(r.closing_advance ?? 0);
    totalDue += due;
    totalAdvance += advance;
    if (due > 0) customersWithDue++;
  }

  return {
    totalDueAmount: Math.round(totalDue * 100) / 100,
    totalCustomerAdvance: Math.round(totalAdvance * 100) / 100,
    customersWithDueCount: customersWithDue,
    totalCustomersCount: (data || []).length,
    asOfDate: effectiveEndDate,
  };
}

export async function getPendingInvoicesReport(
  filters: CustomerDueReportFilters
): Promise<InvoicePendingDueRow[]> {
  const context = await getAuthContext();
  if (!context) redirect("/login?error=account_unavailable");
  if (!hasPermission({ permissions: context.permissions }, "customers.view")) {
    throw new Error("Forbidden: customers.view");
  }

  const supabase = await createServerSupabaseClient();
  if (!supabase) throw new Error("Supabase client not available");

  const { endDate } = resolveDateRange(filters);
  const effectiveEndDate = clampAsOfDateToTodayIST(endDate);
  const round2 = (n: number) => Math.round((Number(n) + Number.EPSILON) * 100) / 100;
  const toIstDate = (ts: string | null | undefined) => {
    if (!ts) return effectiveEndDate;
    if (/^\d{4}-\d{2}-\d{2}$/.test(ts)) return ts;
    return new Intl.DateTimeFormat("en-CA", { timeZone: "Asia/Kolkata" }).format(new Date(ts));
  };

  // 1. Only DELIVERED, non-reversed deliveries on or before effectiveEndDate qualify as receivables
  let delivQuery = supabase
    .from("deliveries")
    .select("id, delivery_number, order_id, customer_id, delivered_at, total_amount")
    .eq("business_id", context.user.business_id)
    .eq("status", "DELIVERED")
    .eq("is_ledger_reversed", false)
    .lte("delivered_at", `${effectiveEndDate}T23:59:59.999+05:30`)
    .order("delivered_at", { ascending: false });

  if (filters.customerId) delivQuery = delivQuery.eq("customer_id", filters.customerId);

  const { data: deliveries, error: delivErr } = await delivQuery;
  if (delivErr) {
    console.error("getPendingInvoicesReport deliveries error:", delivErr);
    throw delivErr;
  }
  if (!deliveries || deliveries.length === 0) return [];

  const deliveryIds = deliveries.map((d: any) => d.id);
  const orderIds = Array.from(new Set(deliveries.map((d: any) => d.order_id).filter(Boolean)));
  if (orderIds.length === 0) return [];

  // 2. Batch-fetch parent orders (non-cancelled, active customers), line items, ledger entries, payments & allocations
  const [ordRes, diRes, ledgerRes, payRes, allocRes] = await Promise.all([
    supabase
      .from("orders")
      .select("id, order_number, order_date, customer_id, status, tax_type, customer:customers(id, name, company_name, status)")
      .eq("business_id", context.user.business_id)
      .neq("status", "CANCELLED")
      .in("id", orderIds),
    supabase
      .from("delivery_items")
      .select("id, delivery_id, order_item_id, delivered_quantity, unit_price, discount_rate, tax_rate, line_total")
      .in("delivery_id", deliveryIds),
    supabase
      .from("customer_ledger")
      .select("order_id, entry_type, debit, credit, entry_date, return_id")
      .eq("business_id", context.user.business_id)
      .in("order_id", orderIds)
      .lte("entry_date", effectiveEndDate),
    supabase
      .from("payments")
      .select("id, order_id, amount, payment_date, status")
      .eq("business_id", context.user.business_id)
      .eq("status", "SUCCESS")
      .in("order_id", orderIds)
      .lte("payment_date", effectiveEndDate),
    supabase
      .from("customer_advance_allocations")
      .select("order_id, payment_id, allocated_amount, status")
      .eq("business_id", context.user.business_id)
      .eq("status", "ACTIVE")
      .in("order_id", orderIds),
  ]);

  if (ordRes.error) {
    console.error("getPendingInvoicesReport orders error:", ordRes.error);
    throw ordRes.error;
  }

  const diRows = diRes.data || [];
  const missingPriceOiIds = Array.from(
    new Set(
      diRows
        .filter((di: any) => di.order_item_id && (di.unit_price == null || di.tax_rate == null))
        .map((di: any) => di.order_item_id)
    )
  );
  const allocPaymentIds = Array.from(
    new Set((allocRes.data || []).map((a: any) => a.payment_id).filter(Boolean))
  );

  const [oiRes, allocPayRes] = await Promise.all([
    missingPriceOiIds.length > 0
      ? supabase
          .from("order_items")
          .select("id, unit_price, discount_rate, tax_rate")
          .in("id", missingPriceOiIds)
      : Promise.resolve({ data: [] as any[] }),
    allocPaymentIds.length > 0
      ? supabase
          .from("payments")
          .select("id, payment_date, status")
          .in("id", allocPaymentIds)
      : Promise.resolve({ data: [] as any[] }),
  ]);

  const oiMap = new Map((oiRes.data || []).map((oi: any) => [oi.id, oi]));
  const allocPayMap = new Map((allocPayRes.data || []).map((p: any) => [p.id, p]));
  const diByDelivery = new Map<string, any[]>();
  for (const di of diRows) {
    if (!diByDelivery.has(di.delivery_id)) diByDelivery.set(di.delivery_id, []);
    diByDelivery.get(di.delivery_id)!.push(di);
  }

  const ordMap = new Map<string, any>();
  for (const o of ordRes.data || []) {
    const cust = (o as any).customer;
    if (cust && cust.status && cust.status !== "ACTIVE") continue;
    ordMap.set(o.id, o);
  }

  const deliveriesByOrder = new Map<string, any[]>();
  for (const del of deliveries) {
    if (!ordMap.has(del.order_id)) continue;
    if (!deliveriesByOrder.has(del.order_id)) deliveriesByOrder.set(del.order_id, []);
    deliveriesByOrder.get(del.order_id)!.push(del);
  }

  const ledgerStatsByOrder = new Map<
    string,
    { invoiceDebits: number; nonReturnAdjCredits: number; returnCredits: number }
  >();
  for (const le of ledgerRes.data || []) {
    if (!le.order_id) continue;
    const stats = ledgerStatsByOrder.get(le.order_id) || {
      invoiceDebits: 0,
      nonReturnAdjCredits: 0,
      returnCredits: 0,
    };
    if (le.entry_type === "INVOICE") {
      stats.invoiceDebits += Number(le.debit || 0);
    } else if (le.entry_type === "CREDIT_NOTE" || (le.entry_type === "ADJUSTMENT" && le.return_id)) {
      stats.returnCredits += Number(le.credit || 0);
    } else if (le.entry_type === "ADJUSTMENT") {
      stats.nonReturnAdjCredits += Number(le.credit || 0);
    }
    ledgerStatsByOrder.set(le.order_id, stats);
  }

  const paidByOrder = new Map<string, number>();
  for (const p of payRes.data || []) {
    if (p.order_id) {
      paidByOrder.set(p.order_id, round2((paidByOrder.get(p.order_id) || 0) + Number(p.amount || 0)));
    }
  }
  for (const a of allocRes.data || []) {
    if (!a.order_id) continue;
    if (a.payment_id) {
      const p = allocPayMap.get(a.payment_id);
      if (p && (p.status !== "SUCCESS" || toIstDate(p.payment_date) > effectiveEndDate)) {
        continue;
      }
    }
    paidByOrder.set(a.order_id, round2((paidByOrder.get(a.order_id) || 0) + Number(a.allocated_amount || 0)));
  }

  const invoiceRows: InvoicePendingDueRow[] = [];
  for (const [orderId, ordDels] of deliveriesByOrder.entries()) {
    const order = ordMap.get(orderId);
    if (!order) continue;

    let deliveredValue = 0;
    const delNumbers: string[] = [];
    let latestDeliveredDate = order.order_date;

    for (const del of ordDels) {
      if (del.delivery_number) delNumbers.push(del.delivery_number);
      const delDate = toIstDate(del.delivered_at);
      if (!latestDeliveredDate || delDate > latestDeliveredDate) {
        latestDeliveredDate = delDate;
      }

      const explicitTotal = Number(del.total_amount || 0);
      if (explicitTotal > 0) {
        deliveredValue = round2(deliveredValue + explicitTotal);
      } else {
        for (const di of diByDelivery.get(del.id) || []) {
          const qty = Number(di.delivered_quantity || 0);
          if (qty <= 0) continue;
          const oi = oiMap.get(di.order_item_id);
          const uPrice = di.unit_price != null ? Number(di.unit_price) : Number(oi?.unit_price || 0);
          const discRate =
            di.discount_rate != null && Number(di.discount_rate) !== 0
              ? Number(di.discount_rate)
              : Number(oi?.discount_rate || 0);
          const tRate = di.tax_rate != null ? Number(di.tax_rate) : Number(oi?.tax_rate || 0);
          const taxable = round2(qty * uPrice * (1 - discRate / 100));
          const gst =
            order.tax_type === "INTER_STATE"
              ? round2(taxable * (tRate / 100))
              : round2(round2(taxable * (tRate / 200)) + round2(taxable * (tRate / 200)));
          deliveredValue = round2(deliveredValue + taxable + gst);
        }
      }
    }

    const lStats = ledgerStatsByOrder.get(orderId) || {
      invoiceDebits: 0,
      nonReturnAdjCredits: 0,
      returnCredits: 0,
    };
    const netOrderLedgerDebit = Math.max(0, round2(lStats.invoiceDebits - lStats.nonReturnAdjCredits));
    // Reconcile delivered value with posted net ledger receivable so unposted/held items are not overstated
    const billAmount = round2(Math.min(deliveredValue, netOrderLedgerDebit));
    const paidAmount = round2(paidByOrder.get(orderId) || 0);
    const creditNotes = round2(lStats.returnCredits);
    const pendingDue = Math.max(0, round2(billAmount - paidAmount - creditNotes));

    if (pendingDue > 0) {
      const cust = (order as any).customer;
      invoiceRows.push({
        order_id: order.id,
        invoice_number:
          delNumbers.length > 0 ? `${order.order_number} (${delNumbers.join(", ")})` : order.order_number,
        invoice_date: latestDeliveredDate,
        customer_id: order.customer_id,
        customer_name: cust?.name || "—",
        customer_company: cust?.company_name || "—",
        bill_amount: billAmount,
        paid_amount: paidAmount,
        credit_notes: creditNotes,
        pending_due: pendingDue,
      });
    }
  }

  invoiceRows.sort((a, b) => b.invoice_date.localeCompare(a.invoice_date) || b.invoice_number.localeCompare(a.invoice_number));
  return invoiceRows;
}

// ============================================
// 5. EXPENSES REPORT
// ============================================

export async function getExpensesReport(
  filters: ExpensesReportFilters,
  limit = 10000,
  offset = 0
): Promise<ExpensesReportRow[]> {
  const context = await getAuthContext();
  if (!context) redirect("/login?error=account_unavailable");
  if (!hasPermission({ permissions: context.permissions }, "expenses.view")) {
    throw new Error("Forbidden: expenses.view");
  }

  const supabase = await createServerSupabaseClient();
  if (!supabase) throw new Error("Supabase client not available");

  const { startDate, endDate } = resolveDateRange(filters);

  let query = supabase
    .from("expenses")
    .select(
      `
      id, category, amount, expense_date, description, reference, status, created_at,
      created_by_user:users!created_by(name)
    `
    )
    .eq("business_id", context.user.business_id);

  if (startDate) query = query.gte("expense_date", startDate);
  if (endDate) query = query.lte("expense_date", endDate);
  if (filters.category) query = query.eq("category", filters.category);
  if (filters.status) {
    query = query.eq("status", filters.status);
  } else {
    // Default to posted business expenses
    query = query.eq("status", "POSTED");
  }

  query = query.order("expense_date", { ascending: false }).range(offset, offset + limit - 1);

  const { data, error } = await query;
  if (error) throw error;

  return ((data as unknown as ExpenseQueryResult[]) ?? []).map((e) => ({
    id: e.id,
    category: e.category,
    amount: e.amount,
    expense_date: e.expense_date,
    description: e.description,
    reference: e.reference,
    status: e.status as any,
    created_by_name: e.created_by_user?.name ?? null,
    created_at: e.created_at,
  }));
}

// ============================================
// 6. PROFIT REPORT
// ============================================

export async function getProfitReport(
  filters: ProfitReportFilters,
  limit = 10000,
  offset = 0
): Promise<ProfitReportRow[]> {
  const context = await getAuthContext();
  if (!context) redirect("/login?error=account_unavailable");
  const isAdminOrSuper = context.roleKey === "admin" || context.roleKey === "super_admin";
  if (!isAdminOrSuper) {
    throw new Error("Forbidden: Profit report is restricted to Admin and Super Admin");
  }

  const supabase = await createServerSupabaseClient();
  if (!supabase) throw new Error("Supabase client not available");

  const { startDate, endDate } = resolveDateRange(filters);

  const rows = await getProfitByPeriodFinancials(supabase, context.user.business_id, {
    startDate,
    endDate,
    customerId: filters.customerId || null,
  });

  return rows.slice(offset, offset + limit);
}

// ============================================
// 7. PRODUCTION REPORT
// ============================================

export async function getProductionReport(
  filters: ProductionReportFilters,
  limit = 10000,
  offset = 0
): Promise<ProductionReportRow[]> {
  const context = await getAuthContext();
  if (!context) redirect("/login?error=account_unavailable");
  if (!hasPermission({ permissions: context.permissions }, "production.view")) {
    throw new Error("Forbidden: production.view");
  }

  const supabase = await createServerSupabaseClient();
  if (!supabase) throw new Error("Supabase client not available");

  const { startDate, endDate } = resolveDateRange(filters);

  let query = supabase
    .from("production_orders")
    .select(
      `
      id, order_id, product_id, quantity, status, priority,
      scheduled_start_date, scheduled_end_date, actual_start_date, actual_end_date, created_at,
      order:orders!inner(order_number, order_date, customer:customers!inner(name)),
      product:products!inner(name, sku)
    `
    )
    .eq("business_id", context.user.business_id);

  if (startDate) query = query.gte("created_at", `${startDate}T00:00:00Z`);
  if (endDate) query = query.lte("created_at", `${endDate}T23:59:59Z`);
  if (filters.productId) query = query.eq("product_id", filters.productId);
  if (filters.status) query = query.eq("status", filters.status);
  if (filters.priority) query = query.eq("priority", filters.priority);

  query = query.order("created_at", { ascending: false }).range(offset, offset + limit - 1);

  const { data, error } = await query;
  if (error) throw error;

  return ((data as unknown as ProductionOrderQueryResult[]) ?? []).map((po) => ({
    id: po.id,
    order_id: po.order_id,
    order_number: po.order?.order_number ?? "",
    customer_name: po.order?.customer?.name ?? null,
    product_id: po.product_id,
    product_name: po.product?.name ?? "",
    product_sku: po.product?.sku ?? null,
    quantity: po.quantity,
    status: po.status as any,
    priority: po.priority as any,
    scheduled_start_date: po.scheduled_start_date,
    scheduled_end_date: po.scheduled_end_date,
    actual_start_date: po.actual_start_date,
    actual_end_date: po.actual_end_date,
    created_at: po.created_at,
  }));
}

// ============================================
// 8. INVENTORY REPORT
// ============================================

export async function getInventoryReport(
  filters: InventoryReportFilters,
  limit = 10000,
  offset = 0
): Promise<InventoryReportRow[]> {
  const context = await getAuthContext();
  if (!context) redirect("/login?error=account_unavailable");
  if (!hasPermission({ permissions: context.permissions }, "inventory.view")) {
    throw new Error("Forbidden: inventory.view");
  }

  const supabase = await createServerSupabaseClient();
  if (!supabase) throw new Error("Supabase client not available");

  let query = supabase
    .from("inventory")
    .select(
      `
      id, item_id, current_stock, reserved_stock, available_stock,
      raw_material:raw_materials!inner(id, code, name, unit, reorder_level, min_stock, purchase_price)
    `
    )
    .eq("business_id", context.user.business_id)
    .eq("item_type", "raw_material");

  if (filters.rawMaterialId) query = query.eq("item_id", filters.rawMaterialId);

  const { data, error } = await query.range(offset, offset + limit - 1);
  if (error) throw error;

  let rows = ((data as unknown as InventoryQueryResult[]) ?? []).map((i) => ({
    item_id: i.item_id,
    code: i.raw_material?.code ?? null,
    name: i.raw_material?.name ?? "",
    unit: i.raw_material?.unit ?? "",
    current_stock: i.current_stock,
    reserved_stock: i.reserved_stock,
    available_stock: i.available_stock,
    reorder_level: i.raw_material?.reorder_level ?? 0,
    min_stock: i.raw_material?.min_stock ?? 0,
    purchase_price: i.raw_material?.purchase_price ?? 0,
    is_low_stock: Number(i.available_stock) <= Number(i.raw_material?.reorder_level ?? 0),
  }));

  if (filters.lowStockOnly) {
    rows = rows.filter((r) => r.is_low_stock);
  }

  return rows;
}

// ============================================
// 9. DELIVERY REPORT
// ============================================

export async function getDeliveryReport(
  filters: DeliveryReportFilters,
  limit = 10000,
  offset = 0
): Promise<DeliveryReportRow[]> {
  const context = await getAuthContext();
  if (!context) redirect("/login?error=account_unavailable");
  if (!hasPermission({ permissions: context.permissions }, "delivery.view")) {
    throw new Error("Forbidden: delivery.view");
  }

  const supabase = await createServerSupabaseClient();
  if (!supabase) throw new Error("Supabase client not available");

  const { startDate, endDate } = resolveDateRange(filters);

  let query = supabase
    .from("deliveries")
    .select(
      `
      id, delivery_number, delivery_date, order_id, status, expected_delivery_date,
      tracking_number, vehicle, driver, dispatched_at, delivered_at, created_at,
      order:orders(
        order_number,
        customer:customers(name, company_name),
        order_items(id, product_id, quantity, dispatched_quantity, products(name, sku))
      ),
      delivery_items(
        id, order_item_id, product_id, ordered_quantity, delivered_quantity,
        products(name, sku)
      )
    `
    )
    .eq("business_id", context.user.business_id);

  if (startDate) query = query.gte("expected_delivery_date", startDate);
  if (endDate) query = query.lte("expected_delivery_date", endDate);
  if (filters.orderId) query = query.eq("order_id", filters.orderId);
  if (filters.status) query = query.eq("status", filters.status);

  query = query.order("created_at", { ascending: false }).range(offset, offset + limit - 1);

  const { data, error } = await query;
  if (error) throw error;

  const resultRows: DeliveryReportRow[] = [];
  for (const d of (data ?? []) as any[]) {
    const orderObj = Array.isArray(d.order) ? d.order[0] : d.order;
    const custObj = orderObj?.customer ? (Array.isArray(orderObj.customer) ? orderObj.customer[0] : orderObj.customer) : null;
    const custName = custObj?.company_name || custObj?.name || "—";
    const ordNum = orderObj?.order_number || "—";
    const delDate = d.delivery_date || (d.expected_delivery_date ? d.expected_delivery_date.split("T")[0] : d.created_at?.split("T")[0]);
    const dItems = Array.isArray(d.delivery_items) ? d.delivery_items : [];
    const oItems = orderObj?.order_items ? (Array.isArray(orderObj.order_items) ? orderObj.order_items : [orderObj.order_items]) : [];

    if (dItems.length > 0) {
      for (const di of dItems) {
        const prodObj = Array.isArray(di.products) ? di.products[0] : di.products;
        const matchingOi = oItems.find((oi: any) => oi.id === di.order_item_id || oi.product_id === di.product_id);
        const oiProd = matchingOi?.products ? (Array.isArray(matchingOi.products) ? matchingOi.products[0] : matchingOi.products) : null;
        const ordQty = Number(di.ordered_quantity ?? matchingOi?.quantity ?? 0);
        const dispQty = Number(di.delivered_quantity ?? 0);
        const totalDispOnItem = Number(matchingOi?.dispatched_quantity ?? dispQty);
        const remQty = Math.max(0, ordQty - totalDispOnItem);

        resultRows.push({
          id: `${d.id}-${di.id || Math.random()}`,
          delivery_number: d.delivery_number,
          order_id: d.order_id,
          order_number: ordNum,
          customer_name: custName,
          delivery_date: delDate,
          sku: prodObj?.sku || oiProd?.sku || "—",
          product_name: prodObj?.name || oiProd?.name || "—",
          ordered_quantity: ordQty,
          dispatched_quantity: dispQty,
          remaining_quantity: remQty,
          status: d.status as any,
          expected_delivery_date: d.expected_delivery_date,
          tracking_number: d.tracking_number,
          vehicle: d.vehicle,
          driver: d.driver,
          dispatched_at: d.dispatched_at,
          delivered_at: d.delivered_at,
          created_at: d.created_at,
        });
      }
    } else {
      resultRows.push({
        id: d.id,
        delivery_number: d.delivery_number,
        order_id: d.order_id,
        order_number: ordNum,
        customer_name: custName,
        delivery_date: delDate,
        sku: "—",
        product_name: "—",
        ordered_quantity: 0,
        dispatched_quantity: 0,
        remaining_quantity: 0,
        status: d.status as any,
        expected_delivery_date: d.expected_delivery_date,
        tracking_number: d.tracking_number,
        vehicle: d.vehicle,
        driver: d.driver,
        dispatched_at: d.dispatched_at,
        delivered_at: d.delivered_at,
        created_at: d.created_at,
      });
    }
  }

  return resultRows;
}

export async function getReturnsReport(
  filters: ReturnsReportFilters,
  limit = 10000,
  offset = 0
): Promise<GoodsReturnReportRow[]> {
  const context = await getAuthContext();
  if (!context) redirect("/login?error=account_unavailable");
  if (!hasPermission({ permissions: context.permissions }, "reports.view")) {
    throw new Error("Forbidden: reports.view");
  }

  const supabase = await createServerSupabaseClient();
  if (!supabase) throw new Error("Supabase client not available");

  const { startDate, endDate } = resolveDateRange(filters);

  let query = supabase
    .from("goods_returns")
    .select(
      `
      id, return_number, return_date, status, product_condition, returned_quantity,
      adjustment_type, adjustment_amount, reason, created_at,
      customer:customers(id, name, company_name),
      order:orders(order_number),
      delivery:deliveries(delivery_number),
      product:products(name, sku),
      invoice_number
    `
    )
    .eq("business_id", context.user.business_id);

  if (startDate) query = query.gte("return_date", startDate);
  if (endDate) query = query.lte("return_date", endDate);
  if (filters.customerId) query = query.eq("customer_id", filters.customerId);
  if (filters.orderId) query = query.eq("order_id", filters.orderId);
  if (filters.status) query = query.eq("status", filters.status);
  if (filters.productCondition) query = query.eq("product_condition", filters.productCondition);

  query = query.order("return_date", { ascending: false }).range(offset, offset + limit - 1);

  const { data, error } = await query;
  if (error) throw error;

  return ((data ?? []) as any[]).map((r) => {
    const custObj = Array.isArray(r.customer) ? r.customer[0] : r.customer;
    const ordObj = Array.isArray(r.order) ? r.order[0] : r.order;
    const delObj = Array.isArray(r.delivery) ? r.delivery[0] : r.delivery;
    const prodObj = Array.isArray(r.product) ? r.product[0] : r.product;

    return {
      id: r.id,
      return_number: r.return_number,
      return_date: r.return_date,
      customer_id: custObj?.id || "",
      customer_name: custObj?.company_name || custObj?.name || "—",
      order_number: ordObj?.order_number || null,
      delivery_number: delObj?.delivery_number || null,
      invoice_number: r.invoice_number || null,
      sku: prodObj?.sku || null,
      product_name: prodObj?.name || null,
      returned_quantity: Number(r.returned_quantity || 0),
      product_condition: r.product_condition,
      status: r.status,
      adjustment_type: r.adjustment_type || null,
      adjustment_amount: Number(r.adjustment_amount || 0),
      reason: r.reason,
      created_at: r.created_at,
    };
  });
}

// ============================================
// LOOKUPS FOR REPORT FILTERS
// ============================================

export async function getReportFilterLookups(): Promise<{
  customers: { id: string; name: string }[];
  products: { id: string; name: string }[];
  rawMaterials: { id: string; name: string }[];
  orders: { id: string; order_number: string }[];
  districts: { value: string; label: string }[];
}> {
  const context = await getAuthContext();
  if (!context) redirect("/login?error=account_unavailable");

  const supabase = await createServerSupabaseClient();
  if (!supabase) return { customers: [], products: [], rawMaterials: [], orders: [], districts: [] };

  const canViewCustomers = hasPermission({ permissions: context.permissions }, "customers.view");
  const canViewProducts = hasPermission({ permissions: context.permissions }, "products.view") || hasPermission({ permissions: context.permissions }, "orders.view");
  const canViewMaterials = hasPermission({ permissions: context.permissions }, "raw_materials.view") || hasPermission({ permissions: context.permissions }, "inventory.view");
  const canViewOrders = hasPermission({ permissions: context.permissions }, "orders.view") || hasPermission({ permissions: context.permissions }, "delivery.view") || hasPermission({ permissions: context.permissions }, "payments.view");

  const [custRes, prodRes, matRes, orderRes, orderDistrictsRes] = await Promise.all([
    canViewCustomers
      ? supabase
          .from("customers")
          .select("id, name, customer_addresses(district)")
          .eq("business_id", context.user.business_id)
          .order("name")
      : Promise.resolve({ data: [] as any[] }),
    canViewProducts
      ? supabase
          .from("products")
          .select("id, name, sku, quality_standard, qty_is_4985, qty_is_12786, qty_is_13487, qty_is_13488, qty_is_12785")
          .eq("business_id", context.user.business_id)
          .order("name")
      : Promise.resolve({ data: [] as any[] }),
    canViewMaterials
      ? supabase.from("raw_materials").select("id, name").eq("business_id", context.user.business_id).order("name")
      : Promise.resolve({ data: [] as any[] }),
    canViewOrders
      ? supabase
          .from("orders")
          .select("id, order_number")
          .eq("business_id", context.user.business_id)
          .order("order_number", { ascending: false })
          .limit(200)
      : Promise.resolve({ data: [] as any[] }),
    canViewOrders
      ? supabase
          .from("orders")
          .select("district")
          .eq("business_id", context.user.business_id)
          .not("district", "is", null)
      : Promise.resolve({ data: [] as any[] }),
  ]);

  const districtSet = new Set<string>();
  for (const c of (custRes.data as any[]) ?? []) {
    const addrs = c.customer_addresses as { district?: string | null }[] | undefined;
    for (const a of addrs ?? []) {
      const d = a.district?.trim();
      if (d) districtSet.add(d);
    }
  }
  for (const o of (orderDistrictsRes.data as any[]) ?? []) {
    const d = o.district?.trim();
    if (d) districtSet.add(d);
  }

  const districtOptions = getIndianDistrictsDropdownOptions(Array.from(districtSet));

  const customersList = (custRes.data ?? []).map((c: any) => ({ id: c.id, name: c.name }));
  const mappedProducts = (prodRes.data ?? []).map((p: any) => {
    const std = p.quality_standard || getProductQualityStandard(p);
    return {
      id: p.id,
      name: std ? `${std} (${p.name})` : p.name,
    };
  });

  return {
    customers: customersList,
    products: mappedProducts,
    rawMaterials: matRes.data ?? [],
    orders: orderRes.data ?? [],
    districts: districtOptions,
  };
}

// ============================================
// SERVER-SIDE PAGINATED PREVIEW (for UI)
// ============================================

export async function getReportPreview(
  reportType: ReportType,
  filters: ReportFilters,
  limit = 50,
  offset = 0
): Promise<{ rows: ReportRow[]; totalCount: number; summary?: any }> {
  const context = await getAuthContext();
  if (!context) redirect("/login?error=account_unavailable");

  const config = REPORT_CONFIGS[reportType];
  if (!hasPermission({ permissions: context.permissions }, config.requiredPermission)) {
    throw new Error(`Forbidden: ${config.requiredPermission}`);
  }

  if (reportType === "sales" || reportType === "profit") {
    const isAdminOrSuper = context.roleKey === "admin" || context.roleKey === "super_admin";
    if (!isAdminOrSuper) {
      throw new Error(`Forbidden: ${reportType} report is restricted to Admin and Super Admin`);
    }
  }

  const supabase = await createServerSupabaseClient();
  if (!supabase) throw new Error("Supabase client not available");

  const { startDate, endDate } = resolveDateRange(filters);

  let rows: ReportRow[] = [];
  let totalCount = 0;

  switch (reportType) {
    case "sales": {
      const bundle = await getSalesReportBundle(filters as SalesReportFilters, limit, offset);
      rows = bundle.rows;
      totalCount = bundle.totalCount;
      break;
    }
    case "orders": {
      rows = await getOrdersReport(filters as OrdersReportFilters, limit, offset);
      let countQuery = supabase
        .from("orders")
        .select("id", { count: "exact", head: true })
        .eq("business_id", context.user.business_id);
      if (startDate) countQuery = countQuery.gte("order_date", startDate);
      if (endDate) countQuery = countQuery.lte("order_date", endDate);
      if ((filters as OrdersReportFilters).customerId) countQuery = countQuery.eq("customer_id", (filters as OrdersReportFilters).customerId);
      if ((filters as OrdersReportFilters).status) countQuery = countQuery.eq("status", (filters as OrdersReportFilters).status);
      if ((filters as OrdersReportFilters).priority) countQuery = countQuery.eq("priority", (filters as OrdersReportFilters).priority);
      const cRes = await countQuery;
      totalCount = cRes.count ?? rows.length;
      break;
    }
    case "payments": {
      rows = await getPaymentsReport(filters as PaymentsReportFilters, limit, offset);
      let countQuery = supabase
        .from("payments")
        .select("id", { count: "exact", head: true })
        .eq("business_id", context.user.business_id);
      if (startDate) countQuery = countQuery.gte("payment_date", startDate);
      if (endDate) countQuery = countQuery.lte("payment_date", endDate);
      if ((filters as PaymentsReportFilters).customerId) countQuery = countQuery.eq("customer_id", (filters as PaymentsReportFilters).customerId);
      if ((filters as PaymentsReportFilters).orderId) countQuery = countQuery.eq("order_id", (filters as PaymentsReportFilters).orderId);
      if ((filters as PaymentsReportFilters).status) countQuery = countQuery.eq("status", (filters as PaymentsReportFilters).status);
      if ((filters as PaymentsReportFilters).paymentMethod) countQuery = countQuery.eq("payment_method", (filters as PaymentsReportFilters).paymentMethod);
      const cRes = await countQuery;
      totalCount = cRes.count ?? rows.length;
      break;
    }
    case "customer_due": {
      const [dueData, summary] = await Promise.all([
        getCustomerDueReport(filters as CustomerDueReportFilters, limit, offset),
        getCustomerDueSummary(filters as CustomerDueReportFilters),
      ]);
      rows = dueData;
      totalCount = (dueData as any)[0]?.total_count != null ? Number((dueData as any)[0].total_count) : dueData.length;
      return { rows, totalCount, summary };
    }
    case "expenses": {
      rows = await getExpensesReport(filters as ExpensesReportFilters, limit, offset);
      let countQuery = supabase
        .from("expenses")
        .select("id", { count: "exact", head: true })
        .eq("business_id", context.user.business_id);
      if (startDate) countQuery = countQuery.gte("expense_date", startDate);
      if (endDate) countQuery = countQuery.lte("expense_date", endDate);
      if ((filters as ExpensesReportFilters).category) countQuery = countQuery.eq("category", (filters as ExpensesReportFilters).category);
      if ((filters as ExpensesReportFilters).status) {
        countQuery = countQuery.eq("status", (filters as ExpensesReportFilters).status);
      } else {
        countQuery = countQuery.eq("status", "POSTED");
      }
      const cRes = await countQuery;
      totalCount = cRes.count ?? rows.length;
      break;
    }
    case "profit": {
      rows = await getProfitReport(filters as ProfitReportFilters, limit, offset);
      totalCount = rows.length;
      break;
    }
    case "production": {
      rows = await getProductionReport(filters as ProductionReportFilters, limit, offset);
      let countQuery = supabase
        .from("production_orders")
        .select("id", { count: "exact", head: true })
        .eq("business_id", context.user.business_id);
      if (startDate) countQuery = countQuery.gte("created_at", `${startDate}T00:00:00Z`);
      if (endDate) countQuery = countQuery.lte("created_at", `${endDate}T23:59:59Z`);
      if ((filters as ProductionReportFilters).productId) countQuery = countQuery.eq("product_id", (filters as ProductionReportFilters).productId);
      if ((filters as ProductionReportFilters).status) countQuery = countQuery.eq("status", (filters as ProductionReportFilters).status);
      if ((filters as ProductionReportFilters).priority) countQuery = countQuery.eq("priority", (filters as ProductionReportFilters).priority);
      const cRes = await countQuery;
      totalCount = cRes.count ?? rows.length;
      break;
    }
    case "inventory": {
      rows = await getInventoryReport(filters as InventoryReportFilters, limit, offset);
      totalCount = rows.length;
      break;
    }
    case "delivery": {
      rows = await getDeliveryReport(filters as DeliveryReportFilters, limit, offset);
      let countQuery = supabase
        .from("deliveries")
        .select("id", { count: "exact", head: true })
        .eq("business_id", context.user.business_id);
      if (startDate) countQuery = countQuery.gte("expected_delivery_date", startDate);
      if (endDate) countQuery = countQuery.lte("expected_delivery_date", endDate);
      if ((filters as DeliveryReportFilters).orderId) countQuery = countQuery.eq("order_id", (filters as DeliveryReportFilters).orderId);
      if ((filters as DeliveryReportFilters).status) countQuery = countQuery.eq("status", (filters as DeliveryReportFilters).status);
      const cRes = await countQuery;
      totalCount = cRes.count ?? rows.length;
      break;
    }
    case "returns": {
      rows = await getReturnsReport(filters as ReturnsReportFilters, limit, offset);
      let countQuery = supabase
        .from("goods_returns")
        .select("id", { count: "exact", head: true })
        .eq("business_id", context.user.business_id);
      if (startDate) countQuery = countQuery.gte("return_date", startDate);
      if (endDate) countQuery = countQuery.lte("return_date", endDate);
      if ((filters as ReturnsReportFilters).customerId) countQuery = countQuery.eq("customer_id", (filters as ReturnsReportFilters).customerId);
      if ((filters as ReturnsReportFilters).orderId) countQuery = countQuery.eq("order_id", (filters as ReturnsReportFilters).orderId);
      if ((filters as ReturnsReportFilters).status) countQuery = countQuery.eq("status", (filters as ReturnsReportFilters).status);
      if ((filters as ReturnsReportFilters).productCondition) countQuery = countQuery.eq("product_condition", (filters as ReturnsReportFilters).productCondition);
      const cRes = await countQuery;
      totalCount = cRes.count ?? rows.length;
      break;
    }
  }

  return { rows, totalCount };
}

// ============================================
// REPORT EXPORT (FULL DATASET EXPORT)
// ============================================

interface ReportExportData {
  headers: string[];
  rows: any[][];
  totals: any[];
  title: string;
}

function getReportConfig(type: ReportType, rows: ReportRow[]): ReportExportData {
  const totalsMap = calculateReportTotals(type, rows);

  const formatCurrencyVal = (v: number | undefined) =>
    v !== undefined ? formatINR(v, true) : "";

  switch (type) {
    case "sales": {
      const headers = [
        "Order #",
        "Order Date",
        "Customer",
        "District",
        "Product",
        "SKU",
        "Quality Standard",
        "Qty",
        "IS:4985",
        "IS:12786",
        "IS:13487",
        "IS:13488",
        "IS:12785",
        "Unit Price",
        "CGST",
        "SGST",
        "IGST",
        "Line Total",
        "Gross",
        "Discount",
        "Tax",
        "Net",
        "Paid",
        "Outstanding",
        "Status",
      ];
      const mappedRows = (rows as SalesReportRow[]).map((r) => [
        r.order_number,
        r.order_date,
        r.customer_name + (r.customer_company ? ` (${r.customer_company})` : ""),
        r.customer_district || "Unknown District",
        r.product_name,
        r.product_sku ?? "",
        r.quality_standard ?? "",
        r.quantity,
        r.qty_is_4985 ?? 0,
        r.qty_is_12786 ?? 0,
        r.qty_is_13487 ?? 0,
        r.qty_is_13488 ?? 0,
        r.qty_is_12785 ?? 0,
        formatCurrencyVal(Number(r.unit_price)),
        formatCurrencyVal(Number(r.cgst_amount || 0)),
        formatCurrencyVal(Number(r.sgst_amount || 0)),
        formatCurrencyVal(Number(r.igst_amount || 0)),
        formatCurrencyVal(Number(r.line_total)),
        formatCurrencyVal(Number(r.gross_amount)),
        formatCurrencyVal(Number(r.discount_amount)),
        formatCurrencyVal(Number(r.tax_amount)),
        formatCurrencyVal(Number(r.net_amount)),
        formatCurrencyVal(Number(r.paid_amount)),
        formatCurrencyVal(Number(r.outstanding_amount)),
        r.order_status,
      ]);
      const totals = [
        "TOTALS",
        "",
        "",
        "",
        "",
        "",
        "",
        totalsMap["quantity"] ?? 0,
        totalsMap["qty_is_4985"] ?? 0,
        totalsMap["qty_is_12786"] ?? 0,
        totalsMap["qty_is_13487"] ?? 0,
        totalsMap["qty_is_13488"] ?? 0,
        totalsMap["qty_is_12785"] ?? 0,
        "",
        formatCurrencyVal(totalsMap["cgst_amount"]),
        formatCurrencyVal(totalsMap["sgst_amount"]),
        formatCurrencyVal(totalsMap["igst_amount"]),
        formatCurrencyVal(totalsMap["line_total"]),
        formatCurrencyVal(totalsMap["gross_amount"]),
        formatCurrencyVal(totalsMap["discount_amount"]),
        formatCurrencyVal(totalsMap["tax_amount"]),
        formatCurrencyVal(totalsMap["net_amount"]),
        formatCurrencyVal(totalsMap["paid_amount"]),
        formatCurrencyVal(totalsMap["outstanding_amount"]),
        "",
      ];
      return { headers, rows: mappedRows, totals, title: "Sales Report" };
    }
    case "orders": {
      const headers = [
        "Order #",
        "Date",
        "Customer",
        "Priority",
        "Status",
        "Subtotal",
        "Discount",
        "Tax",
        "Total",
        "Paid",
        "Due",
        "Earliest Delivery",
        "Latest Delivery",
        "Expected Delivery",
        "Delivery Status",
      ];
      const mappedRows = (rows as OrdersReportRow[]).map((r) => [
        r.order_number,
        r.order_date,
        r.customer_name + (r.customer_company ? ` (${r.customer_company})` : ""),
        r.priority,
        r.status,
        formatCurrencyVal(Number(r.subtotal)),
        formatCurrencyVal(Number(r.discount_amount)),
        formatCurrencyVal(Number(r.tax_amount)),
        formatCurrencyVal(Number(r.total_amount)),
        formatCurrencyVal(Number(r.paid_amount)),
        formatCurrencyVal(Number(r.due_amount)),
        r.earliest_delivery_date ?? "",
        r.latest_delivery_date ?? "",
        r.expected_delivery_date ?? "",
        r.delivery_status,
      ]);
      const totals = [
        "TOTALS",
        "",
        "",
        "",
        "",
        formatCurrencyVal(totalsMap["subtotal"]),
        formatCurrencyVal(totalsMap["discount_amount"]),
        formatCurrencyVal(totalsMap["tax_amount"]),
        formatCurrencyVal(totalsMap["total_amount"]),
        formatCurrencyVal(totalsMap["paid_amount"]),
        formatCurrencyVal(totalsMap["due_amount"]),
        "",
        "",
        "",
        "",
      ];
      return { headers, rows: mappedRows, totals, title: "Orders Report" };
    }
    case "payments": {
      const headers = ["Payment #", "Date", "Customer", "Order #", "Amount", "Method", "Reference", "Status", "Notes"];
      const mappedRows = (rows as PaymentsReportRow[]).map((r) => [
        r.payment_number,
        r.payment_date,
        r.customer_name + (r.customer_company ? ` (${r.customer_company})` : ""),
        r.order_number ?? "",
        formatCurrencyVal(Number(r.amount)),
        r.payment_method,
        r.reference ?? "",
        r.status,
        r.notes ?? "",
      ]);
      const totals = ["TOTALS", "", "", "", formatCurrencyVal(totalsMap["amount"]), "", "", "", ""];
      return { headers, rows: mappedRows, totals, title: "Payments Report" };
    }
    case "customer_due": {
      const headers = [
        "Customer",
        "Company",
        "Phone",
        "Opening Receivable",
        "Opening Credit",
        "Period Sales",
        "Payments Received",
        "Total Due Amount",
        "Customer Advance",
        "Last Payment Date",
        "Last Payment",
        "Credit Limit",
        "Terms",
      ];
      const mappedRows = (rows as CustomerDueReportRow[]).map((r) => [
        r.customer_name,
        r.customer_company ?? "",
        r.customer_phone ?? "",
        formatCurrencyVal(Number(r.opening_receivable ?? (r.opening_balance_type === "RECEIVABLE" ? r.opening_balance : 0))),
        formatCurrencyVal(Number(r.opening_credit ?? (r.opening_balance_type === "PAYABLE" ? r.opening_balance : 0))),
        formatCurrencyVal(Number(r.period_sales ?? r.total_purchases ?? 0)),
        formatCurrencyVal(Number(r.period_payments ?? r.total_paid ?? 0)),
        formatCurrencyVal(Number(r.closing_receivable ?? r.total_due ?? 0)),
        formatCurrencyVal(Number(r.closing_advance ?? 0)),
        r.last_payment_date ?? "",
        formatCurrencyVal(Number(r.last_payment_amount)),
        formatCurrencyVal(Number(r.credit_limit)),
        r.payment_terms ?? "",
      ]);
      const totals = [
        "TOTALS",
        "",
        "",
        formatCurrencyVal(totalsMap["opening_receivable"] ?? 0),
        formatCurrencyVal(totalsMap["opening_credit"] ?? 0),
        formatCurrencyVal(totalsMap["period_sales"] ?? totalsMap["total_purchases"] ?? 0),
        formatCurrencyVal(totalsMap["period_payments"] ?? totalsMap["total_paid"] ?? 0),
        formatCurrencyVal(totalsMap["closing_receivable"] ?? totalsMap["total_due"] ?? 0),
        formatCurrencyVal(totalsMap["closing_advance"] ?? 0),
        "",
        "",
        "",
        "",
      ];
      return { headers, rows: mappedRows, totals, title: "Customer Outstanding & Due Report" };
    }
    case "expenses": {
      const headers = ["Category", "Amount", "Date", "Description", "Reference", "Status", "Created By", "Created At"];
      const mappedRows = (rows as ExpensesReportRow[]).map((r) => [
        r.category,
        formatCurrencyVal(Number(r.amount)),
        r.expense_date,
        r.description ?? "",
        r.reference ?? "",
        r.status,
        r.created_by_name ?? "",
        r.created_at,
      ]);
      const totals = ["TOTALS", formatCurrencyVal(totalsMap["amount"]), "", "", "", "", "", ""];
      return { headers, rows: mappedRows, totals, title: "Expenses Report" };
    }
    case "profit": {
      const headers = [
        "Period",
        "Gross Sales",
        "Discounts",
        "Tax",
        "Net Sales",
        "Received",
        "Outstanding",
        "Expenses",
        "Profit",
      ];
      const mappedRows = (rows as ProfitReportRow[]).map((r) => [
        r.period,
        formatCurrencyVal(Number(r.gross_sales)),
        formatCurrencyVal(Number(r.discounts)),
        formatCurrencyVal(Number(r.tax)),
        formatCurrencyVal(Number(r.net_sales)),
        formatCurrencyVal(Number(r.payments_received)),
        formatCurrencyVal(Number(r.outstanding)),
        formatCurrencyVal(Number(r.total_expenses)),
        formatCurrencyVal(Number(r.profit)),
      ]);
      const totals = [
        "TOTALS",
        formatCurrencyVal(totalsMap["gross_sales"]),
        formatCurrencyVal(totalsMap["discounts"]),
        formatCurrencyVal(totalsMap["tax"]),
        formatCurrencyVal(totalsMap["net_sales"]),
        formatCurrencyVal(totalsMap["payments_received"]),
        formatCurrencyVal(totalsMap["outstanding"]),
        formatCurrencyVal(totalsMap["total_expenses"]),
        formatCurrencyVal(totalsMap["profit"]),
      ];
      return { headers, rows: mappedRows, totals, title: "Profit & Loss Report" };
    }
    case "production": {
      const headers = [
        "Order #",
        "Customer",
        "Product",
        "SKU",
        "Qty",
        "Status",
        "Priority",
        "Scheduled Start",
        "Scheduled End",
        "Actual Start",
        "Actual End",
        "Created",
      ];
      const mappedRows = (rows as ProductionReportRow[]).map((r) => [
        r.order_number,
        r.customer_name ?? "",
        r.product_name,
        r.product_sku ?? "",
        r.quantity,
        r.status,
        r.priority,
        r.scheduled_start_date ?? "",
        r.scheduled_end_date ?? "",
        r.actual_start_date ?? "",
        r.actual_end_date ?? "",
        r.created_at,
      ]);
      const totals = ["TOTALS", "", "", "", totalsMap["quantity"] ?? 0, "", "", "", "", "", "", ""];
      return { headers, rows: mappedRows, totals, title: "Production Report" };
    }
    case "inventory": {
      const headers = [
        "Code",
        "Name",
        "Unit",
        "Current Stock",
        "Reserved",
        "Available",
        "Reorder Level",
        "Min Stock",
        "Purchase Price",
        "Low Stock",
      ];
      const mappedRows = (rows as InventoryReportRow[]).map((r) => [
        r.code ?? "",
        r.name,
        r.unit,
        r.current_stock,
        r.reserved_stock,
        r.available_stock,
        r.reorder_level,
        r.min_stock,
        formatCurrencyVal(Number(r.purchase_price)),
        r.is_low_stock ? "YES" : "NO",
      ]);
      const totals = [
        "TOTALS",
        "",
        "",
        totalsMap["current_stock"] ?? 0,
        totalsMap["reserved_stock"] ?? 0,
        totalsMap["available_stock"] ?? 0,
        "",
        "",
        "",
        "",
      ];
      return { headers, rows: mappedRows, totals, title: "Inventory Report" };
    }
    case "delivery": {
      const headers = [
        "Order #",
        "Delivery #",
        "Customer",
        "Delivery Date",
        "SKU",
        "Product",
        "Ordered Qty",
        "Dispatched Qty",
        "Remaining Qty",
        "Status",
        "Vehicle",
        "Driver",
        "Tracking #",
      ];
      const mappedRows = (rows as DeliveryReportRow[]).map((r) => [
        r.order_number,
        r.delivery_number,
        r.customer_name ?? "",
        r.delivery_date ?? r.expected_delivery_date ?? "",
        r.sku ?? "",
        r.product_name ?? "",
        r.ordered_quantity ?? 0,
        r.dispatched_quantity ?? 0,
        r.remaining_quantity ?? 0,
        r.status,
        r.vehicle ?? "",
        r.driver ?? "",
        r.tracking_number ?? "",
      ]);
      const deliveryRows = rows as DeliveryReportRow[];
      const totals = [
        `TOTAL ROWS: ${rows.length}`,
        "",
        "",
        "",
        "",
        "",
        deliveryRows.reduce((sum, r) => sum + (Number(r.ordered_quantity) || 0), 0),
        deliveryRows.reduce((sum, r) => sum + (Number(r.dispatched_quantity) || 0), 0),
        deliveryRows.reduce((sum, r) => sum + (Number(r.remaining_quantity) || 0), 0),
        "",
        "",
        "",
        "",
      ];
      return { headers, rows: mappedRows, totals, title: "Delivery Report" };
    }
    case "returns": {
      const headers = [
        "Return #",
        "Return Date",
        "Customer",
        "Order #",
        "Delivery #",
        "Invoice #",
        "SKU",
        "Product",
        "Returned Qty",
        "Condition",
        "Status",
        "Adjustment",
        "Amount",
        "Reason",
      ];
      const mappedRows = (rows as GoodsReturnReportRow[]).map((r) => [
        r.return_number,
        r.return_date,
        r.customer_name ?? "",
        r.order_number ?? "",
        r.delivery_number ?? "",
        r.invoice_number ?? "",
        r.sku ?? "",
        r.product_name ?? "",
        r.returned_quantity ?? 0,
        r.product_condition,
        r.status,
        r.adjustment_type ?? "",
        formatCurrencyVal(Number(r.adjustment_amount)),
        r.reason ?? "",
      ]);
      const returnRows = rows as GoodsReturnReportRow[];
      const totals = [
        `TOTAL ROWS: ${rows.length}`,
        "",
        "",
        "",
        "",
        "",
        "",
        "",
        returnRows.reduce((sum, r) => sum + (Number(r.returned_quantity) || 0), 0),
        "",
        "",
        "",
        formatCurrencyVal(returnRows.reduce((sum, r) => sum + (Number(r.adjustment_amount) || 0), 0)),
        "",
      ];
      return { headers, rows: mappedRows, totals, title: "Goods Returns Report" };
    }
  }
}

async function fetchReportData(type: ReportType, filters: ReportFilters): Promise<ReportExportData> {
  let rows: ReportRow[] = [];
  const exportLimit = 50000;

  switch (type) {
    case "sales":
      rows = await getSalesReport(filters as SalesReportFilters, exportLimit, 0);
      break;
    case "orders":
      rows = await getOrdersReport(filters as OrdersReportFilters, exportLimit, 0);
      break;
    case "payments":
      rows = await getPaymentsReport(filters as PaymentsReportFilters, exportLimit, 0);
      break;
    case "customer_due":
      rows = await getCustomerDueReport(filters as CustomerDueReportFilters, exportLimit, 0);
      break;
    case "expenses":
      rows = await getExpensesReport(filters as ExpensesReportFilters, exportLimit, 0);
      break;
    case "profit":
      rows = await getProfitReport(filters as ProfitReportFilters, exportLimit, 0);
      break;
    case "production":
      rows = await getProductionReport(filters as ProductionReportFilters, exportLimit, 0);
      break;
    case "inventory":
      rows = await getInventoryReport(filters as InventoryReportFilters, exportLimit, 0);
      break;
    case "delivery":
      rows = await getDeliveryReport(filters as DeliveryReportFilters, exportLimit, 0);
      break;
    case "returns":
      rows = await getReturnsReport(filters as ReturnsReportFilters, exportLimit, 0);
      break;
  }

  return getReportConfig(type, rows);
}

export type SalesReportVariant =
  | "gst_paid_summary"
  | "sale_details_product_wise"
  | "state_wise_gst"
  | "detailed_transactions";

/**
 * Exports Detailed Sales Transactions table in the exact 8-column structure:
 * 1. ORDER #
 * 2. DATE
 * 3. CUSTOMER
 * 4. DISTRICT
 * 5. PRODUCT
 * 6. QUALITY STANDARD
 * 7. QTY
 * 8. IS:498
 *
 * Preserves all active filters and screen table sorting order.
 */
export async function exportDetailedSalesTransactions(
  filters: SalesReportFilters,
  format: ExportFormat,
  sortConfig?: { key: string; direction: "asc" | "desc" } | null
): Promise<{ content: string; contentType: string; filename: string }> {
  const context = await getAuthContext();
  if (!context) redirect("/login?error=account_unavailable");

  const isAdminOrSuper = context.roleKey === "admin" || context.roleKey === "super_admin";
  if (!isAdminOrSuper) {
    throw new Error("Forbidden: Exporting sales report is restricted to Admin and Super Admin");
  }

  const supabase = await createServerSupabaseClient();
  if (!supabase) throw new Error("Supabase client not available");

  let companyName = context.businessName || "SANKALP IRRIGATION";
  if (context.user?.business_id) {
    const { data: bData } = await supabase
      .from("businesses")
      .select("name, legal_name")
      .eq("id", context.user.business_id)
      .maybeSingle();
    if (bData) {
      companyName = bData.legal_name || bData.name || companyName;
    }
  }

  // Fetch all matching records via single backend source of truth
  const bundle = await getSalesReportBundle(filters, 50000, 0);
  const rows = [...bundle.rows];

  // Maintain active screen sort if provided
  if (sortConfig && sortConfig.key) {
    const { key, direction } = sortConfig;
    rows.sort((a, b) => {
      const aVal = (a as any)[key];
      const bVal = (b as any)[key];
      if (aVal === null || aVal === undefined) return 1;
      if (bVal === null || bVal === undefined) return -1;
      if (typeof aVal === "string" && typeof bVal === "string") {
        return direction === "asc" ? aVal.localeCompare(bVal) : bVal.localeCompare(aVal);
      }
      if (typeof aVal === "number" && typeof bVal === "number") {
        return direction === "asc" ? aVal - bVal : bVal - aVal;
      }
      return 0;
    });
  }

  await auditExport(context, "sales", filters, format, rows.length);

  // Exact 8 columns as displayed
  const headers = [
    "ORDER #",
    "DATE",
    "CUSTOMER",
    "DISTRICT",
    "PRODUCT",
    "QUALITY STANDARD",
    "QTY",
    "IS:498",
  ];

  let totalQty = 0;
  let totalIS498 = 0;

  const dataRows = rows.map((r) => {
    const q = Number(r.quantity) || 0;
    const is498 = Number(r.qty_is_4985) || 0;
    totalQty += q;
    totalIS498 += is498;

    const customerDisplay =
      r.customer_company && r.customer_company !== r.customer_name
        ? `${r.customer_company} (${r.customer_name})`
        : r.customer_name;

    return [
      r.order_number,
      formatLedgerDate(r.order_date),
      customerDisplay,
      r.customer_district || "—",
      r.product_name,
      r.quality_standard || "—",
      q,
      is498,
    ];
  });

  const totalsRow = [
    "TOTAL",
    "",
    "",
    "",
    "",
    "",
    totalQty,
    totalIS498,
  ];

  const { startDate, endDate } = resolveDateRange(filters);
  const periodStr =
    startDate && endDate
      ? `${formatLedgerDate(startDate)} to ${formatLedgerDate(endDate)}`
      : startDate
      ? `From ${formatLedgerDate(startDate)}`
      : endDate
      ? `Up to ${formatLedgerDate(endDate)}`
      : "All Time";

  const filterParts: string[] = [`Period: ${periodStr}`];
  if (filters.district) filterParts.push(`District: ${filters.district}`);
  if (filters.status) filterParts.push(`Status: ${filters.status}`);
  const activeFiltersStr = filterParts.join("  |  ");

  const dateStr = new Date().toISOString().split("T")[0];
  const filename = `detailed_sales_transactions_${dateStr}.${format === "excel" ? "xlsx" : format}`;

  const exportData: DetailedSalesTableData = {
    companyName,
    reportTitle: "DETAILED SALES TRANSACTIONS",
    periodStr,
    activeFiltersStr,
    totalRecords: rows.length,
    headers,
    rows: dataRows,
    totals: totalsRow,
  };

  switch (format) {
    case "csv":
      return {
        content: generateDetailedSalesTableCSV(exportData),
        contentType: "text/csv; charset=utf-8",
        filename,
      };
    case "excel":
      return {
        content: generateDetailedSalesTableXLSX(exportData),
        contentType: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        filename,
      };
    case "pdf":
      return {
        content: generateDetailedSalesTablePDF(exportData),
        contentType: "application/pdf",
        filename,
      };
  }
}

export async function exportSalesReport(
  variant: SalesReportVariant,
  filters: SalesReportFilters,
  format: ExportFormat
): Promise<{ content: string; contentType: string; filename: string }> {
  if (variant === "detailed_transactions") {
    return exportDetailedSalesTransactions(filters, format);
  }
  const context = await getAuthContext();
  if (!context) redirect("/login?error=account_unavailable");

  const isAdminOrSuper = context.roleKey === "admin" || context.roleKey === "super_admin";
  if (!isAdminOrSuper) {
    throw new Error("Forbidden: Exporting sales report is restricted to Admin and Super Admin");
  }

  const supabase = await createServerSupabaseClient();
  if (!supabase) throw new Error("Supabase client not available");

  let companyName = context.businessName || "SANKALP IRRIGATION";
  if (context.user?.business_id) {
    const { data: bData } = await supabase
      .from("businesses")
      .select("name, legal_name")
      .eq("id", context.user.business_id)
      .maybeSingle();
    if (bData) {
      companyName = bData.legal_name || bData.name || companyName;
    }
  }

  const { startDate, endDate } = resolveDateRange(filters);
  const periodStr =
    startDate && endDate
      ? `${formatLedgerDate(startDate)} to ${formatLedgerDate(endDate)}`
      : startDate
      ? `From ${formatLedgerDate(startDate)}`
      : endDate
      ? `Up to ${formatLedgerDate(endDate)}`
      : "All Time";

  const dateStr = new Date().toISOString().split("T")[0];

  let query = supabase
    .from("orders")
    .select(
      `
      id, order_number, order_date, status, subtotal, discount_amount, tax_amount, cgst_amount, sgst_amount, igst_amount, tax_type, total_amount, paid_amount, due_amount, district, place_of_supply,
      customer_gstin, business_gstin,
      customer:customers!inner(
        id, name, company_name, phone, email, gst_number,
        customer_addresses(address, city, state, postal_code, district, address_type)
      ),
      items:order_items(
        id, product_id, product_name, quantity, unit_price, discount_rate, tax_rate, line_total, taxable_amount, cgst_amount, sgst_amount, igst_amount,
        product:products(id, name, sku)
      )
    `
    )
    .eq("business_id", context.user.business_id);

  if (filters.status) {
    query = query.eq("status", filters.status);
  } else {
    query = query.neq("status", "CANCELLED");
  }

  if (startDate) query = query.gte("order_date", startDate);
  if (endDate) query = query.lte("order_date", endDate);
  if (filters.customerId) query = query.eq("customer_id", filters.customerId);

  const { data: rawOrders, error } = await query.order("order_date", { ascending: true });
  if (error) throw error;

  const filteredOrders = ((rawOrders as unknown as OrderQueryResult[]) ?? []).filter((order) => {
    const addrs = order.customer?.customer_addresses as CustomerAddressQueryResult[] | undefined;
    const primaryAddr = addrs?.find((a) => a.address_type === "PRIMARY") ?? addrs?.[0];
    const rawDistrict = (order.district && order.district.trim()) || primaryAddr?.district?.trim() || null;
    const rawState = (order.place_of_supply && order.place_of_supply.trim()) || primaryAddr?.state?.trim() || null;

    if (!matchesDistrict(rawDistrict, rawState, filters.district)) {
      return false;
    }

    if (filters.productId) {
      const allItems = order.items ?? [];
      const hasProduct = allItems.some((it) => it.product_id === filters.productId);
      if (!hasProduct) return false;
    }

    return true;
  });

  await auditExport(context, "sales", filters, format, filteredOrders.length);

  if (variant === "state_wise_gst" || variant === "gst_paid_summary") {
    const filename = `gst_paid_sales_summary_${dateStr}.${format === "excel" ? "xls" : format}`;
    const headers = [
      "Sr. No.",
      "District",
      "Dealer Name & Address",
      "GST Number",
      "Month",
      "Taxable Amount",
      "IGST",
      "CGST",
      "SGST",
      "Cess",
      "Total",
      "Amount Paid (₹)",
      "Amount Due (₹)",
    ];

    let totalTaxable = 0;
    let totalIGST = 0;
    let totalCGST = 0;
    let totalSGST = 0;
    let totalSum = 0;
    let totalPaidSum = 0;
    let totalDueSum = 0;

    const rows = filteredOrders.map((order, idx) => {
      const addrs = order.customer?.customer_addresses as any[] | undefined;
      const primaryAddr = addrs?.find((a: any) => a.address_type === "PRIMARY") ?? addrs?.[0];
      const rawDistrict = (order.district && order.district.trim()) || primaryAddr?.district?.trim() || "-";
      const districtDisplay = resolveDistrictDisplayName(rawDistrict, null);

      const custName = order.customer?.name || "Customer";
      const compName = order.customer?.company_name;
      const dealerName = compName && compName !== custName ? `${compName} (${custName})` : custName;
      const addrComponents = [
        primaryAddr?.address,
        primaryAddr?.city,
        primaryAddr?.district,
        primaryAddr?.state,
        primaryAddr?.postal_code,
      ].filter(Boolean);
      const dealerWithAddr = addrComponents.length > 0 ? `${dealerName}, ${addrComponents.join(", ")}` : dealerName;

      const gstNo = order.customer_gstin || (order.customer as any)?.gst_number || "Unregistered";

      const orderD = new Date(order.order_date);
      const monthStr = !isNaN(orderD.getTime())
        ? orderD.toLocaleString("en-US", { month: "short", year: "numeric" })
        : "-";

      const taxable =
        Number(
          order.subtotal != null
            ? order.subtotal
            : Number(order.total_amount || 0) - Number(order.tax_amount || 0)
        ) || 0;
      const igst = Number(order.igst_amount || 0);
      const cgst = Number(order.cgst_amount || 0);
      const sgst = Number(order.sgst_amount || 0);
      const total = Number(order.total_amount || 0);

      const paidAmt = Number(order.paid_amount || 0);
      const dueAmt =
        order.status === "CANCELLED"
          ? 0
          : Math.max(0, Number(order.due_amount != null ? order.due_amount : total - paidAmt));

      totalTaxable += taxable;
      totalIGST += igst;
      totalCGST += cgst;
      totalSGST += sgst;
      totalSum += total;
      totalPaidSum += paidAmt;
      totalDueSum += dueAmt;

      return [
        idx + 1,
        districtDisplay,
        dealerWithAddr,
        gstNo,
        monthStr,
        formatIndianCurrency(taxable, true),
        formatIndianCurrency(igst, true),
        formatIndianCurrency(cgst, true),
        formatIndianCurrency(sgst, true),
        "0.00",
        formatIndianCurrency(total, true),
        formatIndianCurrency(paidAmt, true),
        formatIndianCurrency(dueAmt, true),
      ];
    });

    const totalsRow = [
      "TOTALS",
      "",
      "",
      "",
      "",
      formatIndianCurrency(totalTaxable, true),
      formatIndianCurrency(totalIGST, true),
      formatIndianCurrency(totalCGST, true),
      formatIndianCurrency(totalSGST, true),
      "0.00",
      formatIndianCurrency(totalSum, true),
      formatIndianCurrency(totalPaidSum, true),
      formatIndianCurrency(totalDueSum, true),
    ];

    const reportData = {
      companyName,
      reportTitle: "GST Paid / Sales Summary",
      periodStr,
      headers,
      rows,
      totals: totalsRow,
    };

    switch (format) {
      case "csv":
        return {
          content: generateStateWiseGstCSV(reportData),
          contentType: "text/csv; charset=utf-8",
          filename,
        };
      case "excel":
        return {
          content: generateStateWiseGstExcel(reportData),
          contentType: "application/vnd.ms-excel; charset=utf-8",
          filename,
        };
      case "pdf":
        return {
          content: generateStateWiseGstPDF(reportData),
          contentType: "application/pdf",
          filename,
        };
    }
  } else if (variant === "sale_details_product_wise") {
    // Dynamic Quality Standard columns configuration
    interface QualityStandardCol {
      name: string; // ONLY the configured Quality Standard name (e.g. "IS:4985 PVC Pipe", "IS:12785 Filters")
      productIds: string[];
    }

    let qualityStandardCols: QualityStandardCol[] = [];
    let reportTitleSuffix = "";
    let fileSuffix = "all_standards";

    if (filters.productId) {
      const { data: dbProduct, error: prodErr } = await supabase
        .from("products")
        .select("id, name, sku, quality_grade, quality_standard, qty_is_4985, qty_is_12786, qty_is_13487, qty_is_13488, qty_is_12785")
        .eq("id", filters.productId)
        .eq("business_id", context.user.business_id)
        .maybeSingle();

      if (prodErr || !dbProduct) {
        throw new Error("Selected product was not found in your business.");
      }

      // Show ONLY the selected product's configured Quality Standard name (never old product codes like 12-4-40-2)
      const selectedStandard = dbProduct.quality_standard || getProductQualityStandard(dbProduct);
      const standardName = selectedStandard || dbProduct.name || "Quality Standard";

      qualityStandardCols = [
        {
          name: standardName,
          productIds: [dbProduct.id],
        },
      ];
      reportTitleSuffix = ` (${standardName})`;
      fileSuffix = standardName.replace(/[^a-zA-Z0-9_-]/g, "_");
    } else {
      // Load all products for the business to dynamically discover configured Quality Standards
      const { data: dbProducts } = await supabase
        .from("products")
        .select("id, name, sku, quality_grade, quality_standard, qty_is_4985, qty_is_12786, qty_is_13487, qty_is_13488, qty_is_12785")
        .eq("business_id", context.user.business_id)
        .order("name");

      // Group products dynamically by their configured Quality Standard
      const standardMap = new Map<string, { name: string; productIds: string[] }>();

      for (const p of dbProducts || []) {
        const std = p.quality_standard || getProductQualityStandard(p);
        // Column header must be ONLY the Quality Standard name (never old product codes like 12-4-40-2 or 16-4-40-2)
        const standardName = std || p.name;
        if (!standardName) continue;

        if (!standardMap.has(standardName)) {
          standardMap.set(standardName, {
            name: standardName,
            productIds: [p.id],
          });
        } else {
          standardMap.get(standardName)!.productIds.push(p.id);
        }
      }

      // Also ensure any snapshotted quality standards in relevant orders are included
      for (const order of filteredOrders) {
        for (const it of order.items || []) {
          const itemStd =
            it.quality_standard ||
            it.product?.quality_standard ||
            getProductQualityStandard(it.product || undefined);
          if (itemStd && !standardMap.has(itemStd)) {
            standardMap.set(itemStd, {
              name: itemStd,
              productIds: it.product_id ? [it.product_id] : [],
            });
          }
        }
      }

      // Sort according to canonical QUALITY_STANDARDS order, then any custom standards alphabetically
      const canonicalOrder: readonly string[] = QUALITY_STANDARDS;
      qualityStandardCols = Array.from(standardMap.values()).sort((a, b) => {
        const idxA = canonicalOrder.indexOf(a.name as any);
        const idxB = canonicalOrder.indexOf(b.name as any);
        if (idxA !== -1 && idxB !== -1) return idxA - idxB;
        if (idxA !== -1) return -1;
        if (idxB !== -1) return 1;
        return a.name.localeCompare(b.name);
      });
    }

    // Filter to relevant orders
    const relevantOrders = filters.productId
      ? filteredOrders.filter((order) => {
          return (order.items || []).some((it) => it.product_id === filters.productId);
        })
      : filteredOrders;

    const columnTotals = new Array(qualityStandardCols.length).fill(0);
    let grandTotalQty = 0;

    const rows = relevantOrders.map((order, idx) => {
      const addrs = order.customer?.customer_addresses as any[] | undefined;
      const primaryAddr = addrs?.find((a: any) => a.address_type === "PRIMARY") ?? addrs?.[0];
      const rawDistrict = (order.district && order.district.trim()) || primaryAddr?.district?.trim() || "-";
      const districtDisplay = resolveDistrictDisplayName(rawDistrict, null);

      const custName = order.customer?.name || "Customer";
      const compName = order.customer?.company_name;
      const dealerName = compName && compName !== custName ? `${compName} (${custName})` : custName;
      const addrComponents = [
        primaryAddr?.address,
        primaryAddr?.city,
        primaryAddr?.district,
        primaryAddr?.state,
        primaryAddr?.postal_code,
      ].filter(Boolean);
      const dealerWithAddr = addrComponents.length > 0 ? `${dealerName}, ${addrComponents.join(", ")}` : dealerName;

      const gstNo = order.customer_gstin || (order.customer as any)?.gst_number || "Unregistered";
      const billNo = order.order_number;
      const billDate = formatLedgerDate(order.order_date);

      // Quantities for each configured quality standard column
      let orderTotalQty = 0;
      const standardQtys = qualityStandardCols.map((col, colIdx) => {
        let q = 0;
        for (const it of order.items || []) {
          const itemStd =
            it.quality_standard ||
            it.product?.quality_standard ||
            getProductQualityStandard(it.product || undefined);

          const matchesProductId = it.product_id && col.productIds.includes(it.product_id);
          const matchesStandardName = itemStd && itemStd === col.name;

          if (matchesProductId || matchesStandardName) {
            q += Number(it.quantity) || 0;
          }
        }
        columnTotals[colIdx] += q;
        orderTotalQty += q;
        return q;
      });

      grandTotalQty += orderTotalQty;

      return [
        idx + 1,
        districtDisplay,
        dealerWithAddr,
        gstNo,
        billNo,
        billDate,
        ...standardQtys,
        orderTotalQty,
      ];
    });

    const totalsRow = [
      "TOTALS",
      "",
      "",
      "",
      "",
      "",
      ...columnTotals,
      grandTotalQty,
    ];

    const filename = `sale_details_${fileSuffix}_${dateStr}.${format === "excel" ? "xls" : format}`;

    const reportData: SaleDetailsProductWiseData = {
      companyName,
      reportTitle: `Sale Details / Product-wise${reportTitleSuffix}`,
      periodStr,
      fixedHeaders: [
        "Sr. No.",
        "District",
        "Dealer Name & Address",
        "GST Number",
        "Bill No.",
        "Bill Date",
      ],
      products: qualityStandardCols.map((col) => ({
        id: col.name,
        name: col.name, // ONLY the configured Quality Standard name
        sku: null,
      })),
      rows,
      totals: totalsRow,
    };

    switch (format) {
      case "csv":
        return {
          content: generateSaleDetailsProductWiseCSV(reportData),
          contentType: "text/csv; charset=utf-8",
          filename,
        };
      case "excel":
        return {
          content: generateSaleDetailsProductWiseExcel(reportData),
          contentType: "application/vnd.ms-excel; charset=utf-8",
          filename,
        };
      case "pdf":
        return {
          content: generateSaleDetailsProductWisePDF(reportData),
          contentType: "application/pdf",
          filename,
        };
    }
  } else {
    // If format === "pdf", generate the 6-column Sales Ledger (Transactions) PDF
    if (format === "pdf") {
      let openingDebit = 0;
      let openingCredit = 0;
      const ledgerEntries: LedgerEntryRow[] = [];

      // Opening balance prior to startDate
      if (startDate) {
        let preQ = supabase
          .from("customer_ledger")
          .select(`
            debit, credit,
            customer:customers(
              customer_addresses(address, city, state, postal_code, district, address_type)
            )
          `)
          .eq("business_id", context.user.business_id)
          .lt("entry_date", startDate);

        if (filters.customerId) {
          preQ = preQ.eq("customer_id", filters.customerId);
        }

        const { data: preEntries } = await preQ;
        let preDebit = 0;
        let preCredit = 0;
        for (const pe of preEntries ?? []) {
          if (filters.district) {
            const addrs = (pe.customer as any)?.customer_addresses as CustomerAddressQueryResult[] | undefined;
            const primaryAddr = addrs?.find((a) => a.address_type === "PRIMARY") ?? addrs?.[0];
            if (!matchesDistrict(primaryAddr?.district, primaryAddr?.state, filters.district)) {
              continue;
            }
          }
          preDebit += Number(pe.debit || 0);
          preCredit += Number(pe.credit || 0);
        }
        const netPre = preDebit - preCredit;
        if (netPre > 0) openingDebit = netPre;
        else if (netPre < 0) openingCredit = Math.abs(netPre);
      }

      // Query customer ledger entries
      let ledgerQuery = supabase
        .from("customer_ledger")
        .select(`
          id, entry_type, entry_date, debit, credit, description, adjustment_id, created_at,
          customer:customers(
            id, name, company_name,
            customer_addresses(address, city, state, postal_code, district, address_type)
          ),
          order:orders(
            id, order_number, status, district, place_of_supply,
            items:order_items(product_id)
          ),
          payment:payments(id, payment_number, payment_method, reference),
          delivery:deliveries(id, delivery_number)
        `)
        .eq("business_id", context.user.business_id);

      if (filters.customerId) {
        ledgerQuery = ledgerQuery.eq("customer_id", filters.customerId);
      }
      if (startDate) ledgerQuery = ledgerQuery.gte("entry_date", startDate);
      if (endDate) ledgerQuery = ledgerQuery.lte("entry_date", endDate);

      const { data: rawLedger, error: ledgerError } = await ledgerQuery
        .order("entry_date", { ascending: true })
        .order("created_at", { ascending: true });

      if (ledgerError) throw ledgerError;

      const filteredLedger = (rawLedger ?? []).filter((e: any) => {
        if (filters.district) {
          const addrs = e.customer?.customer_addresses as CustomerAddressQueryResult[] | undefined;
          const primaryAddr = addrs?.find((a) => a.address_type === "PRIMARY") ?? addrs?.[0];
          const rawDistrict = (e.order?.district && e.order.district.trim()) || primaryAddr?.district?.trim() || null;
          const rawState = (e.order?.place_of_supply && e.order.place_of_supply.trim()) || primaryAddr?.state?.trim() || null;
          if (!matchesDistrict(rawDistrict, rawState, filters.district)) {
            return false;
          }
        }

        if (filters.status) {
          if (e.order && e.order.status !== filters.status) {
            return false;
          }
        } else {
          if (e.order && e.order.status === "CANCELLED") {
            return false;
          }
        }

        if (filters.productId) {
          if (e.order) {
            const items = e.order.items ?? [];
            if (!items.some((it: any) => it.product_id === filters.productId)) {
              return false;
            }
          }
        }

        return true;
      });

      for (const e of filteredLedger) {
        const d = Number(e.debit) || 0;
        const c = Number(e.credit) || 0;
        const cust = (Array.isArray(e.customer) ? e.customer[0] : e.customer) as any;
        const ord = (Array.isArray(e.order) ? e.order[0] : e.order) as any;
        const pay = (Array.isArray(e.payment) ? e.payment[0] : e.payment) as any;

        const custName = cust?.name || "Customer";
        const compName = cust?.company_name;
        const partyDisplayName = compName && compName !== custName ? `${compName} (${custName})` : custName;

        const del = (Array.isArray(e.delivery) ? e.delivery[0] : e.delivery) as any;
        let vchNo = "—";
        if (del?.delivery_number) {
          vchNo = del.delivery_number;
        } else if (pay?.payment_number) {
          vchNo = pay.payment_number;
        } else if (e.entry_type === "INVOICE") {
          vchNo = "LEGACY-INV";
        } else if (e.entry_type === "ADJUSTMENT") {
          vchNo = "ADJ-REV";
        }

        let vchType = "Journal";
        if (e.entry_type === "INVOICE") vchType = "Sales";
        else if (e.entry_type === "PAYMENT") vchType = "Receipt";
        else if (e.entry_type === "CREDIT_NOTE") vchType = "Credit Note";
        else if (e.entry_type === "DEBIT_NOTE") vchType = "Debit Note";
        else if (e.entry_type === "ADVANCE") vchType = "Receipt";
        else if (e.entry_type === "REFUND") vchType = "Payment";

        const isMaskedAdjustment =
          Boolean(e.adjustment_id) && context.roleKey !== "super_admin";
        const safeDescription = isMaskedAdjustment
          ? "Ledger Adjustment"
          : (e.description || (vchType === "Sales" ? "To Sales" : "By Receipt"));

        let particulars = "";
        if (filters.customerId) {
          particulars = safeDescription;
        } else {
          particulars = `${partyDisplayName}: ${safeDescription}`;
        }

        ledgerEntries.push({
          date: formatLedgerDate(e.entry_date),
          particulars,
          vchType,
          vchNo,
          debit: d > 0 ? d : null,
          credit: c > 0 ? c : null,
        });
      }

      // Fallback: If ledgerEntries is empty but matching orders exist, populate from orders
      if (ledgerEntries.length === 0 && filteredOrders.length > 0) {
        for (const order of filteredOrders) {
          const custName = order.customer?.name || "Customer";
          const compName = order.customer?.company_name;
          const partyDisplayName = compName && compName !== custName ? `${compName} (${custName})` : custName;
          const total = Number(order.total_amount || 0);

          ledgerEntries.push({
            date: formatLedgerDate(order.order_date),
            particulars: filters.customerId ? `To Sales (Order ${order.order_number})` : `${partyDisplayName}: To Sales (Order ${order.order_number})`,
            vchType: "Sales",
            vchNo: order.order_number,
            debit: total > 0 ? total : null,
            credit: null,
          });
        }
      }

      const salesLedgerData: LedgerReportData = {
        companyName,
        reportTitle: "Sales Ledger (Transactions)",
        periodStr,
        openingDebit,
        openingCredit,
        entries: ledgerEntries,
      };

      return {
        content: generateDetailedSalesPDF(salesLedgerData),
        contentType: "application/pdf",
        filename: `sales_ledger_transactions_${dateStr}.pdf`,
      };
    }

    // Detailed Sales Transactions with dynamic product columns (CSV / Excel)
    const filename = `detailed_sales_transactions_${dateStr}.${format === "excel" ? "xls" : format}`;

    const productMap = new Map<string, { id: string; name: string; sku: string | null }>();
    for (const order of filteredOrders) {
      for (const item of order.items || []) {
        if (!productMap.has(item.product_id)) {
          productMap.set(item.product_id, {
            id: item.product_id,
            name: item.product_name || item.product?.name || "Product",
            sku: item.product?.sku || null,
          });
        }
      }
    }
    const productList = Array.from(productMap.values()).sort((a, b) => a.name.localeCompare(b.name));

    const headers = [
      "Sr. No.",
      "District",
      "Dealer Name & Address",
      "GST Number",
      "Bill Number",
      "Bill Date",
      ...productList.map((p) => (p.sku ? `${p.name} (${p.sku})` : p.name)),
      "Total Qty",
      "Bill Amount",
      "Amount Paid (₹)",
      "Amount Due (₹)",
    ];

    const productTotals = new Array(productList.length).fill(0);
    let overallQtySum = 0;
    let overallAmountSum = 0;
    let overallPaidSum = 0;
    let overallDueSum = 0;

    const rows = filteredOrders.map((order, idx) => {
      const addrs = order.customer?.customer_addresses as any[] | undefined;
      const primaryAddr = addrs?.find((a: any) => a.address_type === "PRIMARY") ?? addrs?.[0];
      const rawDistrict = (order.district && order.district.trim()) || primaryAddr?.district?.trim() || "-";
      const districtDisplay = resolveDistrictDisplayName(rawDistrict, null);

      const custName = order.customer?.name || "Customer";
      const compName = order.customer?.company_name;
      const dealerName = compName && compName !== custName ? `${compName} (${custName})` : custName;
      const addrComponents = [
        primaryAddr?.address,
        primaryAddr?.city,
        primaryAddr?.district,
        primaryAddr?.state,
        primaryAddr?.postal_code,
      ].filter(Boolean);
      const dealerWithAddr = addrComponents.length > 0 ? `${dealerName}, ${addrComponents.join(", ")}` : dealerName;

      const gstNo = order.customer_gstin || (order.customer as any)?.gst_number || "Unregistered";
      const billNo = order.order_number;
      const billDate = formatLedgerDate(order.order_date);

      const itemMap = new Map<string, number>();
      let orderTotalQty = 0;
      for (const it of order.items || []) {
        const q = Number(it.quantity) || 0;
        itemMap.set(it.product_id, (itemMap.get(it.product_id) || 0) + q);
        orderTotalQty += q;
      }

      const productQtyCells = productList.map((p, pIdx) => {
        const q = itemMap.get(p.id) || 0;
        productTotals[pIdx] += q;
        return q > 0 ? q : 0;
      });

      const billAmount = Number(order.total_amount || 0);
      const paidAmt = Number(order.paid_amount || 0);
      const dueAmt =
        order.status === "CANCELLED"
          ? 0
          : Math.max(0, Number(order.due_amount != null ? order.due_amount : billAmount - paidAmt));

      overallQtySum += orderTotalQty;
      overallAmountSum += billAmount;
      overallPaidSum += paidAmt;
      overallDueSum += dueAmt;

      return [
        idx + 1,
        districtDisplay,
        dealerWithAddr,
        gstNo,
        billNo,
        billDate,
        ...productQtyCells,
        orderTotalQty,
        formatIndianCurrency(billAmount, true),
        formatIndianCurrency(paidAmt, true),
        formatIndianCurrency(dueAmt, true),
      ];
    });

    const totalsRow = [
      "TOTALS",
      "",
      "",
      "",
      "",
      "",
      ...productTotals,
      overallQtySum,
      formatIndianCurrency(overallAmountSum, true),
      formatIndianCurrency(overallPaidSum, true),
      formatIndianCurrency(overallDueSum, true),
    ];

    const reportData = {
      companyName,
      reportTitle: "Detailed Sales Transactions",
      periodStr,
      headers,
      productStartIndex: 6,
      rows,
      totals: totalsRow,
    };

    switch (format) {
      case "csv":
        return {
          content: generateDetailedSalesCSV(reportData),
          contentType: "text/csv; charset=utf-8",
          filename,
        };
      case "excel":
        return {
          content: generateDetailedSalesExcel(reportData),
          contentType: "application/vnd.ms-excel; charset=utf-8",
          filename,
        };
      default:
        throw new Error(`Unsupported format: ${format}`);
    }
  }
}

export async function exportReport(
  reportType: ReportType,
  filters: ReportFilters,
  format: ExportFormat
): Promise<{ content: string; contentType: string; filename: string }> {
  const context = await getAuthContext();
  if (!context) redirect("/login?error=account_unavailable");

  const config = REPORT_CONFIGS[reportType];
  if (!hasPermission({ permissions: context.permissions }, config.requiredPermission)) {
    throw new Error(`Forbidden: ${config.requiredPermission}`);
  }
  if (!hasPermission({ permissions: context.permissions }, config.exportPermission)) {
    throw new Error(`Forbidden: ${config.exportPermission}`);
  }

  if (reportType === "sales" || reportType === "profit") {
    const isAdminOrSuper = context.roleKey === "admin" || context.roleKey === "super_admin";
    if (!isAdminOrSuper) {
      throw new Error(`Forbidden: Exporting ${reportType} report is restricted to Admin and Super Admin`);
    }
  }

  const supabase = await createServerSupabaseClient();
  if (!supabase) throw new Error("Supabase client not available");

  let companyName = context.businessName || "SANKALP IRRIGATION";
  if (context.user?.business_id) {
    const { data: bData } = await supabase
      .from("businesses")
      .select("name, legal_name")
      .eq("id", context.user.business_id)
      .maybeSingle();
    if (bData) {
      companyName = bData.legal_name || bData.name || companyName;
    }
  }

  const { startDate, endDate } = resolveDateRange(filters);
  const periodStr =
    startDate && endDate
      ? `${formatLedgerDate(startDate)} to ${formatLedgerDate(endDate)}`
      : startDate
      ? `From ${formatLedgerDate(startDate)}`
      : endDate
      ? `Up to ${formatLedgerDate(endDate)}`
      : "All Time";

  const dateStr = new Date().toISOString().split("T")[0];
  const filename = `${reportType}_report_${dateStr}.${format === "excel" ? "xls" : format}`;

  // 1. SALES REPORT (Sales Ledger & District Summary)
  if (reportType === "sales") {
    const salesRows = await getSalesReport(filters as SalesReportFilters, 50000, 0);
    const { summary: districtSummaries, totals: districtTotals } = await getDistrictSalesSummary(
      filters as SalesReportFilters
    );
    await auditExport(context, reportType, filters, format, salesRows.length);

    const districtHeaders = [
      "District",
      "Orders",
      "Qty",
      "Taxable Sales",
      "CGST",
      "SGST",
      "IGST",
      "Total Sales",
      "Received",
      "Outstanding",
    ];
    const districtRows = districtSummaries.map((d) => [
      d.district,
      d.total_orders,
      d.total_quantity,
      formatIndianCurrency(d.taxable_sales, true),
      formatIndianCurrency(d.cgst, true),
      formatIndianCurrency(d.sgst, true),
      formatIndianCurrency(d.igst, true),
      formatIndianCurrency(d.total_sales, true),
      formatIndianCurrency(d.amount_received, true),
      formatIndianCurrency(d.outstanding_amount, true),
    ]);
    const districtTotalsRow = [
      "TOTALS",
      districtTotals.total_orders,
      districtTotals.total_quantity,
      formatIndianCurrency(districtTotals.taxable_sales, true),
      formatIndianCurrency(districtTotals.cgst, true),
      formatIndianCurrency(districtTotals.sgst, true),
      formatIndianCurrency(districtTotals.igst, true),
      formatIndianCurrency(districtTotals.total_sales, true),
      formatIndianCurrency(districtTotals.amount_received, true),
      formatIndianCurrency(districtTotals.outstanding_amount, true),
    ];

    // Build distinct sales ledger entries (1 row per sales invoice to prevent double counting)
    const distinctOrdersMap = new Map<string, {
      order_number: string;
      order_date: string;
      customer_name: string;
      customer_company: string | null;
      product_name: string;
      total_amount: number;
    }>();

    for (const r of salesRows) {
      if (!distinctOrdersMap.has(r.order_number)) {
        distinctOrdersMap.set(r.order_number, {
          order_number: r.order_number,
          order_date: r.order_date,
          customer_name: r.customer_name,
          customer_company: r.customer_company,
          product_name: r.product_name,
          total_amount: Number(r.net_amount || r.gross_amount || 0),
        });
      }
    }

    const ledgerEntries: LedgerEntryRow[] = Array.from(distinctOrdersMap.values())
      .sort((a, b) => new Date(a.order_date).getTime() - new Date(b.order_date).getTime())
      .map((o) => ({
        date: formatLedgerDate(o.order_date),
        particulars: `To Sales - ${o.customer_name}${o.customer_company ? ` (${o.customer_company})` : ""}`,
        vchType: "Sales",
        vchNo: o.order_number,
        debit: o.total_amount,
        credit: null,
      }));

    const salesData = {
      companyName,
      reportTitle: "Sales Report & Ledger",
      periodStr,
      districtHeaders,
      districtRows,
      districtTotals: districtTotalsRow,
      ledgerEntries,
    };

    switch (format) {
      case "csv":
        return {
          content: generateSalesLedgerCSV(salesData),
          contentType: "text/csv; charset=utf-8",
          filename,
        };
      case "excel":
        return {
          content: generateSalesLedgerExcel(salesData),
          contentType: "application/vnd.ms-excel; charset=utf-8",
          filename,
        };
      case "pdf":
        return {
          content: generateSalesLedgerPDF(salesData),
          contentType: "application/pdf",
          filename,
        };
    }
  }

  // 2. CUSTOMER DUE / CUSTOMER LEDGER REPORT
  if (reportType === "customer_due") {
    const customerId = (filters as CustomerDueReportFilters).customerId;

    if (customerId) {
      let openingDebit = 0;
      let openingCredit = 0;
      const ledgerEntries: LedgerEntryRow[] = [];
      let reportTitle = "Customer Due & Accounts Ledger Report";

      const { data: cust } = await supabase
        .from("customers")
        .select("id, name, company_name")
        .eq("id", customerId)
        .eq("business_id", context.user.business_id)
        .maybeSingle();

      if (cust) {
        reportTitle = `${cust.name}${cust.company_name ? ` (${cust.company_name})` : ""} - Customer Due & Ledger Statement`;
      }

      // Compute opening balance prior to startDate or from customer_opening_balances
      if (startDate) {
        let opFound = false;
        try {
          const { data: periodBal } = await supabase.rpc("get_customer_period_balance", {
            p_business_id: context.user.business_id,
            p_customer_id: customerId,
            p_start_date: startDate,
            p_end_date: clampAsOfDateToTodayIST(endDate),
          });

          if (periodBal && periodBal.length > 0) {
            const bal = periodBal[0];
            const opBal = Number(bal.opening_balance || 0);
            if (bal.opening_balance_type === "RECEIVABLE" || opBal > 0) {
              openingDebit = Math.abs(opBal);
              openingCredit = 0;
            } else if (bal.opening_balance_type === "PAYABLE" || opBal < 0) {
              openingCredit = Math.abs(opBal);
              openingDebit = 0;
            }
            opFound = true;
          }
        } catch (err) {
          console.warn("get_customer_period_balance RPC failed, falling back to direct ledger sum:", err);
        }

        if (!opFound) {
          // Fallback: permanent initial opening balance + all ledger transactions prior to startDate
          const { data: cob } = await supabase
            .from("customer_opening_balances")
            .select("initial_amount, initial_balance_type, initial_as_on_date, amount, balance_type, as_on_date")
            .eq("business_id", context.user.business_id)
            .eq("customer_id", customerId)
            .is("deleted_at", null)
            .order("as_on_date", { ascending: false })
            .limit(1)
            .maybeSingle();

          let baseSigned = 0;
          if (cob) {
            const amt = Math.abs(Number(cob.initial_amount ?? cob.amount ?? 0));
            const type = cob.initial_balance_type || cob.balance_type || "RECEIVABLE";
            baseSigned = type === "RECEIVABLE" ? amt : -amt;
          }

          const { data: priorEntries } = await supabase
            .from("customer_ledger")
            .select("debit, credit")
            .eq("business_id", context.user.business_id)
            .eq("customer_id", customerId)
            .lt("entry_date", startDate);

          let priorDebit = 0;
          let priorCredit = 0;
          for (const pe of priorEntries || []) {
            priorDebit += Number(pe.debit || 0);
            priorCredit += Number(pe.credit || 0);
          }

          const netPrior = baseSigned + priorDebit - priorCredit;
          if (netPrior >= 0) {
            openingDebit = netPrior;
            openingCredit = 0;
          } else {
            openingCredit = Math.abs(netPrior);
            openingDebit = 0;
          }
        }
      } else {
        // All Time statement: Use permanent initial opening balance
        const { data: opEntry } = await supabase
          .from("customer_opening_balances")
          .select("initial_amount, initial_balance_type, initial_as_on_date, amount, balance_type, as_on_date")
          .eq("business_id", context.user.business_id)
          .eq("customer_id", customerId)
          .is("deleted_at", null)
          .order("as_on_date", { ascending: false })
          .limit(1)
          .maybeSingle();

        if (opEntry) {
          const amt = Math.abs(Number(opEntry.initial_amount ?? opEntry.amount ?? 0));
          const type = opEntry.initial_balance_type || opEntry.balance_type;
          if (type === "RECEIVABLE") {
            openingDebit = amt;
            openingCredit = 0;
          } else if (type === "PAYABLE") {
            openingCredit = amt;
            openingDebit = 0;
          }
        }
      }

      let q = supabase
        .from("customer_ledger")
        .select("*, orders(id, order_number, total_amount, paid_amount, due_amount, status), payments(id, payment_number, amount, order_id), deliveries(id, delivery_number)")
        .eq("business_id", context.user.business_id)
        .eq("customer_id", customerId);

      if (startDate) q = q.gte("entry_date", startDate);
      if (endDate) q = q.lte("entry_date", endDate);

      const { data: cEntries } = await q
        .order("entry_date", { ascending: true })
        .order("created_at", { ascending: true })
        .order("id", { ascending: true });

      // Enrich Super Admin adjustment entries with voucher details without modifying existing joins
      const adjIds = Array.from(
        new Set((cEntries ?? []).map((e: any) => e.adjustment_id).filter(Boolean))
      );
      const adjMap = new Map<string, any>();
      if (adjIds.length > 0 && context.roleKey === "super_admin") {
        const { data: adjRows } = await supabase
          .from("customer_ledger_adjustments")
          .select("id, voucher_number, adjustment_type, is_reversal, narration, status")
          .eq("business_id", context.user.business_id)
          .in("id", adjIds);
        for (const row of adjRows ?? []) {
          adjMap.set(row.id, row);
        }
      }

      for (const e of cEntries ?? []) {
        const d = Number(e.debit) || 0;
        const c = Number(e.credit) || 0;
        const isMaskedAdjustment =
          Boolean((e as any).adjustment_id) && context.roleKey !== "super_admin";
        const adjInfo = (e as any).adjustment_id ? adjMap.get((e as any).adjustment_id) : null;
        const deliveryNum = (e as any).deliveries?.delivery_number || (e.description?.match(/Delivery\s+([A-Za-z0-9-]+)/i)?.[1]) || null;
        const orderNum = (e as any).orders?.order_number || (e.description?.match(/Inv\s+([A-Za-z0-9-]+)/i)?.[1]) || null;
        const paymentNum = (e as any).payments?.payment_number || null;

        const vchNo = isMaskedAdjustment
          ? "—"
          : adjInfo?.voucher_number ||
            deliveryNum ||
            orderNum ||
            paymentNum ||
            (e.description && !e.description.startsWith("To Sales") && !e.description.startsWith("By Payment")
              ? e.description
              : "—");
        const vchType =
          e.entry_type === "INVOICE"
            ? (deliveryNum ? "Delivery" : "Sales")
            : e.entry_type === "PAYMENT"
            ? "Receipt"
            : e.entry_type === "CREDIT_NOTE"
            ? "Credit Note"
            : e.entry_type === "DEBIT_NOTE"
            ? "Debit Note"
            : isMaskedAdjustment
            ? "Adjustment"
            : adjInfo
            ? (adjInfo.is_reversal
                ? "Reversal"
                : adjInfo.adjustment_type === "CREDIT"
                ? "Credit Adjustment"
                : "Debit Adjustment")
            : "Journal";

        let amountDue: number | null = null;
        if (e.entry_type === "INVOICE") {
          const ord = (e as any).orders;
          if (ord) {
            const tot = Number(ord.total_amount || d);
            const paid = Number(ord.paid_amount || 0);
            const due = ord.due_amount != null ? Number(ord.due_amount) : Math.max(0, tot - paid);
            amountDue = Math.max(0, due);
          } else {
            amountDue = d;
          }
        } else if (e.entry_type === "DEBIT_NOTE" || (e.entry_type === "ADJUSTMENT" && d > 0)) {
          amountDue = d;
        }

        let particulars = isMaskedAdjustment
          ? "Ledger Adjustment"
          : (adjInfo?.narration || e.description || "—");
        if (e.entry_type === "INVOICE") {
          if (deliveryNum && orderNum) {
            particulars = `Delivery ${deliveryNum} (Inv ${orderNum})`;
          } else if (deliveryNum) {
            particulars = `Delivery ${deliveryNum}`;
          } else if (orderNum) {
            particulars = `Invoice ${orderNum}`;
          } else {
            particulars = e.description || "To Sales";
          }
        } else if (e.entry_type === "PAYMENT") {
          if (paymentNum && orderNum) {
            particulars = `Payment ${paymentNum} for ${orderNum}`;
          } else if (paymentNum) {
            particulars = `Payment received (${paymentNum})`;
          } else {
            particulars = e.description || "By Payment received";
          }
        }

        ledgerEntries.push({
          date: formatLedgerDate(e.entry_date),
          particulars,
          vchType,
          vchNo,
          debit: d > 0 ? d : null,
          credit: c > 0 ? c : null,
          amountDue,
        });
      }

      await auditExport(context, reportType, filters, format, ledgerEntries.length);

      const ledgerData: LedgerReportData = {
        companyName,
        customerName: cust?.name,
        customerCompany: cust?.company_name || undefined,
        reportTitle: `${cust?.name || "Customer"}${cust?.company_name ? ` (${cust.company_name})` : ""} - Customer Due & Ledger Statement`,
        periodStr,
        openingDebit,
        openingCredit,
        entries: ledgerEntries,
      };

      switch (format) {
        case "csv":
          return {
            content: generateLedgerCSV(ledgerData),
            contentType: "text/csv; charset=utf-8",
            filename,
          };
        case "excel":
          return {
            content: generateLedgerExcel(ledgerData),
            contentType: "application/vnd.ms-excel; charset=utf-8",
            filename,
          };
        case "pdf":
          return {
            content: generateLedgerPDF(ledgerData),
            contentType: "application/pdf",
            filename,
          };
      }
    } else {
      // All customers: Customer Outstanding Report Table Export
      const reportData = await fetchReportData(reportType, filters);
      await auditExport(context, reportType, filters, format, reportData.rows.length);

      const outstandingData: CustomerOutstandingReportData = {
        companyName,
        reportTitle: reportData.title,
        periodStr,
        activeFiltersStr: (filters as CustomerDueReportFilters).minDueAmount
          ? `Min Due: ${(filters as CustomerDueReportFilters).minDueAmount}`
          : undefined,
        totalRecords: reportData.rows.length,
        headers: reportData.headers,
        rows: reportData.rows,
        totals: reportData.totals,
      };

      switch (format) {
        case "csv":
          return {
            content: generateCustomerOutstandingReportCSV(outstandingData),
            contentType: "text/csv; charset=utf-8",
            filename,
          };
        case "excel":
          return {
            content: generateCustomerOutstandingReportExcel(outstandingData),
            contentType: "application/vnd.ms-excel; charset=utf-8",
            filename,
          };
        case "pdf":
          return {
            content: generateCustomerOutstandingReportPDF(outstandingData),
            contentType: "application/pdf",
            filename,
          };
      }
    }
  }

  // 3. PAYMENTS REPORT (Receipt / Payment Ledger)
  if (reportType === "payments") {
    const paymentsRows = await getPaymentsReport(filters as PaymentsReportFilters, 50000, 0);
    await auditExport(context, reportType, filters, format, paymentsRows.length);

    const ledgerEntries: LedgerEntryRow[] = paymentsRows.map((p) => {
      const isRefund = p.status === "REFUNDED";
      const amt = Number(p.amount) || 0;
      return {
        date: formatLedgerDate(p.payment_date),
        particulars: `Received from ${p.customer_name}${p.payment_method ? ` (${p.payment_method})` : ""}${p.reference ? ` - Ref: ${p.reference}` : ""}`,
        vchType: isRefund ? "Payment" : "Receipt",
        vchNo: p.payment_number,
        debit: isRefund ? null : amt,
        credit: isRefund ? amt : null,
      };
    });

    const ledgerData = {
      companyName,
      reportTitle: "Receipt & Payment Ledger",
      periodStr,
      entries: ledgerEntries,
    };

    switch (format) {
      case "csv":
        return {
          content: generateLedgerCSV(ledgerData),
          contentType: "text/csv; charset=utf-8",
          filename,
        };
      case "excel":
        return {
          content: generateLedgerExcel(ledgerData),
          contentType: "application/vnd.ms-excel; charset=utf-8",
          filename,
        };
      case "pdf":
        return {
          content: generateLedgerPDF(ledgerData),
          contentType: "application/pdf",
          filename,
        };
    }
  }

  // 4. EXPENSES REPORT (Expense Ledger / Payment Book)
  if (reportType === "expenses") {
    const expenseRows = await getExpensesReport(filters as ExpensesReportFilters, 50000, 0);
    await auditExport(context, reportType, filters, format, expenseRows.length);

    const ledgerEntries: LedgerEntryRow[] = expenseRows.map((e) => ({
      date: formatLedgerDate(e.expense_date),
      particulars: `${e.category}: ${e.description || "Expense"}`,
      vchType: "Payment",
      vchNo: e.reference || `EXP-${e.id.slice(0, 8).toUpperCase()}`,
      debit: Number(e.amount) || 0,
      credit: null,
    }));

    const ledgerData = {
      companyName,
      reportTitle: "Expense Ledger (Payment Book)",
      periodStr,
      entries: ledgerEntries,
    };

    switch (format) {
      case "csv":
        return {
          content: generateLedgerCSV(ledgerData),
          contentType: "text/csv; charset=utf-8",
          filename,
        };
      case "excel":
        return {
          content: generateLedgerExcel(ledgerData),
          contentType: "application/vnd.ms-excel; charset=utf-8",
          filename,
        };
      case "pdf":
        return {
          content: generateLedgerPDF(ledgerData),
          contentType: "application/pdf",
          filename,
        };
    }
  }

  // 5. ORDERS REPORT (Sales Orders Register)
  if (reportType === "orders") {
    const ordersRows = await getOrdersReport(filters as OrdersReportFilters, 50000, 0);
    await auditExport(context, reportType, filters, format, ordersRows.length);

    const ledgerEntries: LedgerEntryRow[] = ordersRows.map((o) => ({
      date: formatLedgerDate(o.order_date),
      particulars: `${o.customer_name}${o.customer_company ? ` (${o.customer_company})` : ""} [${o.status}]`,
      vchType: "Sales Order",
      vchNo: o.order_number,
      debit: Number(o.total_amount) || null,
      credit: Number(o.paid_amount) || null,
    }));

    const ledgerData = {
      companyName,
      reportTitle: "Sales Orders Register",
      periodStr,
      entries: ledgerEntries,
    };

    switch (format) {
      case "csv":
        return {
          content: generateLedgerCSV(ledgerData),
          contentType: "text/csv; charset=utf-8",
          filename,
        };
      case "excel":
        return {
          content: generateLedgerExcel(ledgerData),
          contentType: "application/vnd.ms-excel; charset=utf-8",
          filename,
        };
      case "pdf":
        return {
          content: generateLedgerPDF(ledgerData),
          contentType: "application/pdf",
          filename,
        };
    }
  }

  // 6. PROFIT REPORT (Profit & Loss Statement)
  if (reportType === "profit") {
    const profitRows = await getProfitReport(filters as ProfitReportFilters, 50000, 0);
    await auditExport(context, reportType, filters, format, profitRows.length);

    const headers = [
      "Period",
      "Gross Sales",
      "Discounts",
      "Tax",
      "Net Sales",
      "Received",
      "Outstanding",
      "Expenses",
      "Profit",
    ];
    const rows = profitRows.map((r) => [
      r.period,
      formatIndianCurrency(Number(r.gross_sales), true),
      formatIndianCurrency(Number(r.discounts), true),
      formatIndianCurrency(Number(r.tax), true),
      formatIndianCurrency(Number(r.net_sales), true),
      formatIndianCurrency(Number(r.payments_received), true),
      formatIndianCurrency(Number(r.outstanding), true),
      formatIndianCurrency(Number(r.total_expenses), true),
      formatIndianCurrency(Number(r.profit), true),
    ]);

    const totalsMap = calculateReportTotals("profit", profitRows);
    const totals = [
      "TOTALS",
      formatIndianCurrency(totalsMap["gross_sales"], true),
      formatIndianCurrency(totalsMap["discounts"], true),
      formatIndianCurrency(totalsMap["tax"], true),
      formatIndianCurrency(totalsMap["net_sales"], true),
      formatIndianCurrency(totalsMap["payments_received"], true),
      formatIndianCurrency(totalsMap["outstanding"], true),
      formatIndianCurrency(totalsMap["total_expenses"], true),
      formatIndianCurrency(totalsMap["profit"], true),
    ];

    const opData: OperationalReportData = {
      companyName,
      reportTitle: "Profit & Loss Statement",
      periodStr,
      headers,
      rows,
      totals,
      numericColumnIndices: [1, 2, 3, 4, 5, 6, 7, 8],
    };

    switch (format) {
      case "csv":
        return {
          content: generateOperationalCSV(opData),
          contentType: "text/csv; charset=utf-8",
          filename,
        };
      case "excel":
        return {
          content: generateOperationalExcel(opData),
          contentType: "application/vnd.ms-excel; charset=utf-8",
          filename,
        };
      case "pdf":
        return {
          content: generateOperationalPDF(opData),
          contentType: "application/pdf",
          filename,
        };
    }
  }

  // 7. OPERATIONAL REPORTS (inventory, production, delivery)
  const reportData = await fetchReportData(reportType, filters);
  await auditExport(context, reportType, filters, format, reportData.rows.length);

  let numericColumnIndices: number[] = [];
  if (reportType === "inventory") {
    numericColumnIndices = [3, 4, 5, 6, 7, 8];
  } else if (reportType === "production") {
    numericColumnIndices = [4];
  } else if (reportType === "returns") {
    numericColumnIndices = [8, 12];
  }

  const opData: OperationalReportData = {
    companyName,
    reportTitle: reportData.title,
    periodStr,
    headers: reportData.headers,
    rows: reportData.rows,
    totals: reportData.totals,
    numericColumnIndices,
  };

  switch (format) {
    case "csv":
      return {
        content: generateOperationalCSV(opData),
        contentType: "text/csv; charset=utf-8",
        filename,
      };
    case "excel":
      return {
        content: generateOperationalExcel(opData),
        contentType: "application/vnd.ms-excel; charset=utf-8",
        filename,
      };
    case "pdf":
      return {
        content: generateOperationalPDF(opData),
        contentType: "application/pdf",
        filename,
      };
  }
}