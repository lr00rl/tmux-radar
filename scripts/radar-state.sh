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
# directory of its own under servers/, named after its path. The server is the
# one plain `tmux` reaches: $TMUX when set, the default socket otherwise. An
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
  case "${_radar_sock##*/}" in
    ''|default) ;;
    *) STATE_DIR="$STATE_DIR/servers/${_radar_sock//[^A-Za-z0-9._-]/_}" ;;
  esac
  unset _radar_sock
fi
