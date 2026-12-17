#!/usr/bin/env bash
# shellcheck disable=SC2016
# Mark / clear panes and sessions with AI-status notices, driven by Claude Code
# hooks plus Codex hooks / legacy notify. Single state file under $STATE_DIR:
#
#   need-input   one mark per line, 6 TAB-separated fields:
#                "<pane>\t<epoch>\t<source>\t<key>\t<label>\t<saved_title>"
#     pane        %id of the marked pane, or "-" for paneless (background) marks
#     key         stable clear key: "s:<claude session_id>" or the pane id
#     saved_title pane_title before we retitled it (restored on clear)
#
# Presentation (kept in sync by every mutation + `tick`):
#   - persistent bar: status line 2 (status-format[1] -> needinput-toast.sh)
#     shows marks whose pane is not currently on screen; `status 2` while any
#     such mark is live, `status on` when none.
#   - pane retitle: marked panes get a status-prefixed pane_title (`⚠` action,
#     `✓` finished, `!` notice), restored on clear.
#     Disable with `set -g @radar-retitle off`.
#
# Claude background sessions (dashboard / cloud / `claude` jobs) run outside
# any tmux pane ($TMUX_PANE unset, $CLAUDE_JOB_DIR set): they are recorded as
# paneless marks keyed by session_id so the bar still notifies you, and the
# AI status view lists them. Disable with `set -g @radar-claude-bg off`.
#
# Agent-session registry (agent-registry, TSV, 9 fields):
#   "<kind>\t<key>\t<pid>\t<pane>\t<started>\t<last_event>\t<state>\t<cwd>\t<proc>"
# One row per live agent session, maintained by native lifecycle hooks:
# Claude SessionStart/SessionEnd (claude-register / claude-end), every other
# Claude/Codex event (sessions predating hook install are adopted on their
# first event), and the opencode plugin (opencode-hook). pid is the agent
# process resolved from the hook's own ancestry; `proc` records the argv
# basename that matched, so GC requires pid alive AND argv still matching —
# a reused pid can't fake liveness. The registry replaces the old
# ~/.claude/jobs/*/state.json guessing (those files freeze at "blocked"
# after a session dies and kept zombie marks alive for hours).
# state is working | waiting | done, plus `woken` for a Claude turn that a
# scheduled wakeup started (every reader treats it as working; claude-stop
# uses it to tell a loop iteration from a turn the user started).
#
# Live scanner (ai-live, TSV, 5 fields): hooks are push and miss what they
# never saw — sessions started before the hooks were installed, agents with
# no adapter, and permission prompts approved in place (no UserPromptSubmit
# fires, so the ACTION mark outlives the wait). Every @radar-scan-interval
# seconds the scanner classifies each pane hosting a watched agent process
# (same ps argv0 rules as _agent_panes) as `working` (pane title or screen
# changed since the previous sample; for Codex, its busy line on screen; a
# pane seen for the first time shows as working but counts as no change),
# `stalled` (no visible change while the process stays alive), or `blocked`
# (the agent's own title says action is required, e.g. Codex's animated
# "Action Required" marker). Output:
#   "<pane>\t<kind>\t<state>\t<title>\t<epoch>"
# Untracked agent panes are adopted into the registry as "p:<pid>" rows so
# every surface reads one model; an agent-sourced mark heals once its pane has
# been seen working in two scans SINCE the mark was written (a freshly
# rendered permission prompt explains one screen change, never two in a row);
# a registry `waiting` the screen contradicts is downgraded; rows whose pane
# lives on a foreign tmux server keep liveness but are re-homed to paneless,
# and a paneless row whose pid is the agent of a pane here is rejoined with it.
# The title a mark gives its pane is not agent activity: while it shows, the
# scan carries the previous title hash, and titles are compared on their first
# 150 bytes, which a mark always keeps when it saves the title it replaces.
# The scanner never invents events, but an OBSERVED transition is one: for a
# pane with no unread mark whose window is off-screen, a flip into `blocked`,
# or from `working` into `stalled`, synthesizes exactly one mark (keyed by the
# adopted p:<pid> row) — that is how hookless sessions (started before hook
# install, or without an adapter) still reach the Inbox. A pane owned by a
# hook-claimed session of a natively reporting agent (_native_events) gets no
# synthesized mark: its hooks are the events. Nor does a member of a Claude
# agent team going quiet: the member reports to its lead, and the lead's turn
# reports to you. Disable with `set -g @radar-scan off`.
#
# State is per tmux server (radar-state.sh): the default socket uses the base
# directory, any other socket its own directory under servers/.
#
# Safe to call outside tmux (no-op unless a server is reachable).
set -euo pipefail

# Hooks may run with a minimal PATH.
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"

# The state rule is sourced without a subshell: the tool-result fast path
# below runs after every tool call and must stay cheap.
# shellcheck source=radar-state.sh
case "${BASH_SOURCE[0]}" in
  */*) . "${BASH_SOURCE[0]%/*}/radar-state.sh" ;;
  *) _radar_self="$(command -v -- "${BASH_SOURCE[0]}" 2>/dev/null || true)"
     case "$_radar_self" in */*) . "${_radar_self%/*}/radar-state.sh" ;; *) . ./radar-state.sh ;; esac ;;
esac
STATE_FILE="${TMUX_RADAR_NEEDINPUT_FILE:-${TMUX_SWITCHER_NEEDINPUT_FILE:-$STATE_DIR/need-input}}"

# A tool-result hook runs after every tool call of every session, so it leaves
# before bash reads the rest of this script: at once when no mark is on file,
# and after one grep when none carries this session's key. The hook
# environment names the session. An agent's own variable is asked first:
# inside Grok, CLAUDE_CODE_SESSION_ID is what some Claude session above left.
case "${1:-}" in claude-resolved|hook-resolved)
  [ -s "$STATE_FILE" ] || exit 0
  RADAR_SID="${GROK_SESSION_ID:-${GEMINI_SESSION_ID:-${AUGMENT_CONVERSATION_ID:-${CLAUDE_CODE_SESSION_ID:-}}}}"
  if [ -n "$RADAR_SID" ] && ! grep -qF "s:${RADAR_SID}" "$STATE_FILE" 2>/dev/null; then
    exit 0
  fi
  ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=radar-level.sh
. "$SCRIPT_DIR/radar-level.sh"
# shellcheck source=radar-match.sh
. "$SCRIPT_DIR/radar-match.sh"
REG_FILE="${TMUX_RADAR_REGISTRY_FILE:-$STATE_DIR/agent-registry}"
LIVE_FILE="${TMUX_RADAR_LIVE_FILE:-$STATE_DIR/ai-live}"
LIVE_SAMPLES="$STATE_DIR/.ai-live-samples"
LIVE_STAMP="$STATE_DIR/.ai-live-at"
OC_EVENTS_FILE="${TMUX_RADAR_OPENCODE_EVENTS_FILE:-$STATE_DIR/opencode-events}"
BG_TTL="${TMUX_RADAR_BG_TTL:-${TMUX_SWITCHER_BG_TTL:-86400}}"   # paneless marks expire after 24h
LOCK="$STATE_DIR/.need-input.lock"    # one lock guards need-input AND agent-registry
PS_BIN="${TMUX_RADAR_TEST_PS_BIN:-ps}"

[ "${TMUX_RADAR_INTERNAL:-0}" = 1 ] && exit 0

mkdir -p "$STATE_DIR"

have_tmux() { command -v tmux >/dev/null 2>&1 && tmux list-sessions >/dev/null 2>&1; }

# tmux-resurrect / continuum restore creates sessions and switches windows in a
# burst. Those events are topology, not user focus: skip focus-clears and
# hook-driven ticks until restore-end. Set by restore-begin.
_restoring() {
  [ "$(tmux show-option -gqv @radar-restoring 2>/dev/null || true)" = 1 ]
}

# Use an OS lock primitive instead of a shell-level reaper protocol. macOS
# shlock publishes with link(2) and reaps dead PIDs; Linux flock is released by
# the kernel when the process exits. Legacy directory locks are migrated only
# when their recorded owner is dead.
LOCK_OWNED=0
LOCK_KIND=""

_legacy_lock_migrate() {
  local owner holder stale
  [ -d "$LOCK" ] || return 0
  if [ -r "$LOCK/owner" ]; then owner="$(cat "$LOCK/owner" 2>/dev/null || true)"
  else owner="$(cat "$LOCK/pid" 2>/dev/null || true)"; fi
  holder="${owner%% *}"
  [ -n "$holder" ] || return 1
  [ -n "$holder" ] && kill -0 "$holder" 2>/dev/null && return 1
  # The owner is absent/dead. The trailing slash makes rename require the
  # source to still be this directory. Without it, a concurrent migrator can
  # replace the directory with a live shlock file between our read and mv, and
  # this stale reaper would move that new lock away (an ABA race).
  stale="${LOCK}.legacy.$$.$RANDOM"
  if mv "$LOCK/" "$stale" 2>/dev/null; then
    rm -rf "$stale" 2>/dev/null || true
  fi
  [ ! -d "$LOCK" ]
}

lock() {
  local n=0 max_attempts=40
  while [ -d "$LOCK" ]; do
    _legacy_lock_migrate && continue
    n=$((n + 1))
    [ "$n" -gt "$max_attempts" ] && return 1
    sleep 0.05
  done
  if command -v flock >/dev/null 2>&1; then
    exec 9>"$LOCK" 2>/dev/null || return 1
    if flock -w 2 9 2>/dev/null; then
      LOCK_KIND=flock
      LOCK_OWNED=1
      return 0
    fi
    exec 9>&-
    return 1
  fi
  if command -v shlock >/dev/null 2>&1; then
    n=0
    while ! shlock -f "$LOCK" -p "$$" 2>/dev/null; do
      n=$((n + 1))
      [ "$n" -gt "$max_attempts" ] && return 1
      sleep 0.05
    done
    LOCK_KIND=shlock
    LOCK_OWNED=1
    return 0
  fi
  return 1
}

ERR_LOG="$STATE_DIR/notify-errors.log"
SPOOL_FILE="$STATE_DIR/needinput-spool"

_notify_err() {  # append a timestamped diagnostic; hooks discard stderr, this survives
  printf '%s\t%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$ERR_LOG" 2>/dev/null || true
}

lock_or_error() {
  lock && return 0
  echo "tmux-radar: state lock unavailable: $LOCK" >&2
  _notify_err "state lock unavailable (caller: ${FUNCNAME[1]:-?})"
  return 1
}

unlock() {
  [ "${LOCK_OWNED:-0}" = 1 ] || return 0
  case "$LOCK_KIND" in
    flock)
      flock -u 9 2>/dev/null || true
      exec 9>&-
      ;;
    shlock)
      [ "$(cat "$LOCK" 2>/dev/null || true)" = "$$" ] && rm -f "$LOCK"
      ;;
  esac
  LOCK_OWNED=0
  LOCK_KIND=""
  return 0
}
trap 'unlock' EXIT INT TERM                             # never leak on set -e abort

opt() {  # opt <option> <default> (empty/no server -> default)
  local key="$1" def="$2" v legacy
  v="$(tmux show-option -gqv "$key" 2>/dev/null || true)"
  if [ -n "$v" ]; then printf '%s' "$v"; return; fi
  case "$key" in
    @radar-*)
      legacy="@switcher-${key#@radar-}"
      v="$(tmux show-option -gqv "$legacy" 2>/dev/null || true)"
      ;;
  esac
  if [ -n "${v:-}" ]; then printf '%s' "$v"; else printf '%s' "$def"; fi
}

_san() {
  printf '%s' "${1:-}" |
    LC_ALL=C tr '\000-\037\177' ' ' |
    sed 's/  */ /g; s/^ //; s/ $//'
}

# Text as a mark may store it (label, saved title): control characters gone,
# at most 200 characters, cut on a character boundary. Every mark is written
# through here, so no payload field, window title or error string can bloat
# the state file that each tick rewrites in full.
_label() {  # _label <text>
  local s
  s="$(_san "${1:-}")"
  if [ "${#s}" -gt 200 ]; then   # bytes under LC_ALL=C: jq then counts characters
    if command -v jq >/dev/null 2>&1; then
      s="$(printf '%s' "$s" | jq -Rrj 'if length > 200 then .[0:199] + "…" else . end' 2>/dev/null || true)"
    else
      s="$(printf '%s' "$s" | cut -c 1-200)"
    fi
  fi
  printf '%s' "$s"
}

_b64d() { printf '%s' "$1" | base64 -d 2>/dev/null || printf '%s' "$1" | base64 -D 2>/dev/null || true; }

_schedule_tick() {  # _schedule_tick <delay-seconds> <stamp-file>
  local delay="$1" stamp="$2" due now
  [ "${TMUX_RADAR_NO_SCHEDULE:-0}" = 1 ] && return 0   # tests drive ticks themselves
  now="$(date +%s)"
  due="$(cat "$stamp" 2>/dev/null || true)"
  case "$due" in ''|*[!0-9]*) due=0 ;; esac
  [ "$due" -le "$now" ] || return 0               # one pending tick is enough
  printf '%s\n' "$((now + delay))" > "$stamp" 2>/dev/null || true
  # embed the state env: run-shell executes in the tmux server's environment,
  # which does not carry a custom TMUX_RADAR_* setup. hook-tick (not tick): a
  # delayed resync is a tmux run-shell, and a non-zero exit becomes
  # `'… tick' returned 1` on every attached client.
  tmux run-shell -b "sleep $delay; TMUX_RADAR_STATE_DIR=$(printf '%q' "$STATE_DIR") TMUX_RADAR_NEEDINPUT_FILE=$(printf '%q' "$STATE_FILE") TMUX_RADAR_REGISTRY_FILE=$(printf '%q' "$REG_FILE") $(printf '%q' "$SCRIPT_DIR/needinput-notify.sh") hook-tick || true" \
    >/dev/null 2>&1 || true
}

# The spool is the no-event-left-behind fallback: when the state lock is
# contended (a tick's GC holds it, several agent hooks fire at once) the event
# is appended here instead of being dropped, and a near-term tick replays it.
# Rows: "mark\t<pane>\t<epoch>\t<source>\t<key>\t<label>\t<title>" or
#       "agent\t<kind>\t<event>\t<base64 JSON payload>".
_spool_row() {
  local IFS=$'\t'
  printf '%s\n' "$*" >> "$SPOOL_FILE" 2>/dev/null || return 1
  _notify_err "state lock contended; event spooled ($1 ${2:-})"
  _schedule_tick 2 "$STATE_DIR/.drain-at"
}

_drain_spool() {  # replay spooled events; call WITHOUT the lock held
  [ -s "$SPOOL_FILE" ] || return 0
  [ "${RADAR_DRAINING:-0}" = 1 ] && return 0
  RADAR_DRAINING=1
  local spool_tmp="$SPOOL_FILE.drain.$$" rtype f1 f2 f3 f4 f5 f6 json
  if ! mv "$SPOOL_FILE" "$spool_tmp" 2>/dev/null; then
    RADAR_DRAINING=0
    return 0
  fi
  while IFS=$'\t' read -r rtype f1 f2 f3 f4 f5 f6; do
    case "$rtype" in
      mark)
        [ -n "$f4" ] || continue
        if lock; then
          _rewrite 'if (key == delkey || (mp != "-" && pane == mp)) next' \
            -v delkey="$f4" -v mp="$f1"
          # stamped with the replay time, like a replayed agent event: the
          # mark arrives now, and only a fresh mark is announced
          printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$f1" "$(date +%s)" "$f3" "$f4" "$f5" "$f6" >> "$STATE_FILE"
          ANNOUNCE=1
          unlock
        else
          _spool_row mark "$f1" "$f2" "$f3" "$f4" "$f5" "$f6"
        fi
        ;;
      agent)
        json="$(_b64d "$f3")"
        [ -n "$json" ] && _agent_event_apply "$f1" "$f2" "$json" || true
        ;;
    esac
  done < "$spool_tmp"
  rm -f "$spool_tmp"
  RADAR_DRAINING=0
}

# One tmux round-trip: "<pane_id> <on_screen 0|1>" per live pane, records
# joined with \001 (BSD awk rejects newlines in -v values).
_pane_map() {
  have_tmux || return 0
  tmux list-panes -a -F \
    '#{pane_id} #{&&:#{pane_active},#{&&:#{window_active},#{!=:#{session_attached},0}}}' 2>/dev/null |
    tr '\n' '\001' || true
}

# Watched agent commands, one place: process scans, registry synthesis and the
# live scanner all match against this list.
_watched_commands() {
  printf '%s' "${TMUX_RADAR_NEEDINPUT_COMMANDS:-${TMUX_SWITCHER_NEEDINPUT_COMMANDS:-$(opt @radar-needinput-commands 'codex claude opencode kimi pi cursor-agent grok gemini amp droid auggie')}}"
}

# Mark sources that are agents: every watched command, plus the legacy `ai`.
# Only their marks follow the agent's liveness and heal on renewed work; a
# mark a user script wrote through the public API is that script's contract.
# \001-joined, for index() in awk.
_agent_sources() {
  printf '\001ai\001'
  _watched_commands | tr '[:upper:]' '[:lower:]' | tr -s ' ,:\t' '\001\001\001\001'
  printf '\001'
}

# Agents whose adapter reports both approval waits and finished turns as native
# events. The scanner synthesizes nothing on a pane such a session owns. pi
# reports a dialog an extension opens mid-run (pi-permission-system's
# approvals) and the run's final settle; the screen alone reads a pi blocked
# on a dialog as finished. The older pi bridge reported no dialogs and keyed
# its session by pid, so a pi still running that copy (until /reload) keeps
# the scanner floor. Cursor and Auggie are absent on purpose (no approval
# event), and so is any agent wired through the generic agent-event adapter,
# whose coverage radar cannot know.
_native_events() {  # _native_events <kind> [session key]
  case "${1:-}" in
    claude|codex|kimi|opencode|grok|droid|gemini) return 0 ;;
    pi) case "${2:-}" in s:*[!0-9]*) return 0 ;; esac ;;
  esac
  return 1
}

# Every process matcher below is radar_kind from radar-match.sh: argv0 path
# components, and behind a wrapper (node/bun/deno, a generic launcher) the
# program it runs.

