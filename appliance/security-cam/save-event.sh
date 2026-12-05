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
#
# Motion also saves one snapshot per Motion event, with a box drawn around
# what moved, into RAM (target_dir in motion.conf) and calls this script in
# "picture" mode. The snapshot is filed into the folder that holds that
# event's footage as trigger-<start time>.jpg, or deleted if the event is
# not being saved.
set -euo pipefail

umask 077

STORAGE_ROOT="/var/lib/security-cam"
SAVED_DIR="$STORAGE_ROOT/saved_events"
RAM_ROOT="/run/security-cam"
RING_DIR="$RAM_ROOT/ring"
SEGMENT_LIST="$RING_DIR/segments.list"
STATE_FILE="$RAM_ROOT/current_event"
LOCK_FILE="$RAM_ROOT/event.lock"
# Motion writes trigger snapshots here (target_dir in motion.conf).
SNAPSHOT_DIR="$RAM_ROOT/snapshots"
SNAPSHOT_NAME_RE='^trigger-([0-9]{8}-[0-9]{6})\.(jpg|webp|ppm)$'
# Which event folder each Motion event's snapshot belongs in.
TRIGGER_DIR="$RAM_ROOT/triggers"
TRIGGER_NOTE_MAX_AGE_MINUTES=1440
SNAPSHOT_WAIT_SECONDS=15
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

# Print the event timestamp of a trigger snapshot that Motion staged in RAM.
# Anything else fails, so this script never moves or deletes other files.
snapshot_ts() {
    local path="$1"
    [[ "${path%/*}" == "$SNAPSHOT_DIR" ]] || return 1
    [[ "${path##*/}" =~ $SNAPSHOT_NAME_RE ]] || return 1
    printf '%s' "${BASH_REMATCH[1]}"
}

# When the hook gives up, delete the staged snapshot so it cannot pile up
# in RAM.
discard_snapshot() {
    [[ "$MODE" == "picture" ]] || return 0
    if snapshot_ts "$1" >/dev/null; then
        rm -f -- "$1"
    fi
    return 0
}

# Motion hooks must never create event state or recordings on the system
# disk when the dedicated recording filesystem is missing.
if ! /usr/bin/mountpoint -q "$STORAGE_ROOT"; then
    discard_snapshot "${2:-}"
    logger -t security-cam -- "recording storage is not mounted at $STORAGE_ROOT; ignoring event hook"
    exit 1
fi

if ! /usr/bin/mountpoint -q "$RAM_ROOT"; then
    discard_snapshot "${2:-}"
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

# Motion names each trigger snapshot after its event's start time (%C), the
# same timestamp on_event_start passes here. Note which folder that event's
# footage goes to, so the snapshot can follow it when Motion saves it,
# possibly minutes later. Notes are tiny, kept in RAM, and dropped after a
# day if no snapshot claims them.
remember_trigger() {
    local ts="$1" dest="$2" tmp
    [[ "$ts" =~ ^[0-9]{8}-[0-9]{6}$ ]] || return 0
    mkdir -p "$TRIGGER_DIR"
    find "$TRIGGER_DIR" -maxdepth 1 -type f -mmin "+$TRIGGER_NOTE_MAX_AGE_MINUTES" -delete 2>/dev/null || true
    tmp="$TRIGGER_DIR/.$ts.tmp.$$"
    printf '%s\n' "$dest" > "$tmp"
    mv -f -- "$tmp" "$TRIGGER_DIR/$ts"
}

# Optional trigger details passed by on_event_start (%K %L %i %J %D): the
# centre x and y of the motion box, its width and height, and how many
# pixels changed.
describe_trigger() {
    local v
    (( $# >= 5 )) || return 1
    for v in "$1" "$2" "$3" "$4" "$5"; do
        [[ "$v" =~ ^[0-9]+$ ]] || return 1
    done
    printf 'motion centred at x=%s y=%s, box %sx%s px, %s pixels changed' "$1" "$2" "$3" "$4" "$5"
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
        if details="$(describe_trigger "${@:3}")"; then
            log_msg "trigger $TS: $details"
        fi
        flock -x 9

        BASE="$(latest_completed_index || true)"
        now="$(date +%s)"
        new_deadline=$((now + POST_SEGMENTS * 30 + 60))

        if read_state; then
            DEST="$STATE_DEST"
            remember_trigger "$TS" "$DEST"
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
            remember_trigger "$TS" "$DEST"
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

    picture)
        # Motion saved a trigger snapshot (on_picture_save). File it with
        # the footage of the event it belongs to.
        SNAPSHOT="${2:-}"
        if ! TS="$(snapshot_ts "$SNAPSHOT")"; then
            log_msg "ignoring picture that is not a staged trigger snapshot: $SNAPSHOT"
            exit 0
        fi
        NAME="${SNAPSHOT##*/}"
        NOTE="$TRIGGER_DIR/$TS"

        # With picture_output first, Motion saves the snapshot at the same
        # moment it runs on_event_start, so give that hook a moment to note
        # where the event is going.
        for ((i = 0; i < SNAPSHOT_WAIT_SECONDS; i++)); do
            [[ -f "$NOTE" ]] && break
            sleep 1
        done

        flock -x 9
        DEST=""
        if [[ -f "$NOTE" ]]; then
            DEST="$(head -n 1 -- "$NOTE")"
            rm -f -- "$NOTE"
        fi
        if [[ -n "$DEST" && "${DEST%/*}" == "$SAVED_DIR" && -d "$DEST" ]]; then
            copy_if_absent "$SNAPSHOT" "$DEST"
            if [[ -f "$DEST/$NAME" ]]; then
                log_msg "trigger snapshot for $TS saved as $DEST/$NAME"
            fi
        else
            log_msg "no saved event for trigger $TS; snapshot discarded"
        fi
        flock -u 9
        rm -f -- "$SNAPSHOT"
        ;;

    worker)
        run_worker
        ;;

    *)
        echo "usage: save-event.sh start TIMESTAMP [X Y WIDTH HEIGHT PIXELS] | end | picture FILE" >&2
        exit 2
        ;;
esac
