"use client";

import { useEffect, useMemo, useState } from "react";
import Link from "next/link";
import {
  Loader2,
  ExternalLink,
  Copy,
  CheckCircle2,
  AlertCircle,
  ArrowLeft,
  Flag,
  RefreshCw,
  ShieldCheck,
  Lock,
  Undo2,
  Wallet,
  Scale,
  Clock,
} from "lucide-react";
import { useAccount } from "wagmi";
import { toast } from "sonner";
import { formatUnits } from "viem";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Textarea } from "@/components/ui/textarea";
import { Label } from "@/components/ui/label";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { Skeleton } from "@/components/ui/skeleton";
import { Separator } from "@/components/ui/separator";
import { Badge } from "@/components/ui/badge";
import { StatusBadge } from "@/components/invoice/StatusBadge";
import { ProgressBar } from "@/components/invoice/ProgressBar";
import { PaymentQR } from "@/components/invoice/PaymentQR";
import { ConnectWallet } from "@/components/wallet/ConnectWallet";
import {
  useInvoice,
  useSplits,
  useDispute,
  useInvoiceAccount,
  usePendingWithdrawal,
  useEchoActions,
  useContractReady,
  actionError,
  type EchoAction,
} from "@/hooks/use-echo-contract";
import { formatUsdc, formatTimestamp, parseUsdcInput, USDC_DECIMALS } from "@/lib/format";
import {
  getInvoiceStatus,
  remainingOf,
  bpsToPercent,
  hasArbiter,
  isActive,
  reviewEndsAt,
  formatDuration,
} from "@/lib/contracts/types";
import { truncateAddress, copyToClipboard } from "@/lib/utils";
import { EXPLORER_TX, EXPLORER_ADDRESS, isContractConfigured } from "@/lib/contracts/config";