# Panes currently hosting a watched AI agent (claude/codex/…). Prints
# "OK\001%id\001%id\001…" — "OK\001" alone means the scan RAN and found none;
# EMPTY output means the scan failed and the caller must not GC on it.
# Matching mirrors switcher.sh's AI status view: an agent claims a pane when
# its ps argv0 — any path component, ".app" stripped — equals a watched command
# name AND it either sits on the pane's tty or has the pane's shell in its
# parent chain. pane_current_command is NOT reliable here: Claude Code's
# foreground binary is a bare version number ("2.1.199"), its argv0 is "claude".
_agent_panes() {
  have_tmux || return 0
  local cmds panes ps_rows
  cmds="$(_watched_commands)"
  panes="$(tmux list-panes -a -F '#{pane_id} #{pane_pid} #{pane_tty}' 2>/dev/null)" || return 0
  [ -n "$panes" ] || return 0
  ps_rows="${1:-}"
  if [ "$#" -eq 0 ]; then
    ps_rows="$("$PS_BIN" -axo pid=,ppid=,tty=,command= 2>/dev/null)" || return 0
  fi
  [ -n "$ps_rows" ] || return 0
  { printf '__PANES__\n%s\n__PS__\n%s\n' "$panes" "$ps_rows"; } | LC_ALL=C awk -v cmds="$cmds" "$RADAR_MATCH_AWK"'
    function cleantty(t) { sub(/^\/dev\//, "", t); return t }
    function command_of(row) {   # the row past pid, ppid and tty
      sub(/^[[:space:]]*[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+/, "", row)
      return row
    }
    BEGIN {
      m = split(tolower(cmds), raw, /[[:space:],:]+/)
      for (i = 1; i <= m; i++) if (raw[i] != "") want[raw[i]] = 1
    }
    $0 == "__PANES__" { mode = 1; next }
    $0 == "__PS__"    { mode = 2; next }
    mode == 1 && $1 != "" { bypid[$2] = $1; bytty[cleantty($3)] = $1; next }
    mode == 2 && $1 != "" {
      par[$1] = $2
      if (radar_kind(command_of($0), "", want) != "") { agent[$1] = 1; atty[$1] = cleantty($3) }
      next
    }
    END {
      for (pid in agent) {
        if (atty[pid] != "" && atty[pid] != "??" && (atty[pid] in bytty)) { hit[bytty[atty[pid]]] = 1; continue }
        cur = pid
        for (hops = 0; hops < 80 && cur != "" && cur != "0"; hops++) {
          if (cur in bypid) { hit[bypid[cur]] = 1; break }
          cur = par[cur]
        }
      }
      out = "OK"
      for (p in hit) out = out "\001" p
      printf "%s\001", out
    }'
}

# Who fired this event. Hooks run as children of their agent, so walking our
# own ancestry finds the agent even under env-scrubbed launchers, and shows
# whether that agent runs inside another one (radar_firing in radar-match.sh).
# One ps snapshot per process, whatever is asked of it afterwards.
#   AGENT_PID     the agent process, empty when nothing in the chain is <kind>
#   AGENT_PROC    the argv name recorded for liveness
#   AGENT_NESTED  1 when another watched agent stands above it
#   AGENT_KIND    what it is; `*` for <kind> asks for the nearest watched
#                 agent whatever it is
#   AGENT_SERVER  1 when it is Codex's shared background server, which runs the
#                 hooks of every TUI attached to it (see _codex_locate)
#   AGENT_TEAM    1 when it is a member of a Claude agent team (radar_teammate)
AGENT_FOR=""; AGENT_PID=""; AGENT_PROC=""; AGENT_NESTED=0; AGENT_KIND=""; AGENT_SERVER=0; AGENT_TEAM=0
_agent_identify() {  # _agent_identify <kind|*>
  local kind out
  kind="$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')"
  [ "$AGENT_FOR" = "$kind" ] && return 0
  AGENT_FOR="$kind"; AGENT_PID=""; AGENT_PROC=""; AGENT_NESTED=0; AGENT_KIND=""; AGENT_SERVER=0; AGENT_TEAM=0
  [ -n "$kind" ] || return 0
  [ "$kind" != '*' ] || kind=""
  out="$("$PS_BIN" -axo pid=,ppid=,etime=,command= 2>/dev/null |
    LC_ALL=C awk -v me="$$" -v kind="$kind" -v cmds="$(_watched_commands)" "$RADAR_MATCH_AWK"'
    BEGIN {
      n = split(tolower(cmds), raw, /[[:space:],:]+/)
      for (i = 1; i <= n; i++) if (raw[i] != "") want[raw[i]] = 1
      if (kind != "") want[kind] = 1
    }
    {
      row = $0; sub(/^[[:space:]]+/, "", row)
      pid = row; sub(/[[:space:]].*/, "", pid); sub(/^[^[:space:]]+[[:space:]]+/, "", row)
      ppid = row; sub(/[[:space:]].*/, "", ppid); sub(/^[^[:space:]]+[[:space:]]+/, "", row)
      et = row; sub(/[[:space:]].*/, "", et); sub(/^[^[:space:]]+[[:space:]]+/, "", row)
      par[pid] = ppid; age[pid] = radar_elapsed(et); cmd[pid] = row
    }
    END {
      out = radar_firing(me, kind, want)
      if (out != "") { split(out, o, "\t"); out = out "\t" radar_teammate(cmd[o[1]]) }
      print out
    }' || true)"
  [ -n "$out" ] || return 0
  IFS=$'\t' read -r AGENT_PID AGENT_PROC AGENT_NESTED AGENT_KIND AGENT_SERVER AGENT_TEAM <<< "$out"
  case "$AGENT_NESTED" in 1) ;; *) AGENT_NESTED=0 ;; esac
  case "$AGENT_SERVER" in 1) ;; *) AGENT_SERVER=0 ;; esac
  case "$AGENT_TEAM" in 1) ;; *) AGENT_TEAM=0 ;; esac
}

# An event that claims a pane must come from the agent sitting in it. A run
# an agent started from a tool call (claude -p, codex exec, an SDK script)
# inherits that agent's $TMUX_PANE: its "finished" would mark a pane whose
# own agent is mid-turn, and its "prompt submitted" would clear that agent's
# unread mark. Such a run is part of its host's work and reports nothing.
_nested_run() {  # _nested_run <kind>
  _agent_identify "$1"
  [ "$AGENT_NESTED" = 1 ]
}

# --- agent-session registry (see header). -----------------------------------
_reg_upsert_locked() {  # caller holds lock
  local kind="${1:-}" key="${2:-}" pid="${3:-0}" pane="${4:--}" state="${5:-working}" cwd="${6:-}" proc="${7:-}"
  [ -n "$kind" ] && [ -n "$key" ] || return 0
  case "$pid" in ''|*[!0-9]*) pid=0 ;; esac
  local now old started tmp
  now="$(date +%s)"
  old="$(awk -F '\t' -v k="$key" 'NF >= 9 && $2 == k { print; exit }' "$REG_FILE" 2>/dev/null || true)"
  started="$now"
  if [ -n "$old" ]; then
    # carry fields forward when this event could not re-resolve them
    started="$(printf '%s' "$old" | cut -f5)"
    [ "$pid" = 0 ] && pid="$(printf '%s' "$old" | cut -f3)"
    [ "$pane" = "-" ] && pane="$(printf '%s' "$old" | cut -f4)"
    [ -z "$cwd" ] && cwd="$(printf '%s' "$old" | cut -f8)"
    [ -z "$proc" ] && proc="$(printf '%s' "$old" | cut -f9)"
  fi
  [ -n "$proc" ] || proc="$kind"
  tmp="$(mktemp "${REG_FILE}.XXXXXX")" || return 1
  if ! { [ -r "$REG_FILE" ] && awk -F '\t' -v k="$key" 'NF >= 9 && $2 != k' "$REG_FILE"; :; } > "$tmp" 2>/dev/null; then
    rm -f "$tmp"
    return 1
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$kind" "$(_san "$key")" "$pid" "$pane" "$started" "$now" "$state" "$(_san "$cwd")" "$(_san "$proc")" >> "$tmp" ||
    { rm -f "$tmp"; return 1; }
  mv "$tmp" "$REG_FILE" || { rm -f "$tmp"; return 1; }
}

_reg_upsert() {  # _reg_upsert <kind> <key> <pid> <pane> <state> <cwd> <proc>
  lock_or_error || return 1
  _reg_upsert_locked "$@"
  unlock
}

_reg_remove_locked() {  # caller holds lock
  local key="${1:-}" tmp
  [ -n "$key" ] && [ -r "$REG_FILE" ] || return 0
  tmp="$(mktemp "${REG_FILE}.XXXXXX")" || return 1
  awk -F '\t' -v k="$key" 'NF >= 9 && $2 != k' "$REG_FILE" > "$tmp" 2>/dev/null || true
  mv "$tmp" "$REG_FILE" || { rm -f "$tmp"; return 1; }
}

_reg_remove() {  # _reg_remove <key>
  lock_or_error || return 1
  _reg_remove_locked "$1"
  unlock
}

# Drop every mark for a session whose lifecycle has ended.
_drop_session_marks() {  # _drop_session_marks <key>
  [ -n "${1:-}" ] || return 0
  lock_or_error || return 1
  _drop_rows '$4 == k' -v k="$1"
  unlock
}

# Find the tmux pane hosting THIS process (a Claude hook runs as a child of its
# claude): match our controlling tty against pane ttys, else walk our parent
# chain to a pane shell pid. Lets marks land on the real pane even when
# $TMUX_PANE was scrubbed from the environment (agent launchers, job runners).
_resolve_pane_by_proc() {
  have_tmux || return 1
  local map rel
  map="$(tmux list-panes -a -F '#{pane_id} #{pane_pid} #{pane_tty}' 2>/dev/null)"
  [ -n "$map" ] || return 1
  rel="$("$PS_BIN" -axo pid=,ppid=,tty= 2>/dev/null)"
  [ -n "$rel" ] || return 1
  { printf '__PANES__\n%s\n__PS__\n%s\n' "$map" "$rel"; } | awk -v me="$$" '
    function cleantty(t) { sub(/^\/dev\//, "", t); return t }
    $0 == "__PANES__" { mode = 1; next }
    $0 == "__PS__"    { mode = 2; next }
    mode == 1 && $1 != "" { bypid[$2] = $1; bytty[cleantty($3)] = $1; next }
    mode == 2 && $1 != "" { par[$1] = $2; tty[$1] = cleantty($3); next }
    END {
      if (tty[me] != "" && tty[me] != "??" && (tty[me] in bytty)) { print bytty[tty[me]]; exit }
      cur = me
      for (hops = 0; hops < 40 && cur != "" && cur != "0" && cur != "1"; hops++) {
        if (cur in bypid) { print bypid[cur]; exit }
        cur = par[cur]
      }
    }'
}

_resolve_pane_by_cwd() {  # _resolve_pane_by_cwd <cwd>
  have_tmux || return 1
  local cwd="${1:-}" map
  [ -n "$cwd" ] || return 1
  map="$(tmux list-panes -a -F '#{pane_id}'$'\t''#{pane_current_path}'$'\t''#{window_name}'$'\t''#{pane_title}'$'\t''#{pane_current_command}' 2>/dev/null)"
  [ -n "$map" ] || return 1
  printf '%s\n' "$map" | awk -F '\t' -v cwd="$cwd" '
    function score(name, title, cmd, text) {
      text = tolower(name " " title " " cmd)
      return (text ~ /claude/ ? 3 : (text ~ /(ai|agent)/ ? 2 : 1))
    }
    $2 == cwd {
      s = score($3, $4, $5)
      if (s > best) { best = s; pane = $1 }
      hits++
    }
    END {
      if (hits == 1 || best >= 3) print pane
    }'
}

# Rewrite the state file through an awk filter (callers hold the lock).
# Also normalizes legacy 4-field rows and drops dead-pane / expired-bg rows.
_rewrite() {  # _rewrite <awk-filter-body> [extra awk -v args...]
  local body="$1"; shift || true
  local tmp
  tmp="$(mktemp "${STATE_FILE}.XXXXXX")" || return 1
  if ! { [ -r "$STATE_FILE" ] && cat "$STATE_FILE"; :; } |
    awk -F '\t' -v OFS='\t' -v now="$(date +%s)" -v bgttl="$BG_TTL" -v panes="$(_pane_map)" "$@" "$RADAR_LEVEL_AWK"'
      BEGIN {
        n = split(panes, pl, "\001")
        have_map = 0
        for (i = 1; i <= n; i++) { split(pl[i], f, " "); if (f[1] != "") { alive[f[1]] = 1; have_map = 1 } }
      }
      NF < 4 { next }
      {
        pane = $1; epoch = $2; src = $3
        if (NF >= 5) { key = $4; label = $5; title = (NF >= 6 ? $6 : "") }
        else         { key = $1; label = $4; title = "" }          # legacy row
        if (pane == "-") { if (now - epoch > bgttl) next }         # expired bg
        else if (have_map && !(pane in alive)) next                # dead pane
        '"$body"'
        print pane, epoch, src, key, label, title
      }
    ' > "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  mv "$tmp" "$STATE_FILE" || { rm -f "$tmp"; return 1; }
}

_restore_title() {  # _restore_title <pane> <saved_title>
  local pane="$1" saved="$2" cur
  [ "$pane" = "-" ] || [ -z "$pane" ] && return 0
  [ "$(opt @radar-retitle on)" = "off" ] && return 0
  cur="$(tmux display-message -p -t "$pane" '#{pane_title}' 2>/dev/null || true)"
  if [ -z "$saved" ]; then
    saved="$(_san "$(tmux display-message -p -t "$pane" '#{window_name}' 2>/dev/null || true)")"
    [ -n "$saved" ] || saved="$(_san "$(tmux display-message -p -t "$pane" '#{pane_current_command}' 2>/dev/null || true)")"
  fi
  case "$cur" in "⚠ "*|"✓ "*|"! "*|"· "*) tmux select-pane -t "$pane" -T "$saved" 2>/dev/null || true ;; esac
}

_mark_icon() { radar_icon "${1:-}" "${2:-}"; }  # _mark_icon <source> <label>

# Re-apply the status title of every marked pane. Runs under the state lock:
# every other title write (the restore in _drop_rows) holds it too, so a
# focus-clear landing in the middle of a tick can no longer have its restored
# title overwritten from a row it has just dropped. A busy lock skips the
# pass; the next tick converges.
_refresh_titles() {
  have_tmux || return 0
  [ "$(opt @radar-retitle on)" = "off" ] && return 0
  [ -r "$STATE_FILE" ] || return 0
  lock || return 0
  local pane _epoch source _key label _title
  while IFS=$'\t' read -r pane _epoch source _key label _title; do
    [ -n "$pane" ] || continue
    [ "$pane" = "-" ] && continue
    tmux display-message -p -t "$pane" '#{pane_id}' >/dev/null 2>&1 || continue
    tmux select-pane -t "$pane" -T "$(_mark_icon "$source" "$label") ${label}" 2>/dev/null || true
  done < "$STATE_FILE"
  unlock
}

# Restore titles for rows an awk filter is about to drop, then rewrite.
_drop_rows() {  # _drop_rows <awk-condition-marking-rows-to-DROP> [extra -v args...]
  local cond="$1"; shift || true
  if [ -r "$STATE_FILE" ] && [ "$(opt @radar-retitle on)" != "off" ]; then
    local victims pane title
    # same variables _rewrite gives the condition: without `now` an age test
    # selects nothing here and the rows it drops keep their status title
    victims="$(awk -F '\t' -v now="$(date +%s)" "$@" "$RADAR_LEVEL_AWK""NF >= 6 && ($cond) { print \$1 \"\t\" \$6 }" "$STATE_FILE" 2>/dev/null || true)"
    while IFS=$'\t' read -r pane title; do
      [ -n "$pane" ] && _restore_title "$pane" "$title"
    done <<< "$victims"
  fi
  _rewrite "if ($cond) next" "$@"
}

_bar_lower() {  # legacy self-heal: restore a status line raised by an older
  local cur prev   # (pre-inline) version of the notifier; never touch what we didn't set
  prev="$(tmux show-option -gqv @radar-prev-status 2>/dev/null || true)"
  [ -n "$prev" ] || return 0                     # we never raised — not ours
  cur="$(tmux show-option -gv status 2>/dev/null || echo on)"
  if [ "$cur" = "2" ]; then
    tmux set -g status "$prev" >/dev/null 2>&1 || true
  fi                                             # user changed it since: leave it
  tmux set -gu @radar-prev-status >/dev/null 2>&1 || true
}

_refresh_status() {  # redraw every attached client's status line right now
  local c
  tmux list-clients -F '#{client_name}' 2>/dev/null | while IFS= read -r c; do
    [ -n "$c" ] || continue
    tmux refresh-client -S -t "$c" >/dev/null 2>&1 || true
  done
}

# The shortest chip lifetime @radar-bar-ttl gives any level, in seconds; 0
# when every chip stays until handled. Same reading as the chip renderer: one
# number for every level, or level=seconds words over the defaults.
_bar_ttl_min() {
  local v w a=0 d=600 n=600 min=0 t
  v="$(opt @radar-bar-ttl 'action=0 done=600 notice=600')"
  case "$v" in
    ''|*[!0-9]*)
      for w in $(printf '%s' "$v" | tr ',' ' '); do
        case "$w" in
          action=[0-9]*) a="${w#action=}" ;;
          done=[0-9]*)   d="${w#done=}" ;;
          notice=[0-9]*) n="${w#notice=}" ;;
        esac
      done ;;
    *) a="$v"; d="$v"; n="$v" ;;
  esac
  for t in "$a" "$d" "$n"; do
    case "$t" in ''|*[!0-9]*) continue ;; esac
    [ "$t" -gt 0 ] || continue
    { [ "$min" -eq 0 ] || [ "$t" -lt "$min" ]; } && min="$t"
  done
  printf '%s' "$min"
}

# While chips are visible, guarantee a future resync so TTL fade and the
# agent-liveness GC keep running without any event: one tmux-owned sleeper at a
# time (stamp-guarded), never a resident poller. The chip strip itself is pure
# option content, so nothing redraws or forks between resyncs.
_schedule_resync() {
  local barttl delay
  barttl="$(_bar_ttl_min)"
  delay=$((barttl + 2))
  { [ "$barttl" -gt 0 ] && [ "$delay" -lt 30 ]; } || delay=30
  _schedule_tick "$delay" "$STATE_DIR/.resync-at"
}

# --- announce: say once what a write added ------------------------------------
# A mark is written by a hook running beside the agent, and the person it is
# for is usually looking at another pane. After a write, each mark the write
# added is announced once, in two ways:
#   - a toast on every attached client that is not on the marked pane. It is
#     a status-line message (display-message): -C keeps the pane drawing
#     underneath, and a key press reaches the pane and dismisses the toast,
#     so it never takes the keyboard the way a popup would.
#   - @radar-notify-command, with the mark in RADAR_* variables.
# The hook only hands the job to the tmux server (run-shell -b) and returns:
# the agent waits for its hooks, and neither a slow command nor the toasts
# should hold it up, nor should the agent's end of the hook cut them short.
# "Once" holds across hooks that sync at the same moment: each mark is
# claimed with an atomic mkdir, and only the claimant announces it. Only marks
# written in the last 30 seconds qualify, so a restart announces nothing old.
ANNOUNCE=0
ANNOUNCED_DIR="$STATE_DIR/.announced"

_fmt_literal() {  # a string tmux prints as it is when it expands formats
  local h='#' hh='##'
  printf '%s' "${1//"$h"/$hh}"
}

