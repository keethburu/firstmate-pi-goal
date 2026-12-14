---
name: goal
description: >-
  Manage and coordinate Pi-only persistent goals that run across multiple tasks and wake cycles until acceptance criteria are verified with evidence, paused, cancelled, blocked for captain input, or stopped by an execution budget.
  Use when the captain invokes /goal or /skill:goal, asks to create, inspect, edit, pause, resume, or cancel a persistent goal on a Pi primary, or when a Pi goal continuation fires.
user-invocable: true
metadata:
  internal: true
---

# goal

Pi-only persistent goal coordination for the Pi primary FirstMate.
This skill applies only to Pi primary homes (`pi` or `pi-signed`); non-Pi homes do not load `.pi/extensions/fm-primary-goal.ts` and stay unchanged.
`bin/fm-goal.sh` (`--help` and header) owns the durable `fm-goal.v1` state schema under `state/goals/`, live task reconciliation, duplicate-dispatch guards, ownership checks, budget enforcement, and evidence-backed completion.
`.pi/extensions/fm-primary-goal.ts` owns the `/goal` command and Pi lifecycle continuation while `.pi/extensions/fm-primary-pi-watch.ts` remains the sole owner of watcher supervision.

## Invocation

- `/goal create <outcome summary>` or `/goal create <id> --outcome ... --criterion 'c1|desc|cmd' ...` creates and starts a goal.
- `/goal status [id]` and `/goal list` inspect live reconciled state, criteria, linked tasks, and budgets.
- `/goal edit <id> <flags or request>` updates scope, constraints, limits, or criteria while preserving existing criteria unless explicitly changed.
- `/goal pause <id> [reason]` stops further automatic coordination without disturbing running workers.
- `/goal resume <id>` reconciles live worker and backlog reality and resumes coordination.
- `/goal cancel <id> [reason]` permanently stops the goal without force-tearing down running workers.
- `/goal verify <id>` runs declared read-only acceptance check commands and records their concrete output.
- `/skill:goal` loads this workflow directly when slash-command discovery is unavailable.

## Required goal specification

Every goal must define five elements before coordination begins:

1. Desired outcome (`--outcome`).
2. Acceptance criteria and how each criterion will be checked (`--criterion "<cid>|<description>[|<readonly-check-cmd>]"`).
3. Scope and explicit constraints (`--scope`, `--constraint`).
4. Execution limits (`--max-iterations`, `--max-duration`, `--stagnation-limit`, and optional `--max-cost` enforced only when cost is reliably measurable).
5. Conditions requiring captain input (`--captain-input`), on top of FirstMate's standing approval and merge boundaries.

Keep the initial plan small and choose sensible defaults (`--max-iterations 20`, `--max-duration 14400`, `--stagnation-limit 3`) rather than asking repetitive setup questions when the captain's intent is already clear.

## Coordination workflow

1. **Reconcile before acting.**
   After startup, reload, resume, or compaction, read the reconciled goal state (`bin/fm-goal.sh status <id> --reconcile`) before filing or spawning anything.
   Linked tasks reference existing FirstMate task IDs (`data/backlog.md`, `state/<id>.meta`, `state/<id>.status`, `data/<id>/report.md`) and never duplicate task state inside the goal record.
2. **Prevent duplicate dispatch.**
   Always call `bin/fm-goal.sh claim-dispatch <goal-id> <step-key> --task <task-id>` before filing and spawning a task for a goal step.
   If it exits 3, that step or task is already claimed, running, or landed; inspect the existing task instead of spawning a second worker.
3. **Delegate through normal FirstMate rules.**
   Use FirstMate's normal project resolution, `quota-array-dispatch` / model preferences, `bin/fm-brief.sh`, `bin/fm-spawn.sh`, parallel workers when tasks are independent, `ask-user-authority`, and `AGENTS.md` section 7 merge authority.
   Never bypass approval boundaries, `yolo` posture, or merge authority just because a goal is active.
4. **Wait silently on the single existing watcher.**
   While linked workers are running and no independent task is ready to dispatch, leave the goal in `waiting` and end the turn with the single Pi watcher active (`fm-primary-pi-watch.ts`).
   Never start a second watcher or polling loop, and do not re-invoke the model while legitimately waiting.
   When a worker completes, blocks, or fails, the existing watcher wakes FirstMate and `.pi/extensions/fm-primary-goal.ts` reconciles and advances the goal automatically.
5. **Verify acceptance criteria with concrete evidence.**
   Preserve the original acceptance criteria even when revising the implementation plan.
   Check criteria using read-only verification commands (`bin/fm-goal.sh verify <id>`) or recorded concrete evidence (`bin/fm-goal.sh record-criterion <id> <cid> --status pass|fail --evidence "..."`).
   If any criterion fails, keep the goal active and dispatch follow-up work to fix the gap rather than declaring completion.
   Run `bin/fm-goal.sh complete <id>` only after every criterion is `passed` with concrete evidence; the CLI refuses completion otherwise.

## Already-running workers on pause, cancel, block, or budget limit

- **Pause (`paused`):** Freezes the goal's active duration clock and stops automatic goal continuations and new task dispatches.
  Already-running linked workers keep running under FirstMate's normal watcher supervision with unlanded work preserved; normal completion and review handling still applies, and `/goal resume <id>` reconciles anything that finished while paused.
- **Cancel (`cancelled`):** Permanently stops automatic goal coordination and new dispatches.
  Already-running linked workers are never killed or force-torn-down; report which workers are still active so the captain can explicitly decide whether to let them land or discard them under `AGENTS.md` hard rule 3.
- **Blocked (`blocked`) and budget-limited (`budget-limited`):** Stops further automatic dispatches and continuations after a real blocker, captain-input condition, stagnation limit, iteration limit, duration limit, or measurable cost limit.
  Already-running workers remain supervised with unlanded work preserved while FirstMate escalates to the captain with concrete evidence and options (unblock, raise limits via `/goal edit` + `/goal resume`, or `/goal cancel`).

## Milestone reporting

Report goal transitions in plain captain-facing outcomes (`AGENTS.md` section 9), distinguishing `active`, `waiting`, `paused`, `blocked`, `completed`, `cancelled`, and `budget-limited` states.
Each milestone update states what was verified with concrete evidence, what criteria or tasks remain, any still-running workers when stopping early, and the next action or captain decision needed.
