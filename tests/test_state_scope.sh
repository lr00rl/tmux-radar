#!/usr/bin/env bash
# State is per tmux server: a second server that loads the same tmux.conf must
# never read or rewrite the state of the server the user works in. Isolated
# servers under a private TMUX_TMPDIR and HOME; never touches the live ones.
set -u
WT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
N="$WT/scripts/needinput-notify.sh"
MRU="$WT/scripts/mru-record.sh"
T="$(mktemp -d /tmp/radar-scope.XXXXXX)"
export TMUX_TMPDIR="$T" HOME="$T/home" TMUX_RADAR_NO_SCHEDULE=1
unset TMUX TMUX_PANE TMUX_RADAR_STATE_DIR TMUX_SWITCHER_STATE_DIR TMUX_RADAR_NEEDINPUT_FILE \
  TMUX_RADAR_REGISTRY_FILE TMUX_RADAR_LIVE_FILE TMUX_RADAR_MRU_FILE TMUX_RADAR_PANE_MRU_FILE \
  CLAUDE_JOB_DIR CLAUDE_CODE_SESSION_ATTENDED CLAUDE_CODE_ENTRYPOINT CLAUDE_CODE_SESSION_KIND \
  CLAUDE_CODE_SESSION_ID 2>/dev/null || true
BASE="$HOME/.local/state/tmux"

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "PASS: $1"; }
bad()  { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
chk()  { if eval "$2"; then ok "$1"; else bad "$1 -- [$2]"; fi; }

cleanup() {
  tmux -L default kill-server 2>/dev/null || true
  tmux -L throwaway kill-server 2>/dev/null || true
  rm -rf "$T" 2>/dev/null || true
}
trap cleanup EXIT

# --- 1. the rule ------------------------------------------------------------------
dir_for() {  # dir_for <TMUX value or "-" for unset> [explicit state dir]
  ( if [ "$1" = - ]; then unset TMUX; else export TMUX="$1"; fi
    [ -n "${2:-}" ] && export TMUX_RADAR_STATE_DIR="$2"
    # shellcheck source=../scripts/radar-state.sh
    . "$WT/scripts/radar-state.sh"; printf '%s' "$STATE_DIR" )
}
chk "outside tmux the state is the base directory" \
  "[ \"\$(dir_for -)\" = '$BASE' ]"
chk "the default socket keeps the base directory" \
  "[ \"\$(dir_for /private/tmp/tmux-501/default,123,0)\" = '$BASE' ]"
chk "any other socket gets a directory named after its path" \
  "[ \"\$(dir_for /private/tmp/tmux-501/teamsdemo,123,0)\" = '$BASE/servers/%2Fprivate%2Ftmp%2Ftmux-501%2Fteamsdemo' ]"
chk "a socket named default outside tmux's own directory is another server" \
  "[ \"\$(dir_for /tmp/elsewhere/default,123,0)\" = '$BASE/servers/%2Ftmp%2Felsewhere%2Fdefault' ]"
chk "socket paths that differ only in / and _ get different directories" \
  "[ \"\$(dir_for /tmp/a_b,1,0)\" != \"\$(dir_for /tmp/a/b,1,0)\" ]"
chk "an explicit TMUX_RADAR_STATE_DIR is used as given" \
  "[ \"\$(dir_for /private/tmp/tmux-501/teamsdemo,123,0 /given)\" = /given ]"

# --- 2. a throwaway server leaves the user's state alone ------------------------------
mkdir -p "$T/bin"
cat > "$T/start-agent.sh" <<EOF
#!/usr/bin/env bash
printf 'waiting at a prompt\n'
exec -a "$T/bin/claude" sleep 600
EOF
chmod +x "$T/start-agent.sh"
tmux -L default -f /dev/null new-session -d -s work -x 120 -y 30
tmux -L default new-window -t work 'sleep 600'
tmux -L default new-window -t work "bash $T/start-agent.sh"   # %2: no such pane on the throwaway server
tmux -L throwaway -f /dev/null new-session -d -s scratch -x 80 -y 24
DEF="$(tmux -L default display-message -p '#{socket_path}'),1,0"
TMP_SRV="$(tmux -L throwaway display-message -p '#{socket_path}'),1,0"
APANE="$(tmux -L default display-message -p -t work:2 '#{pane_id}')"
APID="$(tmux -L default display-message -p -t work:2 '#{pane_pid}')"
sleep 0.5

TMUX="$DEF" "$N" agent-register claude s:main1 "$APID" "$APANE" /tmp/proj
TMUX="$DEF" "$N" mark "$APANE" claude "Claude finished — your turn" s:main1
TMUX="$DEF" "$N" tick
TMUX="$DEF" "$MRU" "$APANE"
chk "the default server writes the base directory" \
  "awk -F'\t' -v p='$APANE' '\$1==p && \$4==\"s:main1\"' '$BASE/need-input' | grep -q ."
cp "$BASE/need-input" "$T/marks.before"; cp "$BASE/agent-registry" "$T/reg.before"
cp "$BASE/window-mru" "$T/wmru.before"; cp "$BASE/pane-mru" "$T/pmru.before"

rm -f "$BASE/.ai-live-at"
TMUX="$TMP_SRV" "$N" tick                       # what loading the plugin there runs
TMUX="$TMP_SRV" "$N" mark %0 claude "Claude needs your permission" s:other1
TMUX="$TMP_SRV" "$MRU" %0
chk "a tick on another server leaves the marks of the default one" \
  "cmp -s '$T/marks.before' '$BASE/need-input'"
chk "and its registry, panes included" \
  "cmp -s '$T/reg.before' '$BASE/agent-registry'"
chk "that server records its own marks in its own directory" \
  "awk -F'\t' '\$4==\"s:other1\"' \"$BASE\"/servers/*/need-input | grep -q ."
chk "and its own focus history" \
  "ls \"$BASE\"/servers/*/pane-mru \"$BASE\"/servers/*/window-mru >/dev/null 2>&1"
chk "the focus history of the default server is unchanged" \
  "cmp -s '$T/wmru.before' '$BASE/window-mru' && cmp -s '$T/pmru.before' '$BASE/pane-mru'"
chk "nothing it wrote shows up in the default directory" \
  "! grep -q 's:other1' '$BASE/need-input'"

TMUX="$DEF" "$N" tick
chk "the default server still has its mark afterwards" \
  "awk -F'\t' -v p='$APANE' '\$1==p && \$4==\"s:main1\"' '$BASE/need-input' | grep -q ."
chk "and the agent row still names its pane" \
  "awk -F'\t' -v p='$APANE' '\$2==\"s:main1\" && \$4==p' '$BASE/agent-registry' | grep -q ."

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
