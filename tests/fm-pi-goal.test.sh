#!/usr/bin/env bash
# Standalone test suite for firstmate-pi-goal:
#   - bin/fm-goal.sh (durable state, live task reconciliation, duplicate-dispatch
#     guards, session-lock ownership, budgets, stagnation, evidence completion)
#   - .pi/extensions/fm-primary-goal.ts (/goal command, lifecycle continuation,
#     reload/compaction recovery, pause/resume/cancel, waiting silence,
#     captain-input priority, abort respect, measurable session cost tracking)
#   - Standalone mode and simulated FirstMate-home installation (fm-wake-lib.sh,
#     fm-crew-state.sh, fm-tasks-axi.sh, state/.afk-contract away posture,
#     and FM_TASK_ID worker exemption)
set -u

SCRIPT_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
GOAL_SH="$ROOT/bin/fm-goal.sh"
GOAL_EXT="$ROOT/.pi/extensions/fm-primary-goal.ts"
GOAL_SKILL="$ROOT/.agents/skills/goal/SKILL.md"
export NODE_NO_WARNINGS=1
unset FM_TASK_ID

command -v jq >/dev/null 2>&1 || {
  printf 'Bail out! jq is required to run tests/fm-pi-goal.test.sh\n' >&2
  exit 1
}
command -v node >/dev/null 2>&1 || {
  printf 'Bail out! node is required to run tests/fm-pi-goal.test.sh\n' >&2
  exit 1
}

TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/firstmate-pi-goal-test.XXXXXX")
cleanup_tmp() {
  rm -rf -- "$TMP_ROOT" 2>/dev/null || true
}
trap cleanup_tmp EXIT

TEST_NUM=0
TEST_FAILS=0
CURRENT_CASE_FAILED=0

fail_assertion() {
  local msg=$1
  CURRENT_CASE_FAILED=1
  printf '# FAIL assertion: %s\n' "$msg" >&2
}

assert_equals() {
  local expected=$1 actual=$2 msg=$3
  if [ "$expected" != "$actual" ]; then
    fail_assertion "$msg (expected='$expected', actual='$actual')"
  fi
}

assert_contains() {
  local haystack=$1 needle=$2 msg=$3
  case "$haystack" in
    *"$needle"*) ;;
    *) fail_assertion "$msg (missing '$needle')" ;;
  esac
}

assert_not_contains() {
  local haystack=$1 needle=$2 msg=$3
  case "$haystack" in
    *"$needle"*) fail_assertion "$msg (unexpectedly found '$needle')" ;;
    *) ;;
  esac
}

assert_present() {
  local path=$1 msg=$2
  if [ ! -e "$path" ]; then
    fail_assertion "$msg (missing path '$path')"
  fi
}

pass() {
  local label=$1
  TEST_NUM=$((TEST_NUM + 1))
  if [ "$CURRENT_CASE_FAILED" -eq 0 ]; then
    printf 'ok %d - %s\n' "$TEST_NUM" "$label"
  else
    TEST_FAILS=$((TEST_FAILS + 1))
    printf 'not ok %d - %s\n' "$TEST_NUM" "$label"
  fi
}

run_tests() {
  printf '1..%d\n' "$#"
  local fn
  for fn in "$@"; do
    CURRENT_CASE_FAILED=0
    "$fn"
  done
  if [ "$TEST_FAILS" -gt 0 ]; then
    printf '# %d test(s) failed\n' "$TEST_FAILS" >&2
    return 1
  fi
  return 0
}

make_home() {
  local name=$1
  local home="$TMP_ROOT/$name"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/artifacts"
  printf '%s\n' "$$" > "$home/state/.lock"
  printf '%s\n' "$home"
}

run_goal() {
  local home=$1
  shift
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_GOAL_SKIP_CREW_STATE=1 bash "$GOAL_SH" "$@"
}

test_crud_and_completion_gate() {
  local home artifact out rc edit_out complete_err status_txt
  home=$(make_home "home-crud")
  artifact="$home/artifacts/output.txt"

  out=$(run_goal "$home" create demo-goal \
    --title "Two-stage deliverable" \
    --outcome "Build stage 1 then stage 2 and pass acceptance checks" \
    --scope "Isolated demo artifacts only" \
    --constraint "Never touch live projects" \
    --captain-input "Escalate if external credentials are needed" \
    --criterion "c1|Stage 1 artifact exists|test -f '$home/artifacts/stage1.txt'" \
    --criterion "c2|Stage 2 verified marker present|grep -q '^VERIFIED_OK$' '$artifact'" \
    --task "task-1" \
    --task "task-2:task-1" \
    --max-iterations 10 \
    --max-duration 3600 \
    --stagnation-limit 3 \
    --json)
  rc=$?
  assert_equals "0" "$rc" "create goal exits 0"
  assert_equals "demo-goal" "$(printf '%s' "$out" | jq -r '.goal.id')" "goal id persisted"
  assert_equals "active" "$(printf '%s' "$out" | jq -r '.reconciled.status')" "initial goal status is active"
  assert_equals "task-1" "$(printf '%s' "$out" | jq -r '.reconciled.ready_tasks | join(",")')" "only task-1 is initially ready"
  assert_present "$home/state/goals/demo-goal.json" "durable goal file written under state/goals/"

  edit_out=$(run_goal "$home" edit demo-goal --max-iterations 12 --add-constraint "Keep changes minimal" --json)
  rc=$?
  assert_equals "0" "$rc" "edit goal exits 0"
  assert_equals "12" "$(printf '%s' "$edit_out" | jq -r '.goal.limits.max_iterations')" "edit updates max_iterations"
  assert_equals "2" "$(printf '%s' "$edit_out" | jq -r '.goal.criteria | length')" "edit preserves existing criteria"
  assert_equals "2" "$(printf '%s' "$edit_out" | jq -r '.goal.constraints | length')" "edit appends constraint"

  complete_err=$(run_goal "$home" complete demo-goal 2>&1)
  rc=$?
  assert_equals "2" "$rc" "complete refuses with exit 2 while criteria are pending"
  assert_contains "$complete_err" "unverified acceptance criteria" "complete refusal names unverified criteria"

  status_txt=$(run_goal "$home" status demo-goal)
  assert_contains "$status_txt" "Goal: demo-goal - Two-stage deliverable" "status shows goal title"
  assert_contains "$status_txt" "cost=unmeasured" "unmeasurable cost is reported as unmeasured"

  assert_contains "$(run_goal "$home" digest)" "demo-goal [active]" "digest prints active goal"
  pass "CRUD, edit preservation, digest, and evidence-gated completion refusal"
}

