#!/usr/bin/env bash
# tests/test-stop.sh — `launchpad stop <port>` against real throwaway servers.
cd "$(dirname "$0")/.." || exit 1
. tests/lib.sh
LP="$PWD/scripts/launchpad"
TMP="$(cd "$(mktemp -d)" && pwd -P)"
LABEL="launchpad.test-stop.$$"
STARTED=""
cleanup() {
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null
  launchctl bootout "gui/$(id -u)/$LABEL.host" 2>/dev/null
  for p in $STARTED; do kill "$p" 2>/dev/null; done
  rm -rf "$TMP"
}
trap cleanup EXIT

git init -q "$TMP/app"
git -C "$TMP/app" -c user.name=t -c user.email=t@t -c core.hooksPath=/dev/null commit -q --allow-empty -m init
git -C "$TMP/app" worktree add -q "$TMP/app/.worktrees/mine" -b mine
git -C "$TMP/app" worktree add -q "$TMP/app/.worktrees/other" -b other
MINE="$TMP/app/.worktrees/mine"; OTHER="$TMP/app/.worktrees/other"
mkdir "$MINE/sub"

# Listens on <host> <port>, starts one child, and records the child's pid.
cat > "$TMP/server.py" <<'PY'
import socket, subprocess, sys, time
host, port, pidfile = sys.argv[1], int(sys.argv[2]), sys.argv[3]
s = socket.socket(socket.AF_INET6 if ":" in host else socket.AF_INET)
s.bind((host, port)); s.listen()
child = subprocess.Popen(["sleep", "120"])
open(pidfile, "w").write(str(child.pid))
time.sleep(120)
PY
free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }
wait_file() { for _ in $(seq 1 50); do [ -s "$1" ] && return; sleep 0.1; done; echo "server did not start: $1"; exit 1; }
serve() { # serve <folder> <host> <port> <name>; sets PID and CHILD
  ( cd "$1" && exec python3 "$TMP/server.py" "$2" "$3" "$TMP/$4" ) & PID=$!
  disown "$PID"; wait_file "$TMP/$4"; CHILD="$(cat "$TMP/$4")"; STARTED="$STARTED $PID $CHILD"
}
alive() { kill -0 "$1" 2>/dev/null && echo alive || echo gone; }
stop_from() { ( cd "$1" && bash "$LP" stop "${@:2}" >"$TMP/out" 2>&1 ); echo $?; }
said() { grep -q "$1" "$TMP/out" && echo yes || cat "$TMP/out"; }

P="$(free_port)"; serve "$MINE/sub" 127.0.0.1 "$P" own
assert_eq "$(stop_from "$MINE" "$P")" 0        "stops a server from the same worktree"
assert_eq "$(alive "$PID") $(alive "$CHILD")" "gone gone" "the server and its child are both gone"
assert_eq "$(stop_from "$MINE" "$P")" 0        "an already free port is success"

P="$(free_port)"; serve "$OTHER" 127.0.0.1 "$P" other
assert_eq "$(stop_from "$MINE" "$P")" 1        "refuses another worktree's server"
assert_eq "$(said "not this worktree")" yes "  ...and says why"
assert_eq "$(alive "$PID") $(alive "$CHILD")" "alive alive" "the other worktree's server survives"

P="$(free_port)"; serve "$TMP/app" 127.0.0.1 "$P" main
assert_eq "$(stop_from "$MINE" "$P")" 1        "refuses the main folder's server"
assert_eq "$(said "not this worktree")" yes "  ...and says why"
assert_eq "$(stop_from "$TMP/app" "$P")" 1     "refuses it even when run from the main folder"
assert_eq "$(said "main project folder")" yes "  ...and says why"
assert_eq "$(alive "$PID")" alive              "the main folder's server survives"

P="$(free_port)"; serve "$TMP" 127.0.0.1 "$P" outside
assert_eq "$(stop_from "$MINE" "$P")" 1        "refuses a server outside any project"
assert_eq "$(said "not this worktree")" yes "  ...and says why"
assert_eq "$(alive "$PID")" alive              "the outside server survives"

P="$(free_port)"
serve "$MINE" 127.0.0.1 "$P" mixed-a; A="$PID"
serve "$OTHER" ::1 "$P" mixed-b
assert_eq "$(stop_from "$MINE" "$P")" 1        "refuses a port shared with another worktree"
assert_eq "$(said "not this worktree")" yes "  ...and says why"
assert_eq "$(alive "$A") $(alive "$PID")" "alive alive" "nothing on the shared port is stopped"

P="$(free_port)"
cat > "$TMP/job.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>Label</key><string>$LABEL</string>
<key>WorkingDirectory</key><string>$MINE</string>
<key>RunAtLoad</key><true/>
<key>ProgramArguments</key><array><string>$(command -v python3)</string><string>$TMP/server.py</string><string>127.0.0.1</string><string>$P</string><string>$TMP/job</string></array>
</dict></plist>
PLIST
launchctl bootstrap "gui/$(id -u)" "$TMP/job.plist"; wait_file "$TMP/job"
STARTED="$STARTED $(cat "$TMP/job")"
assert_eq "$(stop_from "$MINE" "$P")" 1        "refuses a background service macOS manages"
assert_eq "$(said "background service")" yes "  ...and says why"
assert_eq "$(alive "$(cat "$TMP/job")")" alive "the background service survives"

# Cursor's agent host is a launchd job, but the apps its agents start are not.
P="$(free_port)"
cat > "$TMP/host.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>Label</key><string>$LABEL.host</string>
<key>WorkingDirectory</key><string>/</string>
<key>RunAtLoad</key><true/>
<key>ProgramArguments</key><array><string>/bin/bash</string><string>-c</string><string>(cd "$MINE" &amp;&amp; exec "$(command -v python3)" "$TMP/server.py" 127.0.0.1 $P "$TMP/hosted") &amp; wait; sleep 60</string></array>
</dict></plist>
PLIST
launchctl bootstrap "gui/$(id -u)" "$TMP/host.plist"; wait_file "$TMP/hosted"
assert_eq "$(stop_from "$MINE" "$P")" 0        "stops an app started by an agent host that macOS manages"

for bad in "" node 0 70000 "80 -u"; do
  assert_eq "$(stop_from "$MINE" "$bad")" 2    "rejects bad port [$bad]"
done
assert_eq "$(stop_from "$MINE" 3000 -n)" 2     "rejects extra arguments"

t_done
