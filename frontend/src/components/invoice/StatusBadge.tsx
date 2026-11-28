import { Badge } from "@/components/ui/badge";
import type { InvoiceStatus } from "@/lib/contracts/types";

const map: Record<
  InvoiceStatus,
  {
    label: string;
    variant: "success" | "default" | "warn" | "destructive" | "secondary";
  }
> = {
  pending: { label: "Pending", variant: "default" },
  partial: { label: "Partial", variant: "warn" },
  in_review: { label: "In escrow", variant: "warn" },
  releasable: { label: "Ready to release", variant: "success" },
  disputed: { label: "Disputed", variant: "destructive" },
  released: { label: "Released", variant: "success" },
  refunded: { label: "Refunded", variant: "secondary" },
  resolved: { label: "Resolved", variant: "secondary" },
  expired: { label: "Expired", variant: "destructive" },
};

export function StatusBadge({ status }: { status: InvoiceStatus }) {
  const cfg = map[status];
  return <Badge variant={cfg.variant}>{cfg.label}</Badge>;
}