test_dependent_tasks_waiting_failed_check_and_completion() {
  local home artifact node_out rc
  home=$(make_home "home-flow")
  artifact="$home/artifacts/result.txt"

  run_goal "$home" create flow-goal \
    --title "Dependent two-task flow" \
    --outcome "Finish task-a then task-b and verify artifact" \
    --criterion "c-a|Task A artifact present|test -f '$home/artifacts/a.ok'" \
    --criterion "c-b|Task B verified output|grep -q '^VERIFIED_OK$' '$artifact'" \
    --task "task-a" \
    --task "task-b:task-a" \
    --max-iterations 10 \
    --max-duration 3600 \
    --stagnation-limit 3 >/dev/null

  node_out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_ROOT_OVERRIDE="$ROOT" FM_GOAL_SCRIPT="$GOAL_SH" FM_GOAL_SKIP_CREW_STATE=1 \
    node --input-type=module - "$GOAL_EXT" "$home" "$artifact" <<'EOF'
import { writeFileSync, unlinkSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { pathToFileURL } from "node:url";

const [extPath, home, artifactPath] = process.argv.slice(2);
const state = `${home}/state`;
writeFileSync(`${state}/.lock`, `${process.pid}\n`);

const mod = await import(pathToFileURL(extPath).href);
const handlers = new Map();
const eventBus = new Map();
const commands = new Map();
const sentMessages = [];
const sentUserMessages = [];
const notifications = [];
const statuses = [];

const pi = {
  on(name, fn) {
    if (!handlers.has(name)) handlers.set(name, []);
    handlers.get(name).push(fn);
  },
  events: {
    on(name, fn) {
      if (!eventBus.has(name)) eventBus.set(name, []);
      eventBus.get(name).push(fn);
    },
    emit(name, payload) {
      for (const fn of eventBus.get(name) ?? []) fn(payload);
    },
  },
  registerCommand(name, def) {
    commands.set(name, def);
  },
  sendMessage(msg, opts) {
    sentMessages.push({ msg, opts });
  },
  async sendUserMessage(content, opts) {
    sentUserMessages.push({ content, opts });
  },
};

let pendingMsgs = false;
const ctx = {
  hasUI: true,
  hasPendingMessages: () => pendingMsgs,
  sessionManager: {
    getSessionId: () => "pi-sess-1",
    getEntries: () => [],
  },
  ui: {
    notify(msg, level) { notifications.push({ msg, level }); },
    setStatus(key, text) { statuses.push({ key, text }); },
  },
};

mod.default(pi);

async function emit(name, event = {}) {
  let result;
  for (const fn of handlers.get(name) ?? []) {
    const r = await fn(event, ctx);
    if (r !== undefined) result = r;
  }
  return result;
}

function goalCli(...args) {
  return spawnSync("bash", [process.env.FM_GOAL_SCRIPT, ...args], {
    encoding: "utf8",
    env: process.env,
  });
}

if (!commands.has("goal")) throw new Error("expected /goal command to be registered");

await emit("session_start", { reason: "startup" });

// Claim & start task-a as live in-flight worker.
const claimA = goalCli("claim-dispatch", "flow-goal", "step-a", "--task", "task-a", "--json");
if (claimA.status !== 0) throw new Error(`claim-dispatch task-a failed: ${claimA.stderr}`);
writeFileSync(`${state}/task-a.meta`, "kind=ship\nbranch=fm/task-a\n");
writeFileSync(`${state}/task-a.status`, "working [at=100]: implementing stage A\n");

// Legitimate waiting must NOT repeatedly invoke the model.
for (let i = 0; i < 5; i += 1) {
  await emit("agent_start");
  await emit("agent_settled", { aborted: false });
}
const waitOffer = { accepted: true, settlement: Promise.resolve() };
pi.events.emit("fm-branch-supervision:dispatch", waitOffer);
await new Promise((r) => setTimeout(r, 30));

const afterWait = sentMessages.filter((m) => m.msg.customType === "firstmate-goal-continuation").length;
if (afterWait !== 0) {
  throw new Error(`legitimate waiting triggered ${afterWait} continuations, expected 0`);
}
const waitStatus = JSON.parse(goalCli("status", "flow-goal", "--json").stdout);
if (waitStatus.reconciled.status !== "waiting") {
  throw new Error(`expected waiting status, got ${waitStatus.reconciled.status}`);
}
if (waitStatus.reconciled.counters.iterations !== 0) {
  throw new Error(`expected 0 iterations while waiting, got ${waitStatus.reconciled.counters.iterations}`);
}

// task-a finishes -> captain priority & abort checks, then automatic advance to task-b.
writeFileSync(`${home}/artifacts/a.ok`, "ok\n");
writeFileSync(`${state}/task-a.status`, "working [at=100]: implementing stage A\ndone [at=120]: ready in branch fm/task-a\n");
unlinkSync(`${state}/task-a.meta`);

pendingMsgs = true;
await emit("agent_start");
await emit("agent_settled", { aborted: false });
if (sentMessages.filter((m) => m.msg.customType === "firstmate-goal-continuation").length !== 0) {
  throw new Error("expected goal continuation to yield when captain message is pending");
}
pendingMsgs = false;

await emit("agent_start");
await emit("agent_settled", { aborted: true });
if (sentMessages.filter((m) => m.msg.customType === "firstmate-goal-continuation").length !== 0) {
  throw new Error("expected aborted run to suppress automatic continuation");
}

await emit("agent_start");
await emit("agent_settled", { aborted: false });
const conts1 = sentMessages.filter((m) => m.msg.customType === "firstmate-goal-continuation");
if (conts1.length !== 1) {
  throw new Error(`expected 1 continuation after task-a completed, got ${conts1.length}`);
}
if (!conts1[0].msg.content.includes("task-b") || conts1[0].opts?.triggerTurn !== true) {
  throw new Error(`unexpected continuation payload: ${JSON.stringify(conts1[0])}`);
}

// task-b finishes with bad artifact -> verify fails -> automatic remediation continuation.
const claimB = goalCli("claim-dispatch", "flow-goal", "step-b", "--task", "task-b", "--json");
if (claimB.status !== 0) throw new Error(`claim-dispatch task-b failed: ${claimB.stderr}`);
writeFileSync(artifactPath, "WRONG_OUTPUT\n");
writeFileSync(`${state}/task-b.status`, "done [at=150]: ready in branch fm/task-b\n");

await commands.get("goal").handler("verify flow-goal", ctx);
const afterBadVerify = JSON.parse(goalCli("status", "flow-goal", "--json").stdout);
const cA = afterBadVerify.goal.criteria.find((c) => c.id === "c-a");
const cB = afterBadVerify.goal.criteria.find((c) => c.id === "c-b");
if (cA.status !== "passed" || cB.status !== "failed") {
  throw new Error(`expected c-a passed & c-b failed, got c-a=${cA.status} c-b=${cB.status}`);
}
if (goalCli("complete", "flow-goal").status !== 2) {
  throw new Error("expected complete to fail with exit 2 on failed criterion");
}

await emit("agent_start");
await emit("agent_settled", { aborted: false });
const conts2 = sentMessages.filter((m) => m.msg.customType === "firstmate-goal-continuation");
if (conts2.length !== 2) {
  throw new Error(`expected 2nd continuation after failed acceptance check, got ${conts2.length}`);
}
if (!conts2[1].msg.content.includes("c-b") || !conts2[1].msg.content.includes("acceptance criteria failed")) {
  throw new Error(`expected failed criterion c-b in continuation: ${conts2[1].msg.content}`);
}

// Fix artifact -> verify passes -> complete succeeds with concrete evidence.
writeFileSync(artifactPath, "VERIFIED_OK\n");
await commands.get("goal").handler("verify flow-goal", ctx);
const compRes = goalCli("complete", "flow-goal", "--summary", "Both tasks finished and verified", "--json");
if (compRes.status !== 0) throw new Error(`complete failed: ${compRes.stderr}`);
const compJson = JSON.parse(compRes.stdout);
if (compJson.goal.status !== "completed") throw new Error("expected completed status");
for (const crit of compJson.goal.criteria) {
  if (crit.status !== "passed" || !crit.evidence) {
    throw new Error(`criterion ${crit.id} missing passed evidence: ${JSON.stringify(crit)}`);
  }
}

// Completed goal triggers 0 further continuations.
await emit("agent_start");
await emit("agent_settled", { aborted: false });
const contsFinal = sentMessages.filter((m) => m.msg.customType === "firstmate-goal-continuation");
if (contsFinal.length !== 2) {
  throw new Error(`completed goal triggered extra continuation: ${contsFinal.length}`);
}

console.log(JSON.stringify({
  ok: true,
  continuations: contsFinal.length,
  final_status: compJson.goal.status,
  criteria_evidence: compJson.goal.criteria.map((c) => ({ id: c.id, status: c.status, evidence: c.evidence })),
}));
EOF
  )
  rc=$?
  assert_equals "0" "$rc" "end-to-end Pi extension run succeeded"
  assert_contains "$node_out" '"final_status":"completed"' "goal reached completed status"
  assert_contains "$node_out" 'check exited 0' "completion includes concrete check evidence"
  assert_equals "" "$(run_goal "$home" digest)" "digest prints nothing once goal is completed"
  pass "Dependent progression, waiting silence, failed check recovery, and evidence completion"
}

