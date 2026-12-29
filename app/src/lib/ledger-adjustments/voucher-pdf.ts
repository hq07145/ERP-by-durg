import { jsPDF } from "jspdf";
import autoTable from "jspdf-autotable";
import {
  ensurePdfUnicodeFont,
  formatINR,
  formatLedgerDate,
} from "@/lib/reports/ledger-formatter";
import type {
  LedgerAdjustmentStatus,
  LedgerAdjustmentType,
} from "@/types/ledger-adjustments";

export interface AdjustmentVoucherPdfInput {
  companyName: string;
  voucherNumber: string;
  financialYear: string;
  adjustmentDate: string;
  customerName: string;
  customerCompany?: string | null;
  adjustmentType: LedgerAdjustmentType;
  amount: number;
  currency: string;
  narration: string;
  referenceNumber?: string | null;
  status: LedgerAdjustmentStatus;
  isReversal: boolean;
  reversesVoucherNumber?: string | null;
  reversedByVoucherNumber?: string | null;
  reversalReason?: string | null;
  createdByName: string;
  createdAt: string;
  postedByName: string;
  postedAt: string;
}

const ONES = [
  "",
  "One",
  "Two",
  "Three",
  "Four",
  "Five",
  "Six",
  "Seven",
  "Eight",
  "Nine",
  "Ten",
  "Eleven",
  "Twelve",
  "Thirteen",
  "Fourteen",
  "Fifteen",
  "Sixteen",
  "Seventeen",
  "Eighteen",
  "Nineteen",
];
const TENS = [
  "",
  "",
  "Twenty",
  "Thirty",
  "Forty",
  "Fifty",
  "Sixty",
  "Seventy",
  "Eighty",
  "Ninety",
];

function twoDigitsToWords(n: number): string {
  if (n < 20) return ONES[n];
  const t = Math.floor(n / 10);
  const o = n % 10;
  return o > 0 ? `${TENS[t]} ${ONES[o]}` : TENS[t];
}

function integerToIndianWords(num: number): string {
  if (num === 0) return "Zero";
  let n = Math.floor(Math.abs(num));
  const parts: string[] = [];

  const crore = Math.floor(n / 10000000);
  if (crore > 0) {
    parts.push(`${integerToIndianWords(crore)} Crore`);
    n %= 10000000;
  }
  const lakh = Math.floor(n / 100000);
  if (lakh > 0) {
    parts.push(`${twoDigitsToWords(lakh)} Lakh`);
    n %= 100000;
  }
  const thousand = Math.floor(n / 1000);
  if (thousand > 0) {
    parts.push(`${twoDigitsToWords(thousand)} Thousand`);
    n %= 1000;
  }
  const hundred = Math.floor(n / 100);
  if (hundred > 0) {
    parts.push(`${ONES[hundred]} Hundred`);
    n %= 100;
  }
  if (n > 0) {
    parts.push(twoDigitsToWords(n));
  }
  return parts.join(" ");
}

export function amountToIndianCurrencyWords(amount: number): string {
  const safe = Math.max(0, Math.round((Number(amount) || 0) * 100) / 100);
  const rupees = Math.floor(safe);
  const paise = Math.round((safe - rupees) * 100);
  if (paise > 0) {
    return `INR ${integerToIndianWords(rupees)} Rupees and ${twoDigitsToWords(paise)} Paise Only`;
  }
  return `INR ${integerToIndianWords(rupees)} Rupees Only`;
}

/**
 * Generates a standalone printable A4 PDF for a single Customer Ledger Adjustment Voucher.
 * Reuses the repository's NotoSans Unicode font so the Indian Rupee symbol (₹) renders cleanly.
 * Returns base64 encoded PDF data safe for Next.js Server Action responses.
 */
