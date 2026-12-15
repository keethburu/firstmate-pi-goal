// Firstmate Pi-only persistent goal coordinator extension.
//
// Owns:
// - The `/goal` Pi command (create, status, list, edit, pause, resume, cancel, verify, help).
// - Event-driven goal continuation on Pi lifecycle boundaries (`agent_settled`,
//   `session_start`, `session_compact`, and read-only observation of
//   `FM_BRANCH_DISPATCH_EVENT` settlements) without starting a second watcher
//   or polling loop.
// - Captain-input priority (`input` + `ctx.hasPendingMessages`) and effective
//   abort/interruption handling (`agent_settled` aborted flag).
// - Reliable Pi session usage-cost delta forwarding when numeric `usage.cost.total`
//   is present (never guessed when absent).
//
// `bin/fm-goal.sh` is the single owner of durable goal state under
// `$FM_STATE_OVERRIDE/goals/` (or `$FM_HOME/state/goals/`), live task
// reconciliation, duplicate-dispatch guards, ownership checks, budget
// enforcement, and evidence-backed completion.
// `.pi/extensions/fm-primary-pi-watch.ts` remains the single owner of watcher
// supervision.
import { spawnSync } from "node:child_process";
import { existsSync, readFileSync, statSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import type { AutocompleteItem } from "@earendil-works/pi-tui";

// Shared FirstMate supervision-branch event name and away-posture record check.
// Inlined here so the extension runs standalone as well as inside a FirstMate home.
const FM_BRANCH_DISPATCH_EVENT = "fm-branch-supervision:dispatch";
const AFK_CONTRACT_FILE = ".afk-contract";

function afkPostureRecordPresent(stateDir: string): boolean {
  try {
    return statSync(join(stateDir, AFK_CONTRACT_FILE)).isFile();
  } catch {
    return false;
  }
}

function firstmateShellInvocation(
  script: string,
  args: readonly string[],
): { command: string; args: string[] } {
  return process.platform === "win32"
    ? { command: "bash", args: [script, ...args] }
    : { command: script, args: [...args] };
}

type LockOwnership = "owned" | "missing" | "other";

type GoalReconciled = {
  id: string;
  title: string;
  status: string;
  status_reason: string;
  actionable: boolean;
  recommended_action: string;
  running_tasks: string[];
  ready_tasks: string[];
  completed_tasks: string[];
  blocked_tasks: string[];
  criteria_summary: {
    total: number;
    passed: string[];
    failed: string[];
    pending: string[];
    all_passed: boolean;
  };
  limits: {
    max_iterations: number;
    max_duration_secs: number;
    stagnation_limit: number;
    max_cost_usd: number | null;
  };
  counters: {
    iterations: number;
    elapsed_active_secs: number;
    stagnation_count: number;
    session_cost_usd?: number | null;
    pipeline_cost_usd?: number | null;
    measured_cost_usd: number | null;
    cost_source: string | null;
  };
};

type ContinuationVerdict = {
  should_continue: boolean;
  goal_id: string | null;
  reason: string | null;
  prompt: string | null;
  stopped_goals: GoalReconciled[];
};

type ReconcileAllResult = {
  goals: Array<{ reconciled: GoalReconciled }>;
};

type BranchOfferLike = {
  accepted?: boolean;
  settlement?: Promise<void>;
};

type ContextLike = {
  hasUI?: boolean;
  hasPendingMessages?: () => boolean;
  sessionManager?: {
    getSessionId?: () => unknown;
    getEntries?: () => unknown[];
  };
  ui?: {
    notify?: (message: string, level?: "info" | "warning" | "error") => void;
    setStatus?: (key: string, text: string | undefined) => void;
  };
};

const extensionFile = fileURLToPath(import.meta.url);
const extensionDir = dirname(extensionFile);
const root = resolve(extensionDir, "../..");
const fmHome = process.env.FM_HOME || process.env.FM_ROOT_OVERRIDE || root;
const fmRoot = process.env.FM_ROOT_OVERRIDE || root;
const state = process.env.FM_STATE_OVERRIDE || `${fmHome}/state`;
const data = process.env.FM_DATA_OVERRIDE || `${fmHome}/data`;
const goalScript = process.env.FM_GOAL_SCRIPT || `${fmRoot}/bin/fm-goal.sh`;

const GOAL_SUBCOMMANDS = [
  "status",
  "list",
  "create",
  "edit",
  "pause",
  "resume",
  "cancel",
  "verify",
  "help",
] as const;

const GOAL_HELP = [
  "Pi persistent goal commands:",
  "  /goal status [id]                  Show live reconciled status for all goals or one goal",
  "  /goal list                         List recorded goals",
  "  /goal create <id> --outcome ... --criterion 'c1|desc|cmd' ...  Create a structured goal",
  "  /goal create <outcome summary>     Ask FirstMate to structure and create a goal",
  "  /goal edit <id> --max-iterations N ...  Edit goal scope, criteria, or limits",
  "  /goal pause <id> [reason]          Pause automatic coordination (running workers stay supervised)",
  "  /goal resume <id>                  Reconcile live state and resume goal coordination",
  "  /goal cancel <id> [reason]         Cancel goal (running workers and unlanded work stay intact)",
  "  /goal verify <id>                  Run declared read-only acceptance check commands",
  "  /skill:goal                        Load the full goal skill directly",
].join("\n");

function parentPid(pid: string): string {
  const result = spawnSync("ps", ["-o", "ppid=", "-p", pid], { encoding: "utf8" });
  if (result.status !== 0) return "";
  return result.stdout.trim();
}

function pidAlive(pid: string): boolean {
  try {
    process.kill(Number(pid), 0);
    return true;
  } catch {
    return false;
  }
}

function lockHolderPid(lockPid: string): string {
  const tagged = process.platform === "win32" ? /^win:([0-9]+)$/.exec(lockPid) : null;
  const pid = tagged ? tagged[1] : lockPid;
  return /^[0-9]+$/.test(pid) && pid !== "1" ? pid : "";
}

function lockOwnership(): LockOwnership {
  let lockPid = "";
  try {
    lockPid = readFileSync(`${state}/.lock`, "utf8").trim();
  } catch {
    return "missing";
  }
  const holderPid = lockHolderPid(lockPid);
  if (!holderPid) return "other";
  let pid = String(process.pid);
  for (let i = 0; i < 8; i += 1) {
    if (pid === holderPid) return "owned";
    pid = parentPid(pid);
    if (!pid || pid === "1") break;
  }
  return pidAlive(holderPid) ? "other" : "missing";
}

function sessionIdFromContext(ctx?: ContextLike): string {
  try {
    return String(ctx?.sessionManager?.getSessionId?.() ?? "");
  } catch {
    return "";
  }
}

function runGoalCli(args: readonly string[]): { ok: boolean; status: number; stdout: string; stderr: string } {
  if (!existsSync(goalScript)) {
    return { ok: false, status: 127, stdout: "", stderr: `fm-goal script not found: ${goalScript}` };
  }
  const invocation = firstmateShellInvocation(goalScript, args);
  const result = spawnSync(invocation.command, invocation.args, {
    cwd: fmRoot,
    encoding: "utf8",
    maxBuffer: 2 * 1024 * 1024,
    env: {
      ...process.env,
      FM_HOME: fmHome,
      FM_ROOT_OVERRIDE: fmRoot,
      FM_STATE_OVERRIDE: state,
      FM_DATA_OVERRIDE: data,
    },
  });
  const status = result.status ?? 1;
  return {
    ok: status === 0,
    status,
    stdout: (result.stdout ?? "").trim(),
    stderr: (result.stderr ?? "").trim(),
  };
}

function tokenizeArgs(input: string): string[] {
  const tokens: string[] = [];
  let current = "";
  let quote: "'" | '"' | null = null;
  let escaping = false;
  for (let i = 0; i < input.length; i += 1) {
    const ch = input[i];
    if (escaping) {
      current += ch;
      escaping = false;
      continue;
    }
    if (ch === "\\" && quote !== "'") {
      escaping = true;
      continue;
    }
    if (quote) {
      if (ch === quote) quote = null;
      else current += ch;
      continue;
    }
    if (ch === "'" || ch === '"') {
      quote = ch;
      continue;
    }
    if (/\s/.test(ch)) {
      if (current.length > 0) {
        tokens.push(current);
        current = "";
      }
      continue;
    }
    current += ch;
  }
  if (current.length > 0) tokens.push(current);
  return tokens;
}

function sumMeasuredSessionCostUsd(ctx?: ContextLike): number | null {
  try {
    const entries = ctx?.sessionManager?.getEntries?.();
    if (!Array.isArray(entries)) return null;
    let total = 0;
    let found = false;
    for (const raw of entries) {
      if (!raw || typeof raw !== "object") continue;
      const entry = raw as {
        type?: unknown;
        message?: { role?: unknown; usage?: { cost?: { total?: unknown } } };
      };
      if (entry.type !== "message" || entry.message?.role !== "assistant") continue;
      const cost = entry.message?.usage?.cost?.total;
      if (typeof cost === "number" && Number.isFinite(cost) && cost >= 0) {
        total += cost;
        found = true;
      }
    }
    return found ? Math.round(total * 1_000_000) / 1_000_000 : null;
  } catch {
    return null;
  }
}

function formatFooterSummary(goals: GoalReconciled[]): string | undefined {
  const live = goals.filter((g) => g.status !== "completed" && g.status !== "cancelled");
  if (live.length === 0) return undefined;
  const summary = live
    .slice(0, 3)
    .map((g) => `${g.id}:${g.status}(${g.criteria_summary.passed.length}/${g.criteria_summary.total})`)
    .join(" ");
  return live.length > 3 ? `goals ${summary} +${live.length - 3}` : `goals ${summary}`;
}

function formatStoppedNotice(stopped: GoalReconciled[]): string {
  return stopped
    .map((g) => {
      const running = g.running_tasks.length > 0 ? g.running_tasks.join(", ") : "none";
      const remaining = [...g.criteria_summary.failed, ...g.criteria_summary.pending];
      const remText = remaining.length > 0 ? remaining.join(", ") : "none";
      return [
        `Goal ${g.id} stopped (${g.status}): ${g.status_reason}`,
        `  Verified criteria: ${g.criteria_summary.passed.length}/${g.criteria_summary.total}; remaining: ${remText}`,
        `  Running workers (preserved, not force-stopped): ${running}`,
        `  Next: ${g.recommended_action}`,
      ].join("\n");
    })
    .join("\n\n");
}

function formatRecoverySummary(goals: GoalReconciled[]): string | null {
  const live = goals.filter((g) => g.status !== "completed" && g.status !== "cancelled");
  if (live.length === 0) return null;
  const lines = [
    "FIRSTMATE GOAL RECOVERY (Pi-only): reconciled durable goals from state/goals/ after session start/compaction.",
    "Do not dispatch duplicate tasks for work already linked or claimed below:",
  ];
  for (const g of live) {
    lines.push(
      `- ${g.id} [${g.status}] ${g.title} | criteria=${g.criteria_summary.passed.length}/${g.criteria_summary.total} ` +
      `| done=${g.completed_tasks.join(",") || "none"} running=${g.running_tasks.join(",") || "none"} ` +
      `ready=${g.ready_tasks.join(",") || "none"} | iter=${g.counters.iterations}/${g.limits.max_iterations} ` +
      `| next: ${g.recommended_action}`,
    );
  }
  return lines.join("\n");
}

export default function (pi: ExtensionAPI) {
  if (process.env.FM_TASK_ID) return;

  let shuttingDown = false;
  let agentRunActive = false;
  let captainInputPending = false;
  let evaluatingContinuation = false;
  let lastSessionCostUsd: number | null = null;
  let lastCoordinatedGoalId: string | null = null;
  let pendingRecoveryMessage: string | null = null;

  function canMutateGoals(): boolean {
    return !shuttingDown && lockOwnership() !== "other";
  }

  function canAutoContinue(): boolean {
    if (shuttingDown || agentRunActive || captainInputPending) return false;
    if (lockOwnership() !== "owned") return false;
    if (afkPostureRecordPresent(state)) return false;
    return true;
  }

  function refreshFooter(ctx?: ContextLike): GoalReconciled[] {
    const res = runGoalCli(["list", "--active", "--json"]);
    if (!res.ok || !res.stdout) {
      ctx?.ui?.setStatus?.("firstmate-goal", undefined);
      return [];
    }
    try {
      const parsed = JSON.parse(res.stdout) as ReconcileAllResult;
      const goals = (parsed.goals ?? []).map((item) => item.reconciled);
      ctx?.ui?.setStatus?.("firstmate-goal", formatFooterSummary(goals));
      return goals;
    } catch {
      return [];
    }
  }

  function recordMeasuredCostDelta(ctx?: ContextLike): void {
    if (!canMutateGoals()) return;
    const current = sumMeasuredSessionCostUsd(ctx);
    if (current === null) return;
    const baseline = lastSessionCostUsd ?? 0;
    const delta = Math.round((current - baseline) * 1_000_000) / 1_000_000;
    lastSessionCostUsd = current;
    if (delta <= 0) return;

    const targetId = lastCoordinatedGoalId;
    if (!targetId) return;
    const res = runGoalCli([
      "record-cost",
      targetId,
      "--cost-usd",
      String(delta),
      "--source",
      "pi-session-usage",
      "--json",
    ]);
    if (!res.ok || !res.stdout) return;
    try {
      const parsed = JSON.parse(res.stdout) as { reconciled?: GoalReconciled };
      if (parsed.reconciled?.status === "budget-limited") {
        lastCoordinatedGoalId = null;
        const notice = formatStoppedNotice([parsed.reconciled]);
        ctx?.ui?.notify?.(notice, "warning");
        pi.sendMessage?.(
          { customType: "firstmate-goal-stopped", content: notice, display: true },
          { triggerTurn: false },
        );
      }
    } catch {
      // Cost already persisted; footer refresh handles display.
    }
  }

  function evaluateContinuation(ctx?: ContextLike): boolean {
    if (evaluatingContinuation || !canAutoContinue()) return false;
    if (ctx?.hasPendingMessages?.()) return false;

    evaluatingContinuation = true;
    try {
      const sessionId = sessionIdFromContext(ctx);
      const args = ["next-continuation", "--record-step", "--json"];
      if (sessionId) args.push("--session-id", sessionId);
      const res = runGoalCli(args);
      if (!res.ok || !res.stdout) return false;
      let verdict: ContinuationVerdict;
      try {
        verdict = JSON.parse(res.stdout) as ContinuationVerdict;
      } catch {
        return false;
      }

      if (Array.isArray(verdict.stopped_goals) && verdict.stopped_goals.length > 0) {
        const notice = formatStoppedNotice(verdict.stopped_goals);
        ctx?.ui?.notify?.(notice, "warning");
        pi.sendMessage?.(
          { customType: "firstmate-goal-stopped", content: notice, display: true },
          { triggerTurn: false },
        );
      }

      refreshFooter(ctx);

      if (!verdict.should_continue || !verdict.prompt || !verdict.goal_id) {
        lastCoordinatedGoalId = null;
        return false;
      }

      lastCoordinatedGoalId = verdict.goal_id;
      pi.sendMessage?.(
        {
          customType: "firstmate-goal-continuation",
          content: verdict.prompt,
          display: false,
          details: { goal_id: verdict.goal_id, reason: verdict.reason },
        },
        { triggerTurn: true, deliverAs: "followUp" },
      );
      return true;
    } finally {
      evaluatingContinuation = false;
    }
  }

  function reconcileOnLifecycle(ctx: ContextLike | undefined, injectImmediate: boolean): void {
    lastSessionCostUsd = sumMeasuredSessionCostUsd(ctx) ?? 0;
    if (!canMutateGoals()) {
      refreshFooter(ctx);
      return;
    }
    const sessionId = sessionIdFromContext(ctx);
    const args = ["reconcile-all", "--claim", "--json"];
    if (sessionId) args.push("--session-id", sessionId);
    const res = runGoalCli(args);
    if (!res.ok || !res.stdout) {
      refreshFooter(ctx);
      return;
    }
    try {
      const parsed = JSON.parse(res.stdout) as ReconcileAllResult;
      const goals = (parsed.goals ?? []).map((item) => item.reconciled);
      ctx?.ui?.setStatus?.("firstmate-goal", formatFooterSummary(goals));
      const summary = formatRecoverySummary(goals);
      if (!summary) return;
      if (injectImmediate) {
        pi.sendMessage?.(
          { customType: "firstmate-goal-recovery", content: summary, display: false },
          { triggerTurn: false },
        );
      } else {
        pendingRecoveryMessage = summary;
      }
    } catch {
      refreshFooter(ctx);
    }
  }

  // Read-only observer of Pi supervision-branch wake settlements: never calls
  // offer.accept(), so fm-branch-supervision.ts and fm-primary-pi-watch.ts keep
  // single ownership of supervision. When a branch-handled wake finishes while
  // main is idle, re-check goals so a finished task unlocks dependent work.
  pi.events?.on?.(FM_BRANCH_DISPATCH_EVENT, (rawOffer: unknown) => {
    const offer = rawOffer as BranchOfferLike | undefined;
    if (!offer || typeof offer !== "object") return;
    queueMicrotask(() => {
      if (!offer.accepted || !offer.settlement) return;
      const onSettled = () => {
        if (shuttingDown || agentRunActive || captainInputPending) return;
        evaluateContinuation(undefined);
      };
      void offer.settlement.then(onSettled, onSettled);
    });
  });

  pi.on?.("session_start", (_event, ctx) => {
    shuttingDown = false;
    agentRunActive = false;
    captainInputPending = false;
    lastCoordinatedGoalId = null;
    reconcileOnLifecycle(ctx as ContextLike, false);
  });

  pi.on?.("session_compact", (_event, ctx) => {
    reconcileOnLifecycle(ctx as ContextLike, true);
  });

  pi.on?.("session_shutdown", () => {
    shuttingDown = true;
    lastCoordinatedGoalId = null;
    pendingRecoveryMessage = null;
  });

  pi.on?.("before_agent_start", () => {
    if (!pendingRecoveryMessage) return undefined;
    const content = pendingRecoveryMessage;
    pendingRecoveryMessage = null;
    return {
      message: {
        customType: "firstmate-goal-recovery",
        content,
        display: false,
      },
    };
  });

  pi.on?.("input", (event) => {
    const inputEvent = event as { source?: unknown; text?: unknown } | undefined;
    const source = String(inputEvent?.source ?? "");
    const text = inputEvent?.text;
    if (typeof text === "string" && text.trimStart().startsWith("/")) {
      return;
    }
    if (source === "interactive" || source === "rpc") {
      captainInputPending = true;
    }
  });

  pi.on?.("agent_start", () => {
    agentRunActive = true;
    captainInputPending = false;
  });

  pi.on?.("agent_settled", (event, ctx) => {
    agentRunActive = false;
    const context = ctx as ContextLike | undefined;
    recordMeasuredCostDelta(context);
    lastCoordinatedGoalId = null;
    const aborted = (event as { aborted?: unknown } | undefined)?.aborted === true;
    if (aborted) {
      captainInputPending = false;
      refreshFooter(context);
      return;
    }
    if (captainInputPending || context?.hasPendingMessages?.()) {
      captainInputPending = false;
      refreshFooter(context);
      return;
    }
    evaluateContinuation(context);
  });

  pi.registerCommand?.("goal", {
    description: "Manage Pi persistent goals (create, status, list, edit, pause, resume, cancel, verify).",
    getArgumentCompletions: (prefix: string): AutocompleteItem[] | null => {
      const trimmed = prefix.trimStart();
      if (trimmed.includes(" ")) return null;
      const matches = GOAL_SUBCOMMANDS
        .filter((cmd) => cmd.startsWith(trimmed))
        .map((cmd) => ({ value: cmd, label: cmd }));
      return matches.length > 0 ? matches : null;
    },
    handler: async (rawArgs, ctx) => {
      const context = ctx as ContextLike;
      const tokens = tokenizeArgs(rawArgs ?? "");
      const sub = (tokens[0] || "status").toLowerCase();
      const rest = tokens.slice(1);
      const sessionId = sessionIdFromContext(context);

      const present = (text: string, level: "info" | "warning" | "error" = "info"): void => {
        context.ui?.notify?.(text, level);
        pi.sendMessage?.(
          { customType: "firstmate-goal-status", content: text, display: true },
          { triggerTurn: false },
        );
      };

      if (sub === "help" || sub === "-h" || sub === "--help") {
        present(GOAL_HELP, "info");
        return;
      }

      if (sub === "status") {
        const res = runGoalCli(["status", ...rest]);
        refreshFooter(context);
        present(res.ok ? res.stdout : (res.stderr || res.stdout || "goal status failed"), res.ok ? "info" : "error");
        return;
      }

      if (sub === "list") {
        const res = runGoalCli(["list", ...rest]);
        refreshFooter(context);
        present(res.ok ? res.stdout : (res.stderr || res.stdout || "goal list failed"), res.ok ? "info" : "error");
        return;
      }

      if (sub === "pause") {
        const id = rest[0];
        if (!id) {
          present("Usage: /goal pause <id> [reason]", "warning");
          return;
        }
        const reason = rest.slice(1).join(" ");
        const cliArgs = ["pause", id];
        if (reason) cliArgs.push("--reason", reason);
        const res = runGoalCli(cliArgs);
        if (lastCoordinatedGoalId === id) lastCoordinatedGoalId = null;
        refreshFooter(context);
        present(res.ok ? res.stdout : (res.stderr || res.stdout || "goal pause failed"), res.ok ? "info" : "error");
        return;
      }

      if (sub === "cancel") {
        const id = rest[0];
        if (!id) {
          present("Usage: /goal cancel <id> [reason]", "warning");
          return;
        }
        const reason = rest.slice(1).join(" ");
        const cliArgs = ["cancel", id];
        if (reason) cliArgs.push("--reason", reason);
        const res = runGoalCli(cliArgs);
        if (lastCoordinatedGoalId === id) lastCoordinatedGoalId = null;
        refreshFooter(context);
        present(res.ok ? res.stdout : (res.stderr || res.stdout || "goal cancel failed"), res.ok ? "info" : "error");
        return;
      }

      if (sub === "resume") {
        const id = rest[0];
        if (!id) {
          present("Usage: /goal resume <id>", "warning");
          return;
        }
        const cliArgs = ["resume", id, "--json"];
        if (sessionId) cliArgs.push("--session-id", sessionId);
        const res = runGoalCli(cliArgs);
        refreshFooter(context);
        if (!res.ok) {
          present(res.stderr || res.stdout || "goal resume failed", "error");
          return;
        }
        const textRes = runGoalCli(["status", id]);
        present(textRes.ok ? textRes.stdout : `Resumed goal ${id}.`, "info");
        try {
          const parsed = JSON.parse(res.stdout) as { reconciled?: GoalReconciled };
          if (parsed.reconciled?.status === "active" && parsed.reconciled.actionable) {
            captainInputPending = false;
            evaluateContinuation(context);
          }
        } catch {
          // Status already printed.
        }
        return;
      }

      if (sub === "verify") {
        const id = rest[0];
        if (!id) {
          present("Usage: /goal verify <id> [--criterion <cid>]", "warning");
          return;
        }
        const res = runGoalCli(["verify", ...rest]);
        refreshFooter(context);
        present(res.ok ? res.stdout : (res.stderr || res.stdout || "goal verify failed"), res.ok ? "info" : "error");
        return;
      }

      if (sub === "create") {
        const hasStructuredFlags = rest.length >= 3 && rest.includes("--outcome") && rest.includes("--criterion");
        if (hasStructuredFlags) {
          const cliArgs = ["create", ...rest];
          if (sessionId && !rest.includes("--session-id")) cliArgs.push("--session-id", sessionId);
          const res = runGoalCli(cliArgs);
          refreshFooter(context);
          present(res.ok ? res.stdout : (res.stderr || res.stdout || "goal create failed"), res.ok ? "info" : "error");
          if (res.ok) {
            captainInputPending = false;
            evaluateContinuation(context);
          }
          return;
        }
        const request = rest.join(" ").trim();
        if (!request) {
          present("Usage: /goal create <outcome summary>  OR  /goal create <id> --outcome ... --criterion 'c1|desc|cmd'", "warning");
          return;
        }
        await pi.sendUserMessage(
          `Load the \`goal\` skill and create a persistent Pi goal via \`bin/fm-goal.sh create\` for this captain request, defining clear outcome, verifiable acceptance criteria, scope/constraints, execution limits, and captain-input conditions, then start coordinating it:\n\n${request}`,
          agentRunActive ? { deliverAs: "followUp" } : undefined,
        );
        return;
      }

      if (sub === "edit") {
        const id = rest[0];
        if (!id) {
          present("Usage: /goal edit <id> [--outcome ... | --max-iterations N | <change request>]", "warning");
          return;
        }
        const hasFlags = rest.length >= 2 && rest[1].startsWith("--");
        if (hasFlags) {
          const res = runGoalCli(["edit", ...rest]);
          refreshFooter(context);
          present(res.ok ? res.stdout : (res.stderr || res.stdout || "goal edit failed"), res.ok ? "info" : "error");
          return;
        }
        const editRequest = rest.slice(1).join(" ").trim();
        if (!editRequest) {
          present("Usage: /goal edit <id> [--outcome ... | <change request>]", "warning");
          return;
        }
        await pi.sendUserMessage(
          `Load the \`goal\` skill and update persistent Pi goal \`${id}\` via \`bin/fm-goal.sh edit\` (preserving existing acceptance criteria unless explicitly changed) for this captain request:\n\n${editRequest}`,
          agentRunActive ? { deliverAs: "followUp" } : undefined,
        );
        return;
      }

      present(`Unknown /goal subcommand: ${sub}\n\n${GOAL_HELP}`, "warning");
    },
  });
}
