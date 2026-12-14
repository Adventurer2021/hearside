#!/bin/bash
# Runs after a captions session (launched by dictate.py): works out who spoke
# when and writes a speaker-labelled transcript next to the live one, e.g.
#   ~/Transcripts/2026-10-09_14-02-17.txt          live captions
#   ~/Transcripts/2026-10-09_14-02-17-speakers.txt  Speaker 1 / Speaker 2 ...
# Everything runs offline, at low CPU priority, one job at a time, and inside a
# sandbox with no network at all (unshare --net), so nothing can leave the machine.
#
# Usage: speakers.sh call.wav live-transcript.txt
set -uo pipefail

# Programs and models are shared, read-only, in the HearSide folder (normally /opt/hearside);
# the log is per user.
DIR="$(dirname "$(readlink -f "$0")")"
STATE="$HOME/.local/share/hearside"
mkdir -p "$STATE"
LOG="$STATE/speakers.log"
for CONF in "$DIR/hearside.env" "$HOME/.config/voice-dictation.env"; do
    [ -f "$CONF" ] && { set -a; . "$CONF"; set +a; }
done
export HF_HOME="$DIR/hf" HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1 PYANNOTE_METRICS_ENABLED=0

WAV="$1"
LIVE="$2"
OUT="${LIVE%.txt}-speakers.txt"
SEG="${XDG_RUNTIME_DIR:-/tmp}/speakers-$$.json"

log() { echo "$(date '+%F %T') $*" >> "$LOG"; }
notify() { notify-send -a HearSide -i dictation-listening "$@" 2>/dev/null || true; }
fail() {
    log "FAILED: $*"
    notify -u critical "Speaker labels failed" "The live transcript is fine. Details: $LOG"
    rm -f "$SEG"
    exit 1
}

if [ -f "$LOG" ] && [ "$(stat -c %s "$LOG")" -gt 1000000 ]; then mv -f "$LOG" "$LOG.1"; fi

# No network inside the sandbox. If neither tool works here, refuse rather than run unsandboxed.
# Ubuntu (apparmor_restrict_unprivileged_userns=1) blocks plain unshare but allows bubblewrap.
if unshare --user --net --map-current-user true 2>/dev/null; then
    SANDBOX=(unshare --user --net --map-current-user)
elif command -v bwrap >/dev/null && bwrap --unshare-net --dev-bind / / true 2>/dev/null; then
    SANDBOX=(bwrap --unshare-net --dev-bind / /)
else
    fail "no network-less sandbox available (tried unshare --user --net and bwrap --unshare-net)"
fi

exec 9>"${XDG_RUNTIME_DIR:-/tmp}/speakers.lock"
flock 9

log "start: $(basename "$WAV")"
nice -n 10 "${SANDBOX[@]}" "$DIR/speakers-venv/bin/python3" "$DIR/diarize.py" "$WAV" "$SEG" >> "$LOG" 2>&1 \
    || fail "diarize.py exited $?"
nice -n 10 "${SANDBOX[@]}" "$DIR/venv/bin/python3" "$DIR/label_speakers.py" "$WAV" "$SEG" "$LIVE" "$OUT" >> "$LOG" 2>&1 \
    || fail "label_speakers.py exited $?"
rm -f "$SEG"

if [ "${CAPTION_KEEP_AUDIO:-1}" = "0" ]; then
    rm -f "$WAV"
    log "audio deleted (CAPTION_KEEP_AUDIO=0)"
fi
log "done: $(basename "$OUT")"
# Let the next queued call start now; the notice below can wait a long time for a click.
flock -u 9; exec 9>&-

# Clicking the notice (or "Open transcript") opens the file; "Open folder" shows it in the
# file manager. Gives up waiting after 12 hours. Older notify-send without buttons: plain notice.
ACTION=$(timeout 12h notify-send -a HearSide -i dictation-listening \
    -A default="Open transcript" -A open="Open transcript" -A folder="Open folder" \
    "Speaker-labeled transcript ready" "$OUT" 2>/dev/null)
case $? in
    0) ;;
    124) exit 0 ;;
    *) notify "Speaker-labeled transcript ready" "$OUT"; exit 0 ;;
esac
case "$ACTION" in
    default|open) xdg-open "$OUT" >/dev/null 2>&1 & ;;
    folder)
        if command -v dolphin >/dev/null; then dolphin --select "$OUT" >/dev/null 2>&1 &
        else xdg-open "$(dirname "$OUT")" >/dev/null 2>&1 &
        fi ;;
esac
