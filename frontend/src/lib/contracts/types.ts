/** On-chain `EchoPay.Status` enum, in declaration order. */
export enum ChainStatus {
  Open = 0,
  Funded = 1,
  Disputed = 2,
  Released = 3,
  Refunded = 4,
  Resolved = 5,
}

/** UI status derived from the chain status plus time and payment progress. */
export type InvoiceStatus =
  | "pending" // open, nothing paid
  | "partial" // open, partly paid
  | "in_review" // fully paid, held in escrow during the review period
  | "releasable" // review period over, anyone can release
  | "disputed"
  | "released"
  | "refunded"
  | "resolved"
  | "expired"; // open, deadline passed (refundable)

export interface RecipientShare {
  account: `0x${string}`;
  bps: number;
}

export interface Invoice {
  id: bigint;
  creator: `0x${string}`;
  arbiter: `0x${string}`;
  amount: bigint;
  amountPaid: bigint;
  description: string;
  deadline: bigint;
  reviewPeriod: bigint;
  status: number;
  recurring: boolean;
  recurringCancelled: boolean;
  intervalDays: number;
  parentId: bigint;
  nextRenewalAt: bigint;
  createdAt: bigint;
  fundedAt: bigint;
  closedAt: bigint;
}

export interface CreatorStats {
  invoiceCount: bigint;
  totalInvoiced: bigint;
  totalReleased: bigint;
  totalRefunded: bigint;
  inEscrow: bigint;
  openCount: bigint;
  fundedCount: bigint;
  disputedCount: bigint;
  releasedCount: bigint;
  refundedCount: bigint;
  expiredCount: bigint;
}

export const ZERO_ADDRESS = "0x0000000000000000000000000000000000000000";

export function hasArbiter(invoice: Invoice): boolean {
  return invoice.arbiter.toLowerCase() !== ZERO_ADDRESS;
}

export function remainingOf(invoice: Invoice): bigint {
  return invoice.amount - invoice.amountPaid;
}

/** Unix seconds when the review period ends (only meaningful once Funded). */
export function reviewEndsAt(invoice: Invoice): number {
  return Number(invoice.fundedAt + invoice.reviewPeriod);
}

export function getInvoiceStatus(invoice: Invoice, nowSec = Date.now() / 1000): InvoiceStatus {
  switch (invoice.status as ChainStatus) {
    case ChainStatus.Funded:
      return nowSec >= reviewEndsAt(invoice) ? "releasable" : "in_review";
    case ChainStatus.Disputed:
      return "disputed";
    case ChainStatus.Released:
      return "released";
    case ChainStatus.Refunded:
      return "refunded";
    case ChainStatus.Resolved:
      return "resolved";
    default: {
      const deadline = Number(invoice.deadline);
      if (deadline > 0 && nowSec > deadline) return "expired";
      return invoice.amountPaid > 0n ? "partial" : "pending";
    }
  }
}

/** Statuses where money is still locked in escrow. */
export function isActive(status: InvoiceStatus): boolean {
  return (
    status === "pending" ||
    status === "partial" ||
    status === "in_review" ||
    status === "releasable" ||
    status === "disputed"
  );
}

export function bpsToPercent(bps: number): string {
  return (bps / 100).toFixed(bps % 100 === 0 ? 0 : 2);
}

export function formatDuration(seconds: number): string {
  if (seconds <= 0) return "none";
  const days = Math.floor(seconds / 86_400);
  const hours = Math.floor((seconds % 86_400) / 3_600);
  if (days > 0) return hours > 0 ? `${days}d ${hours}h` : `${days}d`;
  const mins = Math.floor((seconds % 3_600) / 60);
  return hours > 0 ? `${hours}h ${mins}m` : `${mins}m`;
}
