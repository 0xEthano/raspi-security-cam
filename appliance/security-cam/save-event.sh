#!/bin/bash
# Motion event hook.
#
# A motion trigger creates (or extends) an event capture window. The active
# event receives the last PRE_ROLL_SEGMENTS completed 30-second segments,
# up to and including the one that finished just before the trigger, then
# POST_TRIGGER_SEGMENTS more: the segment that was being recorded when the
# trigger fired, and the ones after it. Defaults are 12 and 13 (six minutes
# before, at least six minutes after); both can be changed in
# /etc/security-cam/storage.conf.
#
# The ring buffer lives in RAM (/run/security-cam/ring), so segments are
# COPIED to the recording disk. Nothing reaches the disk unless Motion
# detects something. Each copy is written under a hidden temporary name and
# renamed into place, so a segment-*.avi in an event folder is always
# complete. Event state also lives in RAM: after a reboot or power cut there
# is no stale "event in progress" left behind to block the next event.
set -euo pipefail

umask 077

STORAGE_ROOT="/var/lib/security-cam"
SAVED_DIR="$STORAGE_ROOT/saved_events"
RAM_ROOT="/run/security-cam"
RING_DIR="$RAM_ROOT/ring"
SEGMENT_LIST="$RING_DIR/segments.list"
STATE_FILE="$RAM_ROOT/current_event"
LOCK_FILE="$RAM_ROOT/event.lock"
PRUNE_SCRIPT="/opt/security-cam/prune-saved-events.sh"
CONFIG="/etc/security-cam/storage.conf"
POST_SEGMENTS=13
PREROLL_SEGMENTS=12
# The RAM ring lists 13 completed segments; 12 leaves a margin so the oldest
# pre-roll segment is not rotated out while it is being copied.
MAX_PREROLL_SEGMENTS=12
MAX_POST_SEGMENTS=60
MAX_GRACE_SECONDS=900
POLL_SECONDS=2

MODE="${1:-}"

# Optional overrides. Read as plain numbers; the file is not executed here.
config_int() {
    local key="$1" value
    [[ -r "$CONFIG" ]] || return 1
    value="$(sed -n "s/^${key}=\([0-9][0-9]*\)[[:space:]]*\$/\1/p" "$CONFIG" | tail -n 1)"
    [[ -n "$value" ]] || return 1
    printf '%d' "$((10#$value))"
}
if v="$(config_int PRE_ROLL_SEGMENTS)"; then
    PREROLL_SEGMENTS="$v"
fi
if v="$(config_int POST_TRIGGER_SEGMENTS)"; then
    POST_SEGMENTS="$v"
fi
(( PREROLL_SEGMENTS <= MAX_PREROLL_SEGMENTS )) || PREROLL_SEGMENTS="$MAX_PREROLL_SEGMENTS"
(( POST_SEGMENTS >= 1 )) || POST_SEGMENTS=1
(( POST_SEGMENTS <= MAX_POST_SEGMENTS )) || POST_SEGMENTS="$MAX_POST_SEGMENTS"

# Motion hooks must never create event state or recordings on the system
# disk when the dedicated recording filesystem is missing.
if ! /usr/bin/mountpoint -q "$STORAGE_ROOT"; then
    logger -t security-cam -- "recording storage is not mounted at $STORAGE_ROOT; ignoring event hook"
    exit 1
fi

if ! /usr/bin/mountpoint -q "$RAM_ROOT"; then
    logger -t security-cam -- "RAM buffer $RAM_ROOT is not mounted; ignoring event hook"
    exit 1
fi

mkdir -p "$SAVED_DIR"
exec 9>"$LOCK_FILE"

log_msg() {
    logger -t security-cam -- "$*"
}

list_indices() {
    [[ -r "$SEGMENT_LIST" ]] || return 0
    sed -n 's#^segment-\([0-9][0-9]*\)\.avi$#\1#p' "$SEGMENT_LIST"
}

latest_completed_index() {
    list_indices | tail -n 1
}

latest_ring_index() {
    find "$RING_DIR" -maxdepth 1 -type f -name 'segment-*.avi' -printf '%f\n' \
        | sed -n 's#^segment-\([0-9][0-9]*\)\.avi$#\1#p' \
        | LC_ALL=C sort -n | tail -n 1
}