test_branch_settlement_advances_idle_main() {
  local home node_out rc
  home=$(make_home "home-branch-wake")
  run_goal "$home" create branch-goal \
    --title "Branch wake handoff" \
    --outcome "Advance when supervision branch finishes a wake while main is idle" \
    --criterion "c1|Done|true" \
    --task "task-1" \
    --task "task-2:task-1" >/dev/null
  printf 'done [at=100]: completed task-1\n' > "$home/state/task-1.status"

  node_out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_ROOT_OVERRIDE="$ROOT" FM_GOAL_SCRIPT="$GOAL_SH" FM_GOAL_SKIP_CREW_STATE=1 \
    node --input-type=module - "$GOAL_EXT" "$home" <<'EOF'
import { writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const [extPath, home] = process.argv.slice(2);
writeFileSync(`${home}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(extPath).href);
const bus = new Map();
const sent = [];
const pi = {
  on() {},
  events: {
    on(name, fn) {
      if (!bus.has(name)) bus.set(name, []);
      bus.get(name).push(fn);
    },
    emit(name, payload) {
      for (const fn of bus.get(name) ?? []) fn(payload);
    },
  },
  registerCommand() {},
  sendMessage(msg, opts) { sent.push({ msg, opts }); },
  async sendUserMessage() {},
};
mod.default(pi);

let resolveSettlement;
const offer = { accepted: false, settlement: new Promise((r) => { resolveSettlement = r; }) };
pi.events.emit("fm-branch-supervision:dispatch", offer);
// Branch accepts after goal listener ran (tests load-order independence).
offer.accepted = true;
resolveSettlement();
await new Promise((r) => setTimeout(r, 40));

const conts = sent.filter((m) => m.msg.customType === "firstmate-goal-continuation");
if (conts.length !== 1 || !conts[0].msg.content.includes("task-2")) {
  throw new Error(`expected 1 continuation for task-2 after branch settlement, got ${JSON.stringify(conts)}`);
}
console.log("branch-settlement-ok");
EOF
  )
  rc=$?
  assert_equals "0" "$rc" "branch settlement wakes idle main for unlocked dependent task"
  assert_contains "$node_out" "branch-settlement-ok" "branch observer continuation verified"
  pass "Supervision-branch settlement advances unlocked dependent task without second watcher"
}

test_reload_recovery_dedup_and_competing_ownership() {
  local home dup1_out dup2_out reload_out comp_out rc foreign_pid
  home=$(make_home "home-reload")
  run_goal "$home" create reload-goal \
    --title "Reload safety goal" \
    --outcome "Recover cleanly after reload without duplicate task dispatch" \
    --criterion "c1|Done|true" \
    --task "task-r1" \
    --task "task-r2:task-r1" >/dev/null

  run_goal "$home" claim-dispatch reload-goal step-r1 --task task-r1 >/dev/null
  printf 'kind=ship\nbranch=fm/task-r1\n' > "$home/state/task-r1.meta"
  printf 'working [at=200]: still running\n' > "$home/state/task-r1.status"

  dup1_out=$(run_goal "$home" claim-dispatch reload-goal step-r1 --task task-r1 2>&1)
  rc=$?
  assert_equals "3" "$rc" "duplicate step claim refused with exit 3"
  assert_contains "$dup1_out" "duplicate dispatch refused" "duplicate step claim prints refusal"

  dup2_out=$(run_goal "$home" claim-dispatch reload-goal step-r1-retry --task task-r1 2>&1)
  rc=$?
  assert_equals "3" "$rc" "already-active task claim refused with exit 3"
  assert_contains "$dup2_out" "already in_flight" "already-active task refusal explains live state"

  reload_out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_ROOT_OVERRIDE="$ROOT" FM_GOAL_SCRIPT="$GOAL_SH" FM_GOAL_SKIP_CREW_STATE=1 \
    node --input-type=module - "$GOAL_EXT" "$home" <<'EOF'
import { writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const [extPath, home] = process.argv.slice(2);
writeFileSync(`${home}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(extPath).href);
const handlers = new Map();
const sent = [];
const pi = {
  on(name, fn) {
    if (!handlers.has(name)) handlers.set(name, []);
    handlers.get(name).push(fn);
  },
  events: { on() {}, emit() {} },
  registerCommand() {},
  sendMessage(msg, opts) { sent.push({ msg, opts }); },
  async sendUserMessage() {},
};
const ctx = {
  hasUI: true,
  hasPendingMessages: () => false,
  sessionManager: { getSessionId: () => "reloaded-sess-2", getEntries: () => [] },
  ui: { notify() {}, setStatus() {} },
};
mod.default(pi);
async function emit(name, ev = {}) {
  let out;
  for (const fn of handlers.get(name) ?? []) {
    const r = await fn(ev, ctx);
    if (r !== undefined) out = r;
  }
  return out;
}

await emit("session_start", { reason: "reload" });
const before = await emit("before_agent_start", { prompt: "hi" });
if (!before?.message?.content?.includes("reload-goal") || !before.message.content.includes("running=task-r1")) {
  throw new Error(`expected recovery summary naming running=task-r1, got ${JSON.stringify(before)}`);
}
await emit("session_compact", {});
if (!sent.find((m) => m.msg.customType === "firstmate-goal-recovery")) {
  throw new Error("expected session_compact to emit recovery summary");
}

await emit("agent_start");
await emit("agent_settled", { aborted: false });
if (sent.filter((m) => m.msg.customType === "firstmate-goal-continuation").length !== 0) {
  throw new Error("expected 0 continuations while task-r1 running after reload");
}
console.log("reload-ok");
EOF
  )
  rc=$?
  assert_equals "0" "$rc" "reload & compaction recovery succeeded without duplicate dispatch"
  assert_contains "$reload_out" "reload-ok" "reload recovery verified"

  sleep 30 &
  foreign_pid=$!
  printf '%s\n' "$foreign_pid" > "$home/state/.lock"
  comp_out=$(run_goal "$home" pause reload-goal 2>&1)
  rc=$?
  kill "$foreign_pid" 2>/dev/null || true
  wait "$foreign_pid" 2>/dev/null || true
  assert_equals "4" "$rc" "competing session lock holder blocks goal mutation with exit 4"
  assert_contains "$comp_out" "competing session owns" "competing ownership error explains lock conflict"
  pass "Reload/restart/compaction recovery, duplicate dispatch refusal, and competing ownership guard"
}

test_pause_resume_and_cancel_preserve_workers() {
  local home pause_out rc
  home=$(make_home "home-pause")
  run_goal "$home" create pause-goal \
    --title "Pause and resume goal" \
    --outcome "Pause cleanly and resume after work completes" \
    --criterion "c1|Done|true" \
    --task "task-p1" \
    --task "task-p2:task-p1" >/dev/null

  printf 'kind=ship\nbranch=fm/task-p1\n' > "$home/state/task-p1.meta"
  printf 'working [at=300]: running p1\n' > "$home/state/task-p1.status"

  pause_out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_ROOT_OVERRIDE="$ROOT" FM_GOAL_SCRIPT="$GOAL_SH" FM_GOAL_SKIP_CREW_STATE=1 \
    node --input-type=module - "$GOAL_EXT" "$home" <<'EOF'
import { existsSync, writeFileSync, unlinkSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { pathToFileURL } from "node:url";

const [extPath, home] = process.argv.slice(2);
const state = `${home}/state`;
writeFileSync(`${state}/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(extPath).href);
const handlers = new Map();
const commands = new Map();
const sent = [];
const pi = {
  on(name, fn) {
    if (!handlers.has(name)) handlers.set(name, []);
    handlers.get(name).push(fn);
  },
  events: { on() {}, emit() {} },
  registerCommand(name, def) { commands.set(name, def); },
  sendMessage(msg, opts) { sent.push({ msg, opts }); },
  async sendUserMessage() {},
};
const ctx = {
  hasUI: true,
  hasPendingMessages: () => false,
  sessionManager: { getSessionId: () => "pause-sess", getEntries: () => [] },
  ui: { notify() {}, setStatus() {} },
};
mod.default(pi);
async function emit(name, ev = {}) {
  for (const fn of handlers.get(name) ?? []) await fn(ev, ctx);
}

await emit("session_start", { reason: "startup" });
await commands.get("goal").handler('pause pause-goal "captain review break"', ctx);

if (!existsSync(`${state}/task-p1.meta`)) {
  throw new Error("pause unexpectedly removed running worker meta");
}

writeFileSync(`${state}/task-p1.status`, "done [at=320]: ready in branch fm/task-p1\n");
unlinkSync(`${state}/task-p1.meta`);
await emit("agent_start");
await emit("agent_settled", { aborted: false });
await emit("agent_start");
await emit("agent_settled", { aborted: false });

if (sent.filter((m) => m.msg.customType === "firstmate-goal-continuation").length !== 0) {
  throw new Error("expected 0 continuations while paused");
}

await commands.get("goal").handler("resume pause-goal", ctx);
const contsAfterResume = sent.filter((m) => m.msg.customType === "firstmate-goal-continuation");
if (contsAfterResume.length !== 1 || !contsAfterResume[0].msg.content.includes("task-p2")) {
  throw new Error(`expected continuation for task-p2 after resume, got ${JSON.stringify(contsAfterResume)}`);
}

writeFileSync(`${state}/task-p2.meta`, "kind=ship\nbranch=fm/task-p2\n");
await commands.get("goal").handler('cancel pause-goal "no longer needed"', ctx);
if (!existsSync(`${state}/task-p2.meta`)) {
  throw new Error("cancel unexpectedly removed running worker meta");
}
const cancelStatus = JSON.parse(spawnSync("bash", [process.env.FM_GOAL_SCRIPT, "status", "pause-goal", "--json"], {
  encoding: "utf8",
  env: process.env,
}).stdout);
if (cancelStatus.goal.status !== "cancelled") {
  throw new Error(`expected cancelled status, got ${cancelStatus.goal.status}`);
}
console.log("pause-resume-cancel-ok");
EOF
  )
  rc=$?
  assert_equals "0" "$rc" "pause/resume/cancel verified"
  assert_contains "$pause_out" "pause-resume-cancel-ok" "pause/resume/cancel preserved workers and gated continuation"
  pass "Pause stops automatic work, resume reconciles and continues, running workers preserved"
}

test_blockers_budgets_and_stagnation_stop() {
  local home blk_verdict home_b v1 v2 v3 home_c s1 s2 s3 stag_status home_d d_verdict home_e cost_out rc

  # Blocker from linked task status.
  home=$(make_home "home-blk")
  run_goal "$home" create blk-goal \
    --title "Blocked goal" \
    --outcome "Should stop when task blocks" \
    --criterion "c1|Done|true" \
    --task "task-blk" >/dev/null
  printf 'kind=ship\nbranch=fm/task-blk\n' > "$home/state/task-blk.meta"
  printf 'blocked [at=400]: missing API credentials\n' > "$home/state/task-blk.status"
  blk_verdict=$(run_goal "$home" next-continuation --record-step --json)
  assert_equals "false" "$(printf '%s' "$blk_verdict" | jq -r '.should_continue')" "blocked task stops continuation"
  assert_equals "blocked" "$(run_goal "$home" status blk-goal --json | jq -r '.goal.status')" "goal transitions to blocked"

  # Iteration limit.
  home_b=$(make_home "home-iter")
  run_goal "$home_b" create iter-goal \
    --title "Iteration cap" \
    --outcome "Cap at 2 iterations" \
    --criterion "c1|Done|false" \
    --max-iterations 2 \
    --stagnation-limit 5 >/dev/null
  v1=$(run_goal "$home_b" next-continuation --record-step --json)
  assert_equals "true" "$(printf '%s' "$v1" | jq -r '.should_continue')" "iteration 1 allowed"
  run_goal "$home_b" record-progress iter-goal --summary "step 1 done" >/dev/null
  v2=$(run_goal "$home_b" next-continuation --record-step --json)
  assert_equals "true" "$(printf '%s' "$v2" | jq -r '.should_continue')" "iteration 2 allowed"
  run_goal "$home_b" record-progress iter-goal --summary "step 2 done" >/dev/null
  v3=$(run_goal "$home_b" next-continuation --record-step --json)
  assert_equals "false" "$(printf '%s' "$v3" | jq -r '.should_continue')" "iteration 3 stopped by max_iterations=2"
  assert_equals "budget-limited" "$(run_goal "$home_b" status iter-goal --json | jq -r '.goal.status')" "iteration exhaustion sets budget-limited"

  # Stagnation limit.
  home_c=$(make_home "home-stag")
  run_goal "$home_c" create stag-goal \
    --title "Stagnation cap" \
    --outcome "Stop when no progress occurs" \
    --criterion "c1|Done|false" \
    --max-iterations 10 \
    --stagnation-limit 2 >/dev/null
  s1=$(run_goal "$home_c" next-continuation --record-step --json)
  assert_equals "true" "$(printf '%s' "$s1" | jq -r '.should_continue')" "stagnation step 1 allowed"
  s2=$(run_goal "$home_c" next-continuation --record-step --json)
  assert_equals "true" "$(printf '%s' "$s2" | jq -r '.should_continue')" "stagnation step 2 counts stagnation=1"
  s3=$(run_goal "$home_c" next-continuation --record-step --json)
  assert_equals "false" "$(printf '%s' "$s3" | jq -r '.should_continue')" "stagnation step 3 hits limit=2 and stops"
  stag_status=$(run_goal "$home_c" status stag-goal --json)
  assert_equals "blocked" "$(printf '%s' "$stag_status" | jq -r '.goal.status')" "stagnation transitions goal to blocked"
  assert_contains "$(printf '%s' "$stag_status" | jq -r '.goal.status_reason')" "stagnation limit reached" "stagnation reason recorded"

  # Duration limit.
  home_d=$(make_home "home-dur")
  run_goal "$home_d" create dur-goal \
    --title "Duration cap" \
    --outcome "Stop when duration budget exceeded" \
    --criterion "c1|Done|false" \
    --max-duration 10 >/dev/null
  jq '.counters.active_since = (.counters.active_since - 15)' "$home_d/state/goals/dur-goal.json" > "$home_d/state/goals/dur-goal.tmp"
  mv "$home_d/state/goals/dur-goal.tmp" "$home_d/state/goals/dur-goal.json"
  d_verdict=$(run_goal "$home_d" next-continuation --record-step --json)
  assert_equals "false" "$(printf '%s' "$d_verdict" | jq -r '.should_continue')" "duration exhaustion stops continuation"
  assert_equals "budget-limited" "$(run_goal "$home_d" status dur-goal --json | jq -r '.goal.status')" "duration exhaustion sets budget-limited"

  # Measurable Pi session cost limit.
  home_e=$(make_home "home-cost")
  run_goal "$home_e" create cost-goal \
    --title "Measurable cost cap" \
    --outcome "Stop when reliable measured cost reaches budget" \
    --criterion "c1|Done|false" \
    --max-cost 0.50 \
    --max-iterations 10 \
    --stagnation-limit 5 >/dev/null

  cost_out=$(FM_HOME="$home_e" FM_STATE_OVERRIDE="$home_e/state" FM_DATA_OVERRIDE="$home_e/data" \
    FM_ROOT_OVERRIDE="$ROOT" FM_GOAL_SCRIPT="$GOAL_SH" FM_GOAL_SKIP_CREW_STATE=1 \
    node --input-type=module - "$GOAL_EXT" "$home_e" <<'EOF'
import { writeFileSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { pathToFileURL } from "node:url";

const [extPath, home] = process.argv.slice(2);
writeFileSync(`${home}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(extPath).href);
const handlers = new Map();
const sent = [];
const pi = {
  on(name, fn) {
    if (!handlers.has(name)) handlers.set(name, []);
    handlers.get(name).push(fn);
  },
  events: { on() {}, emit() {} },
  registerCommand() {},
  sendMessage(msg, opts) { sent.push({ msg, opts }); },
  async sendUserMessage() {},
};
let entries = [];
const ctx = {
  hasUI: true,
  hasPendingMessages: () => false,
  sessionManager: { getSessionId: () => "cost-sess", getEntries: () => entries },
  ui: { notify() {}, setStatus() {} },
};
mod.default(pi);
async function emit(name, ev = {}) {
  for (const fn of handlers.get(name) ?? []) await fn(ev, ctx);
}
function goalStatus() {
  return JSON.parse(spawnSync("bash", [process.env.FM_GOAL_SCRIPT, "status", "cost-goal", "--json"], {
    encoding: "utf8",
    env: process.env,
  }).stdout);
}

await emit("session_start", { reason: "startup" });
await emit("agent_start");
await emit("agent_settled", { aborted: false });
if (goalStatus().goal.counters.measured_cost_usd !== null) {
  throw new Error("expected null cost when no usage entries present");
}

entries = [
  { type: "message", message: { role: "assistant", usage: { cost: { total: 0.60 } } } },
];
await emit("agent_start");
await emit("agent_settled", { aborted: false });

const st = goalStatus();
if (st.goal.status !== "budget-limited") {
  throw new Error(`expected budget-limited after measured cost 0.60, got ${st.goal.status}`);
}
if (st.goal.counters.cost_source !== "pi-session-usage") {
  throw new Error(`expected cost_source pi-session-usage, got ${st.goal.counters.cost_source}`);
}
if (!sent.find((m) => m.msg.customType === "firstmate-goal-stopped")) {
  throw new Error("expected captain notice when cost limit reached");
}
console.log("cost-limit-ok");
EOF
  )
  rc=$?
  assert_equals "0" "$rc" "measurable cost limit stops cleanly via Pi session usage"
  assert_contains "$cost_out" "cost-limit-ok" "measurable cost limit verified"
  pass "Blockers, iteration/duration/cost limits, and stagnation all stop cleanly"
}

