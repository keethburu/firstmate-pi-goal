# firstmate-pi-goal

Pi-only persistent goal coordination capability for FirstMate.

`firstmate-pi-goal` lets a Pi primary FirstMate session coordinate multi-task goals across wake cycles, reloads, and compactions until declared acceptance criteria are verified with concrete evidence—or until the goal is paused, cancelled, blocked for captain input, or stopped by an execution budget.

## Overview

- **Single durable state owner (`bin/fm-goal.sh`):** Manages `fm-goal.v1` JSON records atomically (`0600`) under `$FM_HOME/state/goals/<id>.json` with lock protection (`state/goals/.lock`). Reconciles linked FirstMate tasks live from `state/<id>.meta`, `state/<id>.status`, `bin/fm-crew-state.sh`, `bin/fm-tasks-axi.sh`, `data/<id>/report.md`, and optional `data/pipeline-spend.jsonl` without duplicating task state.
- **Event-driven Pi primary extension (`.pi/extensions/fm-primary-goal.ts`):** Registers `/goal` in Pi, recovers durable goals on `session_start` and `session_compact`, advances actionable goals on `agent_settled` and idle `fm-branch-supervision:dispatch` settlements without spawning a second watcher or polling timer, yields immediately to captain input or abort, respects `state/.afk-contract` away posture, and stays a no-op inside crewmate workers (`FM_TASK_ID`).
- **User-invocable skill (`.agents/skills/goal/SKILL.md`):** Documents the goal specification, coordination workflow, worker-preservation rules, and milestone reporting for `/skill:goal` and Pi agent turns.

## Prerequisites

- **FirstMate** primary home running on **Pi `1.10.0+`** (`pi` or `pi-signed` primary harness). Non-Pi FirstMate homes do not load `.pi/extensions/fm-primary-goal.ts` and remain unaffected.
- **`bash`**, **`jq`**, and **`node`** (Node 22+ with native TypeScript type stripping for running the standalone test suite).

## Repository Layout

```text
.pi/extensions/fm-primary-goal.ts   # Pi primary extension (/goal command + lifecycle continuation)
bin/fm-goal.sh                      # Durable goal CLI (works standalone or inside a FirstMate home)
.agents/skills/goal/SKILL.md        # Goal skill (/skill:goal)
tests/fm-pi-goal.test.sh            # Standalone automated test suite
```

## Installation into a FirstMate Home

Copy the three capability files into your FirstMate home directory (`$FM_HOME`):

```sh
FM_HOME=/path/to/your/firstmate-home

mkdir -p "$FM_HOME/bin" "$FM_HOME/.pi/extensions" "$FM_HOME/.agents/skills/goal"
cp bin/fm-goal.sh "$FM_HOME/bin/fm-goal.sh"
chmod +x "$FM_HOME/bin/fm-goal.sh"
cp .pi/extensions/fm-primary-goal.ts "$FM_HOME/.pi/extensions/fm-primary-goal.ts"
cp .agents/skills/goal/SKILL.md "$FM_HOME/.agents/skills/goal/SKILL.md"
```

When installed in a FirstMate home:
- `bin/fm-goal.sh` automatically reuses `$FM_HOME/bin/fm-wake-lib.sh`, `$FM_HOME/bin/fm-crew-state.sh`, and `$FM_HOME/bin/fm-tasks-axi.sh` when present (and falls back cleanly when run standalone).
- `.pi/extensions/fm-primary-goal.ts` automatically loads on Pi primary startup and leaves `.pi/extensions/fm-primary-pi-watch.ts` as the sole watcher owner.
- *(Optional)* To surface active goals in Pi startup digests, call `bin/fm-goal.sh digest` from your FirstMate `bin/fm-session-start.sh` behind its Pi-only harness check when `$STATE/goals` exists.

Reload or restart your Pi primary session to activate `/goal`.

## Usage

### Pi Slash Command (`/goal`) and Skill (`/skill:goal`)