_sh_quote_to() {  # _sh_quote_to <var> <string>: one shell word, single-quoted, without a fork
  local s="$2"
  case "$s" in *"'"*) s="$(printf '%s' "$s" | sed "s/'/'\\\\''/g")" ;; esac
  printf -v "$1" "'%s'" "$s"
}

_announce_later() {  # one tmux call from the hook; the server does the rest
  local dir file notify h='#' hh='##' cmd
  _sh_quote_to dir "$STATE_DIR"
  _sh_quote_to file "$STATE_FILE"
  _sh_quote_to notify "$SCRIPT_DIR/needinput-notify.sh"
  cmd="TMUX_RADAR_STATE_DIR=$dir TMUX_RADAR_NEEDINPUT_FILE=$file $notify announce"
  # run-shell expands its argument as a format before sh reads it
  tmux run-shell -b "${cmd//"$h"/$hh}" 2>/dev/null || true
}

_toast_glyph() {  # _toast_glyph <level>
  case "$1" in action) printf '⚠' ;; done) printf '✓' ;; *) printf '!' ;; esac
}

_toast_format() {  # _toast_format <level> <where> <label>: the chip colours, then the user's message-style
  local style
  case "$1" in
    action) style='#[fg=colour234,bg=colour208,bold]' ;;
    done)   style='#[fg=colour234,bg=colour35,bold]' ;;
    *)      style='#[fg=colour234,bg=colour220,bold]' ;;
  esac
  printf '%s %s #[default] #[bold]%s#[nobold] · %s' \
    "$style" "$(_toast_glyph "$1")" "$(_toast_literal "$2")" "$(_toast_literal "$3")"
}

_toast_literal() {  # display-message also runs its text through strftime: % too is doubled
  local s p='%' pp='%%'
  s="$(_fmt_literal "$1")"
  printf '%s' "${s//"$p"/$pp}"
}

cmd_announce() {  # announce: run by the tmux server after a write
  # run-shell shows any output and any failure on the client: keep both quiet
  exec </dev/null >/dev/null 2>&1
  have_tmux || return 0
  local toast cmd levels dur rows clients epoch level where label pane key source
  local id watched session cname cpane cctl ctty cpid ccols crows cstatus cpos cutf8 shown fmt text
  local nstatus top bottom
  # float: a box drawn in the top-right corner (radar-float.sh); status: a
  # status-line message; off. `on` is float, which is the default.
  toast="$(opt @radar-toast float)"
  case "$toast" in on|float|popup) toast=float ;; status) ;; *) toast=off ;; esac
  cmd="$(opt @radar-notify-command '')"
  [ "$toast" != off ] || [ -n "$cmd" ] || return 0
  rows="$("$SCRIPT_DIR/needinput-toast.sh" fresh 30 2>/dev/null || true)"
  [ -n "$rows" ] || return 0
  mkdir -p "$ANNOUNCED_DIR" 2>/dev/null || return 0
  levels=" $(opt @radar-toast-levels 'action done notice') "
  dur="$(opt @radar-toast-duration 5000)"
  case "$dur" in ''|*[!0-9]*) dur=5000 ;; esac
  if [ "$toast" = float ]; then
    RADAR_UTF8_LOCALE="$(locale -a 2>/dev/null | grep -m1 -xE 'C\.UTF-8|en_US\.UTF-8|C\.utf8|en_US\.utf8' || true)"
    export RADAR_UTF8_LOCALE
  fi
  clients="$(tmux list-clients -F '#{client_name}'$'\t''#{pane_id}'$'\t''#{client_control_mode}'$'\t''#{client_tty}'$'\t''#{client_pid}'$'\t''#{client_width}'$'\t''#{client_height}'$'\t''#{status}'$'\t''#{status-position}'$'\t''#{client_utf8}' 2>/dev/null || true)"
  while IFS=$'\t' read -r epoch level where label pane key source; do
    [ -n "$epoch" ] || continue
    # the label is in the id: two marks of one pane in one second are two
    id="${epoch}_${pane}_${key}_$(printf '%s' "$label" | cksum | cut -d' ' -f1)"
    id="${id//[^A-Za-z0-9._-]/_}"
    mkdir "$ANNOUNCED_DIR/$id" 2>/dev/null || continue   # announced by another write
    shown=0
    case "$levels" in *" $level "*) [ "$toast" = off ] || shown=1 ;; esac
    fmt="$(_toast_format "$level" "$where" "$label")"
    watched=0
    while IFS=$'\t' read -r cname cpane cctl ctty cpid ccols crows cstatus cpos cutf8; do
      # a control-mode client (iTerm2 -CC, an integration) is nobody's screen
      [ -n "$cname" ] && [ "$cctl" != 1 ] || continue
      if [ "$cpane" = "$pane" ]; then watched=1; continue; fi
      [ "$shown" = 1 ] || continue
      if [ "$toast" = status ]; then
        tmux display-message -C -d "$dur" -c "$cname" "$fmt" 2>/dev/null || true
        continue
      fi
      case "$cstatus" in on) nstatus=1 ;; off|'') nstatus=0 ;; *[!0-9]*) nstatus=1 ;; *) nstatus=$cstatus ;; esac
      if [ "$cpos" = top ]; then top=$((nstatus + 1)); bottom=$crows
      else top=1; bottom=$((crows - nstatus)); fi
      "$SCRIPT_DIR/radar-float.sh" "$cname" "$ctty" "$cpid" "$ccols" "$top" "$bottom" "$cutf8" \
        "$level" "$where" "$label" "$dur" "$key" "$STATE_FILE" "$STATE_DIR/.toast-slots" "$pane" &
    done <<< "$clients"
    [ -n "$cmd" ] || continue
    session=""
    [ "$pane" = "-" ] || session="$(tmux display-message -p -t "$pane" '#{session_name}' 2>/dev/null || true)"
    # each command on its own, so a slow one delays neither the next toast
    # nor the next command
    text="$(_toast_glyph "$level") $where · $label"
    ( export RADAR_LEVEL="$level" RADAR_AGENT="$source" RADAR_LABEL="$label" \
        RADAR_WHERE="$where" RADAR_PANE="$pane" RADAR_SESSION="$session" RADAR_KEY="$key" \
        RADAR_WATCHED="$watched" RADAR_TEXT="$text"
      /bin/sh -c "$cmd" || _notify_err "notify command exited $? for $key" ) &
  done <<< "$rows"
  find "$ANNOUNCED_DIR" -mindepth 1 -maxdepth 1 -type d -mmin +10 -exec rmdir {} + 2>/dev/null || true
  wait
  return 0
}

# --- click: a chip or a toast leads to its pane ---------------------------------
# The plugin wraps the first mouse button's root bindings (tmux-radar.tmux):
# a click on a chip, a status range named radar<pane number> (see
# needinput-toast.sh), or on a floating toast jumps to the pane of its mark on
# the client that was clicked. radar- (a paneless chip, "+N") opens the
# picker, where background sessions are. Every other click keeps the binding
# it had.
cmd_click() {  # click <client> <range>
  local client="${1:-}" range="${2:-}" pane cmd
  have_tmux || return 0
  [ -n "$client" ] || return 0
  case "$range" in
    radar-)
      _sh_quote_to cmd "$SCRIPT_DIR/switcher.sh"
      tmux display-popup -c "$client" -E -w "$(opt @radar-popup-width 100%)" \
        -h "$(opt @radar-popup-height 100%)" "$(_fmt_literal "$cmd menu inbox")" 2>/dev/null || true
      return 0 ;;
    radar[0-9]*) pane="%${range#radar}" ;;
    *) return 0 ;;
  esac
  case "${pane#%}" in *[!0-9]*) return 0 ;; esac
  if [ "$(tmux display-message -p -t "$pane" '#{pane_id}' 2>/dev/null || true)" != "$pane" ]; then
    tmux display-message -c "$client" 'tmux-radar: that pane has closed' 2>/dev/null || true
    return 0
  fi
  tmux switch-client -c "$client" -t "$pane" 2>/dev/null || return 0
  [ -x "$SCRIPT_DIR/mru-record.sh" ] && "$SCRIPT_DIR/mru-record.sh" "$pane" >/dev/null 2>&1 || true
}

# Run inside the wrapped MouseDown1Pane binding while a toast is up, so it
# decides whether the click is the binding's own: exit 0 when the click landed
# on a toast (the jump is handed to the server, the binding stops there),
# 1 when it did not (the binding runs as before, mouse event and all). Each
# toast leaves its box in .toast-slots/<client>/<slot>/hit as
# "<column> <row> <width> <pane> <pid>", 1-based terminal cells, three rows
# high; one whose process is gone is no toast.
cmd_toast_click() {  # toast-click <client> <pane_left> <pane_top> <mouse_x> <mouse_y> <status> <status-position> <offset_x> <offset_y>
  local client="${1:-}" pl="${2:-}" pt="${3:-}" mx="${4:-}" my="${5:-}" st="${6:-}" pos="${7:-}" ox="${8:-0}" oy="${9:-0}"
  local col row nstatus f x y w target tpid range notify qc qr
  case "$pl$pt$mx$my$ox$oy" in ''|*[!0-9]*) return 1 ;; esac
  case "$st" in on) nstatus=1 ;; off|'') nstatus=0 ;; *[!0-9]*) nstatus=1 ;; *) nstatus=$st ;; esac
  col=$((pl + mx + 1 - ox)); row=$((pt + my + 1 - oy))
  [ "$pos" != top ] || row=$((row + nstatus))
  for f in "$STATE_DIR/.toast-slots/${client//[^A-Za-z0-9._-]/_}"/*/hit; do
    [ -r "$f" ] || continue
    read -r x y w target tpid < "$f" || continue
    case "$x$y$w$tpid" in ''|*[!0-9]*) continue ;; esac
    kill -0 "$tpid" 2>/dev/null || continue        # a toast killed before it could tidy up
    { [ "$col" -ge "$x" ] && [ "$col" -lt $((x + w)) ] && [ "$row" -ge "$y" ] && [ "$row" -le $((y + 2)) ]; } || continue
    case "$target" in %[0-9]*) range="radar${target#%}" ;; *) range="radar-" ;; esac
    _sh_quote_to notify "$SCRIPT_DIR/needinput-notify.sh"
    _sh_quote_to qc "$client"
    _sh_quote_to qr "$range"
    tmux run-shell -b "$(_fmt_literal "$notify click $qc $qr")" 2>/dev/null || true
    return 0
  done
  return 1
}

# Publish the chips, then hand what the write before this sync added to the
# tmux server to announce.
_sync_bar() {
  have_tmux || return 0
  _publish_chips || true
  [ "$ANNOUNCE" = 1 ] || return 0
  ANNOUNCE=0
  _announce_later
}

# Recompute and publish the chip strip. Chips live INSIDE an existing status
# line — `auto` injects #{E:@radar-chips} into the user's status-right,
# `pinned` renders it on a permanently reserved line 2. The status line COUNT
# is never changed at runtime: toggling `status` resizes every pane and
# SIGWINCHes every full-screen app, which is exactly the flicker the old
# raise/lower design caused. A chip is visible while its mark is off-screen
# AND younger than its level's lifetime in @radar-bar-ttl (by default an
# approval stays until handled, a finished turn for ten minutes); the mark
# itself persists in the AI status view / pane title until cleared.
#
# The same pass publishes @radar-chips-short (one count per level, for narrow
# clients; `auto` picks it below 120 columns) and the level of every window
# with an unread mark as the window option @radar-color (colour208 action,
# colour35 done, colour220 notice), which a window-status-format can use to
# light that window's number. Both follow the chips' rules: off-screen panes,
# per-level lifetime.
_publish_chips() {
  local mode out chips short windows
  mode="$(opt @radar-bar auto)"
  case "$mode" in auto|pinned|off) ;; *) mode=auto ;; esac
  _bar_lower                                     # heal pre-inline leftovers
  out="$("$SCRIPT_DIR/needinput-toast.sh" publish "$mode" 2>/dev/null || true)"
  chips="$(printf '%s\n' "$out" | sed -n 1p)"
  short="$(printf '%s\n' "$out" | sed -n 2p)"
  windows="$(printf '%s\n' "$out" | awk -F '\t' '$1 == "W" { print $2 "\t" $3 }')"
  if [ "$mode" = off ]; then chips=""; short=""; fi
  [ -z "$chips" ] || chips="$chips "
  [ -z "$short" ] || short="$short "
  tmux set -g @radar-chips "$chips" \; set -g @radar-chips-short "$short" >/dev/null 2>&1 || true
  _publish_window_colours "$windows"
  [ -z "$chips$windows" ] || _schedule_resync
  _refresh_status
}

# Bring each window's @radar-color to what the marks say, touching only the
# windows that change: one call to read, one batched call to write.
_publish_window_colours() {  # _publish_window_colours <"@id<TAB>colour" lines>
  local plan op id val
  local -a args=()
  plan="$( { printf '__WANT__\n%s\n__HAVE__\n' "${1:-}"
             tmux list-windows -a -F '#{window_id}'$'\t''#{@radar-color}' 2>/dev/null || true; } |
    awk -F '\t' '
      $0 == "__WANT__" { m = 1; next }
      $0 == "__HAVE__" { m = 2; next }
      m == 1 && $1 != "" { want[$1] = $2; next }
      m == 2 && $1 != "" { have[$1] = $2; seen[$1] = 1 }
      END {
        for (w in want) if ((w in seen) && have[w] != want[w]) print "set\t" w "\t" want[w]
        for (w in seen) if (have[w] != "" && !(w in want)) print "unset\t" w
      }')"
  [ -n "$plan" ] || return 0
  while IFS=$'\t' read -r op id val; do
    [ -n "$id" ] || continue
    [ "${#args[@]}" -eq 0 ] || args+=(";")
    if [ "$op" = set ]; then args+=(set-option -wq -t "$id" @radar-color "$val")
    else args+=(set-option -wqu -t "$id" @radar-color); fi
  done <<< "$plan"
  [ "${#args[@]}" -eq 0 ] || tmux "${args[@]}" >/dev/null 2>&1 || true
  # names on a narrow client are kept for marked windows only
  _winfit_later
}

# Window names are refitted by the tmux server (run-shell -b), like the
# announce job: the hook returns at once, and its end cannot cut the publish
# short. radar-winfit.sh runs one publish at a time.
_winfit_later() {
  local dir fit h='#' hh='##' cmd
  _sh_quote_to dir "$STATE_DIR"
  _sh_quote_to fit "$SCRIPT_DIR/radar-winfit.sh"
  cmd="TMUX_RADAR_STATE_DIR=$dir $fit publish >/dev/null 2>&1 || true"
  tmux run-shell -b "${cmd//"$h"/$hh}" 2>/dev/null || true
}

cmd_mark() {  # cmd_mark <pane|-> <source> <label> [key]
  local pane="${1:-${TMUX_PANE:-}}" source="${2:-tool}" label="${3:-needs input}" key="${4:-}"
  have_tmux || exit 0
  source="$(_san "$source")"
  key="$(_san "$key")"
  label="$(_label "$label")"
  local now saved_title=""
  now="$(date +%s)"

  if [ "$pane" != "-" ]; then
    [ -n "$pane" ] || exit 0
    tmux display-message -p -t "$pane" '#{pane_id}' >/dev/null 2>&1 || exit 0
    [ -n "$key" ] || key="$pane"
    if [ "$(opt @radar-retitle on)" != "off" ]; then
      saved_title="$(_label "$(tmux display-message -p -t "$pane" '#{pane_title}' 2>/dev/null || true)")"
      case "$saved_title" in "⚠ "*|"✓ "*|"! "*|"· "*) saved_title="" ;; esac   # keep original across re-marks
      tmux select-pane -t "$pane" -T "$(_mark_icon "$source" "$label") ${label}" 2>/dev/null || true
    fi
  else
    [ -n "$key" ] || exit 0
  fi

  if ! lock_or_error; then
    # never lose the event: spool it and let a near-term tick replay it
    _spool_row mark "$pane" "$now" "$source" "$key" "$label" "$saved_title"
    return 0
  fi
  # replace any previous mark with the same key or same pane (a pane waits for
  # at most one thing); keep the earliest saved title across re-marks
  local prev_title=""
  prev_title="$(awk -F '\t' -v k="$key" -v p="$pane" \
    'NF >= 6 && ($4 == k || (p != "-" && $1 == p)) && $6 != "" { print $6; exit }' "$STATE_FILE" 2>/dev/null || true)"
  [ -n "$prev_title" ] && saved_title="$prev_title"
  _rewrite 'if (key == delkey || (mp != "-" && pane == mp)) next' -v delkey="$key" -v mp="$pane"
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$pane" "$now" "$source" "$key" "$label" "$saved_title" >> "$STATE_FILE"
  ANNOUNCE=1
  unlock
  _sync_bar
}

cmd_clear_key()  { [ -n "${1:-}" ] || exit 0; lock_or_error || return 1; _drop_rows '$4 == k' -v k="$1"; unlock; _sync_bar; }
cmd_clear_pane() {
  local target="${1:-${TMUX_PANE:-}}" pane="" resolved=""
  [ -n "$target" ] || exit 0
  # ':' is tmux's "current session". An empty #{hook_session_name} produces it
  # and would clear whatever pane is focused now, not the session that changed.
  # '-' is the focus hooks' "no client shows this pane".
  case "$target" in :|-) return 0 ;; esac
  # Restore creates and selects windows; that is topology, not "the user read this".
  _restoring && return 0
  # Hooks may provide a pane, window, or session target. Resolve it once to the
  # currently focused pane, then clear that exact unread item. Never broaden a
  # focus event to every pane in the window.
  if have_tmux; then
    resolved="$(tmux display-message -p -t "$target" '#{pane_id}' 2>/dev/null || true)"
  fi
  case "$resolved" in %*) pane="$resolved" ;; esac
  if [ -z "$pane" ]; then
    case "$target" in %*) pane="$target" ;; *) return 0 ;; esac
  fi
  if ! lock_or_error; then
    # Focus-clear is best-effort: a later real focus or tick retries. Never
    # exit 1 here — tmux run-shell would print `'… clear' returned 1`.
    _schedule_tick 2 "$STATE_DIR/.drain-at"
    return 0
  fi
  _drop_rows '$1 == p' -v p="$pane"
  unlock
  _sync_bar
}

cmd_clear_window() {  # clear marks for every pane inside a window target
  local target="${1:-}"
  [ -n "$target" ] || exit 0
  have_tmux || exit 0
  local panes
  panes="$(tmux list-panes -t "$target" -F '#{pane_id}' 2>/dev/null | tr '\n' '\034')"
  [ -n "$panes" ] || { _sync_bar; return 0; }
  lock_or_error || return 1
  _drop_rows 'index(ps, "\034" $1 "\034") > 0' -v ps=$'\034'"$panes"
  unlock
  _sync_bar
}

cmd_clear_all() { lock_or_error || return 1; _drop_rows '1'; unlock; _sync_bar; }

# tick = prune + liveness GC + bar resync. Liveness, in order of authority:
#   1. registry rows: pid alive AND argv still matching the recorded proc
#      (one ps snapshot for all rows; reused pids don't count as alive)
#   2. pane agent scan (_agent_panes): fallback for marks with no registry row
# Dead registry rows and all of their marks are removed. If both the ps
# snapshot and the pane scan failed we only do the plain prune.
cmd_tick() {
  local snapshot verdicts dead_specs="" dead_keys="" registry_keys="" agents agent_scan="" tmp reg_ok=""
  # replay events that hook processes spooled under lock contention
  _drain_spool
  # finished-turn marks are a review queue, not an archive: past
  # @radar-done-ttl seconds they stop earning attention (0 = keep forever)
  local donettl
  donettl="$(opt @radar-done-ttl 0)"
  case "$donettl" in ''|*[!0-9]*) donettl=0 ;; esac
  if [ "$donettl" -gt 0 ] && [ -r "$STATE_FILE" ]; then
    lock_or_error || return 1
    _drop_rows 'now - $2 > dt && radar_level($3, $5) == "done"' -v dt="$donettl"
    unlock
  fi
  # GC atomic-write temp files orphaned by killed hook processes (mktemp->mv
  # interrupted by a hook timeout), and keep the diagnostics log bounded
  find "$STATE_DIR" -maxdepth 1 \
    \( -name "$(basename "$STATE_FILE").??????" -o -name "$(basename "$REG_FILE").??????" \) \
    -mmin +10 -delete 2>/dev/null || true
  if [ -r "$ERR_LOG" ] && [ "$(wc -l < "$ERR_LOG" 2>/dev/null || echo 0)" -gt 1000 ]; then
    if tmp="$(mktemp "$ERR_LOG.XXXXXX")" 2>/dev/null; then
      if ! tail -n 500 "$ERR_LOG" > "$tmp" || ! mv "$tmp" "$ERR_LOG"; then
        rm -f "$tmp"
      fi
    fi
  fi
  snapshot="$("$PS_BIN" -axo pid=,ppid=,tty=,command= 2>/dev/null || true)"
  agents="$(_agent_panes "$snapshot" || true)"
  case "$agents" in OK$'\001'*) agent_scan=1 ;; esac
  # reg_ok = "the registry answered". Without it (ps failed, or the registry
  # was never created — pre-upgrade, hooks not installed) we must NOT infer
  # death from a missing row: absence of evidence isn't evidence of absence.
  if [ -n "$snapshot" ] && [ -r "$REG_FILE" ]; then
    reg_ok=1
    verdicts="$({ printf '__PS__\n%s\n__REG__\n' "$snapshot"; cat "$REG_FILE"; } |
      LC_ALL=C awk -F '\t' -v agent_panes="${agents#OK}" -v scan_ok="$agent_scan" "$RADAR_MATCH_AWK"'
      function trim(s) { sub(/^[[:space:]]+/, "", s); sub(/[[:space:]]+$/, "", s); return s }
      $0 == "__PS__"  { mode = 1; next }
      $0 == "__REG__" { mode = 2; next }
      mode == 1 && $0 != "" {
        rest = trim($0)
        pid = rest; sub(/[[:space:]].*/, "", pid); sub(/^[^[:space:]]+[[:space:]]+/, "", rest)
        ppid = rest; sub(/[[:space:]].*/, "", ppid); sub(/^[^[:space:]]+[[:space:]]+/, "", rest)
        tty = rest; sub(/[[:space:]].*/, "", tty); sub(/^[^[:space:]]+[[:space:]]+/, "", rest)
        cmd[pid] = rest; next
      }
      mode == 2 && NF >= 9 {
        pid = $3 + 0
        alive = 0
        if (pid <= 0) {
          if (scan_ok == "") { print "U\t" $0; next }
          if (index(agent_panes, "\001" $4 "\001") > 0) alive = 1
        }
        else if ((pid in cmd) && radar_kind(cmd[pid], tolower($9), none) != "") alive = 1
        print (alive ? "L" : "D") "\t" $0
      }')"
    dead_specs="$(printf '%s\n' "$verdicts" | awk -F '\t' '$1 == "D" { print }')"
    if [ -n "$dead_specs" ]; then
      lock_or_error || return 1
      # Revalidate the exact row identity under the lock. A SessionStart may
      # have replaced the same key after the snapshot; key-only deletion would
      # erase that newer live session and its mark.
      dead_keys="$({ printf '__DEAD__\n%s\n__REG__\n' "$dead_specs"; cat "$REG_FILE"; } |
        awk -F '\t' '
          $0 == "__DEAD__" { mode=1; next }
          $0 == "__REG__"  { mode=2; next }
          mode == 1 && $1 == "D" {
            row=$0
            sub(/^D\t/, "", row)
            dead[row]=1
            next
          }
          mode == 2 && NF >= 9 {
            if ($0 in dead) printf "%s\001", $2
          }')"
      if [ -n "$dead_keys" ]; then
        tmp="$(mktemp "${REG_FILE}.XXXXXX")" || { unlock; return 0; }
        awk -F '\t' -v dk="$(printf '\001%s' "$dead_keys")" \
          'NF >= 9 && index(dk, "\001" $2 "\001") == 0' "$REG_FILE" > "$tmp" 2>/dev/null || true
        mv "$tmp" "$REG_FILE"
        _drop_rows 'index(dk, "\001" $4 "\001") > 0' \
          -v dk="$(printf '\001%s' "$dead_keys")"
      fi
      unlock
    fi
  fi
  lock_or_error || return 1
  [ -r "$REG_FILE" ] &&
    registry_keys="$(awk -F '\t' 'NF >= 9 { printf "%s\001", $2 }' "$REG_FILE" 2>/dev/null || true)"
  if [ -n "$agents" ] || [ -n "$registry_keys" ] || [ -n "$reg_ok" ]; then
    # 1) agent-source pane marks with no current registry row whose pane no longer
    #    hosts that agent (TUI closed, shell reused) — pre-registry fallback;
    # 2) paneless agent action/notice marks with no current registry row are stale
    #    (a background session that cannot take input any more). Requires
    #    regok, and only touches agent sources — a `mark - tool ...` from a
    #    user script has no registry row by design and must survive.
    # (`kinds`, not `src`: _rewrite keeps the row's own source in a variable of that name)
    _drop_rows '( $1 != "-" && index(kinds, "\001" $3 "\001") > 0 && index(rk, "\001" $4 "\001") == 0 && ag != "" && index(ag, "\001" $1 "\001") == 0 ) ||
      ( $1 == "-" && regok != "" && index(kinds, "\001" $3 "\001") > 0 && index(rk, "\001" $4 "\001") == 0 )' \
      -v rk="$(printf '\001%s' "$registry_keys")" -v ag="${agents#OK}" \
      -v regok="$reg_ok" -v kinds="$(_agent_sources)"
  else
    _rewrite ''
  fi
  unlock
  _scan_live "$snapshot"
  _refresh_titles
  _sync_bar
}