export default function PayPage({ params }: { params: { id: string } }) {
  const idStr = params.id;
  const id = (() => {
    try {
      return /^\d+$/.test(idStr) ? BigInt(idStr) : undefined;
    } catch {
      return undefined;
    }
  })();

  const { address, isConnected } = useAccount();
  const { onArc } = useContractReady();
  const { invoice, isLoading, isError, refetch } = useInvoice(id);
  const { splits } = useSplits(id);
  const dispute = useDispute(id);
  const me = useInvoiceAccount(id, address);
  const credit = usePendingWithdrawal();
  const actions = useEchoActions();

  const [payAmount, setPayAmount] = useState("");
  const [disputeText, setDisputeText] = useState("");
  const [showDispute, setShowDispute] = useState(false);
  const [refundPct, setRefundPct] = useState("50");
  const [pageUrl, setPageUrl] = useState("");
  const [now, setNow] = useState(() => Date.now() / 1000);

  useEffect(() => {
    setPageUrl(window.location.href);
    const t = setInterval(() => setNow(Date.now() / 1000), 15_000);
    return () => clearInterval(t);
  }, []);

  // Prefill with the remaining balance only when that balance actually changes,
  // so a background refetch doesn't wipe a partial amount the user typed.
  const remainingKey = invoice ? remainingOf(invoice).toString() : "";
  useEffect(() => {
    if (!remainingKey) return;
    const rem = BigInt(remainingKey);
    if (rem > 0n) setPayAmount(formatUnits(rem, USDC_DECIMALS));
  }, [remainingKey]);

  const payWei = useMemo(() => parseUsdcInput(payAmount), [payAmount]);

  if (!isContractConfigured) {
    return (
      <EmptyState
        title="Contract not configured"
        body="Deploy EchoPay and set NEXT_PUBLIC_ECHOPAY_ADDRESS."
      />
    );
  }
  if (id === undefined) {
    return <EmptyState title="Invalid invoice" body="Invoice id must be a number." />;
  }
  if (isLoading) {
    return (
      <div className="mx-auto max-w-3xl px-4 py-16">
        <Skeleton className="mb-4 h-8 w-40" />
        <Skeleton className="h-80 w-full rounded-2xl" />
      </div>
    );
  }
  if (isError || !invoice) {
    return (
      <EmptyState
        title="Invoice not found"
        body={`No invoice #${idStr} on the configured contract.`}
      />
    );
  }

  const status = getInvoiceStatus(invoice, now);
  const remaining = remainingOf(invoice);
  const inEscrow = isActive(status) ? invoice.amountPaid : 0n;
  const lower = address?.toLowerCase();
  const isCreator = lower === invoice.creator.toLowerCase();
  const isArbiter = hasArbiter(invoice) && lower === invoice.arbiter.toLowerCase();
  const isRaiser = !!dispute.raisedBy && lower === dispute.raisedBy.toLowerCase();
  const isMajorityPayer = me.paidBy * 2n > invoice.amount;
  const reviewEnd = reviewEndsAt(invoice);
  const disputeStale = status === "disputed" && dispute.staleAt > 0n && now >= Number(dispute.staleAt);
  const busy = (a: EchoAction) => actions.pending === a;
  const anyBusy = actions.pending !== null;

  const canPay =
    (status === "pending" || status === "partial") &&
    isConnected &&
    onArc &&
    payWei !== null &&
    payWei > 0n &&
    payWei <= remaining;

  const canRelease =
    isConnected && (status === "releasable" || (status === "in_review" && isMajorityPayer));
  const canCreatorRefund =
    isCreator && (isActive(status) || status === "expired") && status !== "pending";
  const canExpiredRefund = isConnected && !isCreator && status === "expired";
  const canRenew =
    isCreator &&
    invoice.recurring &&
    !invoice.recurringCancelled &&
    status === "released" &&
    me.renewedTo === 0n &&
    invoice.nextRenewalAt > 0n &&
    now >= Number(invoice.nextRenewalAt);
  const canStopRecurring =
    isCreator && invoice.recurring && !invoice.recurringCancelled && me.renewedTo === 0n;

  const refreshAll = () => {
    void refetch();
    void dispute.refetch();
    void credit.refetch();
    me.refetch();
  };

  /** Run an action, toast the outcome, and refresh every read. */
  const act = async (fn: () => Promise<unknown>, success: string) => {
    try {
      await fn();
      toast.success(success);
      refreshAll();
      return true;
    } catch (err) {
      const msg = actionError(err);
      if (msg) toast.error(msg);
      return false;
    }
  };

  return (
    <div className="mx-auto max-w-3xl px-4 py-10 sm:py-14">
      <Link
        href="/dashboard"
        className="mb-6 inline-flex items-center gap-1.5 text-sm text-muted-foreground hover:text-echo-cyan transition-colors"
      >
        <ArrowLeft className="size-4" />
        Dashboard
      </Link>

      <div className="grid gap-6 lg:grid-cols-[1fr_200px]">
        <Card className="relative overflow-hidden border-echo-cyan/15 animate-fade-up">
          <div className="pointer-events-none absolute -left-10 top-0 h-40 w-40 rounded-full bg-echo-cyan/10 blur-3xl" />
          <CardHeader className="relative space-y-3">
            <div className="flex flex-wrap items-center gap-2">
              <p className="font-mono text-xs text-muted-foreground">
                Invoice #{invoice.id.toString()}
              </p>
              <StatusBadge status={status} />
              {invoice.recurring && (
                <Badge variant="secondary" className="gap-1">
                  <RefreshCw className="size-3" />
                  every {invoice.intervalDays}d
                </Badge>
              )}
              {hasArbiter(invoice) && (
                <Badge variant="secondary" className="gap-1">
                  <Scale className="size-3" />
                  arbitrated
                </Badge>
              )}
            </div>
            <CardTitle className="text-2xl leading-snug">{invoice.description}</CardTitle>
          </CardHeader>

          <CardContent className="relative space-y-6">
            {/* Amounts */}
            <div className="rounded-2xl border border-white/5 bg-black/25 p-5">
              <div className="flex flex-wrap items-end justify-between gap-3">
                <div>
                  <p className="text-xs uppercase tracking-wider text-muted-foreground">Total</p>
                  <p className="mt-1 font-display text-3xl font-semibold text-echo-cyan">
                    {formatUsdc(invoice.amount)}
                    <span className="ml-2 text-base font-normal text-muted-foreground">USDC</span>
                  </p>
                </div>
                <div className="grid grid-cols-2 gap-x-6 gap-y-1 text-right text-sm">
                  <p className="text-muted-foreground">Paid</p>
                  <p className="font-medium">{formatUsdc(invoice.amountPaid)}</p>
                  <p className="text-muted-foreground">Remaining</p>
                  <p className="font-medium text-echo-warn">{formatUsdc(remaining)}</p>
                  <p className="inline-flex items-center justify-end gap-1 text-muted-foreground">
                    <Lock className="size-3" /> In escrow
                  </p>
                  <p className="font-medium">{formatUsdc(inEscrow)}</p>
                </div>
              </div>
              <ProgressBar paid={invoice.amountPaid} total={invoice.amount} className="mt-4" />
              {me.paidBy > 0n && (
                <p className="mt-3 text-xs text-muted-foreground">
                  You paid {formatUsdc(me.paidBy)} USDC toward this invoice.
                </p>
              )}
            </div>

            <StatusAlert
              status={status}
              reviewEnd={reviewEnd}
              now={now}
              disputeReason={dispute.reason}
              disputeStaleAt={Number(dispute.staleAt)}
              hasArbiter={hasArbiter(invoice)}
            />

            {/* Pay */}
            {(status === "pending" || status === "partial") && (
              <div className="space-y-3">
                {!isConnected ? (
                  <div className="space-y-3 text-center">
                    <p className="text-sm text-muted-foreground">
                      Connect to pay any amount up to the remaining balance
                    </p>
                    <ConnectWallet className="w-full" />
                  </div>
                ) : (
                  <>
                    <div className="space-y-2">
                      <Label htmlFor="payAmt">Payment amount (USDC)</Label>
                      <div className="flex gap-2">
                        <Input
                          id="payAmt"
                          inputMode="decimal"
                          value={payAmount}
                          onChange={(e) => setPayAmount(e.target.value)}
                          className="font-mono"
                        />
                        <Button
                          type="button"
                          variant="secondary"
                          onClick={() => setPayAmount(formatUnits(remaining, USDC_DECIMALS))}
                        >
                          Max
                        </Button>
                      </div>
                      {payWei !== null && payWei > remaining && (
                        <p className="text-xs text-red-400">
                          Exceeds remaining ({formatUsdc(remaining)} USDC)
                        </p>
                      )}
                      <p className="text-xs text-muted-foreground">
                        Your payment is held in escrow, not sent to the recipients yet.
                      </p>
                    </div>
                    <Button
                      size="lg"
                      className="w-full"
                      disabled={!canPay || anyBusy}
                      onClick={() =>
                        payWei !== null &&
                        act(() => actions.pay(invoice.id, payWei), "Payment confirmed — held in escrow")
                      }
                    >
                      {busy("pay") ? (
                        <>
                          <Loader2 className="animate-spin" />
                          Paying…
                        </>
                      ) : (
                        <>Pay {payWei ? formatUsdc(payWei) : "—"} USDC</>
                      )}
                    </Button>
                  </>
                )}
              </div>
            )}

            {/* Primary escrow actions */}
            {(canRelease || me.claimableRefund > 0n || credit.amount > 0n || canExpiredRefund || disputeStale) && (
              <div className="grid gap-2 sm:grid-cols-2">
                {canRelease && (
                  <ActionButton
                    icon={CheckCircle2}
                    busy={busy("release")}
                    disabled={anyBusy}
                    onClick={() => act(() => actions.release(invoice.id), "Funds released to recipients")}
                  >
                    {status === "in_review" ? "Approve & release" : "Release funds"}
                  </ActionButton>
                )}
                {me.claimableRefund > 0n && (
                  <ActionButton
                    icon={Undo2}
                    busy={busy("claimRefund")}
                    disabled={anyBusy}
                    onClick={() => act(() => actions.claimRefund(invoice.id), "Refund sent to your wallet")}
                  >
                    Claim {formatUsdc(me.claimableRefund)} USDC refund
                  </ActionButton>
                )}
                {credit.amount > 0n && (
                  <ActionButton
                    icon={Wallet}
                    busy={busy("withdraw")}
                    disabled={anyBusy}
                    onClick={() => act(() => actions.withdraw(), "Withdrawn to your wallet")}
                  >
                    Withdraw {formatUsdc(credit.amount)} USDC
                  </ActionButton>
                )}
                {canExpiredRefund && (
                  <ActionButton
                    icon={Undo2}
                    variant="secondary"
                    busy={busy("refund")}
                    disabled={anyBusy}
                    onClick={() => act(() => actions.refund(invoice.id), "Payers can now claim refunds")}
                  >
                    Refund payers (expired)
                  </ActionButton>
                )}
                {disputeStale && (
                  <ActionButton
                    icon={Undo2}
                    variant="secondary"
                    busy={busy("refundStaleDispute")}
                    disabled={anyBusy}
                    onClick={() =>
                      act(() => actions.refundStaleDispute(invoice.id), "Payers can now claim refunds")
                    }
                  >
                    Refund payers (arbiter timed out)
                  </ActionButton>
                )}
              </div>
            )}

            {/* Arbiter ruling */}
            {isArbiter && status === "disputed" && (
              <div className="space-y-3 rounded-xl border border-echo-cyan/20 bg-echo-cyan/5 p-4">
                <p className="flex items-center gap-2 text-sm font-medium">
                  <Scale className="size-4" /> Your ruling as arbiter
                </p>
                <div className="flex items-center gap-3">
                  <Label htmlFor="refundPct" className="shrink-0 text-xs text-muted-foreground">
                    Refund to payers
                  </Label>
                  <Input
                    id="refundPct"
                    type="number"
                    min={0}
                    max={100}
                    step={1}
                    value={refundPct}
                    onChange={(e) => setRefundPct(e.target.value)}
                    className="w-24 font-mono"
                  />
                  <span className="text-sm text-muted-foreground">%</span>
                </div>
                <p className="text-xs text-muted-foreground">
                  {formatUsdc((inEscrow * BigInt(pctToBps(refundPct))) / 10_000n)} USDC back to payers,{" "}
                  {formatUsdc(inEscrow - (inEscrow * BigInt(pctToBps(refundPct))) / 10_000n)} USDC to
                  recipients.
                </p>
                <Button
                  size="sm"
                  disabled={anyBusy || pctToBps(refundPct) < 0}
                  onClick={() =>
                    act(
                      () => actions.resolveDispute(invoice.id, pctToBps(refundPct)),
                      "Ruling recorded",
                    )
                  }
                >
                  {busy("resolveDispute") ? <Loader2 className="animate-spin" /> : <ShieldCheck className="size-3.5" />}
                  Submit ruling
                </Button>
              </div>
            )}

            {/* Details */}
            {splits.length > 0 && (
              <div className="space-y-2">
                <p className="text-xs uppercase tracking-wider text-muted-foreground">
                  Split recipients
                </p>
                <div className="rounded-xl border border-white/5 divide-y divide-white/5">
                  {splits.map((s, i) => (
                    <div key={i} className="flex items-center justify-between gap-3 px-3 py-2.5 text-sm">
                      <a
                        href={EXPLORER_ADDRESS(s.account)}
                        target="_blank"
                        rel="noopener noreferrer"
                        className="font-mono text-xs hover:text-echo-cyan"
                      >
                        {truncateAddress(s.account, 5)}
                      </a>
                      <span className="text-echo-cyan tabular-nums">{bpsToPercent(Number(s.bps))}%</span>
                    </div>
                  ))}
                </div>
              </div>
            )}

            <div className="space-y-3 text-sm">
              <Detail
                label="Creator"
                value={truncateAddress(invoice.creator, 6)}
                href={EXPLORER_ADDRESS(invoice.creator)}
              />
              <Detail
                label="Arbiter"
                value={hasArbiter(invoice) ? truncateAddress(invoice.arbiter, 6) : "None (no disputes)"}
                href={hasArbiter(invoice) ? EXPLORER_ADDRESS(invoice.arbiter) : undefined}
              />
              <Detail label="Review period" value={formatDuration(Number(invoice.reviewPeriod))} />
              <Detail label="Created" value={formatTimestamp(invoice.createdAt)} />
              <Detail
                label="Deadline"
                value={invoice.deadline > 0n ? formatTimestamp(invoice.deadline) : "No deadline"}
              />
              {invoice.fundedAt > 0n && (
                <Detail label="Fully paid" value={formatTimestamp(invoice.fundedAt)} />
              )}
              {invoice.closedAt > 0n && <Detail label="Closed" value={formatTimestamp(invoice.closedAt)} />}
              {invoice.recurring && invoice.nextRenewalAt > 0n && me.renewedTo === 0n && (
                <Detail label="Renew after" value={formatTimestamp(invoice.nextRenewalAt)} />
              )}
            </div>

            {me.renewedTo > 0n && (
              <Link
                href={`/pay/${me.renewedTo.toString()}`}
                className="inline-flex items-center gap-1.5 text-sm text-echo-cyan hover:underline"
              >
                <RefreshCw className="size-3.5" />
                Next period: invoice #{me.renewedTo.toString()}
              </Link>
            )}

            {/* Secondary actions */}
            <Separator />
            <div className="flex flex-wrap gap-2">
              <Button
                variant="secondary"
                size="sm"
                onClick={async () => {
                  await copyToClipboard(window.location.href);
                  toast.success("Payment link copied");
                }}
              >
                <Copy className="size-3.5" />
                Copy link
              </Button>
              {actions.hash && (
                <Button variant="secondary" size="sm" asChild>
                  <a href={EXPLORER_TX(actions.hash)} target="_blank" rel="noopener noreferrer">
                    <ExternalLink className="size-3.5" />
                    Last tx
                  </a>
                </Button>
              )}
              {me.canDispute && (
                <Button variant="outline" size="sm" onClick={() => setShowDispute((v) => !v)}>
                  <Flag className="size-3.5" />
                  Dispute
                </Button>
              )}
              {isRaiser && status === "disputed" && (
                <Button
                  variant="outline"
                  size="sm"
                  disabled={anyBusy}
                  onClick={() => act(() => actions.withdrawDispute(invoice.id), "Dispute withdrawn")}
                >
                  {busy("withdrawDispute") ? <Loader2 className="animate-spin" /> : <Flag className="size-3.5" />}
                  Withdraw dispute
                </Button>
              )}
              {canCreatorRefund && (
                <Button
                  variant="outline"
                  size="sm"
                  disabled={anyBusy}
                  onClick={() => {
                    if (!window.confirm("Refund everything in escrow to the payers? This closes the invoice."))
                      return;
                    void act(() => actions.refund(invoice.id), "Invoice refunded");
                  }}
                >
                  {busy("refund") ? <Loader2 className="animate-spin" /> : <Undo2 className="size-3.5" />}
                  Refund payers
                </Button>
              )}
              {isCreator && status === "pending" && (
                <Button
                  variant="ghost"
                  size="sm"
                  disabled={anyBusy}
                  onClick={() => act(() => actions.refund(invoice.id), "Invoice cancelled")}
                >
                  Cancel invoice
                </Button>
              )}
              {canRenew && (
                <Button
                  size="sm"
                  disabled={anyBusy}
                  onClick={() => act(() => actions.renew(invoice.id), "Next period created")}
                >
                  {busy("renew") ? <Loader2 className="animate-spin" /> : <RefreshCw className="size-3.5" />}
                  Renew period
                </Button>
              )}
              {canStopRecurring && (
                <Button
                  variant="ghost"
                  size="sm"
                  disabled={anyBusy}
                  onClick={() => act(() => actions.cancelRecurring(invoice.id), "Recurring stopped")}
                >
                  Stop recurring
                </Button>
              )}
            </div>

            {showDispute && me.canDispute && (
              <div className="space-y-3 rounded-xl border border-red-500/20 bg-red-500/5 p-4">
                <Label htmlFor="dispute">Dispute reason</Label>
                <Textarea
                  id="dispute"
                  value={disputeText}
                  onChange={(e) => setDisputeText(e.target.value)}
                  placeholder="Describe the issue (max 200 chars)"
                  maxLength={200}
                />
                <p className="text-xs text-muted-foreground">
                  The invoice freezes until the arbiter rules or you withdraw the dispute. If the
                  arbiter doesn&apos;t rule within 30 days, payers can be refunded.
                </p>
                <Button
                  variant="destructive"
                  size="sm"
                  disabled={anyBusy || disputeText.trim().length === 0}
                  onClick={async () => {
                    const ok = await act(
                      () => actions.raiseDispute(invoice.id, disputeText.trim()),
                      "Dispute raised",
                    );
                    if (ok) setShowDispute(false);
                  }}
                >
                  {busy("raiseDispute") ? <Loader2 className="animate-spin" /> : <Flag className="size-3.5" />}
                  Submit dispute
                </Button>
              </div>
            )}
          </CardContent>
        </Card>

        <div className="space-y-4 animate-fade-up" style={{ animationDelay: "60ms" }}>
          {pageUrl && <PaymentQR url={pageUrl} />}
          <Card>
            <CardContent className="p-4 text-xs text-muted-foreground leading-relaxed">
              Payments are held in escrow. Recipients are paid when a majority payer approves or
              the review period ends without a dispute.
            </CardContent>
          </Card>
        </div>
      </div>
    </div>
  );
}

