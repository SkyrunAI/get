#!/bin/sh
# What jetson.sh does to the key a board recovers with, and what it hands the
# board to.
#
# The board keeps that key, so the one thing that must never happen is losing a
# working key to one that does not join. These run jetson.sh the way a board
# does, with every command it shells out to answering the way the case says the
# world is.
#
# Destructive: it writes /etc/skyrun. The CI runner is disposable.
set -eu

KEY=/etc/skyrun/tailnet-authkey
BIN=/tmp/stubs
OLD=tskey-the-key-this-board-already-had
NEW=tskey-the-replacement
SERVER=fleet.example:5000

no() { echo "FAIL: $1"; exit 1; }

# The fleet server is a curl that answers one address with one script. The
# script says it ran, and which server it was told it came from.
stubs() {
    rm -rf "$BIN"; mkdir -p "$BIN"
    printf '#!/bin/sh\nexit 0\n' > "$BIN/sleep"
    printf '#!/bin/sh\necho ci-board\n' > "$BIN/hostnamectl"
    cat > "$BIN/curl" <<STUB
#!/bin/sh
echo "\$*" >> /tmp/asked
out=""
for a; do
    case "\$a" in https://$SERVER/start) known=yes ;; esac
    [ "\$prev" = -o ] && out="\$a"
    prev="\$a"
done
[ "\${known:-}" = yes ] && [ -e /tmp/server-up ] || exit 22
echo 'echo "\$FLEET" > /tmp/started' > "\$out"
STUB
    chmod 755 "$BIN"/*
}

# $1 is what `tailscale up` does, $2 what `tailscale status` reports.
tailscale_says() {
    cat > "$BIN/tailscale" <<STUB
#!/bin/sh
echo "\$*" >> /tmp/tailscale
case "\$1" in
status) echo '{"BackendState": "$2"}'; exit 0 ;;
up)     [ "$1" = ok ] && exit 0
        echo "invalid key: unauthorized" >&2; exit 1 ;;
esac
exit 0
STUB
    chmod 755 "$BIN/tailscale"
}

run() {
    rm -f /tmp/started /tmp/asked /tmp/tailscale
    ( PATH="$BIN:$PATH"; export PATH TS_AUTHKEY="$1" FLEET="$SERVER"; sh jetson.sh >/tmp/run.log 2>&1 )
}

stubs
install -d -m 755 /etc/skyrun
touch /tmp/server-up

echo "== a board with no key gets the one it enrolled with"
rm -f "$KEY"
tailscale_says ok NeedsLogin
run "$NEW" || no "enrolling a fresh board failed: $(tail -3 /tmp/run.log)"
[ "$(cat "$KEY")" = "$NEW" ] || no "the key the board joined with was not kept"
echo "   ok"

echo "== a replacement that will not join does not replace the key"
printf '%s\n' "$OLD" > "$KEY"; chmod 600 "$KEY"
tailscale_says refuse NeedsLogin
run "$NEW" && no "jetson.sh reported success on a key that would not join"
[ "$(cat "$KEY")" = "$OLD" ] || no "a key that would not join replaced a working one"
[ ! -e "$KEY.staged" ] || no "the refused key was left staged on the board"
echo "   ok"

echo "== a replacement that joins does replace the key"
printf '%s\n' "$OLD" > "$KEY"; chmod 600 "$KEY"
tailscale_says ok NeedsLogin
run "$NEW" || no "enrolling with a good key failed: $(tail -3 /tmp/run.log)"
[ "$(cat "$KEY")" = "$NEW" ] || no "the key that joined was not kept"
echo "   ok"

echo "== on a board already on the tailnet, the key is kept, because nothing checked the new one"
# `tailscale up` returns at once on a Running node without asking the control
# server, so its success says nothing about the key it was handed.
printf '%s\n' "$OLD" > "$KEY"; chmod 600 "$KEY"
tailscale_says ok Running
run "$NEW" || no "re-running on a healthy board failed: $(tail -3 /tmp/run.log)"
[ "$(cat "$KEY")" = "$OLD" ] || no "an unchecked key overwrote the one that works"
echo "   ok"

echo "== on a stopped board the key is kept too: it is still logged in"
# Stopped is a client that is logged in and switched off. Starting it uses the
# login it already had, so the key it was handed went just as unchecked.
printf '%s\n' "$OLD" > "$KEY"; chmod 600 "$KEY"
tailscale_says ok Stopped
run "$NEW" || no "re-running on a stopped board failed: $(tail -3 /tmp/run.log)"
[ "$(cat "$KEY")" = "$OLD" ] || no "an unchecked key overwrote the one that works"
echo "   ok"

echo "== a board on the tailnet with no key gets one, unchecked or not"
# Every board enrolled before the key was kept is this board. An unchecked key
# beats no key: without one it cannot log itself back in at all.
rm -f "$KEY"
tailscale_says ok Running
run "$NEW" || no "seeding a healthy board failed: $(tail -3 /tmp/run.log)"
[ "$(cat "$KEY")" = "$NEW" ] || no "a board with no key was left with none"
echo "   ok"

echo "== the key is root-only"
[ "$(stat -c %a "$KEY")" = 600 ] || no "the key is $(stat -c %a "$KEY"), not 600"
echo "   ok"

echo "== an interactive enrolment writes no key"
rm -f "$KEY"
tailscale_says ok NeedsLogin
( PATH="$BIN:$PATH"; export PATH FLEET="$SERVER"; unset TS_AUTHKEY; sh jetson.sh >/tmp/run.log 2>&1 ) ||
    no "interactive enrolment failed: $(tail -3 /tmp/run.log)"
[ ! -e "$KEY" ] || no "an interactive enrolment invented a key"
echo "   ok"

echo "== once joined, the board runs the script the server it was given answers with"
tailscale_says ok NeedsLogin
run "$NEW" || no "enrolling failed: $(tail -3 /tmp/run.log)"
[ "$(cat /tmp/started 2>/dev/null)" = "$SERVER" ] || no "the start script did not run, or was not told its server"
[ "$(grep -c . /tmp/asked)" = 1 ] || no "the board asked for more than the start script: $(cat /tmp/asked)"
echo "   ok"

echo "== a board that could not join is handed to nobody"
tailscale_says refuse NeedsLogin
run "$NEW" && no "jetson.sh reported success on a key that would not join"
[ ! -e /tmp/started ] || no "a board that did not join ran the start script"
echo "   ok"

echo "== a server that never answers is a failed enrolment"
rm /tmp/server-up
tailscale_says ok NeedsLogin
run "$NEW" && no "jetson.sh reported success with no start script"
[ ! -e /tmp/started ] || no "something ran with no answer from the server"
touch /tmp/server-up
echo "   ok"

echo "== with no server named, it stops before it joins"
tailscale_says ok NeedsLogin
rm -f /tmp/tailscale
( PATH="$BIN:$PATH"; export PATH TS_AUTHKEY="$NEW"; unset FLEET; sh jetson.sh >/tmp/run.log 2>&1 ) &&
    no "jetson.sh ran with no server to hand over to"
[ ! -e /tmp/tailscale ] || no "it joined the tailnet with nobody to hand the board to"
echo "   ok"