# Hook-facing tick: never report failure to tmux. Lock miss or a set -e abort
# inside tick becomes a short scheduled retry. Picker still calls cmd_tick
# directly so a stuck lock remains a visible cleanup failure there.
cmd_hook_tick() {
  _restoring && return 0
  ( cmd_tick ) && return 0
  _schedule_tick 2 "$STATE_DIR/.drain-at"
  return 0
}

cmd_restore_begin() {
  have_tmux || return 0
  tmux set-option -g @radar-restoring 1 >/dev/null 2>&1 || true
  return 0
}

cmd_restore_end() {
  have_tmux && tmux set-option -gu @radar-restoring >/dev/null 2>&1 || true
  _schedule_tick 1 "$STATE_DIR/.restore-at"
  _winfit_later                                   # skipped while restoring
  return 0
}
# --- live agent scanner (see file header) ------------------------------------
# Pull-based complement to the push hooks: classify every pane hosting a
# watched agent process as working/stalled/blocked from visible change, adopt
# untracked panes into the registry, heal marks the screen proves stale (two
# post-mark working scans), downgrade contradicted waiting rows, and re-home
# registry rows whose pane belongs to a foreign tmux server.
_scan_live() {  # _scan_live [ps-snapshot] — TTL-guarded; called from cmd_tick
  have_tmux || return 0
  if [ "$(opt @radar-scan on)" = "off" ]; then
    rm -f "$LIVE_FILE" "$LIVE_SAMPLES" 2>/dev/null || true   # no stale badges
    return 0
  fi
  local interval now last snapshot panes sep rows
  interval="$(opt @radar-scan-interval 10)"
  case "$interval" in ''|*[!0-9]*) interval=10 ;; esac
  [ "$interval" -lt 5 ] && interval=5
  now="$(date +%s)"
  last="$(cat "$LIVE_STAMP" 2>/dev/null || printf '0\n')"
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $((now - last)) -lt "$interval" ] && return 0
  # Claim the slot before doing any work: concurrent ticks skip, a crashed
  # scan costs at most one interval of staleness.
  printf '%s\n' "$now" > "$LIVE_STAMP" 2>/dev/null || return 0

  snapshot="${1:-}"
  if [ "$#" -eq 0 ]; then
    snapshot="$("$PS_BIN" -axo pid=,ppid=,tty=,command= 2>/dev/null || true)"
  fi
  [ -n "$snapshot" ] || return 0
  sep=$'\037'
  panes="$(tmux list-panes -a -F "#{pane_id}${sep}#{pane_pid}${sep}#{pane_tty}${sep}#{pane_current_path}${sep}#{pane_title}${sep}#{&&:#{pane_active},#{&&:#{window_active},#{!=:#{session_attached},0}}}" 2>/dev/null)"
  [ -n "$panes" ] || return 0

  # One awk joins panes, ps, previous samples, the last ai-live, marks and
  # registry; emits tagged rows:  A = agent-hosting pane to classify,
  # HEAL = ACTION mark whose pane is already working (candidate, streak
  # checked in the shell loop), REHOME = registry row on a pane this server
  # does not have.
  rows="$({ printf '__PANES__\n%s\n__PS__\n%s\n__SAMPLES__\n' "$panes" "$snapshot"
            [ -r "$LIVE_SAMPLES" ] && cat "$LIVE_SAMPLES"
            printf '__OLDLIVE__\n'
            [ -r "$LIVE_FILE" ] && cat "$LIVE_FILE"
            printf '__MARKS__\n'
            [ -r "$STATE_FILE" ] && cat "$STATE_FILE"
            printf '__REG__\n'
            [ -r "$REG_FILE" ] && cat "$REG_FILE"
            printf '__END__\n'
          } | LC_ALL=C awk -F '\t' -v sep="$sep" -v cmds="$(_watched_commands)" "$RADAR_MATCH_AWK"'
    function cleantty(t) { sub(/^\/dev\//, "", t); return t }
    function clean(s) { gsub(/[[:cntrl:]]/, " ", s); gsub(/[[:space:]][[:space:]]+/, " ", s)
                        sub(/^ /, "", s); sub(/ $/, "", s); return s }
    function pane_of(pid,    cur, hops) {
      if (ptty[pid] != "" && ptty[pid] != "??" && (ptty[pid] in bytty)) return bytty[ptty[pid]]
      cur = pid
      for (hops = 0; hops < 80 && cur != "" && cur != "0"; hops++) {
        if (cur in bypid) return bypid[cur]
        cur = par[cur]
      }
      return ""
    }
    function unvis_sep(s,    i) {
      sub(/\r$/, "", s)
      while ((i = index(s, "\\037")) > 0)
        s = substr(s, 1, i - 1) sep substr(s, i + 4)
      while ((i = index(s, "\\x1f")) > 0)
        s = substr(s, 1, i - 1) sep substr(s, i + 4)
      while ((i = index(s, "\\x1F")) > 0)
        s = substr(s, 1, i - 1) sep substr(s, i + 4)
      return s
    }
    BEGIN { m = split(tolower(cmds), raw, /[[:space:],:]+/); for (i = 1; i <= m; i++) if (raw[i] != "") want[raw[i]] = 1 }
    $0 == "__PANES__"   { mode = 1; next }
    $0 == "__PS__"      { mode = 2; next }
    $0 == "__SAMPLES__" { mode = 3; next }
    $0 == "__OLDLIVE__" { mode = 6; next }
    $0 == "__MARKS__"   { mode = 4; next }
    $0 == "__REG__"     { mode = 5; next }
    $0 == "__END__"     { mode = 0; next }
    mode == 1 {
      # Raw 0x1F (macOS) or vis-escaped \037/\x1f (Linux, WSL, some Windows tmux)
      split(unvis_sep($0), f, sep)
      if (f[1] == "") next
      bypid[f[2]] = f[1]; bytty[cleantty(f[3])] = f[1]; livepane[f[1]] = 1
      ppath[f[1]] = f[4]; ptitle[f[1]] = clean(f[5]); ponscreen[f[1]] = f[6]
      # our own retitle (or one from the user) carries no state signal; strip
      # the status prefix so marks being set/cleared never flip the activity hash
      sub(/^(⚠|✓|!|·) /, "", ptitle[f[1]])
      next
    }
    mode == 2 && $1 != "" {
      rest = $0; sub(/^[[:space:]]+/, "", rest)
      pid = rest; sub(/[[:space:]].*/, "", pid); sub(/^[^[:space:]]+[[:space:]]+/, "", rest)
      ppid = rest; sub(/[[:space:]].*/, "", ppid); sub(/^[^[:space:]]+[[:space:]]+/, "", rest)
      tty = rest; sub(/[[:space:]].*/, "", tty); sub(/^[^[:space:]]+[[:space:]]+/, "", rest)
      par[pid] = ppid; ptty[pid] = cleantty(tty)
      k = radar_kind(rest, "", want)
      if (k != "") {
        akind[pid] = k; atty[pid] = cleantty(tty)
        aproc[pid] = radar_proc(rest, k)
        ateam[pid] = (k == "claude") ? radar_teammate(rest) : 0
      }
      next
    }
    mode == 3 && NF >= 4 {
      pth[$1] = $2; psh[$1] = $3; pstreak[$1] = $4 + 0
      phstreak[$1] = (NF >= 5 ? $5 + 0 : 0); phepoch[$1] = (NF >= 6 ? $6 + 0 : 0)
      phkey[$1] = (NF >= 7 ? $7 : "-")
      next
    }
    mode == 6 && NF >= 3 { oldstate[$1] = $3; next }
    mode == 4 && NF >= 5 {
      markseen[$1] = 1
      # a marked pane is titled with the glyph and label of its mark
      mlabel[$1] = clean($5)
      # only agent-sourced marks are eligible for activity-based healing; a
      # mark written through the public API by a user script is their contract
      if (($3 in want) || $3 == "ai") {
        markkey[$1] = $4; markepoch[$1] = $2 + 0
      }
      next
    }
    mode == 5 && NF >= 9 {
      if ($4 != "-") {
        anyclaim[$4] = 1
        if ($2 !~ /^p:/) {
          hookown[$4] = 1
          # the session that owns the pane: its newest hook-claimed row
          if (!($4 in ownepoch) || ($6 + 0) >= ownepoch[$4]) { ownepoch[$4] = $6 + 0; ownkey[$4] = $2; ownkind[$4] = $1 }
        }
        if (!($4 in livepane)) print "REHOME\t" $2 "\t-"
        else if (($3 + 0) > 0) { nr++; regkey[nr] = $2; regpane[nr] = $4; regpid[nr] = $3 + 0 }
      } else if (($3 + 0) > 0) {
        nl++; lkey[nl] = $2; lpid[nl] = $3 + 0; lkind[nl] = $1; lepoch[nl] = $6 + 0
      }
      if (($3 + 0) > 0) regpid_seen[$3] = 1
      if ($7 == "waiting" && $4 != "-") waitkey[$4] = $2
      next
    }
    END {
      for (pid in akind) {
        pane = pane_of(pid)
        if (pane == "") continue
        # One pane gets one row: a process sitting on the pane tty beats a
        # parent-chain match, and the binary whose basename IS the kind beats
        # a launcher/helper that merely carries it as a path component.
        score = (atty[pid] != "" && (atty[pid] in bytty) && bytty[atty[pid]] == pane ? 2 : 0) + (tolower(aproc[pid]) == akind[pid] ? 1 : 0)
        if (!(pane in bestscore) || score > bestscore[pane] || (score == bestscore[pane] && pid + 0 < bestpid[pane] + 0)) {
          bestscore[pane] = score; bestpid[pane] = pid
        }
      }
      # A paneless row whose pid is the very agent this scan found in a pane
      # belongs to that pane. Pane and row get split when another tmux server
      # scans this state (before state was kept per server), and an idle
      # session sends no event that would rejoin them; until then the pane
      # sits on the screen-change floor and its idle agent reads as finished.
      # Only the pane agent itself proves it: an agent process of the row kind,
      # on the pane tty itself, chosen as the agent of that pane. Another
      # process on the same tty, or an ancestry match, does not.
      for (i = 1; i <= nl; i++) {
        rp = lpid[i] ""
        if (!(rp in akind) || akind[rp] != lkind[i]) continue
        if (atty[rp] == "" || !(atty[rp] in bytty)) continue
        po = bytty[atty[rp]]
        if (!(po in bestpid) || bestpid[po] "" != rp) continue
        print "REHOME\t" lkey[i] "\t" po
        anyclaim[po] = 1
        if (lkey[i] !~ /^p:/) {
          hookown[po] = 1
          if (!(po in ownepoch) || lepoch[i] >= ownepoch[po]) { ownepoch[po] = lepoch[i]; ownkey[po] = lkey[i]; ownkind[po] = lkind[i] }
        }
      }
      # tty/ancestry coherence, two tiers:
      # - the recorded pane hosts no live agent process, and the pid provably
      #   lives on a real tty elsewhere (foreign server, daemon pty): the pane
      #   claim is dead; re-home to the pane of that pid here, or paneless.
      # - the pid provably sits on a DIFFERENT live pane: always correct it.
      # A pid without a tty ("??") proves nothing either way; trust the hook.
      for (i = 1; i <= nr; i++) {
        rp = regpid[i]; po = ""
        if ((rp in ptty) && ptty[rp] != "" && ptty[rp] != "??") {
          po = (ptty[rp] in bytty) ? bytty[ptty[rp]] : "-"
          if ((regpane[i] in bestpid) && po == "-") po = ""   # pane is agent-live; an off-server tty alone does not disprove it
        } else if (rp in par) {
          po = pane_of(rp)                                    # ancestry-only, and only a different live pane corrects
        }
        if (po != "" && po != regpane[i]) {
          print "REHOME\t" regkey[i] "\t" po
          print "DROPKEY\t" regkey[i]        # marks targeted the wrong pane
        }
      }
      for (pane in bestpid) {
        pid = bestpid[pane]
        # claimed: 2 = a hook-owned (s:) session row holds this pane, 1 = only
        # scanner-adopted (p:) rows or a pid match, 0 = untracked
        claimed = (pane in hookown) ? 2 : (((pane in anyclaim) || (pid in regpid_seen)) ? 1 : 0)
        # empty fields collapse under IFS=tab reads; "-" marks "no value"
        t = ptitle[pane]; if (t == "") t = "-"
        # The activity hash reads the first 150 bytes of the title: a mark
        # saves at most 200 characters of the title it replaces, so the title
        # put back when the mark goes always matches there. While the pane
        # shows the title of its mark (mt), the scan carries the previous hash:
        # setting or clearing a mark never looks like the agent doing something.
        ht = substr(t, 1, 150)
        mt = ((pane in mlabel) && ptitle[pane] == mlabel[pane]) ? 1 : 0
        prev = (pane in oldstate ? oldstate[pane] : "-")
        mk = (pane in markkey) ? markkey[pane] : "-"
        me = (pane in markepoch) ? markepoch[pane] : 0
        print "A\t" pane "\t" akind[pid] "\t" pid "\t" aproc[pid] "\t" clean(ppath[pane]) "\t" t "\t" \
              (pane in pth ? pth[pane] : "-") "\t" (pane in psh ? psh[pane] : "-") "\t" (pane in pstreak ? pstreak[pane] : 0) "\t" \
              (pane in phstreak ? phstreak[pane] : 0) "\t" (pane in phepoch ? phepoch[pane] : 0) "\t" \
              claimed "\t" prev "\t" ponscreen[pane] "\t" ((pane in markseen) ? 1 : 0) "\t" mk "\t" me "\t" \
              ((pane in ownkey) ? ownkey[pane] : "-") "\t" ((pane in ownkind) ? ownkind[pane] : "-") "\t" (ateam[pid] + 0) "\t" (pane in phkey ? phkey[pane] : "-") "\t" ht "\t" mt
      }
      for (p in waitkey)   print "DOWN\t" p "\t" waitkey[p]
    }')"

  local pane kind apid aproc path title pth psh pstreak phstreak phepoch claimed prev onscreen hasmark mkey mepoch okey okind team phkey htitle mtitle
  local live_rows="" sample_rows="" adopt_rows="" heal_keys="" down_keys="" rehome_spec="" rehome_drop="" working2="" synth_rows=""
  local th sh screen state observed streak hstreak tag key kn skey synth s_pane s_kind s_label s_key
  while IFS=$'\t' read -r tag pane rest; do
    case "$tag" in
      REHOME) rehome_spec="${rehome_spec}${pane}=${rest:-}"$'\001'; continue ;;  # pane=key, rest=new pane
      DROPKEY) rehome_drop="${rehome_drop}${pane}"$'\001'; continue ;;           # pane holds the mark key
      A) ;;
      *) continue ;;                                                    # DOWN resolved below
    esac
    IFS=$'\t' read -r kind apid aproc path title pth psh pstreak phstreak phepoch claimed prev onscreen hasmark mkey mepoch okey okind team phkey htitle mtitle <<< "$rest"
    [ "$title" = "-" ] && title=""
    [ "$pth" = "-" ] && pth=""
    [ "$psh" = "-" ] && psh=""
    [ "$htitle" = "-" ] && htitle=""
    if [ "$mtitle" = 1 ] && [ -n "$pth" ]; then
      th="$pth"
    else
      th="$(printf '%s' "$htitle" | cksum)"; th="${th%% *}"
    fi
    # One capture per agent pane per scan: cheap at scan cadence, and the
    # working/stalled verdict stays exact even across title-only changes.
    screen="$(tmux capture-pane -p -t "$pane" 2>/dev/null || true)"
    sh="$(printf '%s' "$screen" | cksum)"; sh="${sh%% *}"
    observed=1
    case "$title" in
      # Codex animates an attention marker into its native title while blocked
      # on approval; change detection alone would read it as working. Cursor
      # titles the pane "<task> - 🔐 Waiting for confirmation" when
      # display.showStatusIndicators is on in ~/.cursor/cli-config.json.
      *"Action Required"*|*"action required"*|*"Needs Approval"*|*"needs approval"*|*"Waiting for confirmation"*)
        state=blocked ;;
      *)
        if [ "$kind" = codex ]; then
          # Codex says it is busy in one line above its prompt, "• Working
          # (12s • esc to interrupt)", where a reasoning header can stand in
          # for "Working" and a narrow pane cuts the hint short. The rest of
          # an idle Codex screen changes too: quota warnings arrive in every
          # open session as the account's shared 5-hour window fills, the
          # usage footer ticks, a draft gets typed, and radar's own
          # retitling moves the title. Only that line counts, looked for at
          # the bottom of the screen so a conversation quoting it does not.
          if printf '%s\n' "$screen" | awk 'NF { l[++n] = $0 } END { for (i = (n > 15 ? n - 14 : 1); i <= n; i++) print l[i] }' |
            grep -Eq 'esc to interrupt|(^|[[:space:]])Working \([0-9]+[smh]|\(([0-9]+h )?([0-9]+m )?[0-9]+s •'; then
            state=working
          else
            state=stalled
          fi
        elif [ -z "$psh" ]; then
          # The first sample of a pane (new pane, lost samples) is a baseline.
          # It shows as working, but no change has been seen, so it starts no
          # streak: no healing, no downgrade, and no "finished" on the next
          # scan for an agent that never did anything.
          state=working; observed=0
        elif { [ -n "$pth" ] && [ "$th" != "$pth" ]; } || [ "$sh" != "$psh" ]; then
          state=working
        else
          state=stalled
        fi
        ;;
    esac
    streak=0
    [ "$state" = working ] && [ "$observed" = 1 ] && streak=$((pstreak + 1))
    [ "$streak" -ge 2 ] && working2="${working2}${pane} "
    # Post-mark healing: an agent mark is dropped once the pane has been seen
    # working in two scans SINCE the mark was written. A freshly rendered
    # permission prompt explains one screen change, never two in a row, so a
    # genuine "needs you" never heals under the user. The count belongs to one
    # mark, its key and its second: a new mark written in the same second as
    # the one it replaces starts again from zero.
    hstreak=0
    if [ "$mkey" != "-" ]; then
      [ "$mepoch" = "$phepoch" ] && [ "$mkey" = "$phkey" ] && hstreak="$phstreak"
      [ "$state" = working ] && [ "$observed" = 1 ] && hstreak=$((hstreak + 1))
      if [ "$hstreak" -ge 2 ]; then
        heal_keys="${heal_keys}${mkey}"$'\001'
        hasmark=0
      fi
    fi
    live_rows="${live_rows}${pane}"$'\t'"${kind}"$'\t'"${state}"$'\t'"$(_san "$title")"$'\t'"${now}"$'\n'
    sample_rows="${sample_rows}${pane}"$'\t'"${th}"$'\t'"${sh}"$'\t'"${streak}"$'\t'"${hstreak}"$'\t'"${mepoch}"$'\t'"${mkey}"$'\n'
    if [ "$claimed" = 0 ]; then
      adopt_rows="${adopt_rows}${kind}"$'\t'"p:${apid}"$'\t'"${apid}"$'\t'"${pane}"$'\t'"${now}"$'\t'"${now}"$'\t'"${state}"$'\t'"$(_san "$path")"$'\t'"$(_san "$aproc")"$'\n'
      claimed=1   # adopted now: event synthesis below applies from this scan on
    fi
    # Hookless panes produce no events of their own. An observed transition
    # into blocked, or from working into stalled, IS the event: synthesize it
    # once, off-screen only, never over an existing unread mark. A pane whose
    # own session reports natively is left to its hooks: there every real
    # transition arrives as an event, and what the screen adds is redraw (a
    # resize, a banner) read as work. Where a hook-owned pane still needs the
    # floor, the mark carries the session key so native events clear it.
    skey="p:${apid}"; synth=1
    if [ "$claimed" = 2 ] && [ "$okind" = "$kind" ] && [ "$okey" != "-" ]; then
      skey="$okey"
      _native_events "$kind" "$okey" && synth=0
    fi
    if [ "$synth" = 1 ] && [ "$claimed" -ge 1 ] && [ "$onscreen" = 0 ] && [ "$hasmark" = 0 ]; then
      kn="$(_agent_display_name "$kind")"
      if [ "$state" = blocked ] && [ "$prev" != blocked ]; then
        synth_rows="${synth_rows}${pane}"$'\t'"${kind}"$'\t'"${kn} needs approval (scan)"$'\t'"${skey}"$'\n'
      elif [ "$state" = stalled ] && [ "$prev" = working ] && [ "$pstreak" -ge 1 ] && [ "$team" != 1 ]; then
        synth_rows="${synth_rows}${pane}"$'\t'"${kind}"$'\t'"${kn} finished — your turn (scan)"$'\t'"${skey}"$'\n'
      fi
    fi
    [ -n "${TMUX_RADAR_SCAN_DEBUG:-}" ] && printf 'SCANDBG %s claimed=%s onscreen=%s hasmark=%s prev=%s state=%s synth=%s\n' "$pane" "$claimed" "$onscreen" "$hasmark" "$prev" "$state" "${#synth_rows}" >&2
  done <<< "$rows"

  # Registry rows whose waiting claim the screen contradicts (agent working
  # across two consecutive scans) are downgraded to working.
  while IFS=$'\t' read -r tag pane key; do
    [ "$tag" = "DOWN" ] || continue
    [ -n "$key" ] || continue
    case " $working2" in
      *" ${pane} "*) ;;
      *) continue ;;
    esac
    down_keys="${down_keys}${key}"$'\001'
  done <<< "$rows"

  # Publish ai-live + samples atomically (single writer via the stamp).
  local tmp
  tmp="$(mktemp "${LIVE_FILE}.XXXXXX")" && printf '%s' "$live_rows" > "$tmp" && mv "$tmp" "$LIVE_FILE"
  tmp="$(mktemp "${LIVE_SAMPLES}.XXXXXX")" && printf '%s' "$sample_rows" > "$tmp" && mv "$tmp" "$LIVE_SAMPLES"

  # Synthesized transition events are independent of registry/mark commits:
  # cmd_mark re-locks, validates the pane, retitles, and republishes per event.
  if [ -n "$synth_rows" ] && [ "$(opt @radar-needinput on)" = "on" ]; then
    printf '%s' "$synth_rows" | while IFS=$'\t' read -r s_pane s_kind s_label s_key; do
      [ -n "$s_pane" ] && cmd_mark "$s_pane" "$s_kind" "$s_label" "$s_key"
    done
  fi

  [ -n "$heal_keys" ] || [ -n "$down_keys" ] || [ -n "$adopt_rows" ] || [ -n "$rehome_spec" ] || return 0
  lock_or_error || return 0
  # heal_keys: marks the screen outlived; rehome_drop: marks that pointed at a
  # pane their session never lived in
  if [ -n "$heal_keys" ] || [ -n "$rehome_drop" ]; then
    _drop_rows 'index(hk, "\001" $4 "\001") > 0' -v hk=$'\001'"$heal_keys$rehome_drop"
  fi
  if [ -n "$down_keys" ] || [ -n "$rehome_spec" ] || [ -n "$adopt_rows" ]; then
    tmp="$(mktemp "${REG_FILE}.XXXXXX")" || { unlock; return 0; }
    { if [ -r "$REG_FILE" ]; then
        awk -F '\t' -v OFS='\t' -v down=$'\001'"$down_keys" -v spec=$'\001'"$rehome_spec" 'NF >= 9 {
          if (down != "\001" && $7 == "waiting" && index(down, "\001" $2 "\001") > 0) $7 = "working"
          if (spec != "\001" && index(spec, "\001" $2 "=") > 0) {
            tail = substr(spec, index(spec, "\001" $2 "=") + length($2) + 2)
            sub(/\001.*/, "", tail)
            $4 = tail
          }
          print
        }' "$REG_FILE"
      fi
      printf '%s' "$adopt_rows"
    } > "$tmp" 2>/dev/null && mv "$tmp" "$REG_FILE" || rm -f "$tmp"
  fi
  unlock
}

