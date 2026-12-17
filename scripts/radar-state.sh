#!/usr/bin/env bash
# shellcheck shell=bash
# Where radar keeps its state, defined once for every script. Sourced, never
# executed; sets STATE_DIR.
#
# State belongs to one tmux server. Pane ids (%12) only mean something on the
# server that issued them, and every writer drops marks whose pane the server
# it talks to does not have. A second server that loads the same tmux.conf (a
# throwaway `tmux -L test`, an agent team's swarm) used to share the user's
# state: its first tick found none of the user's panes, stripped the pane from
# every registry row, wiped the marks and the scanner samples, and the user's
# server then read every agent as working and announced each as finished.
#
# So the default socket keeps the base directory, and any other socket gets a
# directory of its own under servers/, named after its percent-encoded path.
# The server is the one plain `tmux` reaches: $TMUX when set, the default
# socket otherwise. Background sessions outside tmux therefore report to the
# default server, and a user whose main server runs on another socket does
# not see them there. An
# explicit TMUX_RADAR_STATE_DIR is used as given: tests set it, and the delayed
# ticks radar schedules carry the directory of the server that scheduled them.
# yagni: servers/<socket> directories are never removed; each is a few small
# files, so a cleanup pass waits until throwaway servers make them pile up.
if [ -n "${TMUX_RADAR_STATE_DIR:-${TMUX_SWITCHER_STATE_DIR:-}}" ]; then
  STATE_DIR="${TMUX_RADAR_STATE_DIR:-$TMUX_SWITCHER_STATE_DIR}"
else
  STATE_DIR="$HOME/.local/state/tmux"
  _radar_sock="${TMUX:-}"
  _radar_sock="${_radar_sock%%,*}"
  _radar_dir="${_radar_sock%/*}"
  # the default server is the `default` socket in tmux's own tmux-<uid>
  # directory; `-S /elsewhere/default` is another server
  if [ -n "$_radar_sock" ] && ! { [ "${_radar_sock##*/}" = default ] && [ "${_radar_dir##*/}" = "tmux-${UID:-$(id -u)}" ]; }; then
    # percent-encode % and / so every socket path names a distinct directory
    _radar_sock="${_radar_sock//[%]/%25}"
    STATE_DIR="$STATE_DIR/servers/${_radar_sock//\//%2F}"
  fi
  unset _radar_sock _radar_dir
fi