/** "37.5" → 3750 bps; returns -1 for invalid input. */
function pctToBps(pct: string): number {
  const n = Number(pct);
  if (!Number.isFinite(n) || n < 0 || n > 100) return -1;
  return Math.round(n * 100);
}

function StatusAlert({
  status,
  reviewEnd,
  now,
  disputeReason,
  disputeStaleAt,
  hasArbiter,
}: {
  status: ReturnType<typeof getInvoiceStatus>;
  reviewEnd: number;
  now: number;
  disputeReason: string;
  disputeStaleAt: number;
  hasArbiter: boolean;
}) {
  switch (status) {
    case "in_review":
      return (
        <Alert
          icon={Clock}
          tone="info"
          title="Paid in full — held in escrow"
          body={`Releases to recipients in ${formatDuration(reviewEnd - now)} unless a payer ${
            hasArbiter ? "disputes" : "is refunded by the creator"
          }. A majority payer can approve and release now.`}
        />
      );
    case "releasable":
      return (
        <Alert
          icon={CheckCircle2}
          tone="success"
          title="Review period over"
          body="No dispute was raised. Anyone can release the funds to the recipients."
        />
      );
    case "disputed":
      return (
        <Alert
          icon={Flag}
          tone="danger"
          title="Disputed — frozen"
          body={`${disputeReason || "Under dispute."} The arbiter can rule until ${formatTimestamp(
            disputeStaleAt,
          )}; after that, anyone can refund the payers.`}
        />
      );
    case "released":
      return (
        <Alert
          icon={CheckCircle2}
          tone="success"
          title="Released"
          body="Escrow credited to the recipients. Each recipient withdraws their share."
        />
      );
    case "refunded":
      return (
        <Alert
          icon={Undo2}
          tone="info"
          title="Refunded"
          body="Escrow returned to the payers. Each payer claims their share."
        />
      );
    case "resolved":
      return (
        <Alert
          icon={Scale}
          tone="info"
          title="Resolved by arbiter"
          body="The arbiter split the escrow. Payers claim refunds; recipients withdraw their share."
        />
      );
    case "expired":
      return (
        <Alert
          icon={AlertCircle}
          tone="danger"
          title="Expired"
          body="The deadline passed before full payment. Payments are closed and payers can be refunded."
        />
      );
    default:
      return null;
  }
}