# Extract a JSON string field (jq if present, else sed best-effort).
_json_field() {
  local field="$1" json="$2"
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$json" | jq -r --arg f "$field" '.[$f] // empty' 2>/dev/null || true
  else
    printf '%s' "$json" | sed -n "s/.*\"$field\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -1
  fi
}

# Like _json_field but tolerant of unquoted values (numbers: pid fields).
_json_field_any() {
  local field="$1" json="$2"
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$json" | jq -r --arg f "$field" '.[$f] // empty | tostring' 2>/dev/null || true
  else
    printf '%s' "$json" | sed -n "s/.*\"$field\"[[:space:]]*:[[:space:]]*\"\{0,1\}\([^\",}]*\)\"\{0,1\}.*/\1/p" | head -1
  fi
}

# --- hook adapter: one reader for every agent that speaks Claude's dialect -------
# Claude Code's hook schema is the common tongue of agent CLIs. Grok and Droid
# copy it (Grok with camelCase fields beside the snake_case ones), Cursor,
# Gemini and Auggie keep its shape under event names of their own, and Grok
# runs Claude's very hooks out of ~/.claude/settings.json. So a hook that
# radar installed for Claude may be fired by another agent, and the payload
# alone does not say by whom. The adapter therefore
#   - rewrites the payload into Claude's field names (_hook_normalize),
#   - reads the agent that fired it off the process tree (_hook_open),
#   - and only then decides what the event means.
# The claude-* subcommands name the event themselves, which is how Claude's own
# settings wire them. `hook [kind]` takes it from the payload.
HOOK_KIND=claude    # the agent that fired this hook
HOOK_NAME=Claude    # its name in a label
HOOK_JSON=""        # the payload, in Claude's field names

_hook_normalize() {  # _hook_normalize <json>
  command -v jq >/dev/null 2>&1 || { printf '%s' "${1:-}"; return 0; }
  printf '%s' "${1:-}" | jq -c '
    def snake: gsub("(?<u>[A-Z])"; "_" + (.u | ascii_downcase));
    (if type == "object" then . else {} end) as $in
    # a snake_case key the agent sent itself wins over one derived here
    | ($in | to_entries | map(.key |= snake) | from_entries)
      + ($in | with_entries(select(.key | test("[A-Z]") | not)))
    | .session_id = (.session_id // .conversation_id // .thread_id)
    | .cwd = (.cwd // .workspace_root // ((.workspace_roots // [])[0]?))
    | .last_assistant_message = (.last_assistant_message // .prompt_response)
    | with_entries(select(.value != null))
  ' 2>/dev/null || printf '%s' "${1:-}"
}

_hook_field()     { _json_field "$1" "$HOOK_JSON"; }
_hook_field_any() { _json_field_any "$1" "$HOOK_JSON"; }

# An unattended Claude run (claude -p, the Agent SDK) has nobody at its prompt:
# a program reads its output. Claude Code says which kind of session a hook
# belongs to in the hook environment: CLAUDE_CODE_SESSION_ATTENDED, and an
# sdk-* CLAUDE_CODE_ENTRYPOINT on versions that predate it. Background jobs
# are unattended too, but they are supervised sessions with paneless marks.
# Only a hook Claude itself fired may be judged by these variables: inside
# another agent they are the leftovers of whatever Claude session started it.
_claude_unattended() {
  [ -z "${CLAUDE_JOB_DIR:-}" ] || return 1
  case "${CLAUDE_CODE_SESSION_KIND:-}" in bg|daemon|daemon-worker) return 1 ;; esac
  case "${CLAUDE_CODE_SESSION_ATTENDED:-}" in
    0) return 0 ;;
    1) return 1 ;;
  esac
  case "${CLAUDE_CODE_ENTRYPOINT:-}" in sdk-*) return 0 ;; esac
  return 1
}

# Reads the payload and names the agent. With a hint (a hook installed in that
# agent's own config) the agent is known and the tree only says whether it is
# nested. Without one the nearest watched agent above the hook fired it. When
# the tree shows nobody, the payload may still name its sender: Cursor stamps
# cursor_version on every event, and its desktop app, which runs the same hook
# files, lives in no pane. Claude is the answer otherwise.
_hook_open() {  # _hook_open [kind-hint]
  local hint
  hint="$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')"
  HOOK_JSON="$(_hook_normalize "$(cat 2>/dev/null || true)")"
  if [ -n "$hint" ]; then
    _agent_kind_valid "$hint" || { echo "hook: invalid agent kind" >&2; exit 1; }
    _agent_identify "$hint"
    if [ -z "$AGENT_PID" ]; then
      # Another agent fired a hook written for this one: it reads that config
      # (Grok loads ~/.cursor/hooks.json), or the hinted agent runs nested in
      # it in a shape the matcher misses. Either way the agent in the tree
      # reports through hooks of its own.
      _agent_identify '*'
      [ -z "$AGENT_PID" ] || exit 0
    fi
    HOOK_KIND="$hint"
  else
    _agent_identify '*'
    HOOK_KIND="${AGENT_KIND:-}"
    if [ -z "$HOOK_KIND" ]; then
      HOOK_KIND=claude
      [ -z "$(_hook_field cursor_version)" ] || HOOK_KIND=cursor-agent
    fi
  fi
  HOOK_NAME="$(_agent_display_name "$HOOK_KIND")"
  if [ "$HOOK_KIND" = claude ] && _claude_unattended; then exit 0; fi
  return 0
}

# Where the event belongs: sets PANE / KEY / WHERE, and leaves when it belongs
# nowhere. An interactive TUI sits in $TMUX_PANE. A Claude background session
# (dashboard, cloud, job: $CLAUDE_JOB_DIR set or $TMUX_PANE unset) gets a
# paneless mark keyed by session id and labelled with its project. A run that
# claims a pane from inside another agent reports nothing (_nested_run), and
# only Claude has background sessions a person supervises.
_hook_target() {
  _hook_locate
  if [ "$PANE" != "-" ] && [ "$AGENT_NESTED" = 1 ]; then exit 0; fi
  if [ "$PANE" = "-" ] && [ "$HOOK_KIND" != claude ]; then exit 0; fi
  return 0
}