export function generateAdjustmentVoucherPDF(v: AdjustmentVoucherPdfInput): string {
  const doc = new jsPDF({
    orientation: "portrait",
    unit: "pt",
    format: "a4",
  });
  ensurePdfUnicodeFont(doc);

  const pageWidth = doc.internal.pageSize.getWidth();
  const pageHeight = doc.internal.pageSize.getHeight();
  const margin = 40;
  const contentWidth = pageWidth - margin * 2;

  // Header
  doc.setFont("NotoSans", "bold");
  doc.setFontSize(15);
  doc.setTextColor(15, 23, 42);
  doc.text(v.companyName || "SANKALP IRRIGATION", pageWidth / 2, 48, { align: "center" });

  doc.setFont("NotoSans", "bold");
  doc.setFontSize(11);
  doc.text("CUSTOMER LEDGER ADJUSTMENT VOUCHER", pageWidth / 2, 68, { align: "center" });

  doc.setFont("NotoSans", "normal");
  doc.setFontSize(8.5);
  doc.setTextColor(71, 85, 105);
  const subLabel = v.isReversal
    ? "REVERSAL VOUCHER (COMPENSATING ENTRY)"
    : v.adjustmentType === "CREDIT"
    ? "CREDIT ADJUSTMENT / DISCOUNT VOUCHER"
    : "DEBIT ADJUSTMENT VOUCHER";
  doc.text(`${subLabel}  •  STATUS: ${v.status}`, pageWidth / 2, 83, { align: "center" });

  // Outer divider
  doc.setDrawColor(15, 23, 42);
  doc.setLineWidth(1);
  doc.line(margin, 95, pageWidth - margin, 95);

  // Reversed banner watermark if applicable
  let y = 112;
  if (v.status === "REVERSED" && v.reversedByVoucherNumber) {
    doc.setFillColor(254, 242, 242);
    doc.setDrawColor(225, 29, 72);
    doc.setLineWidth(0.75);
    doc.roundedRect(margin, y - 10, contentWidth, 28, 4, 4, "FD");
    doc.setFont("NotoSans", "bold");
    doc.setFontSize(8.5);
    doc.setTextColor(159, 18, 57);
    doc.text(
      `REVERSED BY VOUCHER ${v.reversedByVoucherNumber}${v.reversalReason ? ` — Reason: ${v.reversalReason}` : ""}`,
      pageWidth / 2,
      y + 7,
      { align: "center", maxWidth: contentWidth - 20 }
    );
    y += 32;
  } else if (v.isReversal && v.reversesVoucherNumber) {
    doc.setFillColor(248, 250, 252);
    doc.setDrawColor(100, 116, 139);
    doc.setLineWidth(0.75);
    doc.roundedRect(margin, y - 10, contentWidth, 28, 4, 4, "FD");
    doc.setFont("NotoSans", "bold");
    doc.setFontSize(8.5);
    doc.setTextColor(51, 65, 85);
    doc.text(
      `COMPENSATING REVERSAL FOR ORIGINAL VOUCHER ${v.reversesVoucherNumber}`,
      pageWidth / 2,
      y + 7,
      { align: "center", maxWidth: contentWidth - 20 }
    );
    y += 32;
  }

  // Metadata grid
  const typeText = v.isReversal
    ? `Reversal (${v.adjustmentType})`
    : v.adjustmentType === "CREDIT"
    ? "Credit Adjustment / Discount"
    : "Debit Adjustment";

  const customerLine = v.customerCompany
    ? `${v.customerName} (${v.customerCompany})`
    : v.customerName;

  autoTable(doc, {
    startY: y,
    margin: { left: margin, right: margin },
    theme: "grid",
    styles: {
      font: "NotoSans",
      fontSize: 8.5,
      textColor: [15, 23, 42],
      cellPadding: 6,
      lineColor: [203, 213, 225],
      lineWidth: 0.5,
    },
    columnStyles: {
      0: { cellWidth: 105, fontStyle: "bold", fillColor: [248, 250, 252] },
      1: { cellWidth: contentWidth / 2 - 105 },
      2: { cellWidth: 105, fontStyle: "bold", fillColor: [248, 250, 252] },
      3: { cellWidth: contentWidth / 2 - 105 },
    },
    body: [
      ["Voucher Number", v.voucherNumber, "Adjustment Date", formatLedgerDate(v.adjustmentDate)],
      ["Financial Year", `FY ${v.financialYear}`, "Voucher Status", v.status],
      ["Adjustment Type", typeText, "Reference #", v.referenceNumber || "—"],
      ["Customer", { content: customerLine, colSpan: 3 }],
    ],
  });

  const afterMetaY = (doc as any).lastAutoTable.finalY + 18;

  // Accounting Line Entry Table
  const isDebit = v.adjustmentType === "DEBIT";
  const debitStr = isDebit ? formatINR(v.amount, true) : "—";
  const creditStr = !isDebit ? formatINR(v.amount, true) : "—";
  const effectStr = isDebit
    ? `Increases customer due (+${formatINR(v.amount, true)})`
    : `Decreases customer due (−${formatINR(v.amount, true)})`;

  autoTable(doc, {
    startY: afterMetaY,
    margin: { left: margin, right: margin },
    theme: "grid",
    head: [["Particulars / Reason / Narration", "Debit (Dr)", "Credit (Cr)", "Ledger Effect"]],
    body: [[v.narration, debitStr, creditStr, effectStr]],
    foot: [
      [
        "TOTAL",
        isDebit ? formatINR(v.amount, true) : "₹0.00",
        !isDebit ? formatINR(v.amount, true) : "₹0.00",
        v.currency || "INR",
      ],
    ],
    styles: {
      font: "NotoSans",
      fontSize: 8.5,
      textColor: [15, 23, 42],
      cellPadding: 7,
      lineColor: [148, 163, 184],
      lineWidth: 0.5,
      overflow: "linebreak",
    },
    headStyles: {
      font: "NotoSans",
      fontStyle: "bold",
      fillColor: [241, 245, 249],
      textColor: [15, 23, 42],
      lineWidth: { top: 0.75, bottom: 0.75, left: 0.5, right: 0.5 },
    },
    footStyles: {
      font: "NotoSans",
      fontStyle: "bold",
      fillColor: [248, 250, 252],
      textColor: [15, 23, 42],
      lineWidth: { top: 0.75, bottom: 1, left: 0.5, right: 0.5 },
    },
    columnStyles: {
      0: { cellWidth: "auto" },
      1: { cellWidth: 85, halign: "right" },
      2: { cellWidth: 85, halign: "right" },
      3: { cellWidth: 130 },
    },
  });

  const afterTableY = (doc as any).lastAutoTable.finalY + 14;

  // Amount in words
  doc.setFont("NotoSans", "bold");
  doc.setFontSize(8.5);
  doc.setTextColor(15, 23, 42);
  doc.text("Amount in Words:", margin, afterTableY);
  doc.setFont("NotoSans", "normal");
  doc.text(amountToIndianCurrencyWords(v.amount), margin + 88, afterTableY, {
    maxWidth: contentWidth - 88,
  });

  // Audit & Signatures Block
  const auditY = afterTableY + 34;
  autoTable(doc, {
    startY: auditY,
    margin: { left: margin, right: margin },
    theme: "grid",
    head: [["Created By", "Posted By", "Authorized Super Admin Signature"]],
    body: [
      [
        `${v.createdByName}\n${new Date(v.createdAt).toLocaleString("en-IN", { timeZone: "Asia/Kolkata" })} IST`,
        `${v.postedByName}\n${new Date(v.postedAt).toLocaleString("en-IN", { timeZone: "Asia/Kolkata" })} IST`,
        "\n\n_____________________________",
      ],
    ],
    styles: {
      font: "NotoSans",
      fontSize: 8,
      textColor: [51, 65, 85],
      cellPadding: 8,
      lineColor: [203, 213, 225],
      lineWidth: 0.5,
      valign: "top",
    },
    headStyles: {
      font: "NotoSans",
      fontStyle: "bold",
      fillColor: [248, 250, 252],
      textColor: [15, 23, 42],
    },
    columnStyles: {
      0: { cellWidth: contentWidth / 3 },
      1: { cellWidth: contentWidth / 3 },
      2: { cellWidth: contentWidth / 3, halign: "center" },
    },
  });

  // Footer notice
  doc.setDrawColor(203, 213, 225);
  doc.setLineWidth(0.5);
  doc.line(margin, pageHeight - 48, pageWidth - margin, pageHeight - 48);

  doc.setFont("NotoSans", "normal");
  doc.setFontSize(7.5);
  doc.setTextColor(100, 116, 139);
  doc.text(
    "This is a computer-generated immutable Customer Ledger Adjustment Voucher. Original posted vouchers cannot be edited or deleted; corrections require a reversal voucher.",
    margin,
    pageHeight - 34,
    { maxWidth: contentWidth - 70 }
  );
  doc.text("Page 1 of 1", pageWidth - margin, pageHeight - 34, { align: "right" });

  return Buffer.from(doc.output("arraybuffer")).toString("base64");
}
