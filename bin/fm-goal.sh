#!/usr/bin/env bash
# fm-goal.sh - Pi-only persistent goal state, reconciliation, budget, and evidence CLI.
#
# Single owner of the fm-goal.v1 schema stored atomically under
# ${FM_STATE_OVERRIDE:-$FM_HOME/state}/goals/<goal-id>.json, protected by
# ${FM_STATE_OVERRIDE:-$FM_HOME/state}/goals/.lock.
#
# References existing FirstMate task records (state/<id>.meta, state/<id>.status,
# bin/fm-crew-state.sh, data/backlog.md via bin/fm-tasks-axi.sh, data/<id>/report.md)
# rather than duplicating task state.
#
# Usage:
#   fm-goal.sh create <id> [--title <text>] --outcome <text> --criterion <spec>...
#       [--scope <text>] [--constraint <text>]... [--captain-input <text>]...
#       [--task <task-spec>]... [--max-iterations N] [--max-duration SECS]
#       [--stagnation-limit N] [--max-cost USD|none] [--session-id ID] [--json]
#     Criterion spec: "<cid>|<description>" or "<cid>|<description>|<readonly-check-cmd>"
#     Task spec:      "<task-id>" or "<task-id>:<dep1,dep2>"
#   fm-goal.sh status [<id>] [--reconcile] [--json]
#   fm-goal.sh list [--active] [--json]
#   fm-goal.sh edit <id> [--title <text>] [--outcome <text>] [--scope <text>]
#       [--add-constraint <text>]... [--clear-constraints]
#       [--add-captain-input <text>]... [--clear-captain-inputs]
#       [--add-criterion <spec>]... [--update-criterion <spec>]...
#       [--max-iterations N] [--max-duration SECS] [--stagnation-limit N]
#       [--max-cost USD|none] [--next-action <text>] [--json]
#   fm-goal.sh link-task <id> <task-id> [--depends-on <csv>] [--role <text>] [--note <text>] [--json]
#   fm-goal.sh claim-dispatch <id> <step-key> --task <task-id> [--session-id ID] [--json]
#   fm-goal.sh record-progress <id> --summary <text> [--evidence <text>] [--json]
#   fm-goal.sh record-criterion <id> <criterion-id> --status pass|fail|pending --evidence <text> [--ref <text>] [--json]
#   fm-goal.sh verify <id> [--criterion <cid>] [--timeout SECS] [--json]
#   fm-goal.sh record-cost <id> --cost-usd <num> --source <name> [--set] [--json]
#   fm-goal.sh reconcile <id> [--claim] [--session-id ID] [--json]
#   fm-goal.sh reconcile-all [--claim] [--session-id ID] [--json]
#   fm-goal.sh next-continuation [--record-step] [--session-id ID] [--json]
#   fm-goal.sh pause <id> [--reason <text>] [--json]
#   fm-goal.sh resume <id> [--session-id ID] [--json]
#   fm-goal.sh block <id> --reason <text> [--next-action <text>] [--json]
#   fm-goal.sh cancel <id> [--reason <text>] [--json]
#   fm-goal.sh complete <id> [--summary <text>] [--json]
#   fm-goal.sh digest
#   fm-goal.sh --help
#
# Exit codes:
#   0  success
#   1  runtime, storage, or lock failure
#   2  invalid usage, missing goal/criterion, disallowed state mutation, or completion refused (unverified criteria)
#   3  duplicate dispatch refused (step or task already claimed/live/done)
#   4  competing ownership refused (another live session holds state/.lock or goal ownership)
#
# Worker preservation contract:
#   pause, cancel, block, and budget-limited transitions NEVER kill, interrupt,
#   or force-teardown already-running linked workers. Running workers remain
#   under FirstMate's single watcher supervision with unlanded work preserved.
set -u

SCRIPT_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
GOALS_DIR="$STATE/goals"
GOALS_LOCK="$GOALS_DIR/.lock"

# Reuse FirstMate's wake-lib when installed in a FirstMate home; otherwise use
# portable standalone fallbacks so fm-goal.sh works in standalone clones too.
if [ -r "$SCRIPT_DIR/fm-wake-lib.sh" ]; then
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
else
  if [ -n "${EPOCHREALTIME:-}" ]; then
    fm_epoch_seconds_to() { printf -v "$1" '%s' "${EPOCHREALTIME%%[!0-9]*}"; }
  else
    fm_epoch_seconds_to() { printf -v "$1" '%s' "$(date +%s)"; }
  fi

  fm_pid_alive() {
    local pid=$1
    case "$pid" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$pid" 2>/dev/null
  }

  _fm_atomic_replace() {
    mv -f -- "$1" "$2"
  }

  fm_lock_try_acquire() {
    local lockdir=$1 owner_pid=""
    if mkdir "$lockdir" 2>/dev/null; then
      printf '%s\n' "$$" > "$lockdir/pid" 2>/dev/null || true
      return 0
    fi
    if [ -f "$lockdir/pid" ]; then
      owner_pid=$(sed -n '1p' "$lockdir/pid" 2>/dev/null | tr -d '\r\n[:space:]')
      if [ -n "$owner_pid" ] && ! fm_pid_alive "$owner_pid"; then
        rm -rf -- "$lockdir" 2>/dev/null || true
        if mkdir "$lockdir" 2>/dev/null; then
          printf '%s\n' "$$" > "$lockdir/pid" 2>/dev/null || true
          return 0
        fi
      fi
    fi
    return 1
  }

  fm_lock_release() {
    local lockdir=$1
    rm -f -- "$lockdir/pid" 2>/dev/null || true
    rmdir -- "$lockdir" 2>/dev/null || rm -rf -- "$lockdir" 2>/dev/null || true
  }
fi

GOAL_LOCK_HELD=0
GOAL_TMP=""

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

die() {
  local code=$1
  shift
  printf 'fm-goal: %s\n' "$*" >&2
  exit "$code"
}

cleanup() {
  if [ -n "$GOAL_TMP" ] && [ -e "$GOAL_TMP" ]; then
    rm -f -- "$GOAL_TMP" 2>/dev/null || true
  fi
  release_goals_lock
}
trap cleanup EXIT

require_jq() {
  command -v jq >/dev/null 2>&1 || die 1 "jq is required"
}

now_epoch() {
  local now
  fm_epoch_seconds_to now
  printf '%s' "$now"
}

valid_id() {
  case "$1" in
    '') return 1 ;;
    [a-z0-9]*) ;;
    *) return 1 ;;
  esac
  case "$1" in
    *[!a-z0-9._-]*) return 1 ;;
  esac
  [ "${#1}" -le 64 ]
}

valid_pos_int() {
  case "$1" in
    ''|0*|*[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

valid_nonneg_int() {
  case "$1" in
    0) return 0 ;;
    ''|0*|*[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

valid_nonneg_num() {
  local v=$1 int_part frac_part
  case "$v" in
    ''|*[!0-9.]*|*.*.*) return 1 ;;
  esac
  case "$v" in
    *.*)
      int_part=${v%%.*}
      frac_part=${v#*.}
      [ -n "$int_part" ] && [ -n "$frac_part" ] || return 1
      ;;
    *)
      int_part=$v
      ;;
  esac
  case "$int_part" in
    0) return 0 ;;
    0*) return 1 ;;
    *) return 0 ;;
  esac
}

goal_path() {
  printf '%s/%s.json' "$GOALS_DIR" "$1"
}

acquire_goals_lock() {
  local tries=0
  mkdir -p "$GOALS_DIR" || die 1 "cannot create goals directory: $GOALS_DIR"
  while [ "$tries" -lt 200 ]; do
    if fm_lock_try_acquire "$GOALS_LOCK"; then
      GOAL_LOCK_HELD=1
      return 0
    fi
    sleep 0.05
    tries=$((tries + 1))
  done
  die 1 "timed out acquiring goals lock at $GOALS_LOCK"
}

release_goals_lock() {
  if [ "$GOAL_LOCK_HELD" -eq 1 ]; then
    fm_lock_release "$GOALS_LOCK" 2>/dev/null || true
    GOAL_LOCK_HELD=0
  fi
}

write_goal_atomic() {
  local path=$1 json=$2
  [ -n "$json" ] || die 1 "refusing to write empty goal JSON: $path"
  printf '%s' "$json" | jq -e 'type == "object"' >/dev/null 2>&1 || die 1 "refusing to write invalid goal JSON: $path"
  mkdir -p "$GOALS_DIR" || die 1 "cannot create goals directory: $GOALS_DIR"
  GOAL_TMP=$(mktemp "$GOALS_DIR/.tmp.XXXXXX") || die 1 "cannot create temp file"
  chmod 0600 "$GOAL_TMP" || die 1 "cannot chmod temp file"
  printf '%s\n' "$json" > "$GOAL_TMP" || die 1 "cannot write temp goal file"
  _fm_atomic_replace "$GOAL_TMP" "$path" || die 1 "cannot replace goal file: $path"
  GOAL_TMP=""
}

parent_pid() {
  ps -o ppid= -p "$1" 2>/dev/null | tr -d '[:space:]'
}

pid_is_self_or_ancestor() {
  local target=$1 cur i=0
  case "$target" in ''|*[!0-9]*|0|1) return 1 ;; esac
  cur=$$
  while [ "$i" -lt 12 ]; do
    [ "$cur" = "$target" ] && return 0
    cur=$(parent_pid "$cur")
    case "$cur" in ''|0|1|*[!0-9]*) return 1 ;; esac
    i=$((i + 1))
  done
  return 1
}

lock_holder_pid() {
  local raw=""
  [ -f "$STATE/.lock" ] || return 1
  raw=$(sed -n '1p' "$STATE/.lock" 2>/dev/null | tr -d '\r\n[:space:]')
  case "$raw" in
    win:[0-9]*) raw=${raw#win:} ;;
  esac
  case "$raw" in ''|*[!0-9]*|0|1) return 1 ;; esac
  printf '%s' "$raw"
}

# Prints: "owned <pid>", "missing", "stale <pid>", or "other <pid>"
session_lock_status() {
  local holder
  if ! holder=$(lock_holder_pid); then
    printf 'missing\n'
    return 0
  fi
  if pid_is_self_or_ancestor "$holder"; then
    printf 'owned %s\n' "$holder"
    return 0
  fi
  if fm_pid_alive "$holder"; then
    printf 'other %s\n' "$holder"
    return 0
  fi
  printf 'stale %s\n' "$holder"
}

effective_owner_pid() {
  local status holder
  read -r status holder <<<"$(session_lock_status)"
  if [ "$status" = owned ] && [ -n "${holder:-}" ]; then
    printf '%s' "$holder"
  else
    printf '%s' "$$"
  fi
}

assert_session_mutation_authority() {
  local goal_file=${1:-} status holder recorded
  read -r status holder <<<"$(session_lock_status)"
  if [ "$status" = other ]; then
    die 4 "competing session owns $STATE/.lock (pid=$holder); refusing goal mutation"
  fi
  if [ -n "$goal_file" ] && [ -f "$goal_file" ]; then
    recorded=$(jq -r '.ownership.session_pid // ""' "$goal_file" 2>/dev/null || printf '')
    if [ -n "$recorded" ] && [ "$status" != owned ]; then
      if ! pid_is_self_or_ancestor "$recorded" && fm_pid_alive "$recorded"; then
        die 4 "competing live process owns goal (pid=$recorded); refusing goal mutation"
      fi
    fi
  fi
}

assert_goal_not_terminal() {
  local gfile=$1 id=$2 action=$3 cur_status
  cur_status=$(jq -r '.status' "$gfile") || die 1 "failed to read goal status"
  case "$cur_status" in
    completed|cancelled) die 2 "cannot $action goal $id because it is already $cur_status" ;;
  esac
}

# Parse a criterion spec: "id|description" or "id|description|check_cmd"
parse_criterion_json() {
  local spec=$1 cid rest desc check
  cid=${spec%%|*}
  [ "$cid" != "$spec" ] || die 2 "criterion must be formatted as 'id|description' or 'id|description|check_cmd': $spec"
  valid_id "$cid" || die 2 "invalid criterion id: $cid"
  rest=${spec#*|}
  case "$rest" in
    *"|"*)
      desc=${rest%%|*}
      check=${rest#*|}
      ;;
    *)
      desc=$rest
      check=""
      ;;
  esac
  [ -n "$desc" ] || die 2 "criterion description cannot be empty for id: $cid"
  jq -nc \
    --arg id "$cid" \
    --arg description "$desc" \
    --arg check "$check" \
    '{id:$id, description:$description, check:$check, status:"pending", evidence:"", ref:"", checked_at:null}'
}