_hook_locate() {
  local sid cwd ignore p
  sid="$(_hook_field session_id)"
  cwd="$(_hook_field cwd)"
  KEY=""; [ -n "$sid" ] && KEY="s:${sid}"
  WHERE=""; [ -n "$cwd" ] && WHERE="$(basename "$cwd")"
  if [ -n "${CLAUDE_JOB_DIR:-}" ] || [ -z "${TMUX_PANE:-}" ]; then
    # No $TMUX_PANE — but the session may still live in a pane (env-scrubbed
    # launcher, agent runner forked from a pane's claude). Resolve through our
    # own tty / process ancestry before falling back to a paneless mark, so the
    # mark is jumpable instead of a bare "session id + name" row.
    p="$(_resolve_pane_by_proc || true)"
    # The cwd guess is only for Claude hooks with NO controlling terminal
    # (daemons, job runners). A hook that owns a tty we cannot place runs on a
    # foreign tmux server (teammate swarms), and another agent's hook with no
    # pane comes from a desktop app: guessing by cwd would pin the event on an
    # unrelated pane that merely shares the directory.
    if [ -z "$p" ] && [ -n "$cwd" ] && [ "$HOOK_KIND" = claude ]; then
      local mytty
      mytty="$("$PS_BIN" -o tty= -p $$ 2>/dev/null || true)"
      mytty="$(printf '%s' "$mytty" | tr -d '[:space:]')"
      if [ "$mytty" = "??" ] || [ -z "$mytty" ]; then
        p="$(_resolve_pane_by_cwd "$cwd" || true)"
      fi
    fi
    if [ -n "$p" ]; then PANE="$p"; return 0; fi
    PANE="-"
    [ -n "$KEY" ] || KEY="bg:${WHERE:-unknown}"
    # plugin-internal background sessions (claude-mem observers, SDK helpers,
    # ...) live under these path prefixes — pure noise, don't track them
    ignore="$(opt @radar-claude-bg-ignore "$HOME/.claude:$HOME/.claude-mem")"
    if [ -n "$cwd" ] && [ -n "$ignore" ]; then
      IFS=':' read -ra _pfx <<< "$ignore"
      for p in "${_pfx[@]}"; do
        [ -n "$p" ] || continue
        case "$cwd" in "$p"*) exit 0 ;; esac
      done
    fi
  else
    PANE="$TMUX_PANE"
    # A pane id inherited from a FOREIGN tmux server (Claude teammate swarms
    # run under `tmux -L claude-swarm-*`) does not exist here; never record a
    # destination this server cannot switch to. Re-resolve, else paneless.
    if ! tmux display-message -p -t "$PANE" '#{pane_id}' >/dev/null 2>&1; then
      p="$(_resolve_pane_by_proc || true)"
      if [ -z "$p" ] && [ -n "$cwd" ]; then p="$(_resolve_pane_by_cwd "$cwd" || true)"; fi
      if [ -n "$p" ]; then PANE="$p"; else PANE="-"; fi
    fi
  fi
}

_hook_adopt() {  # _hook_adopt <state>: registry upsert for this event
  [ -n "${KEY:-}" ] || return 0
  _reg_upsert "$HOOK_KIND" "$KEY" "${AGENT_PID:-0}" "${PANE:--}" "$1" "$(_hook_field cwd)" "$AGENT_PROC"
}

_hook_mark() {  # _hook_mark <what happened>: "needs approval: Bash", "finished — your turn"
  local msg="$1"
  if [ "$PANE" = "-" ]; then
    [ "$(opt @radar-claude-bg on)" = "on" ] || exit 0
    msg="${HOOK_NAME}·${WHERE:-bg}: ${msg}"
  else
    msg="${HOOK_NAME} ${msg}"
  fi
  [ "$(opt @radar-needinput on)" = "on" ] || exit 0
  cmd_mark "$PANE" "$HOOK_KIND" "$msg" "$KEY"
}

_reg_state() {  # _reg_state <key>: the recorded state of one session
  awk -F '\t' -v k="${1:-}" 'NF >= 9 && $2 == k { print $7; exit }' "$REG_FILE" 2>/dev/null || true
}

# A stop is the user's turn only when nothing will resume the session. Agent
# work still in flight (a subagent, a workflow) reports back and wakes it. A
# scheduled wakeup pauses only the turn the schedule started (state `woken`,
# set when the prompt arrived): a turn the user started is finished even while
# a loop is armed. A background shell decides nothing, since a dev server
# never exits.
_hook_paused() {  # _hook_paused <registry state at stop>
  command -v jq >/dev/null 2>&1 || return 1
  printf '%s' "$HOOK_JSON" | jq -e --arg state "${1:-}" '
    ([(.background_tasks // [])[]? | select(.type == "subagent" or .type == "workflow")] | length > 0)
    or ($state == "woken" and ((.session_crons // []) | length > 0))
  ' >/dev/null 2>&1
}

# The first line of prose in the last assistant message, past headings and
# code fences, at most 60 characters. jq slices by code point, so a cut never
# splits a multibyte character whatever locale the hook runs under.
_hook_summary() {
  command -v jq >/dev/null 2>&1 || return 0
  _san "$(printf '%s' "$HOOK_JSON" | jq -r '
    def heading: test("^\\s*#") or test("^\\s*\\*\\*[^*]+\\*\\*:?\\s*$");
    (.last_assistant_message // "")
    | if type == "string" then . else "" end
    | split("\n")
    | map(select(test("\\S") and (test("^\\s*```") | not)))
    | ((map(select(heading | not)) | .[0]) // .[0] // "")
    | gsub("^[\\s#>*`-]+"; "") | gsub("[\\s*`:]+$"; "")
    | if length > 60 then .[0:59] + "…" else . end
  ' 2>/dev/null || true)"
}

# The session is working again: record it and drop what it was marked with.
_hook_resume() {  # _hook_resume [state]; call _hook_target first
  _hook_adopt "${1:-working}"
  if [ -n "$KEY" ] && [ "${KEY#s:}" != "$KEY" ]; then cmd_clear_key "$KEY"
  elif [ "$PANE" != "-" ] && [ -n "$PANE" ]; then cmd_clear_pane "$PANE"
  fi
}

_hook_start() {  # a session began: adopt it, drop what its previous life asked
  _hook_target
  [ -n "${KEY:-}" ] || exit 0
  _hook_adopt working
  _drop_session_marks "$KEY"
  _sync_bar
}

_hook_prompt() {  # a prompt was submitted
  local state=working
  # a prompt the schedule submitted starts a turn nobody is waiting on
  case "$(_hook_field source)" in
    loop_wakeup|schedule_wakeup) state=woken ;;
  esac
  _hook_target
  _hook_resume "$state"
}

_hook_notify() {  # a notification, read by its type
  local msg ntype detail
  ntype="$(_hook_field notification_type | tr '[:upper:]' '[:lower:]' | tr -d '_')"
  case "$ntype" in
    # idle_prompt repeats, a minute on, that a turn which already ended is
    # waiting; Stop said so first, and overwriting its mark would turn every
    # finished turn into an action. auth_success is housekeeping.
    idleprompt|authsuccess) exit 0 ;;
    # the question an elicitation asked has been answered
    elicitationcomplete|elicitationresponse)
      _hook_target
      _hook_resume
      return 0 ;;
  esac
  msg="$(_hook_field message)"
  case "$ntype" in
    permissionprompt|toolpermission)
      # the message names the tool on some versions and nothing on others
      case "$msg" in
        *" needs your permission to use "*) detail="${msg#* needs your permission to use }" ;;
        *" needs your permission"|"") detail="" ;;
        *) detail="$msg" ;;
      esac
      msg="needs approval${detail:+: $detail}" ;;
    elicitationdialog|elicitationurldialog|agentneedsinput)
      msg="needs your input${msg:+: $msg}" ;;
    # no type (older Claude Code) or one not mapped yet: the message as given
    *)
      [ -n "$msg" ] || msg="${HOOK_NAME} needs input"
      _hook_target
      _hook_adopt waiting
      if [ "$PANE" = "-" ]; then
        [ "$(opt @radar-claude-bg on)" = "on" ] || exit 0
        msg="${HOOK_NAME}·${WHERE:-bg}: ${msg}"
      fi
      [ "$(opt @radar-needinput on)" = "on" ] || exit 0
      cmd_mark "$PANE" "$HOOK_KIND" "$msg" "$KEY"
      return 0 ;;
  esac
  _hook_target
  _hook_adopt waiting
  _hook_mark "$msg"
}

_hook_fail() {  # the turn died: an API error, or the agent's own error stop
  local err="${1:-}"
  [ -n "$err" ] || err="$(_hook_field error)"
  _hook_target
  _hook_adopt "done"
  _hook_mark "turn failed${err:+: $err}"
}

_hook_stop() {  # the turn ended; how decides what it means
  local outcome summary
  # Grok names the reason, Cursor the status, Auggie the cause. Claude names
  # none: its failed and cancelled turns are events of their own.
  outcome="$(_hook_field reason)"
  [ -n "$outcome" ] || outcome="$(_hook_field status)"
  [ -n "$outcome" ] || outcome="$(_hook_field agent_stop_cause)"
  case "$(printf '%s' "$outcome" | tr '[:upper:]' '[:lower:]')" in
    # the session is closing, which its end event reports
    shutdown) exit 0 ;;
    # the person stopped it and is looking at it
    aborted|interrupted|cancelled|canceled)
      _hook_target
      _hook_resume
      return 0 ;;
    error|failed) _hook_fail "$outcome"; return 0 ;;
  esac
  _hook_target
  # A team member's finished turn goes to its lead, whose own turn reports to
  # you; marking every member that idles fills the bar with done chips.
  if [ "$AGENT_TEAM" = 1 ]; then
    _hook_resume "done"
    return 0
  fi
  if _hook_paused "$(_reg_state "$KEY")"; then
    # not the user's turn, and no longer waiting on the user either
    _hook_resume
    return 0
  fi
  _hook_adopt "done"
  summary="$(_hook_summary)"
  if [ -n "$summary" ]; then _hook_mark "finished: $summary"
  else _hook_mark "finished — your turn"; fi
}

# A tool that ran on the main thread proves the session is not blocked. An
# approval answered in place fires no prompt event, and the scanner needs two
# scans to see the same thing. The top of this script already left if no mark
# is on file or none belongs to this session.
_hook_resolved() {
  local sid epoch dur started
  sid="$(_hook_field session_id)"
  [ -n "$sid" ] || exit 0
  epoch="$(awk -F '\t' -v k="s:${sid}" '$4 == k { print $2; exit }' "$STATE_FILE" 2>/dev/null || true)"
  case "$epoch" in ''|*[!0-9]*) exit 0 ;; esac
  # a subagent's tool call says nothing about the prompt its parent waits on
  [ -z "$(_hook_field agent_id)" ] || exit 0
  # Only a tool that started after the mark was written can be the one the
  # user was asked about. A slower call of the same batch, already running
  # when the prompt appeared, proves nothing. duration_ms excludes the time
  # spent on the prompt, so now minus duration is when the tool began.
  dur="$(_hook_field_any duration_ms)"; dur="${dur%%.*}"
  case "$dur" in
    ''|*[!0-9]*) ;;   # not reported: any tool result counts
    *)
      started=$(( $(date +%s) - (dur + 999) / 1000 ))
      [ "$started" -ge $(( epoch - 1 )) ] || exit 0
      ;;
  esac
  _hook_target
  _hook_resume
}

_hook_end() {  # the session is gone: its row and its marks go with it
  [ -n "$(_hook_field session_id)" ] || exit 0
  # the same gate as every other event: a nested run's end must not remove a
  # host session that happens to carry its id
  _hook_target
  _reg_remove "$KEY"
  _drop_session_marks "$KEY"
  _sync_bar
}

# --- turn stamps and session lines --------------------------------------------
# Claude Code and Codex show the user a hook's systemMessage, but Claude Code
# drops one from UserPromptSubmit before display. So the prompt event only
# files when the turn began, and the stop event prints both times and how
# long the turn took, then the session's id and transcript file:
#   UTC 2026-10-16T11:39:03Z → 11:39:50Z  turn took 47s
#   session 2942498d-2c31-4d90-9a2c-ad76dd751434
#   ~/.claude/projects/-Users-me-code-app/2942498d-2c31-4d90-9a2c-ad76dd751434.jsonl
# A Claude session start shows the two session lines on their own. The path
# has a line to itself so it copies in one piece on a narrow screen.
# `set -g @radar-turn-stamp off` drops the time, `@radar-session-info off`
# the session lines. Nothing else in these hooks may write to stdout, or the
# agent reads the output as plain text.
TURN_DIR="$STATE_DIR/turn-start"

# _sys_msg <text>: the JSON a hook prints for the agent to show; text may
# hold newlines.
_sys_msg() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\t'/ }"
  s="${s//$'\n'/\\n}"
  printf '{"systemMessage":"%s"}\n' "$s"
}

# _session_text <session id> <transcript path>: the id, then the file with
# the home dir as ~. Nothing without an id; the id alone without a path.
_session_text() {
  local id="${1:-}" path="${2:-}"
  [ -n "$id" ] || return 0
  case "$path" in "$HOME"/*) path="~${path#"$HOME"}" ;; esac
  printf 'session %s' "$id"
  [ -z "$path" ] || printf '\n%s' "$path"
}

_session_start() {  # _session_start <session id> <transcript path>
  local text
  [ "$(opt @radar-session-info on)" = on ] || return 0
  text="$(_session_text "${1:-}" "${2:-}")"
  [ -z "$text" ] || _sys_msg "$text"
}

_turn_file() { printf '%s/%s' "$TURN_DIR" "$(printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_')"; }

# _utc <epoch> <format>: BSD date takes -r, GNU date -d @.
_utc() { date -u -r "$1" +"$2" 2>/dev/null || date -u -d "@$1" +"$2" 2>/dev/null; }

_turn_begin() {  # _turn_begin <session key>
  [ -n "${1:-}" ] || return 0
  mkdir -p "$TURN_DIR" 2>/dev/null || return 0
  date +%s > "$(_turn_file "$1")" 2>/dev/null || true
  # starts of sessions that died mid-turn
  find "$TURN_DIR" -type f -mtime +2 -delete 2>/dev/null || true
}

# _turn_text <start epoch, or empty when unknown> <end epoch>
_turn_text() {
  local start="$1" end="$2" from to d took
  to="$(_utc "$end" '%Y-%m-%dT%H:%M:%SZ')"
  case "$start" in ''|*[!0-9]*) printf 'UTC %s  turn end' "$to"; return 0 ;; esac
  [ "$start" -le "$end" ] || { printf 'UTC %s  turn end' "$to"; return 0; }
  from="$(_utc "$start" '%Y-%m-%dT%H:%M:%SZ')"
  [ "$(_utc "$start" %F)" != "$(_utc "$end" %F)" ] || to="$(_utc "$end" '%H:%M:%SZ')"
  d=$((end - start))
  if [ "$d" -lt 60 ]; then took="${d}s"
  elif [ "$d" -lt 3600 ]; then took="$(printf '%dm %02ds' $((d / 60)) $((d % 60)))"
  else took="$(printf '%dh %02dm' $((d / 3600)) $((d % 3600 / 60)))"
  fi
  printf 'UTC %s → %s  turn took %s' "$from" "$to" "$took"
}

# _turn_end <state key> <session id> <transcript path>: print the turn's end
# for the agent to show
_turn_end() {
  local file start="" stamp="" session=""
  if [ -n "${1:-}" ]; then
    file="$(_turn_file "$1")"
    start="$(cat "$file" 2>/dev/null || true)"
    rm -f "$file" 2>/dev/null || true
  fi
  [ "$(opt @radar-turn-stamp on)" != on ] || stamp="$(_turn_text "$start" "$(date +%s)")"
  [ "$(opt @radar-session-info on)" != on ] || session="$(_session_text "${2:-}" "${3:-}")"
  if [ -n "$stamp" ] && [ -n "$session" ]; then _sys_msg "$stamp"$'\n'"$session"
  elif [ -n "$stamp$session" ]; then _sys_msg "$stamp$session"
  fi
}

_hook_dispatch() {  # _hook_dispatch <event>
  case "$1" in
    start)    _hook_start ;;
    prompt)   _hook_prompt ;;
    notify)   _hook_notify ;;
    stop)     _hook_stop ;;
    fail)     _hook_fail ;;
    cancel)   _hook_target; _hook_resume ;;
    resolved) _hook_resolved ;;
    end)      _hook_end ;;
  esac
}

# Event names as each dialect spells them, read without case or underscores:
# SessionStart, session_start and sessionStart are one name.
_hook_event() {  # _hook_event <name as the payload gives it>
  case "$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]' | tr -d '_')" in
    sessionstart) printf 'start' ;;
    userpromptsubmit|beforesubmitprompt|beforeagent) printf 'prompt' ;;
    notification) printf 'notify' ;;
    stop|afteragent) printf 'stop' ;;
    stopfailure) printf 'fail' ;;
    stopcancelled|stopcanceled) printf 'cancel' ;;
    posttooluse|aftertool) printf 'resolved' ;;
    sessionend) printf 'end' ;;
    *) return 1 ;;
  esac
}

cmd_hook() {  # hook [kind]: a hook installed in an agent's own config; the payload names the event
  local event
  _hook_open "${1:-}"
  # an event radar has no use for is not an error: agents add events freely
  event="$(_hook_event "$(_hook_field hook_event_name)")" || exit 0
  _hook_dispatch "$event"
}

cmd_hook_as() {  # the claude-* subcommands: the event is the subcommand
  local sid
  _hook_open ""
  # Stamped before dispatch: marking leaves early for a team member or a
  # paused turn, whose turn still ended on someone's screen.
  sid="$(_hook_field session_id)"
  case "$1" in
    start)  _session_start "$sid" "$(_hook_field transcript_path)" ;;
    prompt) _turn_begin "$sid" ;;
    stop)   _turn_end "$sid" "$sid" "$(_hook_field transcript_path)" ;;
    end)    [ -z "$sid" ] || rm -f "$(_turn_file "$sid")" 2>/dev/null || true ;;
  esac
  _hook_dispatch "$1"
}

_codex_pane() {
  local pane
  pane="${TMUX_PANE:-}"
  # Same foreign-server guard as _hook_locate: an id that does not resolve
  # on this tmux server is not a switchable destination.
  if [ -n "$pane" ] && ! tmux display-message -p -t "$pane" '#{pane_id}' >/dev/null 2>&1; then
    pane=""
  fi
  [ -n "$pane" ] || pane="$(_resolve_pane_by_proc || true)"
  printf '%s' "$pane"
}

# Where a Codex event goes: CODEX_PANE, and under the shared server also
# CODEX_TUI_PID. Returns 1 for a nested run (codex started from another
# agent's tool call), which reports nothing. A TUI normally runs its own
# turns and fires its hooks itself, so $TMUX_PANE names its pane. Codex can
# instead run every TUI's turns in one shared background server, which keeps
# the environment of whichever TUI started it: there $TMUX_PANE names that
# first pane for every session, and the pane is found from the payload.
CODEX_PANE=""; CODEX_TUI_PID=""
_codex_locate() {  # _codex_locate <json> <event>
  CODEX_PANE=""; CODEX_TUI_PID=""
  _agent_identify codex
  if [ "$AGENT_SERVER" = 1 ]; then
    _codex_client_pane "$1" "${2:-}"
    return 0
  fi
  CODEX_PANE="$(_codex_pane)"
  [ -n "$CODEX_PANE" ] && [ "$AGENT_NESTED" = 1 ] && return 1
  return 0
}

# The Codex TUIs in tmux panes: "<pane>\t<pid>\t<cwd>\t<shown>\t<command>"
# per TUI, where <shown> is 1 while an attached client shows that pane. Never
# the shared server itself (it runs in the tree of the TUI that started it),
# nor `codex exec` or `codex review`, which nobody types into. A TUI started
# through a wrapper counts once, as its outermost process. The cwd comes from
# the process, since tmux reports the pane's shell for some foreground
# programs.
_codex_tuis() {
  have_tmux || return 0
  local rows pids cwds
  rows="$({ printf '__PANES__\n'; tmux list-panes -a -F '#{pane_id} #{pane_pid} #{pane_tty}' 2>/dev/null
    printf '__CLIENTS__\n'; tmux list-clients -F '#{pane_id}' 2>/dev/null
    printf '__PS__\n'; "$PS_BIN" -axo pid=,ppid=,tty=,command= 2>/dev/null; } |
    LC_ALL=C awk "$RADAR_MATCH_AWK"'
    function cleantty(t) { sub(/^\/dev\//, "", t); return t }
    function command_of(row) {
      sub(/^[[:space:]]*[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+/, "", row)
      return row
    }
    BEGIN { want["codex"] = 1 }
    $0 == "__PANES__"   { mode = 1; next }
    $0 == "__CLIENTS__" { mode = 3; next }
    $0 == "__PS__"      { mode = 2; next }
    mode == 1 && $1 != "" { bypid[$2] = $1; bytty[cleantty($3)] = $1; next }
    mode == 3 && $1 != "" { shown[$1] = 1; next }
    mode == 2 && $1 != "" {
      par[$1] = $2; c = command_of($0)
      if (radar_kind(c, "codex", want) != "" && !radar_server(c) && c !~ /[[:space:]](exec|review)([[:space:]]|$)/) {
        tui[$1] = c; atty[$1] = cleantty($3)
      }
      next
    }
    END {
      for (pid in tui) {
        if (par[pid] in tui) continue
        pane = ""
        if (atty[pid] != "" && atty[pid] != "??" && (atty[pid] in bytty)) pane = bytty[atty[pid]]
        for (cur = par[pid]; pane == "" && cur != "" && cur != "0" && cur != "1"; cur = par[cur])
          if (cur in bypid) pane = bypid[cur]
        if (pane == "" || (pane in seen)) continue
        seen[pane] = 1
        print pane "\t" pid "\t" ((pane in shown) ? 1 : 0) "\t" tui[pid]
      }
    }' || true)"
  [ -n "$rows" ] || return 0
  pids="$(printf '%s\n' "$rows" | cut -f2 | paste -sd, -)"
  if [ -d /proc/self ]; then
    cwds="$(printf '%s\n' "$rows" | cut -f2 | while read -r p; do printf '%s\t%s\n' "$p" "$(readlink "/proc/$p/cwd" 2>/dev/null)"; done)"
  else
    cwds="$(lsof -a -d cwd -p "$pids" -Fpn 2>/dev/null | awk '/^p/ { p = substr($0, 2) } /^n/ { print p "\t" substr($0, 2) }')"
  fi
  # Both lists on stdin: awk -v rejects a value with a newline in it.
  printf '%s\n__ROWS__\n%s\n' "$cwds" "$rows" | awk -F '\t' '
    $0 == "__ROWS__" { rows = 1; next }
    !rows { if ($1 != "") cwd[$1] = $2; next }
    $1 != "" { print $1 "\t" $2 "\t" cwd[$2] "\t" $3 "\t" $4 }'
}

# The pane of the TUI a shared-server event belongs to (CODEX_PANE,
# CODEX_TUI_PID), or neither when no pane can be told apart. A session keeps
# the pane it was placed in while the same TUI still runs there, and a TUI
# resumed with the session's id on its command line is its pane. Otherwise
# only a prompt places a session, since you typed it into one pane: among the
# TUIs working in the session's folder, the one pane a client is showing, or
# else the one whose screen shows the prompt. The folder alone is not
# enough, since the server also runs prompts sent from outside tmux. Every
# other event of an unplaced session names no pane.
_codex_client_pane() {  # _codex_client_pane <json> <event>
  local json="$1" event="${2:-}" sid cwd tuis row hit needle pane pid path shown cmd matches
  sid="$(_codex_sid "$json")"
  cwd="$(_json_field cwd "$json")"
  # The TUIs' folders are real paths (/private/tmp, never /tmp).
  if [ -n "$cwd" ] && [ -d "$cwd" ]; then cwd="$(cd "$cwd" 2>/dev/null && pwd -P || printf '%s' "$cwd")"; fi
  tuis="$(_codex_tuis)"
  [ -n "$tuis" ] || return 0
  if [ -n "$sid" ]; then
    row="$(awk -F '\t' -v k="s:$sid" 'NF >= 9 && $1 == "codex" && $2 == k { print $4 "\t" $3; exit }' "$REG_FILE" 2>/dev/null || true)"
    hit=""
    [ -z "$row" ] || hit="$(printf '%s\n' "$tuis" | awk -F '\t' -v r="$row" '($1 "\t" $2) == r { print; exit }')"
    [ -n "$hit" ] || hit="$(printf '%s\n' "$tuis" | awk -F '\t' -v s="$sid" 'index($5, s) { print; exit }')"
    if [ -n "$hit" ]; then
      IFS=$'\t' read -r CODEX_PANE CODEX_TUI_PID path shown cmd <<< "$hit"
      return 0
    fi
  fi
  [ "$event" = UserPromptSubmit ] || return 0
  matches="$(printf '%s\n' "$tuis" | awk -F '\t' -v c="$cwd" 'c != "" && $3 == c')"
  [ -n "$matches" ] || return 0
  hit="$(printf '%s\n' "$matches" | awk -F '\t' '$4 == 1 { n++; h = $1 "\t" $2 } END { if (n == 1) print h }')"
  if [ -z "$hit" ]; then
    # The TUI echoes the prompt: a stretch of its first line picks the pane.
    needle="$(_json_field prompt "$json" | sed -n '/[^[:space:]]/{p;q;}' | sed 's/^[[:space:]]*//' | cut -c1-32)"
    if [ "${#needle}" -ge 6 ]; then
      while IFS=$'\t' read -r pane pid path shown cmd; do
        if tmux capture-pane -p -J -S -300 -t "$pane" 2>/dev/null | grep -qF -- "$needle"; then
          [ -n "$hit" ] && { hit=""; break; }
          hit="$pane"$'\t'"$pid"
        fi
      done <<< "$matches"
    fi
  fi
  [ -n "$hit" ] || return 0
  IFS=$'\t' read -r CODEX_PANE CODEX_TUI_PID <<< "$hit"
}

