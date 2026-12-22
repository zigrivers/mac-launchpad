#!/usr/bin/env bash
#
# scripts/stop.sh — `launchpad stop <port>`
#
# Stops the app listening on a port, plus its child processes, but only if it
# runs from the same git worktree as the caller. This is the safe replacement
# for `pkill`, which matches by name and can take down unrelated apps.
#
# Exit codes: 0 stopped or already free, 1 refused or still running, 2 bad usage.

set -uo pipefail
unset GIT_DIR GIT_WORK_TREE   # git hooks set these, and they would override -C

refuse() { printf 'Refused, nothing was stopped: %s\n' "$1" >&2; exit 1; }
worktree_of() { git -C "$1" rev-parse --show-toplevel 2>/dev/null; }
folder_of() { lsof -a -p "$1" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p'; }
parent_of() { ps -o ppid= -p "$1" | tr -d ' '; }

# Prints the pid and every process below it.
tree_of() {
  local child
  echo "$1"
  for child in $(ps -axo pid=,ppid= | awk -v p="$1" '$2 == p { print $1 }'); do tree_of "$child"; done
}

# True if launchd keeps this process running, directly or through a wrapper in
# the same worktree. Parents elsewhere don't count: they are the terminal or
# agent host that started the app, and launchd manages some of those too.
is_service() {
  local pid="$1" services
  services="$(launchctl list | awk '$1 ~ /^[0-9]+$/ && $3 !~ /^application\./ { print $1 }')"
  while [ "${pid:-0}" -gt 1 ] && [ "$(worktree_of "$(folder_of "$pid")")" = "$mine" ]; do
    grep -qx "$pid" <<<"$services" && return 0
    pid="$(parent_of "$pid")"
  done
  return 1
}

port="${1:-}"
if [ "$#" -ne 1 ] || ! [[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] || [ "$port" -gt 65535 ]; then
  echo "usage: launchpad stop <port>   (for example: launchpad stop 5173)" >&2; exit 2
fi

listeners() { lsof -nP -iTCP:"$port" -sTCP:LISTEN -t; }
pids="$(listeners)"
[ -n "$pids" ] || { echo "Nothing of yours is listening on port $port."; exit 0; }

mine="$(worktree_of .)"
[ -n "$mine" ] || refuse "run this from inside your project's worktree."
[ "$(git rev-parse --absolute-git-dir)" != "$(cd "$(git rev-parse --git-common-dir)" && pwd -P)" ] ||
  refuse "this is the main project folder, where the owner's own copy may run. If you started the app, use kill with its exact PID."

# Check every listener before stopping any of them.
for pid in $pids; do
  folder="$(folder_of "$pid")"
  [ -n "$folder" ] && [ "$(worktree_of "$folder")" = "$mine" ] ||
    refuse "PID $pid on port $port runs from ${folder:-an unknown folder}, not this worktree ($mine)."
  ! is_service "$pid" || refuse "PID $pid on port $port is a background service that macOS keeps running."
done

targets="$(for pid in $pids; do tree_of "$pid"; done | sort -un)"
# shellcheck disable=SC2086  # one argument per pid
ps -o pid=,command= -p "$(echo $targets | tr ' ' ',')" | cut -c1-150
# shellcheck disable=SC2086
kill $targets 2>/dev/null

for _ in $(seq 1 50); do
  left="$(for pid in $targets; do kill -0 "$pid" 2>/dev/null && echo "$pid"; done)"
  [ -z "$left" ] && break
  sleep 0.1
done
[ -z "$left" ] || { echo "Still running after 5 seconds: PID" $left >&2; exit 1; }
[ -z "$(listeners)" ] || { echo "Stopped, but something started on port $port again. Stop the watcher that restarts it." >&2; exit 1; }
echo "Stopped. Port $port is free."