copy_if_absent() {
    local src="$1" dest_dir="$2" base tmp
    base="$(basename "$src")"
    [[ -e "$dest_dir/$base" ]] && return 0
    tmp="$dest_dir/.$base.part"
    # The ring may delete its name for this segment while we copy; the
    # open file stays readable, so the copy still completes.
    if cp -- "$src" "$tmp" 2>/dev/null; then
        mv -f -- "$tmp" "$dest_dir/$base"
    else
        rm -f -- "$tmp"
        log_msg "warning: could not copy $base to $dest_dir (disk full or segment already rotated out)"
    fi
}

copy_preroll() {
    local dest="$1" base_index="$2"
    local -a candidates
    (( PREROLL_SEGMENTS > 0 )) || return 0
    mapfile -t candidates < <(
        # Include the base segment itself: it is the last one that finished
        # before the trigger. (The original code used "< base" here, while
        # post-trigger collection starts at base + 1, so the 30 seconds right
        # before every trigger were never saved.)
        list_indices | awk -v base="$base_index" '$1 <= base' | tail -n "$PREROLL_SEGMENTS"
    )

    local idx src
    for idx in "${candidates[@]}"; do
        src="$RING_DIR/segment-${idx}.avi"
        [[ -f "$src" ]] && copy_if_absent "$src" "$dest"
    done
    return 0
}

write_state() {
    local ts="$1" dest="$2" base="$3" deadline="$4"
    local tmp="${STATE_FILE}.tmp.$$"
    printf '%s\n%s\n%s\n%s\n' "$ts" "$dest" "$base" "$deadline" > "$tmp"
    chmod 0600 "$tmp"
    mv -f -- "$tmp" "$STATE_FILE"
}

