"use client";

import { useState } from "react";
import {
  useAccount,
  useReadContract,
  useWriteContract,
  useWaitForTransactionReceipt,
  useChainId,
  useConfig,
  useSwitchChain,
} from "wagmi";
import { waitForTransactionReceipt } from "wagmi/actions";
import type { Address, Hash } from "viem";
import { echoPayConfig, isContractConfigured, ARC_CHAIN_ID } from "@/lib/contracts/config";
import type { CreatorStats, Invoice, RecipientShare } from "@/lib/contracts/types";

export function useContractReady() {
  const chainId = useChainId();
  return {
    configured: isContractConfigured,
    onArc: chainId === ARC_CHAIN_ID,
    ready: isContractConfigured && chainId === ARC_CHAIN_ID,
  };
}

export function useEnsureArc() {
  const chainId = useChainId();
  const { switchChainAsync, isPending } = useSwitchChain();

  const ensureArc = async () => {
    if (chainId === ARC_CHAIN_ID) return true;
    await switchChainAsync({ chainId: ARC_CHAIN_ID });
    return true;
  };

  return { ensureArc, isSwitching: isPending, onArc: chainId === ARC_CHAIN_ID };
}

/* ------------------------------------------------------------------ */
/*  Reads                                                              */
/* ------------------------------------------------------------------ */

function validId(id?: bigint): id is bigint {
  return isContractConfigured && id !== undefined && id > 0n;
}

export function useInvoice(id?: bigint) {
  const query = useReadContract({
    ...echoPayConfig,
    functionName: "getInvoice",
    args: validId(id) ? [id] : undefined,
    query: { enabled: validId(id), retry: 1 },
  });

  return {
    invoice: query.data as Invoice | undefined,
    isLoading: query.isLoading,
    isError: query.isError,
    error: query.error,
    refetch: query.refetch,
  };
}

export function useSplits(id?: bigint) {
  const query = useReadContract({
    ...echoPayConfig,
    functionName: "getSplits",
    args: validId(id) ? [id] : undefined,
    query: { enabled: validId(id), retry: 1 },
  });

  return {
    splits: (query.data as RecipientShare[] | undefined) ?? [],
    isLoading: query.isLoading,
    refetch: query.refetch,
  };
}

export function useDispute(id?: bigint) {
  const query = useReadContract({
    ...echoPayConfig,
    functionName: "getDispute",
    args: validId(id) ? [id] : undefined,
    query: { enabled: validId(id), retry: 1 },
  });

  const data = query.data as readonly [Address, bigint, bigint, string] | undefined;
  return {
    raisedBy: data?.[0],
    raisedAt: data?.[1] ?? 0n,
    staleAt: data?.[2] ?? 0n,
    reason: data?.[3] ?? "",
    refetch: query.refetch,
  };
}

/** Per-account view of an invoice: what you paid, can dispute, and can claim back. */
export function useInvoiceAccount(id?: bigint, account?: Address) {
  const enabled = validId(id) && !!account;
  const args = enabled ? ([id, account] as const) : undefined;

  const paid = useReadContract({
    ...echoPayConfig,
    functionName: "paidBy",
    args,
    query: { enabled },
  });
  const dispute = useReadContract({
    ...echoPayConfig,
    functionName: "canDispute",
    args,
    query: { enabled },
  });
  const refund = useReadContract({
    ...echoPayConfig,
    functionName: "claimableRefund",
    args,
    query: { enabled },
  });
  const renewed = useReadContract({
    ...echoPayConfig,
    functionName: "renewedTo",
    args: validId(id) ? [id] : undefined,
    query: { enabled: validId(id) },
  });

  return {
    paidBy: (paid.data as bigint | undefined) ?? 0n,
    canDispute: dispute.data === true,
    claimableRefund: (refund.data as bigint | undefined) ?? 0n,
    renewedTo: (renewed.data as bigint | undefined) ?? 0n,
    refetch: () => {
      void paid.refetch();
      void dispute.refetch();
      void refund.refetch();
      void renewed.refetch();
    },
  };
}

/** Native USDC credited to the connected wallet and ready to withdraw. */
export function usePendingWithdrawal() {
  const { address } = useAccount();
  const query = useReadContract({
    ...echoPayConfig,
    functionName: "pendingWithdrawal",
    args: address ? [address] : undefined,
    query: { enabled: isContractConfigured && !!address },
  });
  return {
    amount: (query.data as bigint | undefined) ?? 0n,
    refetch: query.refetch,
  };
}

export function useMyInvoices() {
  const { address } = useAccount();

  const query = useReadContract({
    ...echoPayConfig,
    functionName: "getMyInvoices",
    args: address ? [address] : undefined,
    query: {
      enabled: isContractConfigured && !!address,
      retry: 1,
    },
  });

  const invoices = (query.data as Invoice[] | undefined) ?? [];

  return {
    invoices: [...invoices].reverse(),
    isLoading: query.isLoading,
    isError: query.isError,
    error: query.error,
    refetch: query.refetch,
  };
}

export function useCreatorStats() {
  const { address } = useAccount();
  const query = useReadContract({
    ...echoPayConfig,
    functionName: "getCreatorStats",
    args: address ? [address] : undefined,
    query: {
      enabled: isContractConfigured && !!address,
      retry: 1,
    },
  });

  return {
    stats: query.data as CreatorStats | undefined,
    isLoading: query.isLoading,
    refetch: query.refetch,
  };
}