# Parse a task spec: "task-id" or "task-id:dep1,dep2"
parse_task_json() {
  local spec=$1 tid deps_csv deps_json
  case "$spec" in
    *:*)
      tid=${spec%%:*}
      deps_csv=${spec#*:}
      ;;
    *)
      tid=$spec
      deps_csv=""
      ;;
  esac
  valid_id "$tid" || die 2 "invalid task id: $tid"
  deps_json=$(csv_to_json_array "$deps_csv") || exit $?
  jq -nc \
    --arg task_id "$tid" \
    --argjson depends_on "$deps_json" \
    '{task_id:$task_id, depends_on:$depends_on, role:"", note:""}'
}

csv_to_json_array() {
  local csv=$1
  if [ -z "$csv" ]; then
    printf '[]'
    return 0
  fi
  jq -Rnc --arg s "$csv" '$s | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0)) | unique'
}

# Inspect live status of one referenced FirstMate task ID without duplicating it.
# Emits one JSON object describing live state from authoritative sources.
inspect_linked_task_json() {
  local tid=$1
  local meta="$STATE/$tid.meta"
  local status_file="$STATE/$tid.status"
  local report_file="$DATA/$tid/report.md"
  local meta_exists=false status_exists=false report_exists=false
  local status_lines=0 last_status="" status_verb="" status_detail=""
  local open_blocker=false open_decision=false
  local crew_state="" crew_source="" crew_detail=""
  local backlog_state="" backlog_hold_kind="" backlog_hold_reason="" backlog_pr="" backlog_report=""
  local live_state="unfiled" live_detail=""
  local meta_pr="" meta_branch=""

  if [ -f "$meta" ]; then
    meta_exists=true
    meta_pr=$(awk -F= '$1=="pr"{print $2; exit}' "$meta" 2>/dev/null || true)
    meta_branch=$(awk -F= '$1=="branch"{print $2; exit}' "$meta" 2>/dev/null || true)
  fi

  if [ -f "$report_file" ] && [ -s "$report_file" ]; then
    report_exists=true
  fi

  if [ -f "$status_file" ]; then
    status_exists=true
    status_lines=$(wc -l < "$status_file" | tr -d '[:space:]')
    last_status=$(awk 'NF { line = $0 } END { print line }' "$status_file" 2>/dev/null || true)
    # Fold open blocked / needs-decision lines respecting resolved lines.
    local fold_out
    fold_out=$(awk '
      {
        line = $0
        sub(/^[[:space:]]+/, "", line)
        if (line == "") next
        verb = ""
        if (line ~ /^done([[:space:]]|\[|:)/) verb = "done"
        else if (line ~ /^failed([[:space:]]|\[|:)/) verb = "failed"
        else if (line ~ /^blocked([[:space:]]|\[|:)/) verb = "blocked"
        else if (line ~ /^needs-decision([[:space:]]|\[|:)/) verb = "needs-decision"
        else if (line ~ /^paused([[:space:]]|\[|:)/) verb = "paused"
        else if (line ~ /^working([[:space:]]|\[|:)/) verb = "working"
        else if (line ~ /^resolved([[:space:]]|\[|:)/) verb = "resolved"
        if (verb == "") next
        key = "__unkeyed__"
        if (match(line, /\[key=[^]]+\]/)) {
          key = substr(line, RSTART + 5, RLENGTH - 6)
        }
        if (verb == "blocked") {
          open_b[key] = 1
        } else if (verb == "needs-decision") {
          open_d[key] = 1
        } else if (verb == "resolved") {
          if (key == "__unkeyed__") {
            delete open_b
            delete open_d
          } else {
            delete open_b[key]
            delete open_d[key]
          }
        } else if (verb == "done" || verb == "failed") {
          delete open_b
          delete open_d
        }
        last_verb = verb
        last_line = line
      }
      END {
        b = 0; for (k in open_b) b++
        d = 0; for (k in open_d) d++
        printf "%s\t%d\t%d\t%s\n", last_verb, b, d, last_line
      }
    ' "$status_file" 2>/dev/null || printf '\t0\t0\t\n')
    IFS=$'\t' read -r status_verb b_cnt d_cnt status_detail <<<"$fold_out"
    [ "${b_cnt:-0}" -gt 0 ] && open_blocker=true
    [ "${d_cnt:-0}" -gt 0 ] && open_decision=true
  fi

  # Consult authoritative fm-crew-state.sh when .meta exists and not explicitly disabled.
  local crew_state_bin=""
  if [ -x "$SCRIPT_DIR/fm-crew-state.sh" ]; then
    crew_state_bin="$SCRIPT_DIR/fm-crew-state.sh"
  elif [ -x "$FM_HOME/bin/fm-crew-state.sh" ]; then
    crew_state_bin="$FM_HOME/bin/fm-crew-state.sh"
  fi
  if [ "$meta_exists" = true ] && [ "${FM_GOAL_SKIP_CREW_STATE:-0}" != 1 ] && [ -n "$crew_state_bin" ]; then
    local cs_out
    if cs_out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
      FM_CREW_STATE_NO_FORGE=1 "$crew_state_bin" "$tid" 2>/dev/null); then
      crew_state=$(printf '%s' "$cs_out" | sed -n 's/^state: \([^ ]*\).*/\1/p')
      crew_source=$(printf '%s' "$cs_out" | sed -n 's/.*source: \([^ ]*\).*/\1/p')
      crew_detail=$cs_out
    fi
  fi

  # Consult tasks-axi backlog row when available.
  local backlog_held="no" backlog_blocked="no" tasks_axi_bin=""
  if [ -x "$SCRIPT_DIR/fm-tasks-axi.sh" ]; then
    tasks_axi_bin="$SCRIPT_DIR/fm-tasks-axi.sh"
  elif [ -x "$FM_HOME/bin/fm-tasks-axi.sh" ]; then
    tasks_axi_bin="$FM_HOME/bin/fm-tasks-axi.sh"
  fi
  if [ -f "$DATA/backlog.md" ] && [ -n "$tasks_axi_bin" ]; then
    local show_out
    if show_out=$(FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$DATA" "$tasks_axi_bin" show "$tid" 2>/dev/null); then
      backlog_state=$(printf '%s\n' "$show_out" | awk -F': ' '{k=$1; gsub(/^[[:space:]]+|[[:space:]]+$/,"",k); if(tolower(k)=="state"){print tolower($2); exit}}' | tr -d '\r')
      backlog_held=$(printf '%s\n' "$show_out" | awk -F': ' '{k=$1; gsub(/^[[:space:]]+|[[:space:]]+$/,"",k); if(tolower(k)=="held"){print tolower($2); exit}}' | tr -d '\r')
      backlog_blocked=$(printf '%s\n' "$show_out" | awk -F': ' '{k=$1; gsub(/^[[:space:]]+|[[:space:]]+$/,"",k); if(tolower(k)=="blocked"){print tolower($2); exit}}' | tr -d '\r')
      backlog_hold_kind=$(printf '%s\n' "$show_out" | awk -F': ' '{k=$1; gsub(/^[[:space:]]+|[[:space:]]+$/,"",k); if(tolower(k)=="hold_kind"){print tolower($2); exit}}' | tr -d '\r')
      backlog_hold_reason=$(printf '%s\n' "$show_out" | awk -F': ' '{k=$1; gsub(/^[[:space:]]+|[[:space:]]+$/,"",k); if(tolower(k)=="hold_reason"){sub(/^[^:]*: /,""); print; exit}}' | tr -d '\r')
      backlog_pr=$(printf '%s\n' "$show_out" | awk -F': ' '{k=$1; gsub(/^[[:space:]]+|[[:space:]]+$/,"",k); if(tolower(k)=="pr"){print $2; exit}}' | tr -d '\r')
      backlog_report=$(printf '%s\n' "$show_out" | awk -F': ' '{k=$1; gsub(/^[[:space:]]+|[[:space:]]+$/,"",k); if(tolower(k)=="report"){print $2; exit}}' | tr -d '\r')
      [ "$backlog_hold_kind" = '"-"' ] || [ "$backlog_hold_kind" = "-" ] && backlog_hold_kind=""
      [ "$backlog_hold_reason" = '"-"' ] || [ "$backlog_hold_reason" = "-" ] && backlog_hold_reason=""
      [ "$backlog_pr" = '"-"' ] || [ "$backlog_pr" = "-" ] && backlog_pr=""
      [ "$backlog_report" = '"-"' ] || [ "$backlog_report" = "-" ] && backlog_report=""
    fi
  fi

  # Normalize authoritative live_state.
  if [ "$backlog_state" = "done" ]; then
    live_state="done"
    live_detail="backlog=done"
  elif [ "$meta_exists" = true ] && [ "$crew_state" = "done" ]; then
    live_state="done"
    live_detail="${crew_detail:-crew-state=done}"
  elif [ "$backlog_state" = "held" ] || [ "$backlog_held" = "yes" ] || [ "$backlog_held" = "true" ]; then
    live_state="held"
    live_detail="captain hold: ${backlog_hold_reason:-held}"
  elif [ "$open_decision" = true ]; then
    live_state="held"
    live_detail="open needs-decision: ${status_detail:-$last_status}"
  elif [ "$open_blocker" = true ]; then
    live_state="blocked"
    live_detail="open blocker: ${status_detail:-$last_status}"
  elif [ "$backlog_blocked" = "yes" ] || [ "$backlog_blocked" = "true" ]; then
    live_state="blocked"
    live_detail="backlog=blocked"
  elif [ "$meta_exists" = true ]; then
    case "$crew_state" in
      done)
        live_state="done"
        live_detail="${crew_detail:-crew-state=done}"
        ;;
      failed)
        live_state="failed"
        live_detail="${crew_detail:-crew-state=failed}"
        ;;
      blocked)
        live_state="blocked"
        live_detail="${crew_detail:-crew-state=blocked}"
        ;;
      parked)
        live_state="held"
        live_detail="${crew_detail:-crew-state=parked}"
        ;;
      paused)
        live_state="paused"
        live_detail="${crew_detail:-crew-state=paused}"
        ;;
      working)
        live_state="in_flight"
        live_detail="${crew_detail:-crew-state=working}"
        ;;
      *)
        case "$status_verb" in
          done)
            live_state="done"
            live_detail="${status_detail:-status=done}"
            ;;
          failed)
            live_state="failed"
            live_detail="${status_detail:-status=failed}"
            ;;
          paused)
            live_state="paused"
            live_detail="${status_detail:-status=paused}"
            ;;
          *)
            live_state="in_flight"
            live_detail="${status_detail:-meta present}"
            ;;
        esac
        ;;
    esac
  else
    case "$status_verb" in
      done)
        live_state="done"
        live_detail="${status_detail:-status=done}"
        ;;
      failed)
        live_state="failed"
        live_detail="${status_detail:-status=failed}"
        ;;
      paused)
        live_state="paused"
        live_detail="${status_detail:-status=paused}"
        ;;
      *)
        case "$backlog_state" in
          in_flight|"in flight")
            live_state="in_flight"
            live_detail="backlog=in_flight"
            ;;
          blocked)
            live_state="blocked"
            live_detail="backlog=blocked"
            ;;
          queued)
            live_state="queued"
            live_detail="backlog=queued"
            ;;
          *)
            live_state="unfiled"
            live_detail="not yet filed or dispatched"
            ;;
        esac
        ;;
    esac
  fi

  local pr_url="${backlog_pr:-$meta_pr}"
  jq -nc \
    --arg task_id "$tid" \
    --arg live_state "$live_state" \
    --arg live_detail "$live_detail" \
    --argjson meta_exists "$meta_exists" \
    --argjson status_exists "$status_exists" \
    --argjson status_lines "${status_lines:-0}" \
    --argjson report_exists "$report_exists" \
    --arg backlog_state "$backlog_state" \
    --arg backlog_hold_kind "$backlog_hold_kind" \
    --arg backlog_hold_reason "$backlog_hold_reason" \
    --arg pr_url "$pr_url" \
    --arg report_link "$backlog_report" \
    --arg branch "$meta_branch" \
    --arg crew_state "$crew_state" \
    --arg crew_source "$crew_source" \
    '{
      task_id:$task_id,
      live_state:$live_state,
      live_detail:$live_detail,
      meta_exists:$meta_exists,
      status_exists:$status_exists,
      status_lines:$status_lines,
      report_exists:$report_exists,
      backlog_state:$backlog_state,
      backlog_hold_kind:$backlog_hold_kind,
      backlog_hold_reason:$backlog_hold_reason,
      pr_url:$pr_url,
      report_link:$report_link,
      branch:$branch,
      crew_state:$crew_state,
      crew_source:$crew_source
    }'
}

# Read measurable pipeline spend for linked task IDs from data/pipeline-spend.jsonl if present.
# Prints numeric USD sum or "null" when no reliable spend records exist.
measure_pipeline_spend_for_tasks() {
  local task_ids_json=$1
  local spend_file="$DATA/pipeline-spend.jsonl"
  if [ ! -f "$spend_file" ] || [ ! -s "$spend_file" ]; then
    printf 'null'
    return 0
  fi
  jq -sc --argjson tids "$task_ids_json" '
    [ .[] | select(type == "object" and (.task_id as $t | $tids | index($t) != null) and ((.cost_usd | type) == "number")) | .cost_usd ]
    | if length == 0 then null else add end
  ' "$spend_file" 2>/dev/null || printf 'null'
}