test_worker_exemption_and_installed_firstmate_home() {
  local fm_home worker_out rc st_held st_done st_crew afk_out
  fm_home="$TMP_ROOT/installed-fm-home"
  mkdir -p \
    "$fm_home/bin" \
    "$fm_home/.pi/extensions" \
    "$fm_home/.agents/skills/goal" \
    "$fm_home/state" \
    "$fm_home/data"
  printf '%s\n' "$$" > "$fm_home/state/.lock"

  # Install the standalone files into the simulated FirstMate home.
  cp "$GOAL_SH" "$fm_home/bin/fm-goal.sh"
  chmod +x "$fm_home/bin/fm-goal.sh"
  cp "$GOAL_EXT" "$fm_home/.pi/extensions/fm-primary-goal.ts"
  cp "$GOAL_SKILL" "$fm_home/.agents/skills/goal/SKILL.md"

  # Provide minimal FirstMate home stubs (fm-wake-lib.sh, fm-crew-state.sh, fm-tasks-axi.sh).
  cat > "$fm_home/bin/fm-wake-lib.sh" <<'EOF'
FM_WAKE_LIB_MARKER_USED=1
fm_epoch_seconds_to() { printf -v "$1" '%s' "$(date +%s)"; }
fm_pid_alive() { case "$1" in ''|*[!0-9]*) return 1 ;; esac; kill -0 "$1" 2>/dev/null; }
_fm_atomic_replace() { mv -f -- "$1" "$2"; }
fm_lock_try_acquire() { mkdir "$1" 2>/dev/null; }
fm_lock_release() { rmdir -- "$1" 2>/dev/null || rm -rf -- "$1" 2>/dev/null || true; }
EOF

  cat > "$fm_home/bin/fm-crew-state.sh" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  t-crew-done) printf 'state: done  source: stub-crew-state\n' ;;
  *) printf 'state: in_flight  source: stub-crew-state\n' ;;
esac
EOF
  chmod +x "$fm_home/bin/fm-crew-state.sh"

  cat > "$fm_home/bin/fm-tasks-axi.sh" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "show" ] && [ -f "$FM_DATA_OVERRIDE/stub-${2:-}.txt" ]; then
  cat "$FM_DATA_OVERRIDE/stub-${2}.txt"
  exit 0