# Who a Codex session belongs to, from the first line of its rollout file.
# CODEX_HEADLESS=1 for `codex exec` and `codex review`, which run the same
# hooks with nobody at the prompt (the legacy notify payload names that
# client too). CODEX_SUB=1 for a subagent thread, and CODEX_PARENT is the
# session that spawned it when the rollout says.
CODEX_HEADLESS=0; CODEX_SUB=0; CODEX_PARENT=""
_codex_origin() {  # _codex_origin <json>
  local path line
  CODEX_HEADLESS=0; CODEX_SUB=0; CODEX_PARENT=""
  if [ "$(_json_field client "$1")" = codex_exec ]; then CODEX_HEADLESS=1; return 0; fi
  path="$(_json_field transcript_path "$1")"
  # The payload names the file: only a regular one is read, since a FIFO would
  # block the hook, and only its first MiB (real first lines run 14 to 46 KB).
  [ -n "$path" ] && [ -f "$path" ] && [ -r "$path" ] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  line="$(head -c 1048576 "$path" 2>/dev/null | head -n 1 | jq -r '.payload as $p
    | (($p.source | objects | .subagent) // null) as $sub
    | [ (if ($p.originator // "") == "codex_exec" or ($p.source // "") == "exec" then 1 else 0 end),
        (if $sub == null then 0 else 1 end),
        (($sub | objects | .thread_spawn.parent_thread_id) // "") ] | @tsv' 2>/dev/null || true)"
  [ -n "$line" ] || return 0
  IFS=$'\t' read -r CODEX_HEADLESS CODEX_SUB CODEX_PARENT <<< "$line"
}

# A subagent thread works inside its parent's turn: its prompt and its end
# are not yours, while an approval it waits on is.
_codex_subagent_skip() {  # _codex_subagent_skip <event-or-type> <json>
  { [ "$CODEX_SUB" = 1 ] || [ -n "$(_json_field agent_id "$2")" ]; } || return 1
  case "$(_codex_event_kind "$1" || true)" in
    turn_complete|user_resumed) return 0 ;;
  esac
  return 1
}

CODEX_KEY=""
# The session a Codex payload reports to: notify payloads carry thread-id or
# thread_id, hook payloads session_id. A subagent thread reports to the
# session that spawned it (CODEX_PARENT, from _codex_origin).
_codex_sid() {  # _codex_sid <json>
  local sid
  if [ -n "$CODEX_PARENT" ]; then printf '%s' "$CODEX_PARENT"; return 0; fi
  sid="$(_json_field thread-id "$1")"
  [ -n "$sid" ] || sid="$(_json_field thread_id "$1")"
  [ -n "$sid" ] || sid="$(_json_field session_id "$1")"
  printf '%s' "$sid"
}

_codex_adopt() {  # _codex_adopt <state> <json> <pane> — sets CODEX_KEY
  local state="$1" json="$2" pane="${3:--}" sid key pid proc
  CODEX_KEY=""
  _agent_identify codex
  pid="$AGENT_PID"; proc="$AGENT_PROC"
  # Under the shared server the firing process serves every session; the
  # session lives as long as its own TUI.
  [ "$AGENT_SERVER" = 1 ] && { pid="$CODEX_TUI_PID"; proc=codex; }
  # hook payloads may carry no id: fall back to a pid key so liveness GC
  # still applies
  sid="$(_codex_sid "$json")"
  if [ -n "$sid" ]; then key="s:${sid}"
  elif [ -n "$pid" ]; then key="p:${pid}"
  else return 0; fi
  if [ -n "$sid" ] && [ -n "$pid" ]; then
    _reg_remove "p:${pid}"
  fi
  _reg_upsert codex "$key" "${pid:-0}" "$pane" "$state" "$(_json_field cwd "$json")" "$proc"
  CODEX_KEY="$key"
}

_codex_event_kind() {
  case "$1" in
    PermissionRequest|exec_approval_request|apply_patch_approval_request|request_permissions) printf 'approval' ;;
    Stop|task_complete|agent-turn-complete|turn_complete|turn-complete) printf 'turn_complete' ;;
    request_user_input) printf 'input_required' ;;
    UserPromptSubmit) printf 'user_resumed' ;;
    *) return 1 ;;
  esac
}

_codex_label() {  # _codex_label <event-or-type> <json>
  local event="$1" json="$2" tool desc
  case "$event" in
    PermissionRequest|exec_approval_request|apply_patch_approval_request|request_permissions)
      tool="$(_json_field tool_name "$json")"
      desc="$(_json_field description "$json")"
      [ -n "$desc" ] || desc="$(_json_field reason "$json")"
      if [ -n "$tool" ]; then printf 'Codex needs approval: %s' "$tool"
      else printf 'Codex needs approval'; fi
      ;;
    Stop|task_complete|agent-turn-complete|turn_complete)
      printf 'Codex finished - your turn'
      ;;
    request_user_input)
      printf 'Codex needs your input'
      ;;
    UserPromptSubmit)
      printf 'Codex resumed by user'
      ;;
    *)
      if [ -n "$event" ]; then printf 'Codex: %s' "$event"
      else printf 'Codex needs input'; fi
      ;;
  esac
}

cmd_codex_hook() {  # Codex native hooks pass JSON on stdin
  local json event pane kind label sid
  json="$(cat 2>/dev/null || true)"
  event="$(_json_field hook_event_name "$json")"
  [ -n "$event" ] || exit 0
  _codex_origin "$json"
  [ "$CODEX_HEADLESS" = 1 ] && exit 0
  _codex_subagent_skip "$event" "$json" && exit 0
  _codex_locate "$json" "$event" || exit 0
  pane="$CODEX_PANE"
  case "$event" in
    UserPromptSubmit) sid="$(_codex_sid "$json")"; _turn_begin "${sid:+codex:$sid}" ;;
    Stop)             sid="$(_codex_sid "$json")"; _turn_end "${sid:+codex:$sid}" "$sid" "$(_json_field transcript_path "$json")" ;;
  esac
  case "$event" in
    UserPromptSubmit)
      _codex_adopt working "$json" "$pane"
      if [ -n "$pane" ]; then
        [ -n "$CODEX_KEY" ] && cmd_clear_key "$CODEX_KEY"
        cmd_clear_pane "$pane"  # also clears pre-registry pane-keyed marks
      fi
      ;;
    *)
      [ -n "$pane" ] || exit 0
      kind="$(_codex_event_kind "$event")" || exit 0
      label="$(_codex_label "$event" "$json")"
      if [ "$kind" = "turn_complete" ]; then _codex_adopt "done" "$json" "$pane"
      else _codex_adopt waiting "$json" "$pane"; fi
      [ "$(opt @radar-needinput on)" = "on" ] || exit 0
      cmd_mark "$pane" codex "$label" "$CODEX_KEY"
      ;;
  esac
}

cmd_codex() {  # Codex notify passes its event JSON as the last argv argument
  local json="${1:-}" type pane kind label
  type="$(_json_field type "$json")"
  [ -n "$type" ] || exit 0
  _codex_origin "$json"
  [ "$CODEX_HEADLESS" = 1 ] && exit 0
  _codex_subagent_skip "$type" "$json" && exit 0
  _codex_locate "$json" "$type" || exit 0
  pane="$CODEX_PANE"
  case "$type" in
    UserPromptSubmit)
      _codex_adopt working "$json" "$pane"
      if [ -n "$pane" ]; then
        [ -n "$CODEX_KEY" ] && cmd_clear_key "$CODEX_KEY"
        cmd_clear_pane "$pane"  # also clears pre-registry pane-keyed marks
      fi
      ;;
    *)
      [ -n "$pane" ] || exit 0
      kind="$(_codex_event_kind "$type")" || exit 0
      label="$(_codex_label "$type" "$json")"
      if [ "$kind" = "turn_complete" ]; then _codex_adopt "done" "$json" "$pane"
      else _codex_adopt waiting "$json" "$pane"; fi
      [ "$(opt @radar-needinput on)" = "on" ] || exit 0
      cmd_mark "$pane" codex "$label" "$CODEX_KEY"
      ;;
  esac
}

# OpenCode watermarks are tombstones as well as ordering metadata:
#   key<TAB>generation<TAB>generation_started_ms<TAB>sequence<TAB>updated_epoch
# A newer plugin generation supersedes an older one for the same session. The
# row remains after end so a delayed event from the old process cannot resurrect
# a deleted/replaced session.
_opencode_accept_locked() {  # <key> <generation> <started-ms> <sequence>
  local key="$1" generation="$2" generation_started="$3" sequence="$4"
  local old old_generation old_started old_sequence now tmp
  generation="$(_san "$generation")"
  case "$generation_started" in ''|*[!0-9]*) generation_started=0 ;; esac
  case "$sequence" in ''|*[!0-9]*) sequence=0 ;; esac
  old="$(awk -F '\t' -v k="$key" 'NF >= 5 && $1 == k { print; exit }' "$OC_EVENTS_FILE" 2>/dev/null || true)"
  if [ -n "$old" ]; then
    old_generation="$(printf '%s' "$old" | cut -f2)"
    old_started="$(printf '%s' "$old" | cut -f3)"
    old_sequence="$(printf '%s' "$old" | cut -f4)"
  else
    old_generation=""; old_started=0; old_sequence=0
  fi

  # Legacy one-shot events carry no ordering fields. Accept them only when they
  # are not attempting to overwrite a generation-aware row.
  if [ -z "$generation" ]; then
    case "$old_generation" in ""|legacy) ;; *) return 1 ;; esac
    generation="legacy"
    generation_started=0
    sequence=$((old_sequence + 1))
  elif [ "$generation" = "$old_generation" ]; then
    [ "$sequence" -gt "$old_sequence" ] || return 1
  elif [ -n "$old_generation" ]; then
    [ "$generation_started" -gt "$old_started" ] || return 1
  fi

  now="$(date +%s)"
  tmp="$(mktemp "${OC_EVENTS_FILE}.XXXXXX")" || return 2
  { [ -r "$OC_EVENTS_FILE" ] &&
      awk -F '\t' -v k="$key" -v now="$now" -v ttl="$BG_TTL" \
        'NF >= 5 && $1 != k && now - $5 <= ttl' "$OC_EVENTS_FILE"; :; } > "$tmp" 2>/dev/null
  printf '%s\t%s\t%s\t%s\t%s\n' \
    "$(_san "$key")" "$generation" "$generation_started" "$sequence" "$now" >> "$tmp"
  mv "$tmp" "$OC_EVENTS_FILE"
}

_session_mark_locked() {  # <pane|-> <source> <label> <key>
  local pane="$1" source="$2" label key="$4" now saved_title="" prev_title=""
  label="$(_label "$3")"
  now="$(date +%s)"
  if [ "$pane" != "-" ] && [ -n "$pane" ] && [ "$(opt @radar-retitle on)" != "off" ]; then
    saved_title="$(_label "$(tmux display-message -p -t "$pane" '#{pane_title}' 2>/dev/null || true)")"
    case "$saved_title" in "⚠ "*|"✓ "*|"! "*|"· "*) saved_title="" ;; esac
  fi
  prev_title="$(awk -F '\t' -v k="$key" -v p="$pane" \
    'NF >= 6 && ($4 == k || $1 == p) && $6 != "" { print $6; exit }' "$STATE_FILE" 2>/dev/null || true)"
  [ -n "$prev_title" ] && saved_title="$prev_title"
  # Agent hosts may run several sessions in one pane. Replace only this
  # session, unlike the public pane mark API which intentionally keeps one row
  # per pane.
  _rewrite 'if (key == delkey) next' -v delkey="$key"
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$pane" "$now" "$source" "$key" "$label" "$saved_title" >> "$STATE_FILE"
  ANNOUNCE=1
}

_opencode_mark_locked() {  # <pane|-> <label> <key>
  _session_mark_locked "$1" opencode "$2" "$3"
}