/* ------------------------------------------------------------------ */
/*  Writes                                                             */
/* ------------------------------------------------------------------ */

function useTxWrite() {
  const config = useConfig();
  const { writeContractAsync, data: hash, isPending, error, reset } = useWriteContract();
  const receipt = useWaitForTransactionReceipt({ hash, chainId: ARC_CHAIN_ID });
  const { ensureArc } = useEnsureArc();

  /** Switch to Arc, send, wait for the receipt, and throw if the tx reverted on-chain. */
  const send = async (write: () => Promise<Hash>): Promise<Hash> => {
    await ensureArc();
    const txHash = await write();
    const r = await waitForTransactionReceipt(config, {
      hash: txHash,
      chainId: ARC_CHAIN_ID,
    });
    if (r.status !== "success") {
      throw new Error("Transaction reverted on-chain. Nothing was changed.");
    }
    return txHash;
  };

  return {
    send,
    writeContractAsync,
    hash,
    isPending: isPending || receipt.isLoading,
    // A receipt arriving does NOT mean success: a reverted tx also has a receipt.
    isSuccess: receipt.isSuccess && receipt.data?.status === "success",
    error: error || receipt.error,
    reset,
  };
}

export interface CreateInvoiceParams {
  description: string;
  amount: bigint;
  deadline: bigint;
  splits: { account: `0x${string}`; bps: number }[];
  arbiter: `0x${string}`;
  reviewPeriod: bigint;
  recurring: boolean;
  intervalDays: number;
}

export function useCreateInvoice() {
  const tx = useTxWrite();

  const createInvoice = (p: CreateInvoiceParams) =>
    tx.send(() =>
      tx.writeContractAsync({
        ...echoPayConfig,
        functionName: "createInvoice",
        args: [
          p.description,
          p.amount,
          p.deadline,
          p.splits,
          p.arbiter,
          p.reviewPeriod,
          p.recurring,
          p.intervalDays,
        ],
      }),
    );

  return { createInvoice, ...tx };
}

export type EchoAction =
  | "pay"
  | "release"
  | "refund"
  | "claimRefund"
  | "withdraw"
  | "raiseDispute"
  | "withdrawDispute"
  | "resolveDispute"
  | "refundStaleDispute"
  | "renew"
  | "cancelRecurring";

/**
 * Every invoice action, sharing one transaction state.
 * `pending` names the action in flight so the UI can show a spinner on the right button.
 */
export function useEchoActions() {
  const tx = useTxWrite();
  const [pending, setPending] = useState<EchoAction | null>(null);

  const run = async (action: EchoAction, write: () => Promise<Hash>) => {
    setPending(action);
    try {
      return await tx.send(write);
    } finally {
      setPending(null);
    }
  };

  const w = tx.writeContractAsync;
  const c = echoPayConfig;

  return {
    pending,
    hash: tx.hash,
    pay: (id: bigint, value: bigint) =>
      run("pay", () => w({ ...c, functionName: "payInvoice", args: [id], value })),
    release: (id: bigint) => run("release", () => w({ ...c, functionName: "release", args: [id] })),
    refund: (id: bigint) => run("refund", () => w({ ...c, functionName: "refund", args: [id] })),
    claimRefund: (id: bigint) =>
      run("claimRefund", () => w({ ...c, functionName: "claimRefund", args: [id] })),
    withdraw: () => run("withdraw", () => w({ ...c, functionName: "withdraw" })),
    raiseDispute: (id: bigint, reason: string) =>
      run("raiseDispute", () => w({ ...c, functionName: "raiseDispute", args: [id, reason] })),
    withdrawDispute: (id: bigint) =>
      run("withdrawDispute", () => w({ ...c, functionName: "withdrawDispute", args: [id] })),
    resolveDispute: (id: bigint, refundBps: number) =>
      run("resolveDispute", () =>
        w({ ...c, functionName: "resolveDispute", args: [id, refundBps] }),
      ),
    refundStaleDispute: (id: bigint) =>
      run("refundStaleDispute", () => w({ ...c, functionName: "refundStaleDispute", args: [id] })),
    renew: (id: bigint) => run("renew", () => w({ ...c, functionName: "renewInvoice", args: [id] })),
    cancelRecurring: (id: bigint) =>
      run("cancelRecurring", () => w({ ...c, functionName: "cancelRecurring", args: [id] })),
  };
}

/** Human-readable message for a failed action (wallet rejections return null = stay quiet). */
export function actionError(err: unknown): string | null {
  const msg = err instanceof Error ? err.message : String(err ?? "Transaction failed");
  if (/user rejected|user denied|rejected the request/i.test(msg)) return null;

  const known: Record<string, string> = {
    InvoiceExpired: "This invoice's deadline has passed.",
    PaymentTooLarge: "That is more than the remaining balance.",
    WrongStatus: "This invoice can't do that in its current state. Refresh and try again.",
    ReviewPeriodActive: "The review period is still running.",
    ReviewPeriodOver: "The review period has ended, so disputes are closed.",
    NotAuthorized: "Your wallet isn't allowed to do this on this invoice.",
    NoArbiter: "This invoice has no arbiter, so disputes are disabled.",
    NothingToClaim: "Nothing to claim.",
    DisputeNotStale: "The arbiter still has time to rule.",
    TransferFailed: "The transfer to your wallet failed.",
  };
  for (const [key, text] of Object.entries(known)) {
    if (msg.includes(key)) return text;
  }
  return msg.length > 160 ? `${msg.slice(0, 157)}…` : msg;
}
