#!/bin/bash
# Tests for push-architecture helpers (no Wayland / Mac required).
set -euo pipefail

TEST_HOME=$(mktemp -d)
export HOME="$TEST_HOME"
export CLIPBOARD_SYNC_STATE="$TEST_HOME/state"
export CLIPBOARD_SYNC_CONFIG="$TEST_HOME/config.ini"
mkdir -p "$CLIPBOARD_SYNC_STATE"
trap 'rm -rf "$TEST_HOME"' EXIT

# shellcheck disable=SC1091
source "$(dirname "$0")/../../bin/clipboard-sync"

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }

[[ "$MACOS_EVENT_MODE" == "fifo" ]] || fail "default macos_event_mode should be fifo (got $MACOS_EVENT_MODE)"
pass "default macos_event_mode=fifo"

[[ "$POLL_INTERVAL" == "30" ]] || fail "default poll_interval should be 30"
pass "default poll_interval=30"

h1=$(get_text_hash "hello")
h2=$(get_text_hash "hello")
h3=$(get_text_hash "hello ")
[[ "$h1" == "$h2" ]] || fail "identical text should hash equal"
[[ "$h1" == "$h3" ]] || fail "trailing whitespace should be ignored in text hash"
pass "text hash stable / trims trailing space"

setup
write_text_hash "abc"
[[ "$(read_text_hash)" == "abc" ]] || fail "read/write text hash"
with_lock write_text_hash "def"
[[ "$(read_text_hash)" == "def" ]] || fail "with_lock write"
pass "state + flock"

apply_text_to_linux() {
    # The inbound path must claim the hash before wl-copy; otherwise the
    # wl-paste --watch worker echoes the text back to the Mac.
    [[ "$(read_text_hash)" == "$(get_text_hash "$1")" ]] \
        || fail "text hash not claimed before wl-copy"
    printf '%s' "$1" > "$TEST_HOME/applied_text"
    return 0
}
notify_linux() { :; }
ENABLE_TEXT=true
MIN_LENGTH=1
b64=$(printf 'pushed-from-mac' | base64 -w0 2>/dev/null || printf 'pushed-from-mac' | base64)
apply_macos_text_payload "$b64"
[[ -f "$TEST_HOME/applied_text" ]] || fail "text not applied"
[[ "$(cat "$TEST_HOME/applied_text")" == "pushed-from-mac" ]] || fail "wrong text applied"
[[ "$(read_text_hash)" == "$(get_text_hash 'pushed-from-mac')" ]] || fail "hash not updated after apply"
pass "TEXT payload apply"

rm -f "$TEST_HOME/applied_text"
apply_macos_text_payload "$b64"
[[ ! -f "$TEST_HOME/applied_text" ]] || fail "duplicate TEXT should be skipped"
pass "TEXT echo-loop guard"

handle_fifo_line "TEXT:$b64"
handle_fifo_line "PING"
pass "fifo line dispatch"

# FIFO burst coalescing: a backlog of stale events must only apply the latest
# effective event instead of replaying every historical clipboard entry.
burst_log="$TEST_HOME/burst_handled"
: > "$burst_log"
handle_fifo_line() {
    printf '%s\n' "$1" >> "$burst_log"
}
sawf="$TEST_HOME/saw"
: > "$sawf"
b64_1=$(printf 'first' | base64 -w0 2>/dev/null || printf 'first' | base64)
b64_2=$(printf 'second' | base64 -w0 2>/dev/null || printf 'second' | base64)
b64_3=$(printf 'third' | base64 -w0 2>/dev/null || printf 'third' | base64)
printf 'TEXT:%s\nTEXT:%s\nTEXT:%s\nPING\n' "$b64_1" "$b64_2" "$b64_3" | consume_fifo_stream "$sawf"
[[ "$(wc -l < "$burst_log" | tr -d ' ')" == "1" ]] || fail "expected 1 coalesced event, got $(cat "$burst_log")"
[[ "$(cat "$burst_log")" == "TEXT:$b64_3" ]] || fail "expected newest non-PING event TEXT:$b64_3, got $(cat "$burst_log")"
[[ -s "$sawf" ]] || fail "saw file should be marked"
pass "FIFO burst coalescing keeps only newest non-PING event"

# Test seed_initial_state with a fake wl-paste binary on PATH (since timeout execs it).
: > "$STATE_TEXT_HASH"
: > "$STATE_IMAGE_HASH"
mkdir -p "$TEST_HOME/bin"
cat > "$TEST_HOME/bin/wl-paste" << 'EOF'
#!/bin/bash
if [[ "$*" == *"--list-types"* ]]; then
    printf 'text/plain\n'
else
    printf '%s' "${FAKE_WL_PASTE_TEXT:-}"
fi
EOF
chmod +x "$TEST_HOME/bin/wl-paste"
orig_path="$PATH"
export PATH="$TEST_HOME/bin:$PATH"
FAKE_WL_PASTE_TEXT="preexisting-linux-text" seed_initial_state
[[ "$(read_text_hash)" == "$(get_text_hash 'preexisting-linux-text')" ]] \
    || fail "seed_initial_state should seed empty text_hash"
FAKE_WL_PASTE_TEXT="newer-linux-text" seed_initial_state
[[ "$(read_text_hash)" == "$(get_text_hash 'preexisting-linux-text')" ]] \
    || fail "seed_initial_state must not overwrite existing text_hash"
export PATH="$orig_path"
pass "seed_initial_state initializes empty state without overwriting existing state"

# Path validation (real apply_macos_imgfile; scp must not run)
if apply_macos_imgfile "/etc/passwd"; then
    fail "should reject non-/tmp path"
fi
if apply_macos_imgfile "/tmp/../etc/passwd"; then
    fail "should reject path with .."
fi
pass "IMGFILE path validation"

cat > "$CLIPBOARD_SYNC_CONFIG" << 'INI'
[remote]
user = alice
host = 10.0.0.2
image_copy_path = /Users/alice/scripts/imagecopy

[sync]
macos_event_mode = fifo
macos_event_fifo = /tmp/custom.fifo
macos_push_image = /tmp/custom.png
poll_interval = 45

[ssh]
mux_enabled = true
mux_persist = 120
INI
parse_config "$CLIPBOARD_SYNC_CONFIG"
[[ "$REMOTE_USER" == "alice" ]] || fail "parse user"
[[ "$REMOTE_HOST" == "10.0.0.2" ]] || fail "parse host"
[[ "$MACOS_EVENT_FIFO" == "/tmp/custom.fifo" ]] || fail "parse fifo"
[[ "$MACOS_PUSH_IMAGE" == "/tmp/custom.png" ]] || fail "parse push image"
[[ "$POLL_INTERVAL" == "45" ]] || fail "parse poll"
[[ "$SSH_MUX_PERSIST" == "120" ]] || fail "parse mux_persist"
pass "parse_config new keys"

echo "All push-protocol tests passed."