_opencode_event() {  # _opencode_event <one JSON object>
  local json="$1" event sid key pane pid cwd msg where label
  event="$(_json_field event "$json")"
  [ -n "$event" ] || return 0
  sid="$(_json_field session_id "$json")"
  pane="$(_json_field pane "$json")"
  pid="$(_json_field_any pid "$json")"; case "$pid" in ''|*[!0-9]*) pid=0 ;; esac
  cwd="$(_json_field cwd "$json")"
  msg="$(_json_field message "$json")"
  generation="$(_json_field generation "$json")"
  generation_started="$(_json_field_any generation_started "$json")"
  sequence="$(_json_field_any sequence "$json")"
  [ -n "$pane" ] || pane="$(_resolve_pane_by_proc || true)"
  if [ -n "$pane" ] && _nested_run opencode; then return 0; fi
  if [ -n "$sid" ]; then key="oc:s:$(_san "$sid")"
  elif [ -n "$generation" ]; then key="oc:g:$(_san "$generation")"
  elif [ "$pid" -gt 0 ]; then key="oc:p:$pid"
  else return 0; fi
  where=""; [ -n "$cwd" ] && where="$(basename "$cwd")"

  lock_or_error || return 1
  if ! _opencode_accept_locked "$key" "$generation" "$generation_started" "$sequence"; then
    unlock
    return 0
  fi
  case "$event" in
    start)
      _reg_upsert_locked opencode "$key" "$pid" "${pane:--}" working "$cwd" opencode
      ;;
    user)
      _reg_upsert_locked opencode "$key" "$pid" "${pane:--}" working "$cwd" opencode
      _drop_rows '$4 == k' -v k="$key"
      ;;
    permission|input)
      _reg_upsert_locked opencode "$key" "$pid" "${pane:--}" waiting "$cwd" opencode
      if [ "$(opt @radar-needinput on)" = "on" ]; then
        if [ "$event" = "input" ]; then
          label="opencode needs your input${msg:+: $msg}"
        else
          label="opencode needs approval${msg:+: $msg}"
        fi
        [ -n "$pane" ] || label="opencode·${where:-bg}: ${label#opencode }"
        _opencode_mark_locked "${pane:--}" "$label" "$key"
      fi
      ;;
    idle)
      _reg_upsert_locked opencode "$key" "$pid" "${pane:--}" "done" "$cwd" opencode
      if [ "$(opt @radar-needinput on)" = "on" ]; then
        label="opencode finished — your turn"
        [ -n "$pane" ] || label="opencode·${where:-bg}: finished — your turn"
        _opencode_mark_locked "${pane:--}" "$label" "$key"
      fi
      ;;
    error)
      if [ "$(opt @radar-needinput on)" = "on" ]; then
        label="opencode: ${msg:-error}"
        [ -n "$pane" ] || label="opencode·${where:-bg}: ${msg:-error}"
        _opencode_mark_locked "${pane:--}" "$label" "$key"
      fi
      ;;
    end)
      _reg_remove_locked "$key"
      _drop_rows '$4 == k' -v k="$key"
      ;;
  esac
  unlock
  _refresh_titles
  _sync_bar
}

cmd_opencode_hook() {
  local json
  json="$(cat 2>/dev/null || true)"
  _opencode_event "$json"
}

# One blocking reader per OpenCode TUI. It sleeps in read(2), creates no polling
# processes, and exits on pipe EOF. Acknowledgements make the JS side apply
# backpressure and prove each event finished before the next begins.
cmd_opencode_stream() {
  local json generation sequence
  while IFS= read -r json; do
    _opencode_event "$json"
    generation="$(_json_field generation "$json")"
    sequence="$(_json_field_any sequence "$json")"
    printf 'ok\t%s\t%s\n' "$generation" "$sequence"
  done
}

_agent_json_object() {  # read exactly one JSON object from stdin
  local raw
  command -v jq >/dev/null 2>&1 || {
    echo "agent event requires jq" >&2
    return 2
  }
  raw="$(cat 2>/dev/null || true)"
  printf '%s' "$raw" | jq -cse '
    if length == 1 and (.[0] | type == "object") then
      .[0]
    else
      error("expected exactly one JSON object")
    end
  ' 2>/dev/null || {
    echo "agent event: expected one JSON object" >&2
    return 2
  }
}

_agent_kind_valid() {
  case "${1:-}" in
    ''|*[!A-Za-z0-9._-]*|[._-]*) return 1 ;;
    *) [ "${#1}" -le 64 ] ;;
  esac
}

_agent_event_valid() {
  case "${1:-}" in
    session_start|approval|approval_resolved|input_required|user_resumed|turn_complete|turn_failed|interrupt|session_end) return 0 ;;
    *) return 1 ;;
  esac
}

_agent_payload_valid() {
  local json="$1"
  printf '%s' "$json" | jq -e '
    def clean_string:
      type == "string" and (explode | all(. >= 32 and . != 127));
    (.session_id | clean_string and length > 0 and length <= 200) and
    ((.cwd // "") | clean_string) and
    ((.label // "") | clean_string) and
    ((.process // "") | clean_string and length <= 200) and
    ((has("pane") | not) or
      (.pane | type == "string" and (. == "" or test("^%[0-9]+$")))) and
    ((has("pid") | not) or
      (.pid | type == "number" and floor == . and . >= 0))
  ' >/dev/null 2>&1
}

_agent_display_name() {
  case "$1" in
    kimi) printf 'Kimi' ;;
    codex) printf 'Codex' ;;
    claude) printf 'Claude' ;;
    opencode) printf 'OpenCode' ;;
    pi) printf 'Pi' ;;
    cursor-agent) printf 'Cursor' ;;
    grok) printf 'Grok' ;;
    gemini) printf 'Gemini' ;;
    amp) printf 'Amp' ;;
    droid) printf 'Droid' ;;
    auggie) printf 'Auggie' ;;
    *) printf '%s' "$1" ;;
  esac
}

_agent_event_apply() {  # <agent-kind> <normalized-event> <one JSON object>
  local kind="$1" event="$2" json="$3" sid key pane pid cwd proc detail
  local display label="" state=working
  _agent_kind_valid "$kind" || {
    echo "agent-event: invalid agent kind" >&2
    return 2
  }
  _agent_event_valid "$event" || {
    echo "agent-event: unsupported event: $event" >&2
    return 2
  }
  _agent_payload_valid "$json" || {
    echo "agent-event: invalid payload" >&2
    return 2
  }

  sid="$(_json_field session_id "$json")"
  key="s:${sid}"
  pane="$(_json_field pane "$json")"
  [ -n "$pane" ] || pane="${TMUX_PANE:-}"
  [ -n "$pane" ] || pane="$(_resolve_pane_by_proc || true)"
  [ -n "$pane" ] || pane="-"
  pid="$(_json_field_any pid "$json")"
  proc="$(_json_field process "$json")"
  if [ "$pane" != "-" ] && _nested_run "$kind"; then return 0; fi
  if [ -z "$pid" ] || [ "$pid" = 0 ]; then
    _agent_identify "$kind"
    if [ -n "$AGENT_PID" ]; then
      pid="$AGENT_PID"
      [ -n "$proc" ] || proc="$AGENT_PROC"
    fi
  fi
  case "$pid" in ''|*[!0-9]*) pid=0 ;; esac
  [ -n "$proc" ] || proc="$kind"
  cwd="$(_json_field cwd "$json")"
  detail="$(_json_field label "$json")"
  display="$(_agent_display_name "$kind")"

  if ! lock_or_error; then
    # Never lose the event: spool it for a near-term tick. Replay is slightly
    # delayed (~2s) and, in the rare contended burst, may reorder against a
    # direct event; registry generation ordering and mark GC self-heal that.
    _spool_row agent "$kind" "$event" "$(printf '%s' "$json" | base64 | tr -d '\n')"
    return 0
  fi
  case "$event" in
    session_start)
      _reg_upsert_locked "$kind" "$key" "$pid" "$pane" working "$cwd" "$proc"
      _drop_rows '$4 == k' -v k="$key"
      ;;
    approval)
      _reg_upsert_locked "$kind" "$key" "$pid" "$pane" waiting "$cwd" "$proc"
      label="$display needs approval${detail:+: $detail}"
      [ "$(opt @radar-needinput on)" = "on" ] &&
        _session_mark_locked "$pane" "$kind" "$label" "$key"
      ;;
    input_required)
      _reg_upsert_locked "$kind" "$key" "$pid" "$pane" waiting "$cwd" "$proc"
      label="$display needs your input${detail:+: $detail}"
      [ "$(opt @radar-needinput on)" = "on" ] &&
        _session_mark_locked "$pane" "$kind" "$label" "$key"
      ;;
    approval_resolved|user_resumed|interrupt)
      _reg_upsert_locked "$kind" "$key" "$pid" "$pane" working "$cwd" "$proc"
      _drop_rows '$4 == k' -v k="$key"
      case "$event" in
        approval_resolved) label="$display approval resolved" ;;
        interrupt) label="$display interrupted by user" ;;
        *) label="$display resumed by user" ;;
      esac
      ;;
    turn_complete)
      _reg_upsert_locked "$kind" "$key" "$pid" "$pane" "done" "$cwd" "$proc"
      label="$display finished - your turn${detail:+: $detail}"
      [ "$(opt @radar-needinput on)" = "on" ] &&
        _session_mark_locked "$pane" "$kind" "$label" "$key"
      ;;
    turn_failed)
      _reg_upsert_locked "$kind" "$key" "$pid" "$pane" "done" "$cwd" "$proc"
      label="$display turn failed${detail:+: $detail}"
      [ "$(opt @radar-needinput on)" = "on" ] &&
        _session_mark_locked "$pane" "$kind" "$label" "$key"
      ;;
    session_end)
      _reg_remove_locked "$key"
      _drop_rows '$4 == k' -v k="$key"
      ;;
  esac
  unlock

  _refresh_titles || true
  _sync_bar || true
  return 0
}

cmd_agent_event() {  # agent-event <agent-kind> <normalized-event>
  local kind="${1:-}" event="${2:-}" json
  json="$(_agent_json_object)" || return 2
  _agent_event_apply "$kind" "$event" "$json"
}

cmd_kimi_hook() {
  local json event normalized rc
  # Kimi reserves exit 2 for an intentional block on Stop/UserPromptSubmit.
  # Adapter/data failures must use an ordinary nonzero code so Kimi fails open.
  json="$(_agent_json_object)" || return 1
  event="$(_json_field hook_event_name "$json")"
  case "$event" in
    SessionStart) normalized=session_start ;;
    PermissionRequest) normalized=approval ;;
    PermissionResult) normalized=approval_resolved ;;
    UserPromptSubmit) normalized=user_resumed ;;
    Stop) normalized=turn_complete ;;
    Interrupt) normalized=interrupt ;;
    SessionEnd) normalized=session_end ;;
    *)
      echo "kimi-hook: unsupported event: ${event:-<missing>}" >&2
      return 1
      ;;
  esac
  _agent_event_apply kimi "$normalized" "$json" || {
    rc=$?
    [ "$rc" -eq 2 ] && return 1
    return "$rc"
  }
}

# Public API for any other agent that wants radar tracking: register with a
# stable key + its own pid, end when it exits. Liveness GC does the rest.
cmd_agent_register() {  # agent-register <kind> <key> <pid> <pane> [cwd]
  local kind="${1:-}" key="${2:-}" pid="${3:-0}" pane="${4:--}" cwd="${5:-}"
  [ -n "$kind" ] && [ -n "$key" ] || { echo "usage: agent-register <kind> <key> <pid> <pane> [cwd]" >&2; exit 2; }
  _reg_upsert "$kind" "$key" "$pid" "$pane" working "$cwd" "$kind"
}

cmd_agent_end() {  # agent-end <kind> <key>
  local key="${2:-}"
  [ -n "$key" ] || { echo "usage: agent-end <kind> <key>" >&2; exit 2; }
  _reg_remove "$key"
  _drop_session_marks "$key"
  _sync_bar
}

cmd_registry() {  # debug: registry rows + per-row liveness verdicts
  if [ ! -r "$REG_FILE" ] || [ ! -s "$REG_FILE" ]; then
    echo "registry: empty ($REG_FILE)"; return 0
  fi
  local kind key pid pane started state cwd proc verdict now age
  now="$(date +%s)"
  printf '%-9s %-40s %-8s %-8s %-6s %s\n' KIND KEY PANE STATE AGE LIVENESS
  while IFS=$'\t' read -r kind key pid pane started _ state cwd proc; do
    [ -n "$kind" ] || continue
    if [ "${pid:-0}" -gt 0 ] 2>/dev/null; then
      if ! kill -0 "$pid" 2>/dev/null; then verdict="dead: pid $pid gone → GC next tick"
      elif "$PS_BIN" -p "$pid" -o command= 2>/dev/null | head -1 | grep -Fqi "$proc"; then verdict="alive: pid $pid ($proc)"
      else verdict="dead: pid $pid reused (argv is no longer $proc) → GC next tick"; fi
    else
      verdict="pid unresolved → liveness via pane scan only"
    fi
    age=$(( now - ${started:-now} )); [ "$age" -lt 0 ] && age=0
    printf '%-9s %-40s %-8s %-8s %-6s %s\n' "$kind" "$key" "$pane" "$state" "${age}s" "$verdict"
  done < "$REG_FILE"
}

cmd_doctor() {  # one-stop "why is this row (not) showing?"
  local o v now agents
  now="$(date +%s)"
  echo "tmux-radar doctor"
  echo "================="
  printf '%-11s %s\n' 'state dir' "$STATE_DIR"
  printf '%-11s %s\n' 'marks' "$STATE_FILE"
  printf '%-11s %s\n' 'registry' "$REG_FILE"
  have_tmux && printf '%-11s reachable\n' 'tmux' || printf '%-11s NOT reachable (marks/bar inert)\n' 'tmux'
  echo
  echo "-- options in effect --"
  for o in @radar-needinput @radar-needinput-commands @radar-bar @radar-bar-ttl \
           @radar-retitle @radar-claude-bg @radar-claude-bg-ignore \
           @radar-toast @radar-toast-levels @radar-toast-duration @radar-notify-command @radar-click \
           @radar-win-fit @radar-win-min @radar-win-reserve; do
    v="$(opt "$o" '(default)')"
    printf '  %-26s %s\n' "$o" "$v"
  done
  printf '  %-26s %s\n' 'window names fitted' "$(opt @radar-win-fit-state 'not set up (plugin not loaded?)')"
  case "$(opt status-left '')$(opt status-right '')" in *'#('*)
    printf '  %-26s %s\n' '' 'status-left/right run #(commands): their output counts as zero width;'
    printf '  %-26s %s\n' '' 'if one prints text, set @radar-win-reserve to its width' ;;
  esac
  echo
  echo "-- agent registry --"
  cmd_registry | sed 's/^/  /'
  echo
  echo "-- marks --"
  if [ -r "$STATE_FILE" ] && [ -s "$STATE_FILE" ]; then
    local pane epoch src key label _title why lvl
    while IFS=$'\t' read -r pane epoch src key label _title; do
      [ -n "$pane" ] || continue
      lvl="$(radar_level "$src" "$label")"
      why="no liveness source — GC candidate"
      if [ -r "$REG_FILE" ] && awk -F '\t' -v k="$key" 'NF >= 9 && $2 == k { found=1 } END { exit !found }' "$REG_FILE" 2>/dev/null; then
        why="registry row exists (see verdict above)"
      elif [ "$lvl" = "done" ]; then
        why="done-level without live evidence — GC candidate"
      fi
      printf '  %-8s %-7s %-9s %-40s %ss old · %s\n    %s\n' "$pane" "$lvl" "$src" "$key" "$(( now - ${epoch:-now} ))" "$why" "$label"
    done < "$STATE_FILE"
  else
    echo "  (none)"
  fi
  echo
  echo "-- agent panes (process scan) --"
  agents="$(_agent_panes | tr '\001' '\n' || true)"
  if [ -z "$agents" ]; then echo "  scan failed (ps/tmux unavailable)"
  else printf '%s\n' "$agents" | sed '1d;/^$/d' | sed 's/^/  /'
       printf '%s\n' "$agents" | sed '1d;/^$/d' | grep -q . || echo "  (none detected)"
  fi
  if [ -x "$SCRIPT_DIR/install-hooks.sh" ]; then
    echo
    echo "-- hooks --"
    "$SCRIPT_DIR/install-hooks.sh" status 2>/dev/null | sed 's/^/  /' || echo "  (status unavailable)"
  fi
  echo
  echo "-- delivery diagnostics --"
  if [ -s "$SPOOL_FILE" ]; then
    printf '  spooled events waiting for replay: %s\n' "$(wc -l < "$SPOOL_FILE" | tr -d ' ')"
  else
    echo "  spool empty (no events waiting)"
  fi
  if [ -s "$ERR_LOG" ]; then
    printf '  recent delivery errors (%s):\n' "$ERR_LOG"
    tail -n 10 "$ERR_LOG" | sed 's/^/    /'
  else
    echo "  no recorded delivery errors"
  fi
}

case "${1:-}" in
  mark)          shift; cmd_mark "${1:-}" "${2:-tool}" "${3:-needs input}" "${4:-}" ;;
  clear)         shift; cmd_clear_pane "${1:-}" ;;
  clear-key)     shift; cmd_clear_key "${1:-}" ;;
  clear-window)  shift; cmd_clear_window "${1:-}" ;;
  clear-all)     cmd_clear_all ;;
  tick)          cmd_tick ;;
  hook-tick)       cmd_hook_tick ;;
  restore-begin)   cmd_restore_begin ;;
  restore-end)     cmd_restore_end ;;
  claude-mark)     cmd_hook_as notify ;;
  claude-stop)     cmd_hook_as stop ;;
  claude-fail)     cmd_hook_as fail ;;
  claude-clear)    cmd_hook_as prompt ;;
  claude-resolved) cmd_hook_as resolved ;;
  claude-register) cmd_hook_as start ;;
  claude-end)      cmd_hook_as end ;;
  hook)            shift; cmd_hook "${1:-}" ;;
  hook-resolved)   shift; _hook_open "${1:-}"; _hook_dispatch resolved ;;
  announce)        cmd_announce ;;
  click)           shift; cmd_click "${1:-}" "${2:-}" ;;
  toast-click)     shift; cmd_toast_click "$@" ;;
  codex-hook)      cmd_codex_hook ;;
  codex)           shift; cmd_codex "${1:-}" ;;
  opencode-hook)   cmd_opencode_hook ;;
  opencode-stream) cmd_opencode_stream ;;
  kimi-hook)       cmd_kimi_hook ;;
  agent-event)     shift; cmd_agent_event "${1:-}" "${2:-}" ;;
  agent-register)  shift; cmd_agent_register "${1:-}" "${2:-}" "${3:-0}" "${4:--}" "${5:-}" ;;
  agent-end)       shift; cmd_agent_end "${1:-}" "${2:-}" ;;
  registry)        cmd_registry ;;                   # debug: registry + liveness verdicts
  doctor)          cmd_doctor ;;                     # debug: full "why is this row here?"
  agent-panes)     _agent_panes | tr '\001' '\n' ;;  # debug: which panes host an agent
  resolve-pane)    _resolve_pane_by_proc ;;          # debug: pane of this process tree
  resolve-cwd)     shift; _resolve_pane_by_cwd "${1:-$PWD}" ;;  # debug: pane owning a cwd
  *) echo "usage: needinput-notify.sh {mark|clear|clear-key <k>|clear-window <t>|clear-all|tick|hook-tick|restore-begin|restore-end|click <client> <range>|toast-click <client> <pane geometry...>|claude-mark|claude-stop|claude-clear|claude-register|claude-end|codex-hook|codex <json>|opencode-hook|opencode-stream|kimi-hook|agent-event <kind> <event>|agent-register <kind> <key> <pid> <pane> [cwd]|agent-end <kind> <key>|registry|doctor|agent-panes|resolve-pane|resolve-cwd [cwd]}" >&2; exit 2 ;;
esac