fi
exit 1
EOF
  chmod +x "$fm_home/bin/fm-tasks-axi.sh"

  # 1. Worker FM_TASK_ID exemption on the installed extension.
  worker_out=$(FM_TASK_ID="some-worker-1" node --input-type=module - "$fm_home/.pi/extensions/fm-primary-goal.ts" <<'EOF'
import { pathToFileURL } from "node:url";
const mod = await import(pathToFileURL(process.argv[2]).href);
let registered = 0;
mod.default({
  on() { registered += 1; },
  events: { on() { registered += 1; } },
  registerCommand() { registered += 1; },
});
if (registered !== 0) throw new Error(`worker should not register goal hooks, got ${registered}`);
console.log("worker-exempt-ok");
EOF
  )
  rc=$?
  assert_equals "0" "$rc" "FM_TASK_ID worker exemption exits 0"
  assert_contains "$worker_out" "worker-exempt-ok" "extension is a no-op inside crewmate workers"

  # 2. Installed fm-goal.sh uses FirstMate home's fm-wake-lib.sh and fm-tasks-axi.sh.
  : > "$fm_home/data/backlog.md"
  FM_HOME="$fm_home" bash "$fm_home/bin/fm-goal.sh" create home-goal \
    --title "Installed FirstMate home goal" \
    --outcome "Verify integration with FirstMate home helpers" \
    --criterion "c1|Done|true" \
    --task "t-one" \
    --task "t-two:t-one" >/dev/null

  printf 'state: todo\nheld: yes\nhold_kind: captain\nhold_reason: pick design option\n' > "$fm_home/data/stub-t-one.txt"
  st_held=$(FM_HOME="$fm_home" bash "$fm_home/bin/fm-goal.sh" reconcile home-goal --json)
  assert_equals "blocked" "$(printf '%s' "$st_held" | jq -r '.reconciled.status')" "captain-held backlog task blocks goal in installed FirstMate home"

  printf 'state: done\nheld: no\n' > "$fm_home/data/stub-t-one.txt"
  st_done=$(FM_HOME="$fm_home" bash "$fm_home/bin/fm-goal.sh" resume home-goal --json)
  assert_equals "active" "$(printf '%s' "$st_done" | jq -r '.reconciled.status')" "completing t-one reactivates goal"
  assert_equals "t-two" "$(printf '%s' "$st_done" | jq -r '.reconciled.ready_tasks | join(",")')" "completing t-one unlocks dependent t-two"

  # 3. Installed fm-goal.sh consults fm-crew-state.sh when task .meta exists.
  FM_HOME="$fm_home" bash "$fm_home/bin/fm-goal.sh" link-task home-goal t-crew-done >/dev/null
  printf 'kind=ship\n' > "$fm_home/state/t-crew-done.meta"
  st_crew=$(FM_HOME="$fm_home" bash "$fm_home/bin/fm-goal.sh" reconcile home-goal --json)
  assert_contains "$(printf '%s' "$st_crew" | jq -r '.reconciled.completed_tasks | join(",")')" "t-crew-done" "fm-crew-state.sh done state recognized"

  # 4. Installed extension respects state/.afk-contract away posture (suppresses main continuations).
  afk_out=$(FM_HOME="$fm_home" node --input-type=module - "$fm_home/.pi/extensions/fm-primary-goal.ts" "$fm_home" <<'EOF'
import { writeFileSync, unlinkSync } from "node:fs";
import { pathToFileURL } from "node:url";

const [extPath, fmHome] = process.argv.slice(2);
writeFileSync(`${fmHome}/state/.lock`, `${process.pid}\n`);
writeFileSync(`${fmHome}/state/.afk-contract`, "away until morning\n");

const mod = await import(pathToFileURL(extPath).href);
const handlers = new Map();
const sent = [];
const pi = {
  on(name, fn) {
    if (!handlers.has(name)) handlers.set(name, []);
    handlers.get(name).push(fn);
  },
  events: { on() {}, emit() {} },
  registerCommand() {},
  sendMessage(msg, opts) { sent.push({ msg, opts }); },
  async sendUserMessage() {},
};
const ctx = {
  hasUI: true,
  hasPendingMessages: () => false,
  sessionManager: { getSessionId: () => "fm-home-sess", getEntries: () => [] },
  ui: { notify() {}, setStatus() {} },
};
mod.default(pi);
async function emit(name, ev = {}) {
  for (const fn of handlers.get(name) ?? []) await fn(ev, ctx);
}

await emit("session_start", { reason: "startup" });
await emit("agent_start");
await emit("agent_settled", { aborted: false });
if (sent.filter((m) => m.msg.customType === "firstmate-goal-continuation").length !== 0) {
  throw new Error("expected 0 continuations while state/.afk-contract away posture is active");
}

unlinkSync(`${fmHome}/state/.afk-contract`);
await emit("agent_start");
await emit("agent_settled", { aborted: false });
if (sent.filter((m) => m.msg.customType === "firstmate-goal-continuation").length !== 1) {
  throw new Error("expected continuation once state/.afk-contract away posture clears");
}
console.log("installed-home-ok");
EOF
  )
  rc=$?
  assert_equals "0" "$rc" "installed FirstMate home extension respects away posture and resolves bin/fm-goal.sh"
  assert_contains "$afk_out" "installed-home-ok" "installed FirstMate home lifecycle verified"
  assert_present "$fm_home/.agents/skills/goal/SKILL.md" "goal skill installed cleanly"
  pass "FM_TASK_ID worker exemption and installed FirstMate home compatibility"
}