function ActionButton({
  icon: Icon,
  busy,
  disabled,
  onClick,
  variant,
  children,
}: {
  icon: typeof CheckCircle2;
  busy: boolean;
  disabled: boolean;
  onClick: () => void;
  variant?: "secondary";
  children: React.ReactNode;
}) {
  return (
    <Button size="lg" variant={variant} className="w-full" disabled={disabled} onClick={onClick}>
      {busy ? <Loader2 className="animate-spin" /> : <Icon className="size-4" />}
      {children}
    </Button>
  );
}

function Detail({ label, value, href }: { label: string; value: string; href?: string }) {
  return (
    <div className="flex items-center justify-between gap-4">
      <span className="text-muted-foreground">{label}</span>
      {href ? (
        <a
          href={href}
          target="_blank"
          rel="noopener noreferrer"
          className="inline-flex items-center gap-1 font-mono text-xs hover:text-echo-cyan transition-colors"
        >
          {value}
          <ExternalLink className="size-3 opacity-50" />
        </a>
      ) : (
        <span className="text-right text-sm font-medium">{value}</span>
      )}
    </div>
  );
}

function Alert({
  icon: Icon,
  tone,
  title,
  body,
}: {
  icon: typeof CheckCircle2;
  tone: "success" | "danger" | "info";
  title: string;
  body: string;
}) {
  const cls =
    tone === "success"
      ? "border-echo-success/25 bg-echo-success/10 text-echo-success"
      : tone === "danger"
        ? "border-red-500/25 bg-red-500/10 text-red-400"
        : "border-echo-cyan/25 bg-echo-cyan/10 text-echo-cyan";
  return (
    <div className={`flex items-start gap-3 rounded-xl border p-4 text-sm ${cls}`}>
      <Icon className="mt-0.5 size-5 shrink-0" />
      <div>
        <p className="font-medium">{title}</p>
        <p className="mt-0.5 opacity-80">{body}</p>
      </div>
    </div>
  );
}

function EmptyState({ title, body }: { title: string; body: string }) {
  return (
    <div className="mx-auto max-w-md px-4 py-24 text-center">
      <h1 className="font-display text-2xl font-semibold">{title}</h1>
      <p className="mt-2 text-sm text-muted-foreground">{body}</p>
      <Button asChild className="mt-6" variant="secondary">
        <Link href="/">Back home</Link>
      </Button>
    </div>
  );
}