```text
/goal create release-v2 --title "Ship v2 CLI" \
  --outcome "Implement parser and formatter stages and pass integration checks" \
  --scope "CLI parser/formatter only" \
  --constraint "Do not modify public config schema" \
  --captain-input "Escalate if external credentials or merge approval are needed" \
  --criterion "c1|Parser tests pass|bash tests/parser.test.sh" \
  --criterion "c2|Formatter integration passes|bash tests/formatter.test.sh" \
  --task "stage-1-parser" \
  --task "stage-2-formatter:stage-1-parser" \
  --max-iterations 15 --max-duration 14400 --stagnation-limit 3

/goal create "Implement feature X with unit and integration tests passing"
/goal status
/goal status release-v2
/goal list
/goal edit release-v2 --max-iterations 25 --add-constraint "Keep diff minimal"
/goal pause release-v2 "waiting on design review"
/goal resume release-v2
/goal verify release-v2
/goal cancel release-v2 "superseded by v3"
/goal help
```

Use `/skill:goal` directly when slash-command discovery is unavailable.

### Underlying CLI (`bin/fm-goal.sh`)

```sh
bin/fm-goal.sh claim-dispatch release-v2 step-1 --task stage-1-parser --json
bin/fm-goal.sh record-progress release-v2 --summary "stage 1 landed" --evidence "branch fm/stage-1-parser"
bin/fm-goal.sh record-criterion release-v2 c1 --status pass --evidence "all 14 parser tests passed"
bin/fm-goal.sh verify release-v2 --json
bin/fm-goal.sh reconcile release-v2 --claim --json
bin/fm-goal.sh complete release-v2 --summary "Parser and formatter verified" --json
```

Key exit codes:
- `0`: success
- `1`: runtime or verification failure
- `2`: invalid usage, missing goal, or `complete` refused because criteria are not all `passed` with non-empty evidence
- `3`: duplicate dispatch refused (step or task already claimed, in-flight, or done)
- `4`: competing ownership refused (another live session holds `state/.lock` or goal ownership)

## Running-Worker Preservation Policy

On `pause`, `cancel`, `block`, or `budget-limited`:

- Automatic goal continuations and new goal dispatches stop immediately.
- Already-running linked workers are **never** killed, interrupted, or force-torn down; they remain supervised under FirstMate's single existing watcher with unlanded work preserved.
- On `resume`, live task and backlog state is reconciled first so work that finished while paused immediately unlocks dependent next steps.
- On `cancel` or `budget-limited`, still-running workers are reported explicitly so disposal or landing remains under normal captain and merge authority.

## Running the Standalone Tests

The test suite runs cleanly on a fresh clone with no FirstMate checkout required:

```sh
bash -n bin/fm-goal.sh tests/fm-pi-goal.test.sh
bash tests/fm-pi-goal.test.sh
```

It verifies both standalone execution and simulated FirstMate-home installation (`fm-wake-lib.sh`, `fm-crew-state.sh`, `fm-tasks-axi.sh`, `state/.afk-contract` away posture, and `FM_TASK_ID` worker exemption), covering CRUD/evidence-gated completion, dependent task progression, waiting silence, failed-check remediation, branch-settlement advancement, reload/compaction recovery, duplicate-dispatch and competing-ownership guards, pause/resume/cancel worker preservation, and blocker/iteration/stagnation/duration/cost limits.

## Remaining Limits

- **Pi-only scope:** Only Pi primary sessions load `.pi/extensions/fm-primary-goal.ts`; other harnesses are intentionally unsupported.
- **Cost measurement scope:** `--max-cost` enforces only reliably measured USD values (Pi session assistant `usage.cost.total` deltas attributed while a goal is actively being coordinated, or `data/pipeline-spend.jsonl` records for linked task IDs). When neither source emits numeric USD cost, cost remains explicitly `unmeasured` (`null`).
- **One goal continuation per turn boundary:** When multiple independent goals are simultaneously `active` and actionable, `next-continuation` advances one goal per settled turn in deterministic sorted ID order so turns stay bounded and predictable.
- **Read-only acceptance checks:** `bin/fm-goal.sh verify` runs declared criterion check commands locally with a bounded timeout (default `30s`); goal authors are responsible for keeping criterion check commands read-only.