test_input_validation_and_state_invariants() {
  local home before_json after_json rc out foreign_pid

  home=$(make_home "home-invariants")
  run_goal "$home" create inv-goal \
    --title "Invariant goal" \
    --outcome "Original outcome" \
    --criterion "c1|First check|true" \
    --task "t-inv" >/dev/null

  # Invalid --criterion on create does not create a corrupt goal file.
  out=$(run_goal "$home" create bad-goal --outcome "Bad" --criterion "BAD" 2>&1)
  rc=$?
  assert_equals "2" "$rc" "create with invalid criterion exits 2"
  assert_equals "false" "$([ -e "$home/state/goals/bad-goal.json" ] && echo true || echo false)" "failed create leaves no goal file"

  # Invalid inputs on edit exit 2 and leave existing goal JSON intact.
  before_json=$(cat "$home/state/goals/inv-goal.json")
  out=$(run_goal "$home" edit inv-goal --add-criterion "BAD" 2>&1)
  rc=$?
  assert_equals "2" "$rc" "edit with invalid --add-criterion exits 2"
  assert_equals "$before_json" "$(cat "$home/state/goals/inv-goal.json")" "failed edit --add-criterion preserves goal JSON"

  out=$(run_goal "$home" edit inv-goal --max-iterations 05 2>&1)
  rc=$?
  assert_equals "2" "$rc" "leading-zero --max-iterations exits 2"
  assert_equals "$before_json" "$(cat "$home/state/goals/inv-goal.json")" "leading-zero --max-iterations preserves goal JSON"

  out=$(run_goal "$home" edit inv-goal --max-duration 00 2>&1)
  rc=$?
  assert_equals "2" "$rc" "leading-zero --max-duration exits 2"

  out=$(run_goal "$home" edit inv-goal --max-cost 05.5 2>&1)
  rc=$?
  assert_equals "2" "$rc" "leading-zero --max-cost exits 2"

  out=$(run_goal "$home" edit inv-goal --outcome "" 2>&1)
  rc=$?
  assert_equals "2" "$rc" "empty --outcome on edit exits 2"
  assert_equals "Original outcome" "$(jq -r '.outcome' "$home/state/goals/inv-goal.json")" "empty --outcome does not wipe outcome"

  out=$(run_goal "$home" edit inv-goal --title 2>&1)
  rc=$?
  assert_equals "2" "$rc" "missing value for --title exits 2"

  # Updating a passed criterion clears stale status/evidence and re-gates completion.
  run_goal "$home" verify inv-goal >/dev/null
  assert_equals "passed" "$(jq -r '.criteria[0].status' "$home/state/goals/inv-goal.json")" "criterion verified as passed"
  run_goal "$home" edit inv-goal --update-criterion "c1|Updated requirement|true" >/dev/null
  assert_equals "pending" "$(jq -r '.criteria[0].status' "$home/state/goals/inv-goal.json")" "updating criterion resets status to pending"
  assert_equals "" "$(jq -r '.criteria[0].evidence' "$home/state/goals/inv-goal.json")" "updating criterion clears stale evidence"
  out=$(run_goal "$home" complete inv-goal 2>&1)
  rc=$?
  assert_equals "2" "$rc" "complete refused after criterion updated without re-verification"

  # verify --criterion rejects nonexistent criterion IDs with exit 2.
  out=$(run_goal "$home" verify inv-goal --criterion does-not-exist 2>&1)
  rc=$?
  assert_equals "2" "$rc" "verify rejects missing criterion id with exit 2"

  # verify releases the goals lock while running external check commands.
  run_goal "$home" edit inv-goal --add-criterion "c2|Concurrent CLI check|FM_HOME='$home' FM_STATE_OVERRIDE='$home/state' FM_DATA_OVERRIDE='$home/data' FM_GOAL_SKIP_CREW_STATE=1 bash '$GOAL_SH' record-progress inv-goal --summary 'from-verify-check'" >/dev/null
  out=$(run_goal "$home" verify inv-goal --criterion c2 --json)
  rc=$?
  assert_equals "0" "$rc" "verify runs concurrent mutating CLI inside check without lock deadlock"
  assert_equals "passed" "$(printf '%s' "$out" | jq -r '.goal.criteria[] | select(.id == "c2") | .status')" "concurrent check criterion passed"
  assert_equals "1" "$(printf '%s' "$out" | jq -r '.goal.verified_progress | length')" "concurrent record-progress preserved after verify merge"

  # resume on already-active goal accumulates elapsed_active_secs instead of erasing it.
  jq '.counters.active_since = (.counters.active_since - 25)' "$home/state/goals/inv-goal.json" > "$home/state/goals/inv-goal.tmp"
  mv "$home/state/goals/inv-goal.tmp" "$home/state/goals/inv-goal.json"
  out=$(run_goal "$home" resume inv-goal --json)
  rc=$?
  assert_equals "0" "$rc" "resume on active goal exits 0"
  assert_equals "true" "$(printf '%s' "$out" | jq -r '.goal.counters.elapsed_active_secs >= 25')" "resume preserves accumulated active duration"

  # claim-dispatch refuses duplicate task claim before .meta exists (exit 3) and refuses blocked goals (exit 2).
  run_goal "$home" claim-dispatch inv-goal step-1 --task t-inv >/dev/null
  out=$(run_goal "$home" claim-dispatch inv-goal step-1b --task t-inv 2>&1)
  rc=$?
  assert_equals "3" "$rc" "duplicate task claim under second step key exits 3 before .meta exists"
  assert_contains "$out" "already claimed" "duplicate task claim reports existing step"

  run_goal "$home" block inv-goal --reason "waiting on decision" >/dev/null
  out=$(run_goal "$home" claim-dispatch inv-goal step-2 --task t-inv2 2>&1)
  rc=$?
  assert_equals "2" "$rc" "claim-dispatch refuses blocked goal with exit 2"

  # Linked task that logged blocked and later logged done reconciles as done, not blocked.
  printf 'blocked [at=100]: needed secret\ndone [at=120]: finished cleanly\n' > "$home/state/t-inv.status"
  out=$(run_goal "$home" resume inv-goal --json)
  assert_equals "done" "$(printf '%s' "$out" | jq -r '.reconciled.tasks[] | select(.task_id == "t-inv") | .live_state')" "done status supersedes prior blocked status"

  # Terminal-state guards: completed and cancelled goals reject mutating commands except record-cost.
  run_goal "$home" verify inv-goal --criterion c1 >/dev/null
  run_goal "$home" complete inv-goal >/dev/null
  out=$(run_goal "$home" block inv-goal --reason "nope" 2>&1)
  assert_equals "2" "$?" "block refuses completed goal with exit 2"
  out=$(run_goal "$home" cancel inv-goal --reason "nope" 2>&1)
  assert_equals "2" "$?" "cancel refuses completed goal with exit 2"
  out=$(run_goal "$home" complete inv-goal 2>&1)
  assert_equals "2" "$?" "complete refuses already-completed goal with exit 2"
  out=$(run_goal "$home" edit inv-goal --add-criterion "c3|Extra|false" 2>&1)
  assert_equals "2" "$?" "edit refuses completed goal with exit 2"
  out=$(run_goal "$home" link-task inv-goal t-extra 2>&1)
  assert_equals "2" "$?" "link-task refuses completed goal with exit 2"
  out=$(run_goal "$home" record-progress inv-goal --summary "late" 2>&1)
  assert_equals "2" "$?" "record-progress refuses completed goal with exit 2"
  out=$(run_goal "$home" record-criterion inv-goal c1 --status fail --evidence "bad" 2>&1)
  assert_equals "2" "$?" "record-criterion refuses completed goal with exit 2"
  out=$(run_goal "$home" verify inv-goal 2>&1)
  assert_equals "2" "$?" "verify refuses completed goal with exit 2"
  assert_equals "true" "$(run_goal "$home" status inv-goal --json | jq -r '.reconciled.criteria_summary.all_passed')" "completed goal preserves all_passed criteria invariant"

  out=$(run_goal "$home" record-cost inv-goal --cost-usd 0.05 --source pi-session-usage --json)
  assert_equals "0" "$?" "record-cost remains allowed on completed goal for end-of-turn attribution"
  assert_equals "completed" "$(printf '%s' "$out" | jq -r '.reconciled.status')" "record-cost on completed goal preserves completed status"

  run_goal "$home" create cancel-guard --outcome "Cancel guard" --criterion "c1|Ok|true" >/dev/null
  run_goal "$home" verify cancel-guard >/dev/null
  run_goal "$home" cancel cancel-guard >/dev/null
  out=$(run_goal "$home" complete cancel-guard 2>&1)
  assert_equals "2" "$?" "complete refuses cancelled goal with exit 2"
  out=$(run_goal "$home" block cancel-guard --reason "nope" 2>&1)
  assert_equals "2" "$?" "block refuses cancelled goal with exit 2"
  out=$(run_goal "$home" edit cancel-guard --title "Renamed" 2>&1)
  assert_equals "2" "$?" "edit refuses cancelled goal with exit 2"
  out=$(run_goal "$home" link-task cancel-guard t-extra 2>&1)
  assert_equals "2" "$?" "link-task refuses cancelled goal with exit 2"
  out=$(run_goal "$home" record-progress cancel-guard --summary "late" 2>&1)
  assert_equals "2" "$?" "record-progress refuses cancelled goal with exit 2"
  out=$(run_goal "$home" record-criterion cancel-guard c1 --status fail --evidence "bad" 2>&1)
  assert_equals "2" "$?" "record-criterion refuses cancelled goal with exit 2"
  out=$(run_goal "$home" verify cancel-guard 2>&1)
  assert_equals "2" "$?" "verify refuses cancelled goal with exit 2"

  # verify re-checks terminal state after re-acquiring the lock if the goal becomes cancelled mid-check.
  run_goal "$home" create mid-cancel --outcome "Cancel during verify" \
    --criterion "c1|Cancels while unlocked|FM_HOME='$home' FM_STATE_OVERRIDE='$home/state' FM_DATA_OVERRIDE='$home/data' FM_GOAL_SKIP_CREW_STATE=1 bash '$GOAL_SH' cancel mid-cancel" >/dev/null
  out=$(run_goal "$home" verify mid-cancel 2>&1)
  assert_equals "2" "$?" "verify refuses merging results when goal became cancelled mid-check"
  assert_equals "pending" "$(jq -r '.criteria[0].status' "$home/state/goals/mid-cancel.json")" "cancelled goal criteria remain untouched after mid-check cancel"

  # Multi-goal commands enforce per-goal live-owner PID check when state/.lock is absent.
  local home_own
  home_own=$(make_home "home-multi-own")
  rm -f "$home_own/state/.lock"
  run_goal "$home_own" create own-goal --outcome "Owned goal" --criterion "c1|Ok|true" >/dev/null
  sleep 30 &
  foreign_pid=$!
  jq --arg pid "$foreign_pid" '.ownership.session_pid = $pid' "$home_own/state/goals/own-goal.json" > "$home_own/state/goals/own-goal.tmp"
  mv "$home_own/state/goals/own-goal.tmp" "$home_own/state/goals/own-goal.json"

  out=$(run_goal "$home_own" reconcile-all 2>&1)
  assert_equals "4" "$?" "reconcile-all refuses goal owned by live process with exit 4"
  out=$(run_goal "$home_own" next-continuation --json 2>&1)
  assert_equals "4" "$?" "next-continuation refuses goal owned by live process with exit 4"
  out=$(run_goal "$home_own" status --reconcile 2>&1)
  assert_equals "4" "$?" "status --reconcile refuses goal owned by live process with exit 4"
  kill "$foreign_pid" 2>/dev/null || true
  wait "$foreign_pid" 2>/dev/null || true

  # edit lowering a budget below current usage persists reconciled budget-limited state immediately.
  local home_ed ed_out
  home_ed=$(make_home "home-edit-persist")
  run_goal "$home_ed" create ed-budget \
    --outcome "Persist reconciled edit state" \
    --criterion "c1|Ok|false" \
    --max-cost 1.00 >/dev/null
  run_goal "$home_ed" record-cost ed-budget --cost-usd 0.50 --source pi-session-usage >/dev/null
  ed_out=$(run_goal "$home_ed" edit ed-budget --max-cost 0.25 --json)
  assert_equals "0" "$?" "edit lowering --max-cost below current spend exits 0"
  assert_equals "budget-limited" "$(printf '%s' "$ed_out" | jq -r '.reconciled.status')" "edit reports budget-limited"
  assert_equals "budget-limited" "$(jq -r '.status' "$home_ed/state/goals/ed-budget.json")" "edit persists budget-limited status to disk"
  assert_equals "null" "$(jq -r '.counters.active_since' "$home_ed/state/goals/ed-budget.json")" "edit persists frozen active_since=null to disk"
  out=$(run_goal "$home_ed" claim-dispatch ed-budget step-1 --task t-1 2>&1)
  assert_equals "2" "$?" "claim-dispatch immediately refuses goal after edit lowers budget below spend"

  # list and digest cleanly skip malformed or empty .json files without subshell continue errors.
  printf '{broken-json' > "$home_ed/state/goals/corrupt.json"
  : > "$home_ed/state/goals/empty.json"
  local list_out list_err digest_out digest_err
  list_err=$(mktemp "$TMP_ROOT/list-err.XXXXXX")
  list_out=$(run_goal "$home_ed" list --active --json 2>"$list_err")
  assert_equals "0" "$?" "list --active --json succeeds despite malformed and empty json files"
  assert_equals "" "$(cat "$list_err")" "list emits no stderr errors when skipping bad json files"
  assert_equals "1" "$(printf '%s' "$list_out" | jq '.goals | length')" "list returns the valid goal"

  digest_err=$(mktemp "$TMP_ROOT/digest-err.XXXXXX")
  digest_out=$(run_goal "$home_ed" digest 2>"$digest_err")
  assert_equals "0" "$?" "digest succeeds despite malformed and empty json files"
  assert_equals "" "$(cat "$digest_err")" "digest emits no stderr errors when skipping bad json files"
  assert_contains "$digest_out" "ed-budget [budget-limited]" "digest outputs the valid goal"

  pass "Input validation, state transition guards, unlocked verify, and multi-goal ownership"
}