read_state() {
    [[ -f "$STATE_FILE" ]] || return 1
    mapfile -t STATE < "$STATE_FILE"
    ((${#STATE[@]} >= 4)) || return 1
    STATE_TS="${STATE[0]}"
    STATE_DEST="${STATE[1]}"
    STATE_BASE="${STATE[2]}"
    STATE_DEADLINE="${STATE[3]}"
}

run_worker() {
    local dest base base_num deadline target idx idx_num src post_count now hard_deadline latest_deadline latest_base current_ring current_num

    while :; do
        flock -x 9
        if ! read_state; then
            flock -u 9
            exit 0
        fi
        dest="$STATE_DEST"
        base="$STATE_BASE"
        deadline="$STATE_DEADLINE"
        flock -u 9

        [[ -d "$dest" ]] || exit 0

        # If an event fires during the first segment after boot, there may be
        # no completed segment in the FFmpeg list yet. Wait for that first
        # completion, then treat it as the current segment (base = first-1).
        if [[ "$base" == "WAITING" ]]; then
            current_ring="$(latest_ring_index || true)"
            if [[ -z "$current_ring" ]]; then
                now="$(date +%s)"
                hard_deadline=$((deadline + MAX_GRACE_SECONDS))
                if (( now >= hard_deadline )); then
                    flock -x 9
                    if read_state && [[ "$STATE_BASE" == "WAITING" ]]; then
                        rm -f -- "$STATE_FILE"
                        log_msg "event $STATE_TS timed out before the ring created its first segment"
                    fi
                    flock -u 9
                    "$PRUNE_SCRIPT" || true
                    exit 0
                fi
                sleep "$POLL_SECONDS"
                continue
            fi

            # The newest ring filename is created as soon as FFmpeg starts a
            # segment. If no completed-list entry existed at trigger time,
            # treat that open filename as the segment containing the trigger.
            current_num=$((10#$current_ring))
            base_num=$((current_num - 1))
            flock -x 9
            if read_state && [[ "$STATE_BASE" == "WAITING" ]]; then
                write_state "$STATE_TS" "$STATE_DEST" "$base_num" "$STATE_DEADLINE"
                base="$base_num"
                deadline="$STATE_DEADLINE"
            else
                base="$STATE_BASE"
                deadline="$STATE_DEADLINE"
            fi
            flock -u 9
        fi

        base_num=$((10#$base))
        target=$((base_num + POST_SEGMENTS))

        # FFmpeg's segment list is updated only for completed segments.
        # Therefore anything present in this list is safe to copy; the
        # currently-open file is not listed yet.
        while read -r idx; do
            [[ -n "$idx" ]] || continue
            idx_num=$((10#$idx))
            (( idx_num > base_num && idx_num <= target )) || continue
            src="$RING_DIR/segment-${idx}.avi"
            [[ -f "$src" ]] || continue
            copy_if_absent "$src" "$dest"
        done < <(list_indices)

        post_count="$(find "$dest" -maxdepth 1 -type f -name 'segment-*.avi' -printf '%f\n' \
            | sed -n 's/^segment-\([0-9][0-9]*\)\.avi$/\1/p' \
            | awk -v base="$base_num" -v n="$POST_SEGMENTS" '$1 > base && $1 <= base + n' | wc -l)"

        if (( post_count >= POST_SEGMENTS )); then
            flock -x 9
            if read_state; then
                latest_deadline="$STATE_DEADLINE"
                latest_base="$STATE_BASE"
                if [[ "$latest_deadline" == "$deadline" && "$latest_base" == "$base" ]]; then
                    rm -f -- "$STATE_FILE"
                    log_msg "event $STATE_TS complete: $post_count post-trigger segments plus pre-roll in $dest"
                    flock -u 9
                    "$PRUNE_SCRIPT" || log_msg "warning: event pruning failed"
                    exit 0
                fi
            fi
            flock -u 9
        fi

        now="$(date +%s)"
        hard_deadline=$((deadline + MAX_GRACE_SECONDS))
        if (( now >= hard_deadline )); then
            flock -x 9
            if read_state; then
                latest_deadline="$STATE_DEADLINE"
                latest_base="$STATE_BASE"
                if [[ "$latest_deadline" == "$deadline" && "$latest_base" == "$base" ]]; then
                    rm -f -- "$STATE_FILE"
                    log_msg "event $STATE_TS timed out: saved $post_count post-trigger segments plus pre-roll in $dest"
                    flock -u 9
                    "$PRUNE_SCRIPT" || log_msg "warning: event pruning failed"
                    exit 0
                fi
            fi
            flock -u 9
        fi

        sleep "$POLL_SECONDS"
    done
}

case "$MODE" in
    start)
        TS="${2:?missing timestamp argument}"
        flock -x 9

        BASE="$(latest_completed_index || true)"
        now="$(date +%s)"
        new_deadline=$((now + POST_SEGMENTS * 30 + 60))

        if read_state; then
            DEST="$STATE_DEST"
            # A later trigger extends the existing capture so another six
            # minutes of post-trigger coverage are retained after that
            # newer trigger. If the ring has not produced a completed
            # segment yet, preserve the WAITING state.
            deadline="$STATE_DEADLINE"
            (( new_deadline > deadline )) && deadline="$new_deadline"
            state_base="$STATE_BASE"
            if [[ -n "$BASE" ]]; then
                copy_preroll "$DEST" "$BASE"
                state_base="$BASE"
            fi
            write_state "$STATE_TS" "$DEST" "$state_base" "$deadline"
            log_msg "event $STATE_TS extended by trigger $TS; base=$state_base deadline=$deadline"
        else
            DEST="$SAVED_DIR/$TS"
            mkdir -p "$DEST"
            chmod 0700 "$DEST"
            if [[ -n "$BASE" ]]; then
                copy_preroll "$DEST" "$BASE"
                write_state "$TS" "$DEST" "$BASE" "$new_deadline"
                log_msg "event $TS started; base=$BASE destination=$DEST"
            else
                CURRENT_RING="$(latest_ring_index || true)"
                if [[ -n "$CURRENT_RING" ]]; then
                    CURRENT_NUM=$((10#$CURRENT_RING))
                    BASE=$((CURRENT_NUM - 1))
                    write_state "$TS" "$DEST" "$BASE" "$new_deadline"
                    log_msg "event $TS started during first ring segment; base=$BASE destination=$DEST"
                else
                    write_state "$TS" "$DEST" "WAITING" "$new_deadline"
                    log_msg "event $TS started before the ring created its first segment; collector is waiting"
                fi
            fi
            nohup "$0" worker >/dev/null 2>&1 &
        fi

        flock -u 9
        ;;

    end)
        # Do not end the collector. Motion's event ending only means that
        # event_gap expired; the security-camera requirement is to retain
        # the post-trigger six-minute recording window.
        TS="${2:-unknown}"
        log_msg "Motion event ended at $TS; post-trigger collector continues independently"
        ;;

    worker)
        run_worker
        ;;

    *)
        echo "usage: save-event.sh start|end [timestamp]" >&2
        exit 2
        ;;
esac