# Reconcile one goal file in place (under caller-held lock if mutating).
# Usage: reconcile_goal_core <goal-file> <claim:0|1> <session-id> <mutate:0|1>
# Prints reconciled JSON report to stdout.
reconcile_goal_core() {
  local gfile=$1 do_claim=$2 session_id=$3 do_mutate=$4
  local goal_json now owner_pid
  goal_json=$(cat "$gfile") || die 1 "cannot read goal file: $gfile"
  now=$(now_epoch)
  owner_pid=$(effective_owner_pid)

  local tids_list tid tasks_live_json="[]" task_obj
  tids_list=$(printf '%s' "$goal_json" | jq -r '.linked_tasks[].task_id') || die 1 "failed to read linked tasks from $gfile"
  while IFS= read -r tid; do
    [ -n "$tid" ] || continue
    task_obj=$(inspect_linked_task_json "$tid") || die 1 "failed to inspect linked task: $tid"
    tasks_live_json=$(jq -nc --argjson arr "$tasks_live_json" --argjson obj "$task_obj" '$arr + [$obj]') || die 1 "failed to accumulate linked tasks"
  done <<<"$tids_list"

  local task_ids_json pipeline_cost
  task_ids_json=$(printf '%s' "$goal_json" | jq -c '[.linked_tasks[].task_id]') || die 1 "failed to read linked task ids from $gfile"
  pipeline_cost=$(measure_pipeline_spend_for_tasks "$task_ids_json")

  local result_json updated_goal
  result_json=$(jq -nc \
    --argjson goal "$goal_json" \
    --argjson live_tasks "$tasks_live_json" \
    --argjson now "$now" \
    --argjson do_claim "$do_claim" \
    --arg owner_pid "$owner_pid" \
    --arg session_id "$session_id" \
    --argjson pipeline_cost "$pipeline_cost" '
    def live_map: ($live_tasks | map({(.task_id): .}) | add // {});
    (live_map) as $lm |
    ($goal.linked_tasks | map(
      . as $lt |
      ($lm[$lt.task_id] // {task_id:$lt.task_id, live_state:"unfiled", live_detail:"unknown", meta_exists:false, status_exists:false, status_lines:0, report_exists:false, pr_url:"", backlog_state:""}) as $live |
      (($lt.depends_on // []) | all(. as $dep | (($lm[$dep].live_state // "unfiled") == "done"))) as $deps_met |
      $live + {
        depends_on: ($lt.depends_on // []),
        role: ($lt.role // ""),
        note: ($lt.note // ""),
        deps_met: $deps_met
      }
    )) as $tasks |
    ($tasks | map(select(.live_state == "in_flight" or .live_state == "paused")) | map(.task_id)) as $running_tasks |
    ($tasks | map(select(.live_state == "done")) | map(.task_id)) as $completed_tasks |
    ($tasks | map(select(.live_state == "held" or .live_state == "blocked" or .live_state == "failed"))) as $blocker_objs |
    ($blocker_objs | map(.task_id)) as $blocked_tasks |
    ($tasks | map(select(.deps_met and (.live_state == "queued" or .live_state == "unfiled"))) | map(.task_id)) as $ready_tasks |
    ($goal.criteria | map(select(.status == "passed" and ((.evidence // "") | length > 0))) | map(.id)) as $passed_criteria |
    ($goal.criteria | map(select(.status == "failed")) | map(.id)) as $failed_criteria |
    ($goal.criteria | map(select(.status == "pending" or (.status == "passed" and ((.evidence // "") | length == 0)))) | map(.id)) as $pending_criteria |
    (($goal.criteria | length) > 0 and (($passed_criteria | length) == ($goal.criteria | length))) as $all_criteria_passed |
    (
      ($goal.counters.elapsed_active_secs // 0) +
      (if ($goal.counters.active_since // null) != null and ($goal.status == "active" or $goal.status == "waiting")
       then (if $now > $goal.counters.active_since then ($now - $goal.counters.active_since) else 0 end)
       else 0 end)
    ) as $elapsed_secs |
    (
      if ($goal.counters.session_cost_usd // null) != null then $goal.counters.session_cost_usd
      elif ($goal.counters.measured_cost_usd // null) != null and ($goal.counters.cost_source // "") != "" and $goal.counters.cost_source != "pipeline-spend" then $goal.counters.measured_cost_usd
      else null end
    ) as $sess_cost |
    (
      if ($goal.counters.session_cost_source // null) != null then $goal.counters.session_cost_source
      elif ($goal.counters.cost_source // "") != "" and $goal.counters.cost_source != "pipeline-spend" then $goal.counters.cost_source
      else "recorded" end
    ) as $sess_src |
    (
      if $pipeline_cost != null then ($pipeline_cost * 1000000 | round / 1000000)
      elif ($goal.counters.pipeline_cost_usd // null) != null then $goal.counters.pipeline_cost_usd
      elif ($goal.counters.measured_cost_usd // null) != null and $goal.counters.cost_source == "pipeline-spend" then $goal.counters.measured_cost_usd
      else null end
    ) as $pipe_cost |
    (
      if $sess_cost != null and $pipe_cost != null then
        {
          session_cost: $sess_cost,
          session_source: $sess_src,
          pipeline_cost: $pipe_cost,
          cost: (($sess_cost + $pipe_cost) * 1000000 | round / 1000000),
          source: ($sess_src + "+pipeline-spend")
        }
      elif $sess_cost != null then
        {
          session_cost: $sess_cost,
          session_source: $sess_src,
          pipeline_cost: null,
          cost: $sess_cost,
          source: $sess_src
        }
      elif $pipe_cost != null then
        {
          session_cost: null,
          session_source: null,
          pipeline_cost: $pipe_cost,
          cost: $pipe_cost,
          source: "pipeline-spend"
        }
      else
        {
          session_cost: null,
          session_source: null,
          pipeline_cost: null,
          cost: null,
          source: null
        }
      end
    ) as $cost_info |
    (
      {
        tasks: ($tasks | sort_by(.task_id) | map({id:.task_id, s:.live_state, n:.status_lines, p:.pr_url, r:.report_exists})),
        criteria: ($goal.criteria | sort_by(.id) | map({id:.id, s:.status, e:.evidence})),
        progress_count: ($goal.verified_progress | length),
        claims: ($goal.ownership.dispatch_claims // {} | keys | sort)
      } | tojson
    ) as $fingerprint |
    (
      if $goal.status == "paused" or $goal.status == "completed" or $goal.status == "cancelled" then
        {
          next_status: $goal.status,
          reason: ($goal.status_reason // $goal.status),
          actionable: false,
          recommended_action: (
            if $goal.status == "paused" then "goal is paused; run /goal resume " + $goal.id + " to continue"
            elif $goal.status == "completed" then "goal completed with verified acceptance evidence"
            else "goal cancelled"
            end
          ),
          freeze_clock: false
        }
      elif ($goal.counters.iterations // 0) > ($goal.limits.max_iterations // 20) then
        {
          next_status: "budget-limited",
          reason: ("iteration limit reached (" + (($goal.counters.iterations // 0) | tostring) + "/" + (($goal.limits.max_iterations // 20) | tostring) + ")"),
          actionable: false,
          recommended_action: ("raise --max-iterations and resume, or cancel; running workers preserved: " + (if ($running_tasks | length) > 0 then ($running_tasks | join(", ")) else "none" end)),
          freeze_clock: true
        }
      elif (($goal.limits.max_duration_secs // 0) > 0) and ($elapsed_secs >= ($goal.limits.max_duration_secs // 0)) then
        {
          next_status: "budget-limited",
          reason: ("duration limit reached (" + ($elapsed_secs | tostring) + "s/" + (($goal.limits.max_duration_secs // 0) | tostring) + "s)"),
          actionable: false,
          recommended_action: ("raise --max-duration and resume, or cancel; running workers preserved: " + (if ($running_tasks | length) > 0 then ($running_tasks | join(", ")) else "none" end)),
          freeze_clock: true
        }
      elif ($goal.limits.max_cost_usd != null) and ($cost_info.cost != null) and ($cost_info.cost >= $goal.limits.max_cost_usd) then
        {
          next_status: "budget-limited",
          reason: ("cost limit reached ($" + ($cost_info.cost | tostring) + "/$" + ($goal.limits.max_cost_usd | tostring) + " via " + ($cost_info.source // "measured") + ")"),
          actionable: false,
          recommended_action: ("raise --max-cost and resume, or cancel; running workers preserved: " + (if ($running_tasks | length) > 0 then ($running_tasks | join(", ")) else "none" end)),
          freeze_clock: true
        }
      elif $goal.status == "budget-limited" then
        {
          next_status: "budget-limited",
          reason: ($goal.status_reason // "budget limit reached"),
          actionable: false,
          recommended_action: ($goal.next_action // "raise limit and resume, or cancel"),
          freeze_clock: false
        }
      elif ($blocker_objs | length) > 0 then
        {
          next_status: "blocked",
          reason: ($blocker_objs | map(.task_id + " (" + .live_state + "): " + .live_detail) | join("; ")),
          actionable: false,
          recommended_action: ("resolve blocker or escalate to captain for: " + ($blocked_tasks | join(", "))),
          freeze_clock: true
        }
      elif $goal.status == "blocked" and (($goal.status_reason // "") | length > 0) then
        {
          next_status: "blocked",
          reason: $goal.status_reason,
          actionable: false,
          recommended_action: ($goal.next_action // "resolve blocker and run /goal resume " + $goal.id),
          freeze_clock: false
        }
      elif ($ready_tasks | length) > 0 then
        {
          next_status: "active",
          reason: ("ready task(s) available: " + ($ready_tasks | join(", "))),
          actionable: true,
          recommended_action: ("claim and dispatch ready task(s): " + ($ready_tasks | join(", "))),
          freeze_clock: false
        }
      elif ($running_tasks | length) > 0 then
        {
          next_status: "waiting",
          reason: ("waiting on running worker(s): " + ($running_tasks | join(", "))),
          actionable: false,
          recommended_action: ("wait for existing watcher notification on: " + ($running_tasks | join(", "))),
          freeze_clock: false
        }
      elif ($failed_criteria | length) > 0 then
        {
          next_status: "active",
          reason: ("acceptance criteria failed: " + ($failed_criteria | join(", "))),
          actionable: true,
          recommended_action: ("dispatch follow-up work to fix failed acceptance criteria: " + ($failed_criteria | join(", "))),
          freeze_clock: false
        }
      elif $all_criteria_passed then
        {
          next_status: "active",
          reason: "all acceptance criteria passed with concrete evidence",
          actionable: true,
          recommended_action: ("complete goal with bin/fm-goal.sh complete " + $goal.id + " and report verified evidence"),
          freeze_clock: false
        }
      elif ($pending_criteria | length) > 0 then
        {
          next_status: "active",
          reason: ("acceptance criteria pending verification: " + ($pending_criteria | join(", "))),
          actionable: true,
          recommended_action: (
            if ($tasks | length) == 0 then
              "plan and dispatch first task, then verify acceptance criteria: " + ($pending_criteria | join(", "))
            else
              "verify acceptance criteria (" + ($pending_criteria | join(", ")) + ") with bin/fm-goal.sh verify/record-criterion or dispatch follow-up work"
            end
          ),
          freeze_clock: false
        }
      else
        {
          next_status: "active",
          reason: "goal ready for coordination",
          actionable: true,
          recommended_action: "plan next authorized action toward goal outcome",
          freeze_clock: false
        }
      end
    ) as $verdict |
    (
      $goal
      | .status = $verdict.next_status
      | .status_reason = $verdict.reason
      | .next_action = $verdict.recommended_action
      | .counters.session_cost_usd = $cost_info.session_cost
      | .counters.session_cost_source = $cost_info.session_source
      | .counters.pipeline_cost_usd = $cost_info.pipeline_cost
      | .counters.measured_cost_usd = $cost_info.cost
      | .counters.cost_source = $cost_info.source
      | if $verdict.freeze_clock then
          .counters.elapsed_active_secs = $elapsed_secs
          | .counters.active_since = null
        elif ($verdict.next_status == "active" or $verdict.next_status == "waiting") and (.counters.active_since == null) then
          .counters.active_since = $now
        else . end
      | if $do_claim == 1 then
          .ownership.session_pid = $owner_pid
          | .ownership.claimed_at = $now
          | (if ($session_id | length) > 0 then .ownership.session_id = $session_id else . end)
        else . end
      | .updated_at = $now
    ) as $next_goal |
    {
      goal: $next_goal,
      reconciled: {
        id: $next_goal.id,
        title: $next_goal.title,
        status: $next_goal.status,
        status_reason: $next_goal.status_reason,
        actionable: $verdict.actionable,
        recommended_action: $verdict.recommended_action,
        progress_fingerprint: $fingerprint,
        elapsed_active_secs: $elapsed_secs,
        tasks: $tasks,
        running_tasks: $running_tasks,
        completed_tasks: $completed_tasks,
        ready_tasks: $ready_tasks,
        blocked_tasks: $blocked_tasks,
        criteria_summary: {
          total: ($next_goal.criteria | length),
          passed: $passed_criteria,
          failed: $failed_criteria,
          pending: $pending_criteria,
          all_passed: $all_criteria_passed
        },
        limits: $next_goal.limits,
        counters: ($next_goal.counters + {elapsed_active_secs: $elapsed_secs})
      }
    }
  ') || die 1 "failed to reconcile goal JSON"

  if [ "$do_mutate" -eq 1 ]; then
    updated_goal=$(printf '%s' "$result_json" | jq -c '.goal') || die 1 "failed to extract reconciled goal JSON"
    write_goal_atomic "$gfile" "$updated_goal"
  fi
  printf '%s\n' "$result_json"
}

format_goal_status_text() {
  local rec_json=$1
  printf '%s' "$rec_json" | jq -r '
    .goal as $g | .reconciled as $r |
    "Goal: \($g.id) - \($g.title)",
    "Status: \($g.status) (\($g.status_reason))",
    "Outcome: \($g.outcome)",
    (if ($g.scope | length) > 0 then "Scope: \($g.scope)" else empty end),
    (if ($g.constraints | length) > 0 then "Constraints: " + ($g.constraints | join("; ")) else empty end),
    (if ($g.captain_input_conditions | length) > 0 then "Captain input required when: " + ($g.captain_input_conditions | join("; ")) else empty end),
    "Criteria (\($r.criteria_summary.passed | length)/\($r.criteria_summary.total) passed):",
    ($g.criteria[] | "  - [\(.status)] \(.id): \(.description)" + (if (.evidence | length) > 0 then " - evidence: \(.evidence)" else "" end)),
    "Linked tasks (\($r.tasks | length)):",
    (if ($r.tasks | length) == 0 then "  (none)" else ($r.tasks[] | "  - \(.task_id): \(.live_state)" + (if (.depends_on | length) > 0 then " [depends_on: " + (.depends_on | join(",")) + "]" else "" end) + (if (.pr_url | length) > 0 then " \(.pr_url)" else "" end)) end),
    "Verified progress (\($g.verified_progress | length)):",
    (if ($g.verified_progress | length) == 0 then "  (none yet)" else ($g.verified_progress[-5:][] | "  - \(.summary)" + (if ((.evidence // "") | length) > 0 then " (\(.evidence))" else "" end)) end),
    "Counters: iterations=\($r.counters.iterations)/\($r.limits.max_iterations) active_secs=\($r.elapsed_active_secs)/\($r.limits.max_duration_secs) stagnation=\($r.counters.stagnation_count)/\($r.limits.stagnation_limit) cost=" + (if $r.counters.measured_cost_usd == null then "unmeasured" else "$\($r.counters.measured_cost_usd) (\($r.counters.cost_source // "measured"))" end) + (if $r.limits.max_cost_usd != null then "/$\($r.limits.max_cost_usd)" else "" end),
    "Next action: \($r.recommended_action)"
  '
}

cmd_create() {
  local id=${1:-}
  [ -n "$id" ] || die 2 "create requires <id>"
  valid_id "$id" || die 2 "invalid goal id: $id"
  shift

  local title="" outcome="" scope="" session_id=""
  local max_iterations=20 max_duration=14400 stagnation_limit=3 max_cost="null"
  local json_out=0
  local criteria_json="[]" constraints_json="[]" captain_inputs_json="[]" tasks_json="[]"
  local crit_obj task_obj

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --title)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 "--title requires a non-empty value"
        shift; title=$1
        ;;
      --outcome)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 "--outcome requires a non-empty value"
        shift; outcome=$1
        ;;
      --scope)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 "--scope requires a non-empty value"
        shift; scope=$1
        ;;
      --criterion)
        [ "$#" -ge 2 ] || die 2 "--criterion requires a value"
        shift
        crit_obj=$(parse_criterion_json "$1") || exit $?
        criteria_json=$(jq -nc --argjson arr "$criteria_json" --argjson obj "$crit_obj" '$arr + [$obj]') || die 1 "failed to build criteria JSON"
        ;;
      --constraint)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 "--constraint requires a non-empty value"
        shift
        constraints_json=$(jq -nc --argjson arr "$constraints_json" --arg v "$1" '$arr + [$v]') || die 1 "failed to build constraints JSON"
        ;;
      --captain-input)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 "--captain-input requires a non-empty value"
        shift
        captain_inputs_json=$(jq -nc --argjson arr "$captain_inputs_json" --arg v "$1" '$arr + [$v]') || die 1 "failed to build captain-input JSON"
        ;;
      --task)
        [ "$#" -ge 2 ] || die 2 "--task requires a value"
        shift
        task_obj=$(parse_task_json "$1") || exit $?
        tasks_json=$(jq -nc --argjson arr "$tasks_json" --argjson obj "$task_obj" '$arr + [$obj]') || die 1 "failed to build linked tasks JSON"
        ;;
      --max-iterations)
        [ "$#" -ge 2 ] || die 2 "--max-iterations requires a value"
        shift
        valid_pos_int "$1" || die 2 "--max-iterations must be a positive integer"
        max_iterations=$1
        ;;
      --max-duration)
        [ "$#" -ge 2 ] || die 2 "--max-duration requires a value"
        shift
        valid_nonneg_int "$1" || die 2 "--max-duration must be a non-negative integer (seconds)"
        max_duration=$1
        ;;
      --stagnation-limit)
        [ "$#" -ge 2 ] || die 2 "--stagnation-limit requires a value"
        shift
        valid_pos_int "$1" || die 2 "--stagnation-limit must be a positive integer"
        stagnation_limit=$1
        ;;
      --max-cost)
        [ "$#" -ge 2 ] || die 2 "--max-cost requires a value"
        shift
        if [ "$1" = none ]; then
          max_cost="null"
        else
          valid_nonneg_num "$1" || die 2 "--max-cost must be a non-negative number or 'none'"
          max_cost=$1
        fi
        ;;
      --session-id)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 "--session-id requires a non-empty value"
        shift; session_id=$1
        ;;
      --json) json_out=1 ;;
      *) die 2 "unknown option for create: $1" ;;
    esac
    shift
  done

  [ -n "$title" ] || title="$id"
  [ -n "$outcome" ] || die 2 "create requires --outcome"
  local crit_count
  crit_count=$(printf '%s' "$criteria_json" | jq 'length') || die 1 "failed to count criteria"
  [ "$crit_count" -gt 0 ] || die 2 "create requires at least one --criterion"

  local dup_cids
  dup_cids=$(printf '%s' "$criteria_json" | jq -r '[.[].id] | group_by(.) | map(select(length > 1) | .[0]) | join(",")') || die 1 "failed to check duplicate criteria"
  [ -z "$dup_cids" ] || die 2 "duplicate criterion id(s): $dup_cids"

  acquire_goals_lock
  assert_session_mutation_authority ""
  local gfile
  gfile=$(goal_path "$id")
  [ ! -e "$gfile" ] || die 2 "goal already exists: $id"

  local now owner_pid goal_json
  now=$(now_epoch)
  owner_pid=$(effective_owner_pid)

  goal_json=$(jq -nc \
    --arg id "$id" \
    --arg title "$title" \
    --arg outcome "$outcome" \
    --arg scope "$scope" \
    --argjson criteria "$criteria_json" \
    --argjson constraints "$constraints_json" \
    --argjson captain_inputs "$captain_inputs_json" \
    --argjson linked_tasks "$tasks_json" \
    --argjson max_iterations "$max_iterations" \
    --argjson max_duration "$max_duration" \
    --argjson stagnation_limit "$stagnation_limit" \
    --argjson max_cost "$max_cost" \
    --argjson now "$now" \
    --arg owner_pid "$owner_pid" \
    --arg session_id "$session_id" '
    {
      version: 1,
      id: $id,
      title: $title,
      outcome: $outcome,
      criteria: $criteria,
      scope: $scope,
      constraints: $constraints,
      captain_input_conditions: $captain_inputs,
      status: "active",
      status_reason: "created",
      next_action: "plan and dispatch work toward acceptance criteria",
      linked_tasks: $linked_tasks,
      verified_progress: [],
      evidence: [],
      limits: {
        max_iterations: $max_iterations,
        max_duration_secs: $max_duration,
        stagnation_limit: $stagnation_limit,
        max_cost_usd: $max_cost
      },
      counters: {
        iterations: 0,
        started_at: $now,
        elapsed_active_secs: 0,
        active_since: $now,
        stagnation_count: 0,
        last_progress_fingerprint: "",
        last_step_at: null,
        session_cost_usd: null,
        session_cost_source: null,
        pipeline_cost_usd: null,
        measured_cost_usd: null,
        cost_source: null
      },
      ownership: {
        session_pid: $owner_pid,
        session_id: (if ($session_id | length) > 0 then $session_id else null end),
        claimed_at: $now,
        dispatch_claims: {}
      },
      created_at: $now,
      updated_at: $now,
      completed_at: null,
      paused_at: null,
      cancelled_at: null
    }
  ') || die 1 "failed to build goal JSON"
  write_goal_atomic "$gfile" "$goal_json"

  local rec
  rec=$(reconcile_goal_core "$gfile" 1 "$session_id" 1) || exit $?
  if [ "$json_out" -eq 1 ]; then
    printf '%s\n' "$rec"
  else
    format_goal_status_text "$rec"
  fi
}

cmd_edit() {
  local id=${1:-}
  [ -n "$id" ] || die 2 "edit requires <id>"
  valid_id "$id" || die 2 "invalid goal id: $id"
  shift

  local gfile
  gfile=$(goal_path "$id")
  acquire_goals_lock
  [ -f "$gfile" ] || die 2 "goal not found: $id"
  assert_session_mutation_authority "$gfile"
  assert_goal_not_terminal "$gfile" "$id" "edit"

  local goal_json
  goal_json=$(cat "$gfile") || die 1 "cannot read goal file: $gfile"
  local json_out=0 crit_obj

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --title)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 "--title requires a non-empty value"
        shift
        goal_json=$(printf '%s' "$goal_json" | jq -c --arg v "$1" '.title = $v') || die 1 "failed to update goal JSON"
        ;;
      --outcome)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 "--outcome requires a non-empty value"
        shift
        goal_json=$(printf '%s' "$goal_json" | jq -c --arg v "$1" '.outcome = $v') || die 1 "failed to update goal JSON"
        ;;
      --scope)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 "--scope requires a non-empty value"
        shift
        goal_json=$(printf '%s' "$goal_json" | jq -c --arg v "$1" '.scope = $v') || die 1 "failed to update goal JSON"
        ;;
      --next-action)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 "--next-action requires a non-empty value"
        shift
        goal_json=$(printf '%s' "$goal_json" | jq -c --arg v "$1" '.next_action = $v') || die 1 "failed to update goal JSON"
        ;;
      --clear-constraints)
        goal_json=$(printf '%s' "$goal_json" | jq -c '.constraints = []') || die 1 "failed to update goal JSON"
        ;;
      --add-constraint)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 "--add-constraint requires a non-empty value"
        shift
        goal_json=$(printf '%s' "$goal_json" | jq -c --arg v "$1" '.constraints += [$v]') || die 1 "failed to update goal JSON"
        ;;
      --clear-captain-inputs)
        goal_json=$(printf '%s' "$goal_json" | jq -c '.captain_input_conditions = []') || die 1 "failed to update goal JSON"
        ;;
      --add-captain-input)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 "--add-captain-input requires a non-empty value"
        shift
        goal_json=$(printf '%s' "$goal_json" | jq -c --arg v "$1" '.captain_input_conditions += [$v]') || die 1 "failed to update goal JSON"
        ;;
      --add-criterion)
        [ "$#" -ge 2 ] || die 2 "--add-criterion requires a value"
        shift
        crit_obj=$(parse_criterion_json "$1") || exit $?
        local new_cid
        new_cid=$(printf '%s' "$crit_obj" | jq -r '.id') || die 1 "failed to read criterion id"
        if printf '%s' "$goal_json" | jq -e --arg cid "$new_cid" '.criteria | any(.id == $cid)' >/dev/null; then
          die 2 "criterion already exists: $new_cid (use --update-criterion to edit it)"
        fi
        goal_json=$(printf '%s' "$goal_json" | jq -c --argjson c "$crit_obj" '.criteria += [$c]') || die 1 "failed to update goal JSON"
        ;;
      --update-criterion)
        [ "$#" -ge 2 ] || die 2 "--update-criterion requires a value"
        shift
        crit_obj=$(parse_criterion_json "$1") || exit $?
        local upd_cid
        upd_cid=$(printf '%s' "$crit_obj" | jq -r '.id') || die 1 "failed to read criterion id"
        if ! printf '%s' "$goal_json" | jq -e --arg cid "$upd_cid" '.criteria | any(.id == $cid)' >/dev/null; then
          die 2 "criterion not found: $upd_cid"
        fi
        goal_json=$(printf '%s' "$goal_json" | jq -c --argjson c "$crit_obj" '
          .criteria |= map(
            if .id == $c.id then
              if .description != $c.description or .check != $c.check then
                .description = $c.description
                | .check = $c.check
                | .status = "pending"
                | .evidence = ""
                | .ref = ""
                | .checked_at = null
              else . end
            else . end
          )
        ') || die 1 "failed to update goal JSON"
        ;;
      --max-iterations)
        [ "$#" -ge 2 ] || die 2 "--max-iterations requires a value"
        shift
        valid_pos_int "$1" || die 2 "--max-iterations must be a positive integer"
        goal_json=$(printf '%s' "$goal_json" | jq -c --argjson v "$1" '.limits.max_iterations = $v') || die 1 "failed to update goal JSON"
        ;;
      --max-duration)
        [ "$#" -ge 2 ] || die 2 "--max-duration requires a value"
        shift
        valid_nonneg_int "$1" || die 2 "--max-duration must be a non-negative integer"
        goal_json=$(printf '%s' "$goal_json" | jq -c --argjson v "$1" '.limits.max_duration_secs = $v') || die 1 "failed to update goal JSON"
        ;;
      --stagnation-limit)
        [ "$#" -ge 2 ] || die 2 "--stagnation-limit requires a value"
        shift
        valid_pos_int "$1" || die 2 "--stagnation-limit must be a positive integer"
        goal_json=$(printf '%s' "$goal_json" | jq -c --argjson v "$1" '.limits.stagnation_limit = $v') || die 1 "failed to update goal JSON"
        ;;
      --max-cost)
        [ "$#" -ge 2 ] || die 2 "--max-cost requires a value"
        shift
        if [ "$1" = none ]; then
          goal_json=$(printf '%s' "$goal_json" | jq -c '.limits.max_cost_usd = null') || die 1 "failed to update goal JSON"
        else
          valid_nonneg_num "$1" || die 2 "--max-cost must be a non-negative number or 'none'"
          goal_json=$(printf '%s' "$goal_json" | jq -c --argjson v "$1" '.limits.max_cost_usd = $v') || die 1 "failed to update goal JSON"
        fi
        ;;
      --json) json_out=1 ;;
      *) die 2 "unknown option for edit: $1" ;;
    esac
    shift
  done

  local now
  now=$(now_epoch)
  goal_json=$(printf '%s' "$goal_json" | jq -c --argjson now "$now" '.updated_at = $now') || die 1 "failed to update goal JSON"
  write_goal_atomic "$gfile" "$goal_json"

  local rec
  rec=$(reconcile_goal_core "$gfile" 0 "" 1) || exit $?
  if [ "$json_out" -eq 1 ]; then
    printf '%s\n' "$rec"
  else
    format_goal_status_text "$rec"
  fi
}

cmd_link_task() {
  local id=${1:-} tid=${2:-}
  [ -n "$id" ] && [ -n "$tid" ] || die 2 "link-task requires <goal-id> <task-id>"
  valid_id "$id" || die 2 "invalid goal id: $id"
  valid_id "$tid" || die 2 "invalid task id: $tid"
  shift 2

  local deps_csv="" role="" note="" json_out=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --depends-on)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 "--depends-on requires a non-empty value"
        shift; deps_csv=$1
        ;;
      --role)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 "--role requires a non-empty value"
        shift; role=$1
        ;;
      --note)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 "--note requires a non-empty value"
        shift; note=$1
        ;;
      --json) json_out=1 ;;
      *) die 2 "unknown option for link-task: $1" ;;
    esac
    shift
  done

  local gfile deps_json now goal_json
  gfile=$(goal_path "$id")
  acquire_goals_lock
  [ -f "$gfile" ] || die 2 "goal not found: $id"
  assert_session_mutation_authority "$gfile"
  assert_goal_not_terminal "$gfile" "$id" "link task to"
  deps_json=$(csv_to_json_array "$deps_csv") || die 1 "failed to parse --depends-on"
  now=$(now_epoch)

  goal_json=$(jq -c \
    --arg tid "$tid" \
    --argjson deps "$deps_json" \
    --arg role "$role" \
    --arg note "$note" \
    --argjson now "$now" '
    if (.linked_tasks | any(.task_id == $tid)) then
      .linked_tasks |= map(
        if .task_id == $tid then
          (if ($deps | length) > 0 then .depends_on = $deps else . end)
          | (if ($role | length) > 0 then .role = $role else . end)
          | (if ($note | length) > 0 then .note = $note else . end)
        else . end
      )
    else
      .linked_tasks += [{task_id:$tid, depends_on:$deps, role:$role, note:$note}]
    end
    | .updated_at = $now
  ' "$gfile") || die 1 "failed to update goal JSON"
  write_goal_atomic "$gfile" "$goal_json"
  local rec
  rec=$(reconcile_goal_core "$gfile" 0 "" 1) || exit $?
  if [ "$json_out" -eq 1 ]; then
    printf '%s\n' "$rec"
  else
    format_goal_status_text "$rec"
  fi
}

cmd_claim_dispatch() {
  local id=${1:-} step_key=${2:-}
  [ -n "$id" ] && [ -n "$step_key" ] || die 2 "claim-dispatch requires <goal-id> <step-key> --task <task-id>"
  valid_id "$id" || die 2 "invalid goal id: $id"
  valid_id "$step_key" || die 2 "invalid step key: $step_key"
  shift 2

  local tid="" session_id="" json_out=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --task)
        [ "$#" -ge 2 ] || die 2 "--task requires a value"
        shift; tid=$1
        ;;
      --session-id)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 "--session-id requires a non-empty value"
        shift; session_id=$1
        ;;
      --json) json_out=1 ;;
      *) die 2 "unknown option for claim-dispatch: $1" ;;
    esac
    shift
  done
  [ -n "$tid" ] && valid_id "$tid" || die 2 "claim-dispatch requires valid --task <task-id>"

  local gfile
  gfile=$(goal_path "$id")
  acquire_goals_lock
  [ -f "$gfile" ] || die 2 "goal not found: $id"
  assert_session_mutation_authority "$gfile"

  local status
  status=$(jq -r '.status' "$gfile") || die 1 "failed to read goal status"
  case "$status" in
    paused|cancelled|completed|budget-limited|blocked)
      die 2 "refusing dispatch claim while goal $id is $status"
      ;;
  esac

  local existing_task
  existing_task=$(jq -r --arg k "$step_key" '.ownership.dispatch_claims[$k].task_id // ""' "$gfile") || die 1 "failed to read dispatch claims"
  if [ -n "$existing_task" ]; then
    if [ "$json_out" -eq 1 ]; then
      jq -nc --arg goal_id "$id" --arg step_key "$step_key" --arg task_id "$existing_task" \
        '{ok:false, reason:"already_claimed", goal_id:$goal_id, step_key:$step_key, existing_task_id:$task_id}'
    else
      printf 'fm-goal: duplicate dispatch refused: step %s already claimed for task %s\n' "$step_key" "$existing_task" >&2
    fi
    exit 3
  fi

  local task_info live_state
  task_info=$(inspect_linked_task_json "$tid") || die 1 "failed to inspect linked task: $tid"
  live_state=$(printf '%s' "$task_info" | jq -r '.live_state') || die 1 "failed to read task live state"
  case "$live_state" in
    in_flight|paused|done|held)
      if [ "$json_out" -eq 1 ]; then
        jq -nc --arg goal_id "$id" --arg step_key "$step_key" --arg task_id "$tid" --arg live_state "$live_state" \
          '{ok:false, reason:"task_already_active_or_done", goal_id:$goal_id, step_key:$step_key, task_id:$task_id, live_state:$live_state}'
      else
        printf 'fm-goal: duplicate dispatch refused: task %s is already %s\n' "$tid" "$live_state" >&2
      fi
      exit 3
      ;;
  esac

  local existing_step
  existing_step=$(jq -r --arg tid "$tid" '
    (.ownership.dispatch_claims // {} | to_entries | map(select(.value.task_id == $tid)) | .[0].key) // ""
  ' "$gfile") || die 1 "failed to read dispatch claims"
  if [ -n "$existing_step" ]; then
    if [ "$json_out" -eq 1 ]; then
      jq -nc --arg goal_id "$id" --arg step_key "$step_key" --arg task_id "$tid" --arg existing_step_key "$existing_step" \
        '{ok:false, reason:"task_already_claimed", goal_id:$goal_id, step_key:$step_key, task_id:$task_id, existing_step_key:$existing_step_key}'
    else
      printf 'fm-goal: duplicate dispatch refused: task %s already claimed by step %s\n' "$tid" "$existing_step" >&2
    fi
    exit 3
  fi

  local now owner_pid goal_json
  now=$(now_epoch)
  owner_pid=$(effective_owner_pid)
  goal_json=$(jq -c \
    --arg k "$step_key" \
    --arg tid "$tid" \
    --arg owner_pid "$owner_pid" \
    --arg session_id "$session_id" \
    --argjson now "$now" '
    .ownership.dispatch_claims[$k] = {
      task_id: $tid,
      claimed_at: $now,
      owner_pid: $owner_pid,
      session_id: (if ($session_id | length) > 0 then $session_id else null end)
    }
    | (if (.linked_tasks | any(.task_id == $tid)) then . else .linked_tasks += [{task_id:$tid, depends_on:[], role:"", note:""}] end)
    | .ownership.session_pid = $owner_pid
    | .ownership.claimed_at = $now
    | .counters.stagnation_count = 0
    | .updated_at = $now
  ' "$gfile") || die 1 "failed to update goal JSON"
  write_goal_atomic "$gfile" "$goal_json"
  if [ "$json_out" -eq 1 ]; then
    jq -nc --arg goal_id "$id" --arg step_key "$step_key" --arg task_id "$tid" --argjson now "$now" \
      '{ok:true, goal_id:$goal_id, step_key:$step_key, task_id:$task_id, claimed_at:$now}'
  else
    printf 'claimed dispatch %s -> %s for goal %s\n' "$step_key" "$tid" "$id"
  fi
}

cmd_record_progress() {
  local id=${1:-}
  [ -n "$id" ] || die 2 "record-progress requires <id>"
  valid_id "$id" || die 2 "invalid goal id: $id"
  shift

  local summary="" evidence="" json_out=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --summary)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 "--summary requires a non-empty value"
        shift; summary=$1
        ;;
      --evidence)
        [ "$#" -ge 2 ] || die 2 "--evidence requires a value"
        shift; evidence=$1
        ;;
      --json) json_out=1 ;;
      *) die 2 "unknown option for record-progress: $1" ;;
    esac
    shift
  done
  [ -n "$summary" ] || die 2 "record-progress requires --summary"

  local gfile now goal_json
  gfile=$(goal_path "$id")
  acquire_goals_lock
  [ -f "$gfile" ] || die 2 "goal not found: $id"
  assert_session_mutation_authority "$gfile"
  assert_goal_not_terminal "$gfile" "$id" "record progress on"
  now=$(now_epoch)

  goal_json=$(jq -c \
    --arg summary "$summary" \
    --arg evidence "$evidence" \
    --argjson now "$now" '
    .verified_progress += [{at:$now, summary:$summary, evidence:$evidence}]
    | (if ($evidence | length) > 0 then .evidence += [{at:$now, criterion_id:null, summary:$summary, ref:$evidence}] else . end)
    | .counters.stagnation_count = 0
    | .updated_at = $now
  ' "$gfile") || die 1 "failed to update goal JSON"
  write_goal_atomic "$gfile" "$goal_json"
  if [ "$json_out" -eq 1 ]; then
    printf '%s\n' "$goal_json"
  else
    printf 'recorded verified progress for %s: %s\n' "$id" "$summary"
  fi
}

cmd_record_criterion() {
  local id=${1:-} cid=${2:-}
  [ -n "$id" ] && [ -n "$cid" ] || die 2 "record-criterion requires <goal-id> <criterion-id>"
  valid_id "$id" || die 2 "invalid goal id: $id"
  valid_id "$cid" || die 2 "invalid criterion id: $cid"
  shift 2

  local status="" evidence="" ref="" json_out=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --status)
        [ "$#" -ge 2 ] || die 2 "--status requires a value"
        shift; status=$1
        ;;
      --evidence)
        [ "$#" -ge 2 ] || die 2 "--evidence requires a value"
        shift; evidence=$1
        ;;
      --ref)
        [ "$#" -ge 2 ] || die 2 "--ref requires a value"
        shift; ref=$1
        ;;
      --json) json_out=1 ;;
      *) die 2 "unknown option for record-criterion: $1" ;;
    esac
    shift
  done
  case "$status" in
    pass|passed) status="passed" ;;
    fail|failed) status="failed" ;;
    pending) status="pending" ;;
    *) die 2 "--status must be pass, fail, or pending" ;;
  esac
  if [ "$status" = "passed" ] && [ -z "$evidence" ]; then
    die 2 "recording a passed criterion requires non-empty --evidence"
  fi

  local gfile now goal_json
  gfile=$(goal_path "$id")
  acquire_goals_lock
  [ -f "$gfile" ] || die 2 "goal not found: $id"
  assert_session_mutation_authority "$gfile"
  assert_goal_not_terminal "$gfile" "$id" "record criterion on"
  if ! jq -e --arg cid "$cid" '.criteria | any(.id == $cid)' "$gfile" >/dev/null; then
    die 2 "criterion not found in goal $id: $cid"
  fi
  now=$(now_epoch)

  goal_json=$(jq -c \
    --arg cid "$cid" \
    --arg status "$status" \
    --arg evidence "$evidence" \
    --arg ref "$ref" \
    --argjson now "$now" '
    .criteria |= map(
      if .id == $cid then
        .status = $status
        | .evidence = $evidence
        | .ref = $ref
        | .checked_at = $now
      else . end
    )
    | .evidence += [{at:$now, criterion_id:$cid, summary:($status + ": " + $evidence), ref:$ref}]
    | .updated_at = $now
  ' "$gfile") || die 1 "failed to update goal JSON"
  write_goal_atomic "$gfile" "$goal_json"
  local rec
  rec=$(reconcile_goal_core "$gfile" 0 "" 1) || exit $?
  if [ "$json_out" -eq 1 ]; then
    printf '%s\n' "$rec"
  else
    format_goal_status_text "$rec"
  fi
}

cmd_verify() {
  local id=${1:-}
  [ -n "$id" ] || die 2 "verify requires <id>"
  valid_id "$id" || die 2 "invalid goal id: $id"
  shift

  local only_cid="" timeout_secs=30 json_out=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --criterion)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 "--criterion requires a non-empty value"
        shift
        valid_id "$1" || die 2 "invalid criterion id: $1"
        only_cid=$1
        ;;
      --timeout)
        [ "$#" -ge 2 ] || die 2 "--timeout requires a value"
        shift
        valid_pos_int "$1" || die 2 "--timeout must be a positive integer"
        timeout_secs=$1
        ;;
      --json) json_out=1 ;;
      *) die 2 "unknown option for verify: $1" ;;
    esac
    shift
  done

  local gfile goal_json checks_plan
  gfile=$(goal_path "$id")
  acquire_goals_lock
  [ -f "$gfile" ] || die 2 "goal not found: $id"
  assert_session_mutation_authority "$gfile"
  assert_goal_not_terminal "$gfile" "$id" "verify"
  goal_json=$(cat "$gfile") || die 1 "cannot read goal file: $gfile"
  if [ -n "$only_cid" ]; then
    if ! printf '%s' "$goal_json" | jq -e --arg cid "$only_cid" '.criteria | any(.id == $cid)' >/dev/null; then
      die 2 "criterion not found in goal $id: $only_cid"
    fi
  fi
  checks_plan=$(printf '%s' "$goal_json" | jq -c --arg only "$only_cid" '
    [ .criteria[] | select(($only == "" or .id == $only) and ((.check // "") | length > 0)) | {id, check} ]
  ') || die 1 "failed to snapshot verification checks"
  release_goals_lock

  local plan_len idx=0 cid check_cmd out rc c_status evidence checked_at
  local results_json="[]"
  plan_len=$(printf '%s' "$checks_plan" | jq 'length') || die 1 "failed to read verification plan"

  while [ "$idx" -lt "$plan_len" ]; do
    cid=$(printf '%s' "$checks_plan" | jq -r --argjson i "$idx" '.[$i].id') || die 1 "failed to read check id"
    check_cmd=$(printf '%s' "$checks_plan" | jq -r --argjson i "$idx" '.[$i].check') || die 1 "failed to read check command"
    rc=0
    if command -v timeout >/dev/null 2>&1; then
      out=$(timeout "$timeout_secs" bash -c "$check_cmd" 2>&1) || rc=$?
    else
      out=$(bash -c "$check_cmd" 2>&1) || rc=$?
    fi
    checked_at=$(now_epoch)
    # Keep evidence concise and single-line safe.
    out=$(printf '%s' "$out" | tr '\r\n' ' ' | cut -c1-400)
    if [ "$rc" -eq 0 ]; then
      c_status="passed"
      evidence="check exited 0${out:+: $out}"
    else
      c_status="failed"
      evidence="check exited $rc${out:+: $out}"
    fi
    results_json=$(jq -nc \
      --argjson arr "$results_json" \
      --arg id "$cid" \
      --arg check "$check_cmd" \
      --arg status "$c_status" \
      --arg evidence "$evidence" \
      --argjson checked_at "$checked_at" \
      '$arr + [{id:$id, check:$check, status:$status, evidence:$evidence, checked_at:$checked_at}]') || die 1 "failed to record check result"
    idx=$((idx + 1))
  done

  local now
  acquire_goals_lock
  [ -f "$gfile" ] || die 2 "goal not found: $id"
  assert_session_mutation_authority "$gfile"
  assert_goal_not_terminal "$gfile" "$id" "verify"
  now=$(now_epoch)
  goal_json=$(jq -c --argjson results "$results_json" --argjson now "$now" '
    reduce $results[] as $r (
      .;
      if (.criteria | any(.id == $r.id and .check == $r.check)) then
        .criteria |= map(
          if .id == $r.id then
            .status = $r.status
            | .evidence = $r.evidence
            | .checked_at = $r.checked_at
          else . end
        )
        | .evidence += [{at:$r.checked_at, criterion_id:$r.id, summary:($r.status + ": " + $r.evidence), ref:"verify"}]
        | .updated_at = $now
      else . end
    )
  ' "$gfile") || die 1 "failed to update goal JSON"

  write_goal_atomic "$gfile" "$goal_json"
  local rec
  rec=$(reconcile_goal_core "$gfile" 0 "" 1) || exit $?
  if [ "$json_out" -eq 1 ]; then
    jq -nc --argjson rec "$rec" --argjson checks "$results_json" '$rec + {checks_run: ($checks | map({id, status, evidence}))}'
  else
    format_goal_status_text "$rec"
  fi
}

cmd_record_cost() {
  local id=${1:-}
  [ -n "$id" ] || die 2 "record-cost requires <id>"
  valid_id "$id" || die 2 "invalid goal id: $id"
  shift

  local cost_usd="" source="" set_mode=0 json_out=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --cost-usd)
        [ "$#" -ge 2 ] || die 2 "--cost-usd requires a value"
        shift; cost_usd=$1
        ;;
      --source)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 "--source requires a non-empty value"
        shift; source=$1
        ;;
      --set) set_mode=1 ;;
      --json) json_out=1 ;;
      *) die 2 "unknown option for record-cost: $1" ;;
    esac
    shift
  done
  valid_nonneg_num "$cost_usd" || die 2 "--cost-usd must be a non-negative number"
  [ -n "$source" ] || die 2 "--source is required"

  local gfile now goal_json
  gfile=$(goal_path "$id")
  acquire_goals_lock
  [ -f "$gfile" ] || die 2 "goal not found: $id"
  assert_session_mutation_authority "$gfile"
  now=$(now_epoch)

  goal_json=$(jq -c \
    --argjson delta "$cost_usd" \
    --arg source "$source" \
    --argjson set_mode "$set_mode" \
    --argjson now "$now" '
    (
      if (.counters.session_cost_usd // null) != null then .counters.session_cost_usd
      elif (.counters.measured_cost_usd // null) != null and (.counters.cost_source // "") != "" and .counters.cost_source != "pipeline-spend" then .counters.measured_cost_usd
      else null end
    ) as $prev_sess |
    (
      if (.counters.session_cost_source // null) != null then .counters.session_cost_source
      elif (.counters.cost_source // "") != "" and .counters.cost_source != "pipeline-spend" then .counters.cost_source
      else null end
    ) as $prev_sess_src |
    (
      if (.counters.pipeline_cost_usd // null) != null then .counters.pipeline_cost_usd
      elif (.counters.measured_cost_usd // null) != null and .counters.cost_source == "pipeline-spend" then .counters.measured_cost_usd
      else null end
    ) as $prev_pipe |
    (
      if $source == "pipeline-spend" then
        {
          sess: $prev_sess,
          sess_src: $prev_sess_src,
          pipe: (
            if $set_mode == 1 or $prev_pipe == null then ($delta * 1000000 | round / 1000000)
            else (($prev_pipe + $delta) * 1000000 | round / 1000000)
            end
          )
        }
      else
        {
          sess: (
            if $set_mode == 1 or $prev_sess == null then ($delta * 1000000 | round / 1000000)
            else (($prev_sess + $delta) * 1000000 | round / 1000000)
            end
          ),
          sess_src: $source,
          pipe: $prev_pipe
        }
      end
    ) as $next |
    .counters.session_cost_usd = $next.sess
    | .counters.session_cost_source = $next.sess_src
    | .counters.pipeline_cost_usd = $next.pipe
    | .counters.measured_cost_usd = (
        if $next.sess != null and $next.pipe != null then (($next.sess + $next.pipe) * 1000000 | round / 1000000)
        elif $next.sess != null then $next.sess
        elif $next.pipe != null then $next.pipe
        else null end
      )
    | .counters.cost_source = (
        if $next.sess != null and $next.pipe != null then (($next.sess_src // "recorded") + "+pipeline-spend")
        elif $next.sess != null then ($next.sess_src // "recorded")
        elif $next.pipe != null then "pipeline-spend"
        else null end
      )
    | .updated_at = $now
  ' "$gfile") || die 1 "failed to update goal JSON"
  write_goal_atomic "$gfile" "$goal_json"
  local rec
  rec=$(reconcile_goal_core "$gfile" 0 "" 1) || exit $?
  if [ "$json_out" -eq 1 ]; then
    printf '%s\n' "$rec"
  else
    format_goal_status_text "$rec"
  fi
}

cmd_pause() {
  local id=${1:-}
  [ -n "$id" ] || die 2 "pause requires <id>"
  valid_id "$id" || die 2 "invalid goal id: $id"
  shift

  local reason="paused by captain" json_out=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --reason)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 "--reason requires a non-empty value"
        shift; reason=$1
        ;;
      --json) json_out=1 ;;
      *) die 2 "unknown option for pause: $1" ;;
    esac
    shift
  done

  local gfile now goal_json
  gfile=$(goal_path "$id")
  acquire_goals_lock
  [ -f "$gfile" ] || die 2 "goal not found: $id"
  assert_session_mutation_authority "$gfile"
  assert_goal_not_terminal "$gfile" "$id" "pause"

  now=$(now_epoch)
  goal_json=$(jq -c \
    --arg reason "$reason" \
    --argjson now "$now" '
    (
      (.counters.elapsed_active_secs // 0) +
      (if (.counters.active_since // null) != null and $now > .counters.active_since
       then ($now - .counters.active_since) else 0 end)
    ) as $elapsed |
    .status = "paused"
    | .status_reason = $reason
    | .next_action = ("paused; already-running workers remain supervised with unlanded work preserved; run /goal resume " + .id + " to continue")
    | .counters.elapsed_active_secs = $elapsed
    | .counters.active_since = null
    | .paused_at = $now
    | .updated_at = $now
  ' "$gfile") || die 1 "failed to update goal JSON"
  write_goal_atomic "$gfile" "$goal_json"

  local rec
  rec=$(reconcile_goal_core "$gfile" 0 "" 0) || exit $?
  if [ "$json_out" -eq 1 ]; then
    printf '%s\n' "$rec"
  else
    format_goal_status_text "$rec"
  fi
}

cmd_resume() {
  local id=${1:-}
  [ -n "$id" ] || die 2 "resume requires <id>"
  valid_id "$id" || die 2 "invalid goal id: $id"
  shift

  local session_id="" json_out=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --session-id)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 "--session-id requires a non-empty value"
        shift; session_id=$1
        ;;
      --json) json_out=1 ;;
      *) die 2 "unknown option for resume: $1" ;;
    esac
    shift
  done

  local gfile now owner_pid goal_json
  gfile=$(goal_path "$id")
  acquire_goals_lock
  [ -f "$gfile" ] || die 2 "goal not found: $id"
  assert_session_mutation_authority "$gfile"
  assert_goal_not_terminal "$gfile" "$id" "resume"

  now=$(now_epoch)
  owner_pid=$(effective_owner_pid)
  goal_json=$(jq -c \
    --arg owner_pid "$owner_pid" \
    --arg session_id "$session_id" \
    --argjson now "$now" '
    (
      (.counters.elapsed_active_secs // 0) +
      (if (.counters.active_since // null) != null and $now > .counters.active_since
       then ($now - .counters.active_since) else 0 end)
    ) as $elapsed |
    (.counters.iterations // 0) as $iters |
    (.limits.max_iterations // 20) as $max_iters |
    if .status == "budget-limited" and $iters >= $max_iters then
      .status = "budget-limited"
      | .status_reason = ("iteration limit reached (" + ($iters | tostring) + "/" + ($max_iters | tostring) + ")")
      | .next_action = "raise --max-iterations and resume, or cancel; already-running workers preserved"
      | .counters.elapsed_active_secs = $elapsed
      | .counters.active_since = null
      | .ownership.session_pid = $owner_pid
      | .ownership.claimed_at = $now
      | (if ($session_id | length) > 0 then .ownership.session_id = $session_id else . end)
      | .updated_at = $now
    else
      .status = "active"
      | .status_reason = "resumed"
      | .counters.elapsed_active_secs = $elapsed
      | .counters.active_since = $now
      | .counters.stagnation_count = 0
      | .counters.last_progress_fingerprint = ""
      | .ownership.session_pid = $owner_pid
      | .ownership.claimed_at = $now
      | (if ($session_id | length) > 0 then .ownership.session_id = $session_id else . end)
      | .paused_at = null
      | .updated_at = $now
    end
  ' "$gfile") || die 1 "failed to update goal JSON"
  write_goal_atomic "$gfile" "$goal_json"

  local rec
  rec=$(reconcile_goal_core "$gfile" 1 "$session_id" 1) || exit $?
  if [ "$json_out" -eq 1 ]; then
    printf '%s\n' "$rec"
  else
    format_goal_status_text "$rec"
  fi
}

cmd_block() {
  local id=${1:-}
  [ -n "$id" ] || die 2 "block requires <id>"
  valid_id "$id" || die 2 "invalid goal id: $id"
  shift

  local reason="" next_action="" json_out=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --reason)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 "--reason requires a non-empty value"
        shift; reason=$1
        ;;
      --next-action)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 "--next-action requires a non-empty value"
        shift; next_action=$1
        ;;
      --json) json_out=1 ;;
      *) die 2 "unknown option for block: $1" ;;
    esac
    shift
  done
  [ -n "$reason" ] || die 2 "block requires --reason"
  [ -n "$next_action" ] || next_action="captain input needed: $reason"

  local gfile now goal_json
  gfile=$(goal_path "$id")
  acquire_goals_lock
  [ -f "$gfile" ] || die 2 "goal not found: $id"
  assert_session_mutation_authority "$gfile"
  assert_goal_not_terminal "$gfile" "$id" "block"
  now=$(now_epoch)

  goal_json=$(jq -c \
    --arg reason "$reason" \
    --arg next_action "$next_action" \
    --argjson now "$now" '
    (
      (.counters.elapsed_active_secs // 0) +
      (if (.counters.active_since // null) != null and $now > .counters.active_since
       then ($now - .counters.active_since) else 0 end)
    ) as $elapsed |
    .status = "blocked"
    | .status_reason = $reason
    | .next_action = $next_action
    | .counters.elapsed_active_secs = $elapsed
    | .counters.active_since = null
    | .updated_at = $now
  ' "$gfile") || die 1 "failed to update goal JSON"
  write_goal_atomic "$gfile" "$goal_json"

  local rec
  rec=$(reconcile_goal_core "$gfile" 0 "" 0) || exit $?
  if [ "$json_out" -eq 1 ]; then
    printf '%s\n' "$rec"
  else
    format_goal_status_text "$rec"
  fi
}

cmd_cancel() {
  local id=${1:-}
  [ -n "$id" ] || die 2 "cancel requires <id>"
  valid_id "$id" || die 2 "invalid goal id: $id"
  shift

  local reason="cancelled by captain" json_out=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --reason)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 "--reason requires a non-empty value"
        shift; reason=$1
        ;;
      --json) json_out=1 ;;
      *) die 2 "unknown option for cancel: $1" ;;
    esac
    shift
  done

  local gfile now goal_json
  gfile=$(goal_path "$id")
  acquire_goals_lock
  [ -f "$gfile" ] || die 2 "goal not found: $id"
  assert_session_mutation_authority "$gfile"
  assert_goal_not_terminal "$gfile" "$id" "cancel"
  now=$(now_epoch)

  goal_json=$(jq -c \
    --arg reason "$reason" \
    --argjson now "$now" '
    (
      (.counters.elapsed_active_secs // 0) +
      (if (.counters.active_since // null) != null and $now > .counters.active_since
       then ($now - .counters.active_since) else 0 end)
    ) as $elapsed |
    .status = "cancelled"
    | .status_reason = $reason
    | .next_action = "cancelled; already-running workers remain intact with unlanded work preserved unless explicitly discarded"
    | .counters.elapsed_active_secs = $elapsed
    | .counters.active_since = null
    | .cancelled_at = $now
    | .updated_at = $now
  ' "$gfile") || die 1 "failed to update goal JSON"
  write_goal_atomic "$gfile" "$goal_json"

  local rec
  rec=$(reconcile_goal_core "$gfile" 0 "" 0) || exit $?
  if [ "$json_out" -eq 1 ]; then
    printf '%s\n' "$rec"
  else
    format_goal_status_text "$rec"
  fi
}

cmd_complete() {
  local id=${1:-}
  [ -n "$id" ] || die 2 "complete requires <id>"
  valid_id "$id" || die 2 "invalid goal id: $id"
  shift

  local summary="all acceptance criteria verified with concrete evidence" json_out=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --summary)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 "--summary requires a non-empty value"
        shift; summary=$1
        ;;
      --json) json_out=1 ;;
      *) die 2 "unknown option for complete: $1" ;;
    esac
    shift
  done

  local gfile now goal_json missing
  gfile=$(goal_path "$id")
  acquire_goals_lock
  [ -f "$gfile" ] || die 2 "goal not found: $id"
  assert_session_mutation_authority "$gfile"
  assert_goal_not_terminal "$gfile" "$id" "complete"

  local total_crit
  total_crit=$(jq '.criteria | length' "$gfile") || die 1 "failed to read goal criteria"
  [ "$total_crit" -gt 0 ] || die 2 "cannot complete goal $id: no acceptance criteria defined"

  missing=$(jq -r '
    .criteria
    | map(select(.status != "passed" or ((.evidence // "") | length == 0)))
    | map(.id + " (" + .status + (if ((.evidence // "") | length == 0) then ", missing evidence" else "" end) + ")")
    | join(", ")
  ' "$gfile") || die 1 "failed to read goal criteria"
  if [ -n "$missing" ]; then
    die 2 "cannot complete goal $id: unverified acceptance criteria: $missing"
  fi

  now=$(now_epoch)
  goal_json=$(jq -c \
    --arg summary "$summary" \
    --argjson now "$now" '
    (
      (.counters.elapsed_active_secs // 0) +
      (if (.counters.active_since // null) != null and $now > .counters.active_since
       then ($now - .counters.active_since) else 0 end)
    ) as $elapsed |
    .status = "completed"
    | .status_reason = $summary
    | .next_action = "completed"
    | .verified_progress += [{at:$now, summary:$summary, evidence:"all criteria verified"}]
    | .counters.elapsed_active_secs = $elapsed
    | .counters.active_since = null
    | .completed_at = $now
    | .updated_at = $now
  ' "$gfile") || die 1 "failed to update goal JSON"
  write_goal_atomic "$gfile" "$goal_json"

  local rec
  rec=$(reconcile_goal_core "$gfile" 0 "" 0) || exit $?
  if [ "$json_out" -eq 1 ]; then
    printf '%s\n' "$rec"
  else
    format_goal_status_text "$rec"
  fi
}

cmd_reconcile() {
  local id=${1:-}
  [ -n "$id" ] || die 2 "reconcile requires <id>"
  valid_id "$id" || die 2 "invalid goal id: $id"
  shift

  local do_claim=0 session_id="" json_out=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --claim) do_claim=1 ;;
      --session-id)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 "--session-id requires a non-empty value"
        shift; session_id=$1
        ;;
      --json) json_out=1 ;;
      *) die 2 "unknown option for reconcile: $1" ;;
    esac
    shift
  done

  local gfile
  gfile=$(goal_path "$id")
  acquire_goals_lock
  [ -f "$gfile" ] || die 2 "goal not found: $id"
  assert_session_mutation_authority "$gfile"

  local rec
  rec=$(reconcile_goal_core "$gfile" "$do_claim" "$session_id" 1) || exit $?
  if [ "$json_out" -eq 1 ]; then
    printf '%s\n' "$rec"
  else
    format_goal_status_text "$rec"
  fi
}

cmd_reconcile_all() {
  local do_claim=0 session_id="" json_out=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --claim) do_claim=1 ;;
      --session-id)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 "--session-id requires a non-empty value"
        shift; session_id=$1
        ;;
      --json) json_out=1 ;;
      *) die 2 "unknown option for reconcile-all: $1" ;;
    esac
    shift
  done

  acquire_goals_lock
  assert_session_mutation_authority ""
  local results="[]" gfile rec
  for gfile in "$GOALS_DIR"/*.json; do
    [ -f "$gfile" ] || continue
    assert_session_mutation_authority "$gfile"
  done
  for gfile in "$GOALS_DIR"/*.json; do
    [ -f "$gfile" ] || continue
    rec=$(reconcile_goal_core "$gfile" "$do_claim" "$session_id" 1) || exit $?
    results=$(jq -nc --argjson arr "$results" --argjson obj "$rec" '$arr + [$obj]') || die 1 "failed to accumulate reconcile results"
  done

  if [ "$json_out" -eq 1 ]; then
    jq -nc --argjson goals "$results" '{goals:$goals}'
  else
    local count
    count=$(printf '%s' "$results" | jq 'length')
    if [ "$count" -eq 0 ]; then
      printf '(no goals)\n'
    else
      printf '%s' "$results" | jq -r '.[] | .reconciled | "\(.id)\t\(.status)\tcriteria=\(.criteria_summary.passed | length)/\(.criteria_summary.total)\titer=\(.counters.iterations)/\(.limits.max_iterations)\t\(.recommended_action)"'
    fi
  fi
}

cmd_next_continuation() {
  local record_step=0 session_id="" json_out=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --record-step) record_step=1 ;;
      --session-id)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 "--session-id requires a non-empty value"
        shift; session_id=$1
        ;;
      --json) json_out=1 ;;
      *) die 2 "unknown option for next-continuation: $1" ;;
    esac
    shift
  done

  acquire_goals_lock
  assert_session_mutation_authority ""

  local now selected_json="null" stopped_json="[]" gfile prev_status rec next_status actionable rec_obj
  local fp last_fp stag stag_limit iters max_iters updated_goal
  now=$(now_epoch)

  for gfile in "$GOALS_DIR"/*.json; do
    [ -f "$gfile" ] || continue
    prev_status=$(jq -r '.status' "$gfile") || die 1 "failed to read goal status: $gfile"
    case "$prev_status" in
      paused|completed|cancelled|budget-limited|blocked)
        continue
        ;;
    esac
    assert_session_mutation_authority "$gfile"
  done

  for gfile in "$GOALS_DIR"/*.json; do
    [ -f "$gfile" ] || continue
    prev_status=$(jq -r '.status' "$gfile") || die 1 "failed to read goal status: $gfile"
    case "$prev_status" in
      paused|completed|cancelled|budget-limited|blocked)
        continue
        ;;
    esac

    rec=$(reconcile_goal_core "$gfile" 1 "$session_id" 1) || exit $?
    next_status=$(printf '%s' "$rec" | jq -r '.reconciled.status') || die 1 "failed to read reconciled status"
    actionable=$(printf '%s' "$rec" | jq -r '.reconciled.actionable') || die 1 "failed to read reconciled actionable flag"

    if [ "$next_status" = "budget-limited" ] || [ "$next_status" = "blocked" ]; then
      rec_obj=$(printf '%s' "$rec" | jq -c '.reconciled') || die 1 "failed to read reconciled summary"
      stopped_json=$(jq -nc --argjson arr "$stopped_json" --argjson r "$rec_obj" '$arr + [$r]') || die 1 "failed to accumulate stopped goals"
      continue
    fi

    if [ "$next_status" != "active" ] || [ "$actionable" != "true" ]; then
      continue
    fi

    iters=$(jq -r '.counters.iterations // 0' "$gfile") || die 1 "failed to read goal iterations"
    max_iters=$(jq -r '.limits.max_iterations // 20' "$gfile") || die 1 "failed to read goal max_iterations"
    if [ "$iters" -ge "$max_iters" ]; then
      updated_goal=$(jq -c --argjson now "$now" --arg reason "iteration limit reached ($iters/$max_iters)" '
        (
          (.counters.elapsed_active_secs // 0) +
          (if (.counters.active_since // null) != null and $now > .counters.active_since
           then ($now - .counters.active_since) else 0 end)
        ) as $elapsed |
        .status = "budget-limited"
        | .status_reason = $reason
        | .next_action = "raise --max-iterations and resume, or cancel; already-running workers preserved"
        | .counters.elapsed_active_secs = $elapsed
        | .counters.active_since = null
        | .updated_at = $now
      ' "$gfile") || die 1 "failed to update goal JSON"
      write_goal_atomic "$gfile" "$updated_goal"
      rec=$(reconcile_goal_core "$gfile" 0 "" 0) || exit $?
      rec_obj=$(printf '%s' "$rec" | jq -c '.reconciled') || die 1 "failed to read reconciled summary"
      stopped_json=$(jq -nc --argjson arr "$stopped_json" --argjson r "$rec_obj" '$arr + [$r]') || die 1 "failed to accumulate stopped goals"
      continue
    fi

    # First actionable active goal wins for this single continuation turn.
    if [ "$selected_json" != "null" ]; then
      continue
    fi

    if [ "$record_step" -eq 1 ]; then
      fp=$(printf '%s' "$rec" | jq -r '.reconciled.progress_fingerprint') || die 1 "failed to read progress fingerprint"
      last_fp=$(jq -r '.counters.last_progress_fingerprint // ""' "$gfile") || die 1 "failed to read last progress fingerprint"
      stag=$(jq -r '.counters.stagnation_count // 0' "$gfile") || die 1 "failed to read stagnation count"
      stag_limit=$(jq -r '.limits.stagnation_limit // 3' "$gfile") || die 1 "failed to read stagnation limit"

      if [ -n "$last_fp" ] && [ "$fp" = "$last_fp" ]; then
        stag=$((stag + 1))
      else
        stag=0
      fi

      if [ "$stag" -ge "$stag_limit" ]; then
        updated_goal=$(jq -c --argjson now "$now" --argjson stag "$stag" \
          --arg reason "stagnation limit reached: no observable progress across $stag consecutive coordination steps" '
          (
            (.counters.elapsed_active_secs // 0) +
            (if (.counters.active_since // null) != null and $now > .counters.active_since
             then ($now - .counters.active_since) else 0 end)
          ) as $elapsed |
          .status = "blocked"
          | .status_reason = $reason
          | .next_action = "inspect stagnation cause with captain, revise plan or unblock, then /goal resume " + .id
          | .counters.stagnation_count = $stag
          | .counters.elapsed_active_secs = $elapsed
          | .counters.active_since = null
          | .updated_at = $now
        ' "$gfile") || die 1 "failed to update goal JSON"
        write_goal_atomic "$gfile" "$updated_goal"
        rec=$(reconcile_goal_core "$gfile" 0 "" 0) || exit $?
        rec_obj=$(printf '%s' "$rec" | jq -c '.reconciled') || die 1 "failed to read reconciled summary"
        stopped_json=$(jq -nc --argjson arr "$stopped_json" --argjson r "$rec_obj" '$arr + [$r]') || die 1 "failed to accumulate stopped goals"
        continue
      fi

      updated_goal=$(jq -c \
        --arg fp "$fp" \
        --argjson stag "$stag" \
        --argjson iters "$((iters + 1))" \
        --argjson now "$now" '
        .counters.iterations = $iters
        | .counters.stagnation_count = $stag
        | .counters.last_progress_fingerprint = $fp
        | .counters.last_step_at = $now
        | .updated_at = $now
      ' "$gfile") || die 1 "failed to update goal JSON"
      write_goal_atomic "$gfile" "$updated_goal"
      rec=$(reconcile_goal_core "$gfile" 0 "" 0) || exit $?
    fi

    selected_json=$rec
  done

  local verdict_json
  verdict_json=$(jq -nc --argjson sel "$selected_json" --argjson stopped "$stopped_json" '
    if $sel == null then
      {
        should_continue: false,
        goal_id: null,
        reason: null,
        prompt: null,
        stopped_goals: $stopped
      }
    else
      ($sel.goal) as $g |
      ($sel.reconciled) as $r |
      {
        should_continue: true,
        goal_id: $g.id,
        reason: $r.status_reason,
        recommended_action: $r.recommended_action,
        reconciled: $r,
        stopped_goals: $stopped,
        prompt: (
          "FIRSTMATE GOAL CONTINUATION (Pi-only): goal=" + $g.id + " (" + $g.title + ")\n" +
          "Outcome: " + $g.outcome + "\n" +
          "Why continuing now: " + $r.status_reason + "\n" +
          "Recommended next action: " + $r.recommended_action + "\n" +
          "Ready tasks: " + (if ($r.ready_tasks | length) > 0 then ($r.ready_tasks | join(", ")) else "none" end) + "\n" +
          "Running tasks: " + (if ($r.running_tasks | length) > 0 then ($r.running_tasks | join(", ")) else "none" end) + "\n" +
          "Completed tasks: " + (if ($r.completed_tasks | length) > 0 then ($r.completed_tasks | join(", ")) else "none" end) + "\n" +
          "Criteria: passed=" + ($r.criteria_summary.passed | join(",") | if . == "" then "none" else . end) +
          " failed=" + ($r.criteria_summary.failed | join(",") | if . == "" then "none" else . end) +
          " pending=" + ($r.criteria_summary.pending | join(",") | if . == "" then "none" else . end) + "\n" +
          "Already claimed dispatches (do not duplicate): " + (
            ($g.ownership.dispatch_claims // {} | to_entries | map(.key + "->" + .value.task_id) | join(", ")) | if . == "" then "none" else . end
          ) + "\n" +
          "Budget: iterations=" + ($r.counters.iterations | tostring) + "/" + ($r.limits.max_iterations | tostring) +
          " active_secs=" + ($r.elapsed_active_secs | tostring) + "/" + ($r.limits.max_duration_secs | tostring) +
          " stagnation=" + ($r.counters.stagnation_count | tostring) + "/" + ($r.limits.stagnation_limit | tostring) + "\n\n" +
          "Load the `goal` skill if not already loaded. Reconcile state, take the next single authorized step " +
          "(use `bin/fm-goal.sh claim-dispatch` before spawning any task, `bin/fm-goal.sh verify`/`record-criterion` for evidence, " +
          "`bin/fm-goal.sh complete` only once every criterion has passed with concrete evidence, or `bin/fm-goal.sh block` if captain input is needed). " +
          "Keep existing dispatch rules, approval boundaries, merge authority, and single watcher supervision."
        )
      }
    end
  ') || die 1 "failed to build continuation verdict JSON"

  if [ "$json_out" -eq 1 ]; then
    printf '%s\n' "$verdict_json"
  else
    printf '%s' "$verdict_json" | jq -r '
      if .should_continue then
        "continue\t\(.goal_id)\t\(.reason)"
      else
        "stop\tstopped=\(.stopped_goals | length)"
      end
    '
  fi
}

cmd_status() {
  local id="" do_reconcile=0 json_out=0
  if [ "$#" -gt 0 ]; then
    case "$1" in
      --*) ;;
      *) id=$1; shift ;;
    esac
  fi
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --reconcile) do_reconcile=1 ;;
      --json) json_out=1 ;;
      *) die 2 "unknown option for status: $1" ;;
    esac
    shift
  done

  if [ -n "$id" ]; then
    valid_id "$id" || die 2 "invalid goal id: $id"
    local gfile rec
    gfile=$(goal_path "$id")
    [ -f "$gfile" ] || die 2 "goal not found: $id"
    if [ "$do_reconcile" -eq 1 ]; then
      acquire_goals_lock
      assert_session_mutation_authority "$gfile"
      rec=$(reconcile_goal_core "$gfile" 0 "" 1) || exit $?
    else
      rec=$(reconcile_goal_core "$gfile" 0 "" 0) || exit $?
    fi
    if [ "$json_out" -eq 1 ]; then
      printf '%s\n' "$rec"
    else
      format_goal_status_text "$rec"
    fi
    return 0
  fi

  local results="[]" gfile rec
  if [ "$do_reconcile" -eq 1 ]; then
    acquire_goals_lock
    assert_session_mutation_authority ""
    for gfile in "$GOALS_DIR"/*.json; do
      [ -f "$gfile" ] || continue
      assert_session_mutation_authority "$gfile"
    done
  fi
  for gfile in "$GOALS_DIR"/*.json; do
    [ -f "$gfile" ] || continue
    rec=$(reconcile_goal_core "$gfile" 0 "" "$do_reconcile") || exit $?
    results=$(jq -nc --argjson arr "$results" --argjson obj "$rec" '$arr + [$obj]') || die 1 "failed to accumulate status results"
  done

  if [ "$json_out" -eq 1 ]; then
    jq -nc --argjson goals "$results" '{goals:$goals}'
  else
    local count
    count=$(printf '%s' "$results" | jq 'length')
    if [ "$count" -eq 0 ]; then
      printf 'No goals recorded.\n'
    else
      printf '%s' "$results" | jq -r '
        .[] | .reconciled |
        "\(.id) [\(.status)] - \(.title)\n  criteria: \(.criteria_summary.passed | length)/\(.criteria_summary.total) passed | tasks: running=\(.running_tasks | length) ready=\(.ready_tasks | length) done=\(.completed_tasks | length) blocked=\(.blocked_tasks | length) | iter=\(.counters.iterations)/\(.limits.max_iterations)\n  next: \(.recommended_action)"
      '
    fi
  fi
}

cmd_list() {
  local active_only=0 json_out=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --active) active_only=1 ;;
      --json) json_out=1 ;;
      *) die 2 "unknown option for list: $1" ;;
    esac
    shift
  done

  local results="[]" gfile st rec
  for gfile in "$GOALS_DIR"/*.json; do
    [ -f "$gfile" ] || continue
    st=$(jq -er 'select(type == "object") | .status | select(type == "string" and length > 0)' "$gfile" 2>/dev/null) || continue
    if [ "$active_only" -eq 1 ]; then
      case "$st" in completed|cancelled) continue ;; esac
    fi
    rec=$(reconcile_goal_core "$gfile" 0 "" 0) || exit $?
    results=$(jq -nc --argjson arr "$results" --argjson obj "$rec" '$arr + [$obj]') || die 1 "failed to accumulate list results"
  done

  if [ "$json_out" -eq 1 ]; then
    jq -nc --argjson goals "$results" '{goals:$goals}'
  else
    local count
    count=$(printf '%s' "$results" | jq 'length')
    if [ "$count" -eq 0 ]; then
      printf 'No goals.\n'
    else
      printf '%s' "$results" | jq -r '
        .[] | .reconciled |
        "\(.id)\t\(.status)\tcriteria=\(.criteria_summary.passed | length)/\(.criteria_summary.total)\titer=\(.counters.iterations)/\(.limits.max_iterations)\t\(.title)"
      '
    fi
  fi
}

cmd_digest() {
  local found=0 gfile st rec
  [ -d "$GOALS_DIR" ] || return 0
  for gfile in "$GOALS_DIR"/*.json; do
    [ -f "$gfile" ] || continue
    st=$(jq -er 'select(type == "object") | .status | select(type == "string" and length > 0)' "$gfile" 2>/dev/null) || continue
    case "$st" in completed|cancelled) continue ;; esac
    found=1
    rec=$(reconcile_goal_core "$gfile" 0 "" 0) || exit $?
    printf '%s' "$rec" | jq -r '
      .goal as $g | .reconciled as $r |
      "- \($g.id) [\($r.status)] \($g.title) | criteria=\($r.criteria_summary.passed | length)/\($r.criteria_summary.total) | tasks: done=\($r.completed_tasks | join(",") | if . == "" then "none" else . end) running=\($r.running_tasks | join(",") | if . == "" then "none" else . end) ready=\($r.ready_tasks | join(",") | if . == "" then "none" else . end) | iter=\($r.counters.iterations)/\($r.limits.max_iterations) | next: \($r.recommended_action)"
    '
  done
  [ "$found" -eq 1 ] || return 0
}

main() {
  local cmd=${1:-}
  case "$cmd" in
    ''|-h|--help|help)
      usage
      exit 0
      ;;
  esac
  require_jq
  shift
  case "$cmd" in
    create) cmd_create "$@" ;;
    edit) cmd_edit "$@" ;;
    status) cmd_status "$@" ;;
    list) cmd_list "$@" ;;
    link-task) cmd_link_task "$@" ;;
    claim-dispatch) cmd_claim_dispatch "$@" ;;
    record-progress) cmd_record_progress "$@" ;;
    record-criterion) cmd_record_criterion "$@" ;;
    verify) cmd_verify "$@" ;;
    record-cost) cmd_record_cost "$@" ;;
    reconcile) cmd_reconcile "$@" ;;
    reconcile-all) cmd_reconcile_all "$@" ;;
    next-continuation) cmd_next_continuation "$@" ;;
    pause) cmd_pause "$@" ;;
    resume) cmd_resume "$@" ;;
    block) cmd_block "$@" ;;
    cancel) cmd_cancel "$@" ;;
    complete) cmd_complete "$@" ;;
    digest) cmd_digest "$@" ;;
    *) die 2 "unknown subcommand: $cmd (try --help)" ;;
  esac
}

main "$@"