test_final_iteration_stagnation_verify_and_combined_cost() {
  local home_iter v1 v2 v3 mid_st comp_rc
  local home_stag s1 s2 s3 s4 stag_st
  local home_cost_a home_cost_b ca1 ca2 ca3 cb1 cb2 cb3

  # Final iteration (2/2) stays active during execution and allows verify/claim-dispatch/complete.
  home_iter=$(make_home "home-final-iter")
  run_goal "$home_iter" create final-iter \
    --title "Final iteration active" \
    --outcome "Finish on the final allowed iteration" \
    --criterion "c1|Artifact ready|test -f '$home_iter/artifacts/final.ok'" \
    --max-iterations 2 \
    --stagnation-limit 5 >/dev/null

  v1=$(run_goal "$home_iter" next-continuation --record-step --json)
  assert_equals "true" "$(printf '%s' "$v1" | jq -r '.should_continue')" "iteration 1 starts"
  run_goal "$home_iter" record-progress final-iter --summary "step 1" >/dev/null

  v2=$(run_goal "$home_iter" next-continuation --record-step --json)
  assert_equals "true" "$(printf '%s' "$v2" | jq -r '.should_continue')" "iteration 2 starts"
  assert_equals "active" "$(printf '%s' "$v2" | jq -r '.reconciled.status')" "final iteration 2/2 stays active"
  assert_not_contains "$(printf '%s' "$v2" | jq -r '.prompt')" "iteration limit reached" "final iteration prompt is not budget-limited"

  # Mid-turn verify & claim-dispatch succeed during iteration 2/2 without premature budget-limited.
  run_goal "$home_iter" verify final-iter >/dev/null
  mid_st=$(run_goal "$home_iter" status final-iter --reconcile --json)
  assert_equals "active" "$(printf '%s' "$mid_st" | jq -r '.goal.status')" "verify/reconcile mid-turn keeps iteration 2/2 active"
  run_goal "$home_iter" claim-dispatch final-iter step-final --task t-final >/dev/null
  assert_equals "0" "$?" "claim-dispatch succeeds during final iteration 2/2"

  # Without completing, next-continuation (even without --record-step) stops at iteration limit.
  v3=$(run_goal "$home_iter" next-continuation --json)
  assert_equals "false" "$(printf '%s' "$v3" | jq -r '.should_continue')" "post-final-iteration next-continuation stops"
  assert_equals "budget-limited" "$(run_goal "$home_iter" status final-iter --json | jq -r '.goal.status')" "post-final-iteration transitions to budget-limited"

  # Resuming an iteration-exhausted budget-limited goal without raising --max-iterations stays budget-limited.
  local res_blocked res_raised v4
  res_blocked=$(run_goal "$home_iter" resume final-iter --json)
  assert_equals "0" "$?" "resume on iteration-exhausted goal exits 0"
  assert_equals "budget-limited" "$(printf '%s' "$res_blocked" | jq -r '.reconciled.status')" "resume without raising --max-iterations keeps goal budget-limited"
  assert_equals "false" "$(printf '%s' "$res_blocked" | jq -r '.reconciled.actionable')" "iteration-exhausted resumed goal stays non-actionable"
  assert_equals "null" "$(printf '%s' "$res_blocked" | jq -r '.goal.counters.active_since')" "iteration-exhausted resumed goal keeps active_since frozen"
  run_goal "$home_iter" claim-dispatch final-iter step-over --task t-over >/dev/null 2>&1
  assert_equals "2" "$?" "claim-dispatch stays refused after resume without raising --max-iterations"

  # Raising --max-iterations and resuming reactivates the goal and permits iteration 3.
  run_goal "$home_iter" edit final-iter --max-iterations 3 >/dev/null
  res_raised=$(run_goal "$home_iter" resume final-iter --json)
  assert_equals "active" "$(printf '%s' "$res_raised" | jq -r '.reconciled.status')" "resume after raising --max-iterations reactivates goal"
  v4=$(run_goal "$home_iter" next-continuation --record-step --json)
  assert_equals "true" "$(printf '%s' "$v4" | jq -r '.should_continue')" "iteration 3 starts after raising --max-iterations"

  # Repeated failing verify / record-criterion / no-op link-task must not defeat stagnation limit.
  home_stag=$(make_home "home-stag-verify")
  run_goal "$home_stag" create stag-v \
    --title "Stagnation under repeated verify" \
    --outcome "Stop when verify fails identically across steps" \
    --criterion "c1|Always fails|false" \
    --task "t-noop" \
    --max-iterations 10 \
    --stagnation-limit 2 >/dev/null

  s1=$(run_goal "$home_stag" next-continuation --record-step --json)
  assert_equals "true" "$(printf '%s' "$s1" | jq -r '.should_continue')" "step 1 allowed"
  run_goal "$home_stag" verify stag-v >/dev/null

  s2=$(run_goal "$home_stag" next-continuation --record-step --json)
  assert_equals "true" "$(printf '%s' "$s2" | jq -r '.should_continue')" "step 2 allowed after pending->failed transition"
  run_goal "$home_stag" verify stag-v >/dev/null
  run_goal "$home_stag" record-criterion stag-v c1 --status fail --evidence "check exited 1" >/dev/null
  run_goal "$home_stag" link-task stag-v t-noop >/dev/null

  s3=$(run_goal "$home_stag" next-continuation --record-step --json)
  assert_equals "true" "$(printf '%s' "$s3" | jq -r '.should_continue')" "step 3 records stagnation=1"
  assert_equals "1" "$(printf '%s' "$s3" | jq -r '.reconciled.counters.stagnation_count')" "stagnation incremented to 1"
  run_goal "$home_stag" verify stag-v >/dev/null
  assert_equals "1" "$(jq -r '.counters.stagnation_count' "$home_stag/state/goals/stag-v.json")" "verify does not reset stagnation_count"

  s4=$(run_goal "$home_stag" next-continuation --record-step --json)
  assert_equals "false" "$(printf '%s' "$s4" | jq -r '.should_continue')" "step 4 hits stagnation_limit=2 and stops"
  stag_st=$(run_goal "$home_stag" status stag-v --json)
  assert_equals "blocked" "$(printf '%s' "$stag_st" | jq -r '.goal.status')" "repeated failing verify triggers stagnation block"

  # Combined Pi session cost + pipeline-spend.jsonl: session first, then pipeline spend (no blind spot, no double-count).
  home_cost_a=$(make_home "home-cost-combo-a")
  run_goal "$home_cost_a" create combo-a \
    --title "Combined cost order A" \
    --outcome "Sum session and pipeline spend cleanly" \
    --criterion "c1|Done|false" \
    --task "task-cost-1" \
    --max-cost 0.50 >/dev/null

  ca1=$(run_goal "$home_cost_a" record-cost combo-a --cost-usd 0.10 --source pi-session-usage --json)
  assert_equals "0.1" "$(printf '%s' "$ca1" | jq -r '.goal.counters.session_cost_usd')" "order A records session_cost_usd=0.1"
  assert_equals "null" "$(printf '%s' "$ca1" | jq -r '.goal.counters.pipeline_cost_usd')" "order A pipeline_cost_usd initially null"
  assert_equals "0.1" "$(printf '%s' "$ca1" | jq -r '.goal.counters.measured_cost_usd')" "order A measured_cost_usd=0.1"
  assert_equals "pi-session-usage" "$(printf '%s' "$ca1" | jq -r '.goal.counters.cost_source')" "order A single source is pi-session-usage"
  assert_equals "active" "$(printf '%s' "$ca1" | jq -r '.reconciled.status')" "order A remains active under 0.50 cap"

  printf '{"task_id":"task-cost-1","cost_usd":0.45}\n' > "$home_cost_a/data/pipeline-spend.jsonl"
  ca2=$(run_goal "$home_cost_a" reconcile combo-a --json)
  assert_equals "0.1" "$(printf '%s' "$ca2" | jq -r '.goal.counters.session_cost_usd')" "order A preserves session_cost_usd=0.1"
  assert_equals "0.45" "$(printf '%s' "$ca2" | jq -r '.goal.counters.pipeline_cost_usd')" "order A records pipeline_cost_usd=0.45"
  assert_equals "0.55" "$(printf '%s' "$ca2" | jq -r '.goal.counters.measured_cost_usd')" "order A sums session+pipeline to 0.55"
  assert_equals "pi-session-usage+pipeline-spend" "$(printf '%s' "$ca2" | jq -r '.goal.counters.cost_source')" "order A cost_source reports combined sources"
  assert_equals "budget-limited" "$(printf '%s' "$ca2" | jq -r '.reconciled.status')" "order A combined cost triggers budget-limited"

  ca3=$(run_goal "$home_cost_a" reconcile combo-a --json)
  assert_equals "0.55" "$(printf '%s' "$ca3" | jq -r '.goal.counters.measured_cost_usd')" "order A repeated reconcile does not double-count"

  # Combined cost reverse order: pipeline spend first, then Pi session usage, then more pipeline spend.
  home_cost_b=$(make_home "home-cost-combo-b")
  run_goal "$home_cost_b" create combo-b \
    --title "Combined cost order B" \
    --outcome "Sum pipeline then session spend cleanly" \
    --criterion "c1|Done|false" \
    --task "task-cost-2" \
    --max-cost 0.60 >/dev/null

  printf '{"task_id":"task-cost-2","cost_usd":0.30}\n' > "$home_cost_b/data/pipeline-spend.jsonl"
  cb1=$(run_goal "$home_cost_b" reconcile combo-b --json)
  assert_equals "null" "$(printf '%s' "$cb1" | jq -r '.goal.counters.session_cost_usd')" "order B session_cost_usd initially null"
  assert_equals "0.3" "$(printf '%s' "$cb1" | jq -r '.goal.counters.pipeline_cost_usd')" "order B pipeline_cost_usd=0.3"
  assert_equals "0.3" "$(printf '%s' "$cb1" | jq -r '.goal.counters.measured_cost_usd')" "order B measured_cost_usd=0.3"
  assert_equals "pipeline-spend" "$(printf '%s' "$cb1" | jq -r '.goal.counters.cost_source')" "order B single source is pipeline-spend"

  cb2=$(run_goal "$home_cost_b" record-cost combo-b --cost-usd 0.15 --source pi-session-usage --json)
  assert_equals "0.15" "$(printf '%s' "$cb2" | jq -r '.goal.counters.session_cost_usd')" "order B session_cost_usd=0.15 (not mixed with pipeline)"
  assert_equals "0.3" "$(printf '%s' "$cb2" | jq -r '.goal.counters.pipeline_cost_usd')" "order B pipeline_cost_usd remains 0.3"
  assert_equals "0.45" "$(printf '%s' "$cb2" | jq -r '.goal.counters.measured_cost_usd')" "order B measured_cost_usd=0.45"
  assert_equals "pi-session-usage+pipeline-spend" "$(printf '%s' "$cb2" | jq -r '.goal.counters.cost_source')" "order B combined cost_source accurate"
  assert_equals "active" "$(printf '%s' "$cb2" | jq -r '.reconciled.status')" "order B still active under 0.60 cap"

  printf '{"task_id":"task-cost-2","cost_usd":0.20}\n' >> "$home_cost_b/data/pipeline-spend.jsonl"
  cb3=$(run_goal "$home_cost_b" reconcile combo-b --json)
  assert_equals "0.15" "$(printf '%s' "$cb3" | jq -r '.goal.counters.session_cost_usd')" "order B session_cost_usd stays 0.15"
  assert_equals "0.5" "$(printf '%s' "$cb3" | jq -r '.goal.counters.pipeline_cost_usd')" "order B pipeline_cost_usd updates to 0.5"
  assert_equals "0.65" "$(printf '%s' "$cb3" | jq -r '.goal.counters.measured_cost_usd')" "order B sums to 0.65 without double-counting"
  assert_equals "budget-limited" "$(printf '%s' "$cb3" | jq -r '.reconciled.status')" "order B triggers budget-limited at 0.65/0.60"

  pass "Final iteration active window, stagnation under verify, and combined session+pipeline cost"
}

test_extension_slash_commands_rejection_and_cost_isolation() {
  local home ext_out rc
  home=$(make_home "home-ext-edge")

  ext_out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_ROOT_OVERRIDE="$ROOT" FM_GOAL_SCRIPT="$GOAL_SH" FM_GOAL_SKIP_CREW_STATE=1 \
    node --input-type=module - "$GOAL_EXT" "$home" <<'EOF'
import { writeFileSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { pathToFileURL } from "node:url";

let unhandled = null;
process.on("unhandledRejection", (err) => { unhandled = err; });

const [extPath, home] = process.argv.slice(2);
const state = `${home}/state`;
writeFileSync(`${state}/.lock`, `${process.pid}\n`);

const mod = await import(pathToFileURL(extPath).href);
const handlers = new Map();
const eventBus = new Map();
const commands = new Map();
const sent = [];

const pi = {
  on(name, fn) {
    if (!handlers.has(name)) handlers.set(name, []);
    handlers.get(name).push(fn);
  },
  events: {
    on(name, fn) {
      if (!eventBus.has(name)) eventBus.set(name, []);
      eventBus.get(name).push(fn);
    },
    emit(name, payload) {
      for (const fn of eventBus.get(name) ?? []) fn(payload);
    },
  },
  registerCommand(name, def) { commands.set(name, def); },
  sendMessage(msg, opts) { sent.push({ msg, opts }); },
  async sendUserMessage() {},
};

let entries = [];
const ctx = {
  hasUI: true,
  hasPendingMessages: () => false,
  sessionManager: { getSessionId: () => "edge-sess", getEntries: () => entries },
  ui: { notify() {}, setStatus() {} },
};

mod.default(pi);
async function emit(name, ev = {}) {
  for (const fn of handlers.get(name) ?? []) await fn(ev, ctx);
}
function goalStatus(id) {
  return JSON.parse(spawnSync("bash", [process.env.FM_GOAL_SCRIPT, "status", id, "--json"], {
    encoding: "utf8",
    env: process.env,
  }).stdout);
}

await emit("session_start", { reason: "startup" });

// 1. Slash command /goal create after interactive input immediately launches continuation.
await emit("input", { source: "interactive", text: "/goal create edge-goal --outcome 'Test slash' --criterion 'c1|Done|false' --max-iterations 10 --stagnation-limit 5" });
await commands.get("goal").handler("create edge-goal --outcome 'Test slash' --criterion 'c1|Done|false' --max-iterations 10 --stagnation-limit 5", ctx);
if (sent.filter((m) => m.msg.customType === "firstmate-goal-continuation").length !== 1) {
  throw new Error("expected structured /goal create after slash input to launch continuation");
}

// 2. Abort after coordinated turn bills that turn's cost (0.10), then clears lastCoordinatedGoalId
//    so a subsequent unrelated turn's cost (0.50) is NOT billed to edge-goal.
entries = [{ type: "message", message: { role: "assistant", usage: { cost: { total: 0.10 } } } }];
await emit("agent_start");
await emit("agent_settled", { aborted: true });
if (goalStatus("edge-goal").goal.counters.session_cost_usd !== 0.1) {
  throw new Error(`expected 0.10 billed on aborted coordinated turn, got ${goalStatus("edge-goal").goal.counters.session_cost_usd}`);
}

// Pause edge-goal so the next interactive turn is unrelated to any goal.
await emit("input", { source: "interactive", text: "/goal pause edge-goal" });
await commands.get("goal").handler("pause edge-goal", ctx);
// Also test abort clearing without pause: resume first? Wait—test without pause via .afk-contract too!
entries = [
  { type: "message", message: { role: "assistant", usage: { cost: { total: 0.10 } } } },
  { type: "message", message: { role: "assistant", usage: { cost: { total: 0.50 } } } },
];
await emit("agent_start");
await emit("agent_settled", { aborted: false });
if (goalStatus("edge-goal").goal.counters.session_cost_usd !== 0.1) {
  throw new Error(`unrelated chat turn leaked cost to edge-goal: ${goalStatus("edge-goal").goal.counters.session_cost_usd}`);
}

// 3. /goal resume after interactive slash input immediately launches continuation.
const contsBeforeResume = sent.filter((m) => m.msg.customType === "firstmate-goal-continuation").length;
await emit("input", { source: "interactive", text: "/goal resume edge-goal" });
await commands.get("goal").handler("resume edge-goal", ctx);
if (sent.filter((m) => m.msg.customType === "firstmate-goal-continuation").length !== contsBeforeResume + 1) {
  throw new Error("expected /goal resume after slash input to launch continuation");
}

// Abort coordinated turn again without pausing, then run an unrelated turn with pending captain input:
// cost delta of the unrelated turn must NOT leak to edge-goal.
entries = [
  ...entries,
  { type: "message", message: { role: "assistant", usage: { cost: { total: 0.05 } } } },
];
await emit("agent_start");
await emit("agent_settled", { aborted: true });
if (goalStatus("edge-goal").goal.counters.session_cost_usd !== 0.15) {
  throw new Error(`expected 0.15 after second coordinated turn, got ${goalStatus("edge-goal").goal.counters.session_cost_usd}`);
}
entries = [
  ...entries,
  { type: "message", message: { role: "assistant", usage: { cost: { total: 0.40 } } } },
];
await emit("agent_start");
await emit("input", { source: "interactive", text: "captain chat message" });
await emit("agent_settled", { aborted: false });
if (goalStatus("edge-goal").goal.counters.session_cost_usd !== 0.15) {
  throw new Error(`unrelated turn after aborted goal turn leaked cost: ${goalStatus("edge-goal").goal.counters.session_cost_usd}`);
}

// 4. /goal status while idle does NOT block subsequent branch settlement, and a rejected
//    branch settlement promise causes no unhandledRejection and still evaluates continuation.
await emit("input", { source: "interactive", text: "/goal status" });
await commands.get("goal").handler("status", ctx);
const contsBeforeBranch = sent.filter((m) => m.msg.customType === "firstmate-goal-continuation").length;
const rejOffer = { accepted: true, settlement: Promise.reject(new Error("branch failed")) };
pi.events.emit("fm-branch-supervision:dispatch", rejOffer);
await new Promise((r) => setTimeout(r, 40));
if (unhandled) {
  throw new Error(`unexpected unhandledRejection from rejected branch settlement: ${unhandled}`);
}
if (sent.filter((m) => m.msg.customType === "firstmate-goal-continuation").length !== contsBeforeBranch + 1) {
  throw new Error("expected continuation after rejected branch settlement following /goal status");
}

console.log("ext-edge-ok");
EOF
  )
  rc=$?
  assert_equals "0" "$rc" "extension slash-command, rejection, and cost-isolation checks exited 0"
  assert_contains "$ext_out" "ext-edge-ok" "extension edge cases verified"
  pass "Extension slash-command input, rejected branch settlement, and cost attribution isolation"
}

run_tests \
  test_crud_and_completion_gate \
  test_dependent_tasks_waiting_failed_check_and_completion \
  test_branch_settlement_advances_idle_main \
  test_reload_recovery_dedup_and_competing_ownership \
  test_pause_resume_and_cancel_preserve_workers \
  test_blockers_budgets_and_stagnation_stop \
  test_worker_exemption_and_installed_firstmate_home \
  test_input_validation_and_state_invariants \
  test_final_iteration_stagnation_verify_and_combined_cost \
  test_extension_slash_commands_rejection_and_cost_isolation
