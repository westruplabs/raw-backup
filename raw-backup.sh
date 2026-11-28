#!/bin/bash
#
# raw-backup.sh
# Verified, incremental backup of folders to USB drives - and optionally a NAS -
# on macOS.
#
# You define one or more jobs (source folder -> USB drive or NAS share -> folder)
# in ~/.config/raw-backup.conf. When a drive is plugged in, launchd starts this
# script, which runs every job for the drives that are mounted: new and changed
# files are copied and every copy is checked with SHA-256. NAS jobs run after
# that if NAS_UPLOAD says so, or whenever you run the script with --nas.
#
# https://github.com/westruplabs/raw-backup
#
# Compatible with the bash 3.2 that ships with macOS.

set -uo pipefail

# ---------- Defaults (override in ~/.config/raw-backup.conf) ----------
JOBS=""                     # one job per line: source folder | volume name | folder on volume
FULL_VERIFY_DAYS=30         # full read-back check every N days per job (0 = never automatically)
EJECT_WHEN_DONE=false       # eject the drive(s) when everything succeeded
NOTIFY=true                 # macOS notifications
MIRROR_MAX_DELETE_PERCENT=20  # mirror jobs: ask before deleting more than this share of the copy
PROGRESS_WINDOW=true        # open a Terminal window with live progress when a background run has work to do
LOG_FILE="$HOME/Library/Logs/raw-backup.log"
MTIME_TOLERANCE=2           # seconds (FAT/exFAT store timestamps coarsely)
VOLUMES_ROOT="/Volumes"
NAS_UPLOAD=ask              # NAS jobs after a USB backup: ask | auto | off  (off = only with --nas)
NAS_ASK_TIMEOUT=120         # seconds to wait for an answer; no answer = skip the NAS this time
NAS_FULL_VERIFY_DAYS=0      # full read-back of NAS copies every N days (0 = only with --nas --verify-all)
NAS_MOUNT_TIMEOUT=60        # seconds to wait for the NAS share to mount
NAS_PARALLEL=8              # files uploaded to a NAS at the same time (1 = one at a time).
                            # Each file costs several round trips to the NAS, so small files
                            # over the internet are much faster when several go at once.
NAS_VERIFY_AFTER_COPY=true  # read each file back from the NAS after upload (false = faster;
                            # checksums are still saved and checked by --nas --verify-all)
# Legacy single-job settings (v1). Still honoured if JOBS is empty.
SRC=""; VOLUME_NAME=""; DEST_SUBDIR=""
# -----------------------------------------------------------------------

CONFIG_FILE="${RAW_BACKUP_CONFIG:-$HOME/.config/raw-backup.conf}"
# shellcheck source=/dev/null
[ -f "$CONFIG_FILE" ] && . "$CONFIG_FILE"

APP="Raw-backup"
SCRIPT_PATH="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
PROGRESS_OPENED=0
# Files uploaded to a NAS in fast mode and not yet checked (kept on this Mac)
PENDING_DIR="$HOME/Library/Application Support/raw-backup/unchecked"
PENDING_FILE=""
FORCE_VERIFY=0
PV_CHECKED=0; PV_BAD=0; PV_FIXED=0
LOCK_DIR="/tmp/raw-backup-$(id -u).lock"
STATUS_FILE="$HOME/Library/Logs/raw-backup.status"
SUPPORT_DIR="$HOME/Library/Application Support/raw-backup"
APP_PID_FILE="$SUPPORT_DIR/app.pid"          # written by the Raw Backup app while it runs
LAST_RUN_FILE="$SUPPORT_DIR/last-run.tsv"    # machine-readable result of the last run (for the app)
REQUEST_MODE=0                               # 1 = started by the app (--request)
APP_UI=0                                     # 1 = the app shows progress, so no Terminal window
RUN_RECORDS=""
RUN_MODE=""
EXCLUDE_RE='/(\.DS_Store|\._[^/]*|\.Spotlight-V100|\.Trashes|\.fseventsd|\.TemporaryItems|\.DocumentRevisions-V100|\.raw-backup|@eaDir|#recycle)(/|$)'
PARTIAL_SUFFIX=".rbpartial"
OS="$(uname)"
if [ "$OS" = "Darwin" ]; then CP_OPTS="-X"; else CP_OPTS=""; fi

# Parsed jobs (indexed arrays work in bash 3.2)
JOB_COUNT=0
JOB_SRC=(); JOB_VOL=(); JOB_DIR=()
JOB_NET=(); JOB_MP=(); JOB_MIRROR=()       # NAS jobs: 1 / mount point once mounted
NAS_MOUNTED_BY_US=$'\n'     # shares this run mounted itself (unmounted again at the end)
JOB_IS_NET=0

# Current job (set by set_job)
JOB_IDX=0; JOB_LABEL=""
VOLUME=""; DEST=""; META_ROOT=""; META=""; MANIFEST=""; LAST_VERIFY_FILE=""; HISTORY=""

WORK=""; JW=""
FAILED=0; COPIED=0; COPIED_BYTES=0; NEW_HASHES=""; DELETED=0; DELETED_BYTES=0

# Progress
PROG_LABEL=""; PROG_TOTAL_FILES=0; PROG_TOTAL_BYTES=0; PROG_DONE_FILES=0; PROG_DONE_BYTES=0
PROG_START=0; PROG_LAST_WRITE=-10; PROG_NEXT_MILESTONE=25
MILESTONE_MIN_BYTES=$((2 * 1024 * 1024 * 1024))   # 25/50/75 % notifications only for jobs over 2 GB

# ---------------------------------------------------------------- helpers

log() {
    mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null
    printf '%s  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG_FILE"
    if [ -t 1 ]; then printf '\r\033[K%s\n' "$*"
    elif [ "$REQUEST_MODE" = 1 ]; then printf '%s\n' "$*"; fi
}

app_running() {
    local p
    p=$(cat "$APP_PID_FILE" 2>/dev/null || true)
    [ -n "$p" ] && kill -0 "$p" 2>/dev/null
}

# Records for the app: one line per job (J) or event (E)
run_event() {  # $1 code, $2 $3 optional values
    RUN_RECORDS="$RUN_RECORDS$(printf 'E\t%s\t%s\t%s\t%s' "$1" "$JOB_LABEL" "${2:-}" "${3:-}")"$'\n'
}

write_last_run() {
    [ -n "$RUN_RECORDS" ] && [ "$RUN_MODE" != "dry" ] || return 0
    mkdir -p "$SUPPORT_DIR" 2>/dev/null
    { printf 'T\t%s\t%s\n' "$(date +%s)" "$RUN_MODE"; printf '%s' "$RUN_RECORDS"; } > "$LAST_RUN_FILE.tmp" 2>/dev/null \
        && mv -f "$LAST_RUN_FILE.tmp" "$LAST_RUN_FILE"
    return 0
}

request_finish() {
    [ "$REQUEST_MODE" = 1 ] || return 0
    echo "$1" > "$SUPPORT_DIR/request.done" 2>/dev/null
    return 0
}

notify() {  # $1 title, $2 message
    [ "$NOTIFY" = "true" ] || return 0
    command -v osascript >/dev/null 2>&1 || return 0
    local t="${1//\"/\'}" m="${2//\"/\'}"
    osascript -e "display notification \"$m\" with title \"$t\"" >/dev/null 2>&1 || true
}

human() {  # bytes -> readable
    awk -v b="$1" 'BEGIN { split("B KB MB GB TB", u, " "); i = 1
        while (b >= 1024 && i < 5) { b /= 1024; i++ }
        if (i == 1) printf "%d %s", b, u[i]; else printf "%.1f %s", b, u[i] }'
}

trim() {
    local x="$1"
    x="${x#"${x%%[![:space:]]*}"}"
    x="${x%"${x##*[![:space:]]}"}"
    printf '%s' "$x"
}

file_size() {
    local s
    if [ "$OS" = "Darwin" ]; then s=$(stat -f %z "$1" 2>/dev/null); else s=$(stat -c %s "$1" 2>/dev/null); fi
    echo "${s:-0}"
}

is_mounted() {  # $1 = volume path (defaults to current job's volume)
    # Require a real mount point: a leftover empty folder in /Volumes must never
    # make the backup land on the internal disk.
    local v="${1:-$VOLUME}"
    [ -d "$v" ] || return 1
    mount | grep -F " on $v (" >/dev/null 2>&1
}

acquire_lock() {
    if mkdir "$LOCK_DIR" 2>/dev/null; then echo $$ > "$LOCK_DIR/pid"; return 0; fi
    local pid
    pid=$(cat "$LOCK_DIR/pid" 2>/dev/null || true)
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then return 1; fi
    rm -rf "$LOCK_DIR"
    mkdir "$LOCK_DIR" 2>/dev/null && echo $$ > "$LOCK_DIR/pid"
}

# On exit (also Ctrl+C): store checksums of files verified so far
save_progress() {
    [ -n "$NEW_HASHES" ] && [ -s "$NEW_HASHES" ] && [ -n "$JW" ] && is_mounted && merge_manifest 2>/dev/null
    return 0
}

cleanup() {
    [ -n "$WORK" ] && rm -rf "$WORK"
    if [ "$(cat "$LOCK_DIR/pid" 2>/dev/null)" = "$$" ]; then rm -rf "$LOCK_DIR" "$STATUS_FILE"; fi
}

hash_of() { shasum -a 256 < "$1" 2>/dev/null | awk '{print $1}'; }

# Prints "size<TAB>mtime<TAB>./relative/path" for every file under $1
list_files() {
    if [ "$OS" = "Darwin" ]; then
        (cd "$1" && find . -type f -exec stat -f '%z%t%m%t%N' {} +)
    else
        (cd "$1" && find . -type f -printf '%s\t%T@\t%p\n')
    fi | { grep -Ev "$EXCLUDE_RE" || true; }
}

# Runs a command, killing it after $1 seconds (macOS has no 'timeout'). 124 = timed out.
with_timeout() {
    local secs="$1" pid i=0; shift
    "$@" & pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        if [ $i -ge $((secs * 10)) ]; then kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; return 124; fi
        sleep 0.1; i=$((i + 1))
    done
    wait "$pid"
}

# ---------------------------------------------------------------- NAS (SMB/AFP shares)

is_url() { case "$1" in smb://*|afp://*) return 0 ;; esac; return 1; }

url_host() { local r="${1#*://}"; r="${r%%/*}"; r="${r##*@}"; printf '%s' "${r%%:*}"; }
url_share() { local r="${1#*://}"; case "$r" in */*) r="${r#*/}" ;; *) r="" ;; esac; printf '%s' "${r%/}"; }
url_port() {
    local r="${1#*://}"; r="${r%%/*}"; r="${r##*@}"
    case "$r" in *:*) printf '%s' "${r##*:}"; return ;; esac
    case "$1" in afp://*) printf '548' ;; *) printf '445' ;; esac
}

# Can we open a TCP connection to the NAS within 3 seconds?
reachable() {  # $1 = url
    local h p
    h=$(url_host "$1"); p=$(url_port "$1")
    if command -v perl >/dev/null 2>&1; then
        perl -MIO::Socket::INET -e 'exit(IO::Socket::INET->new(PeerAddr => $ARGV[0], PeerPort => $ARGV[1],
            Proto => "tcp", Timeout => 3) ? 0 : 1)' "$h" "$p" 2>/dev/null
    else
        nc -z -G 3 "$h" "$p" >/dev/null 2>&1
    fi
}

# Prints the mount point if the share is already mounted (by Finder or by us)
net_find_mount() {  # $1 = url
    mount | awk -v h="$(url_host "$1")" -v s="$(url_share "$1")" '
        function norm(x) { x = tolower(x); gsub(/%20/, " ", x)
            sub(/\._(smb|afpovertcp)\._tcp\.local\.?$/, "", x); sub(/\.local\.?$/, "", x); return x }
        / \((smbfs|afpfs)[,)]/ {
            src = $1; sub(/^\/\//, "", src); hs = src; sub(/\/.*/, "", hs); sub(/.*@/, "", hs); sub(/:.*/, "", hs)
            sh = src; sub(/^[^\/]*\//, "", sh)
            mp = $0; sub(/^[^ ]* on /, "", mp); sub(/ \((smbfs|afpfs)[,)].*$/, "", mp)
            if (norm(hs) == norm(h) && norm(sh) == norm(s)) { print mp; exit }
        }'
}

# Mounts the share (macOS uses the password saved in the keychain). Prints the mount point.
net_mount() {  # $1 = url
    local mp
    mp=$(net_find_mount "$1")
    if [ -n "$mp" ]; then printf '%s' "$mp"; return 0; fi
    command -v osascript >/dev/null 2>&1 || return 1
    with_timeout "$NAS_MOUNT_TIMEOUT" osascript -e "mount volume \"$1\"" >/dev/null 2>>"$LOG_FILE" || return 1
    mp=$(net_find_mount "$1")
    [ -n "$mp" ] || return 1
    printf '%s' "$mp"
}

net_unmount_ours() {
    local mp
    while IFS= read -r mp; do
        [ -n "$mp" ] || continue
        is_mounted "$mp" || continue
        if { diskutil unmount "$mp" || umount "$mp"; } >/dev/null 2>&1; then log "Unmounted $mp."; fi
    done <<< "$NAS_MOUNTED_BY_US"
    NAS_MOUNTED_BY_US=$'\n'
}

# Asks whether to upload now. Terminal: y/N prompt. Background: a dialog.
# No answer within NAS_ASK_TIMEOUT counts as "not now".
ask_upload() { ask_choice "$1" "Not now" "Upload"; }

# $1 = question, $2 = "no" button (default on timeout), $3 = "yes" button
ask_choice() {
    local ans no="$2" yes="$3"
    if [ -t 0 ] && [ -t 1 ]; then
        printf '\r\033[K%s [y/N] ' "$1"
        read -r -t "$NAS_ASK_TIMEOUT" ans || { echo; return 1; }
        case "$ans" in [yYjJ]*) return 0 ;; esac
        return 1
    fi
    command -v osascript >/dev/null 2>&1 || return 1
    local q="${1//\"/\'}"
    ans=$(osascript -e "display dialog \"$q\" with title \"$APP\" buttons {\"$no\", \"$yes\"} default button \"$yes\" cancel button \"$no\" with icon note giving up after $NAS_ASK_TIMEOUT" 2>/dev/null) || return 1
    case "$ans" in *"gave up:true"*) return 1 ;; *"button returned:$yes"*) return 0 ;; esac
    return 1
}

# ---------------------------------------------------------------- jobs

config_error() {
    log "CONFIG ERROR: $*"
    [ -t 1 ] || notify "$APP: config error" "$* (see $CONFIG_FILE)"
    exit 78
}

load_jobs() {
    local jobs="$JOBS" line s v d n=0 seen=$'\n' key
    # v1 config: SRC / VOLUME_NAME / DEST_SUBDIR
    if [ -z "$(trim "$jobs")" ] && [ -n "$SRC" ] && [ -n "$VOLUME_NAME" ]; then
        jobs="$SRC | $VOLUME_NAME | ${DEST_SUBDIR:-$(basename "$SRC")}"
    fi
    while IFS= read -r line || [ -n "$line" ]; do
        line=$(trim "$line")
        case "$line" in ""|\#*) continue ;; esac
        case "$line" in *"|"*) ;; *) config_error "job line needs 'source | volume | folder': $line" ;; esac
        s=$(trim "${line%%|*}"); line="${line#*|}"
        if [ "${line#*|}" != "$line" ]; then
            v=$(trim "${line%%|*}"); d="${line#*|}"
        else
            v=$(trim "$line"); d=""
        fi
        case "$s" in "~") s="$HOME" ;; "~/"*) s="$HOME/${s#\~/}" ;; esac
        s="${s%/}"
        [ -n "$s" ] && [ -n "$v" ] || config_error "job line is missing source or volume"
        if is_url "$v"; then
            v="${v%/}"
            case "$(url_share "$v")" in ""|*/*) config_error "NAS address must be smb://server/share - put subfolders in the third column: $v" ;; esac
            [ -n "$(url_host "$v")" ] || config_error "NAS address has no server name: $v"
            JOB_NET[n]=1
        else
            case "$v" in */*) config_error "volume name must be the drive name, not a path: $v" ;; esac
            JOB_NET[n]=0
        fi
        local opt=""
        case "$d" in *"|"*) opt=$(trim "${d#*|}"); d="${d%%|*}" ;; esac
        d=$(trim "$d")
        case "$(printf '%s' "$opt" | tr '[:upper:]' '[:lower:]')" in
            ""|keep) JOB_MIRROR[n]=0 ;;
            mirror)  JOB_MIRROR[n]=1 ;;
            *) config_error "the fourth column must be 'mirror' or 'keep': $opt" ;;
        esac
        [ -n "$d" ] || d=$(basename "$s")
        d="${d#/}"; d="${d%/}"; [ -n "$d" ] || d="."
        case "/$d/" in */../*) config_error "folder on volume may not contain '..': $d" ;; esac
        key="$v|$d"
        case "$seen" in *$'\n'"$key"$'\n'*) config_error "two jobs write to the same folder: $v/$d" ;; esac
        seen="$seen$key"$'\n'
        JOB_SRC[n]="$s"; JOB_VOL[n]="$v"; JOB_DIR[n]="$d"; JOB_MP[n]=""
        n=$((n + 1))
    done <<< "$jobs"
    JOB_COUNT=$n
    [ "$JOB_COUNT" -gt 0 ] || config_error "no jobs configured"
}

set_job() {  # $1 = job index
    JOB_IDX="$1"
    SRC="${JOB_SRC[$1]}"; VOLUME_NAME="${JOB_VOL[$1]}"; DEST_SUBDIR="${JOB_DIR[$1]}"
    JOB_IS_NET="${JOB_NET[$1]}"
    if [ "$JOB_IS_NET" = 1 ]; then
        VOLUME="${JOB_MP[$1]:-/nonexistent-nas-mount}"
        VOLUME_NAME="$(url_host "${JOB_VOL[$1]}")/$(url_share "${JOB_VOL[$1]}")"
    else
        VOLUME="$VOLUMES_ROOT/$VOLUME_NAME"
    fi
    META_ROOT="$VOLUME/.raw-backup"
    local slug
    if [ "$DEST_SUBDIR" = "." ]; then DEST="$VOLUME"; slug="_root"
    else DEST="$VOLUME/$DEST_SUBDIR"; slug=$(printf '%s' "$DEST_SUBDIR" | tr '/' '_'); fi
    META="$META_ROOT/jobs/$slug"
    MANIFEST="$META/manifest.sha256"
    LAST_VERIFY_FILE="$META/last_full_verify"
    HISTORY="$META_ROOT/history.log"
    JOB_LABEL="$(basename "$SRC") → $VOLUME_NAME"
    if [ "$JOB_IS_NET" = 1 ]; then
        PENDING_FILE="$PENDING_DIR/$(printf '%s|%s' "${JOB_VOL[$1]}" "$DEST_SUBDIR" | shasum | cut -c1-16).lst"
    else
        PENDING_FILE=""
    fi
}

list_jobs() {
    local i m
    printf '%-3s %-40s %-16s %-16s %s\n' "#" "SOURCE" "VOLUME" "FOLDER" "MOUNTED"
    for ((i = 0; i < JOB_COUNT; i++)); do
        set_job "$i"
        if [ "$JOB_IS_NET" = 1 ]; then
            if [ -n "$(net_find_mount "${JOB_VOL[$i]}")" ]; then m="NAS, mounted"
            elif reachable "${JOB_VOL[$i]}"; then m="NAS, reachable"
            else m="NAS, not reachable"; fi
        elif is_mounted; then m="yes"; else m="no"; fi
        local f="$DEST_SUBDIR"; [ "${JOB_MIRROR[$i]}" = 1 ] && f="$f (mirror)"
        printf '%-3s %-40s %-16s %-16s %s\n' "$((i + 1))" "$SRC" "$VOLUME_NAME" "$f" "$m"
    done
    echo
    echo "NAS upload after USB backups: $NAS_UPLOAD"
    echo "Config: $CONFIG_FILE"
}

# Move checksums written by v1 (one job per drive) into the per-job folder
migrate_legacy_meta() {
    if [ -f "$META_ROOT/manifest.sha256" ] && [ ! -f "$MANIFEST" ]; then
        mv -f "$META_ROOT/manifest.sha256" "$MANIFEST" \
            && { [ -f "$META_ROOT/last_full_verify" ] && mv -f "$META_ROOT/last_full_verify" "$LAST_VERIFY_FILE"; true; } \
            && log "Moved checksums from previous version to $META"
    fi
}

# ---------------------------------------------------------------- progress

progress_start() {  # $1 label, $2 file count, $3 byte count
    PROG_LABEL="[$JOB_LABEL] $1"; PROG_PHASE="$1"; PROG_TOTAL_FILES="$2"; PROG_TOTAL_BYTES="$3"
    PROG_DONE_FILES=0; PROG_DONE_BYTES=0; PROG_INFLIGHT=0; PROG_START=$SECONDS
    PROG_LAST_WRITE=-10; PROG_NEXT_MILESTONE=25
    mkdir -p "$(dirname "$STATUS_FILE")" 2>/dev/null
    progress_show
}

progress_add() {  # $1 bytes of the file just finished
    PROG_DONE_FILES=$((PROG_DONE_FILES + 1))
    PROG_DONE_BYTES=$((PROG_DONE_BYTES + ${1:-0}))
    progress_show
}

progress_show() {
    local elapsed=$((SECONDS - PROG_START)) out pct long short
    out=$(awk -v d="$((PROG_DONE_BYTES + ${PROG_INFLIGHT:-0}))" -v t="$PROG_TOTAL_BYTES" -v e="$elapsed" \
              -v fd="$PROG_DONE_FILES" -v ft="$PROG_TOTAL_FILES" '
        function h(b,   u, i) { split("B KB MB GB TB", u, " "); i = 1
            while (b >= 1024 && i < 5) { b /= 1024; i++ }
            return (i == 1) ? sprintf("%d %s", b, u[i]) : sprintf("%.1f %s", b, u[i]) }
        BEGIN {
            pct = (t > 0) ? d * 100 / t : ((ft > 0) ? fd * 100 / ft : 100)
            if (pct > 100) pct = 100
            w = 25; n = int(pct * w / 100 + 0.5); bar = ""
            for (i = 0; i < w; i++) bar = bar ((i < n) ? "#" : "-")
            rate = (e > 0) ? d / e : 0
            if (fd >= ft) eta = "done"
            else if (rate > 0 && d > 0 && e >= 3) {
                r = (t - d) / rate
                if (r < 60) eta = "under 1 min left"
                else if (r < 3600) eta = sprintf("about %d min left", int(r / 60 + 0.5))
                else eta = sprintf("about %d h %d min left", int(r / 3600), int((r - int(r / 3600) * 3600) / 60))
            } else eta = "estimating time..."
            speed = (rate > 0) ? h(rate) "/s" : "-"
            rem = (fd >= ft) ? 0 : ((rate > 0 && d > 0 && e >= 3) ? int((t - d) / rate) : -1)
            printf "%d\t[%s] %3d%%  %s of %s  %s  %s  (%d/%d files)\t%d%% done, %s of %s. %s.\t%s\t%s\t%s\t%s\t%s\t%.0f\t%.0f\t%.0f\t%d",
                int(pct), bar, pct, h(d), h(t), speed, eta, fd, ft, int(pct), h(d), h(t), eta,
                bar, h(d), h(t), speed, eta, d, t, rate, rem
        }')
    local bar dh th sp eta rd rt rr rm
    IFS=$'\t' read -r pct long short bar dh th sp eta rd rt rr rm <<< "$out"

    if [ -t 1 ]; then
        printf '\r%s %s\033[K' "$PROG_LABEL" "$long"
    fi
    # Status file for 'raw-backup.sh --status' (at most every 2 seconds)
    if [ $((SECONDS - PROG_LAST_WRITE)) -ge 2 ] || [ "$PROG_DONE_FILES" -ge "$PROG_TOTAL_FILES" ]; then
        # P label long bar pct done total speed eta files totalfiles | doneB totalB rateB/s remS phase job isNAS
        { printf 'P\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$PROG_LABEL" "$long" "$bar" "$pct" \
              "$dh" "$th" "$sp" "$eta" "$PROG_DONE_FILES" "$PROG_TOTAL_FILES" \
              "$rd" "$rt" "$rr" "$rm" "$PROG_PHASE" "$JOB_LABEL" "$JOB_IS_NET" > "$STATUS_FILE"; } 2>/dev/null
        PROG_LAST_WRITE=$SECONDS
    fi
    # Notifications at 25/50/75 % when running in the background
    if [ ! -t 1 ] && [ "$PROGRESS_OPENED" != 1 ] && [ "$APP_UI" != 1 ] && [ "$PROG_TOTAL_BYTES" -ge "$MILESTONE_MIN_BYTES" ]; then
        while [ "$PROG_NEXT_MILESTONE" -lt 100 ] && [ "$pct" -ge "$PROG_NEXT_MILESTONE" ]; do
            notify "$APP: $PROG_LABEL" "$short"
            PROG_NEXT_MILESTONE=$((PROG_NEXT_MILESTONE + 25))
        done
    fi
}

progress_end() { [ -t 1 ] && printf '\n'; return 0; }

# A one-line status message for --status and the progress window ("Preparing...", etc.)
# N text code job value1 value2 isNAS
status_note() {  # $1 text, $2 code, $3 $4 values
    mkdir -p "$(dirname "$STATUS_FILE")" 2>/dev/null
    { printf 'N\t%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "${2:-}" "$JOB_LABEL" "${3:-}" "${4:-}" "$JOB_IS_NET" > "$STATUS_FILE"; } 2>/dev/null
}

backup_running() {
    local pid
    pid=$(cat "$LOCK_DIR/pid" 2>/dev/null || true)
    [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null
}

show_status() {
    local pid kind a b
    pid=$(cat "$LOCK_DIR/pid" 2>/dev/null || true)
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && [ -f "$STATUS_FILE" ]; then
        IFS=$'\t' read -r kind a b _ < "$STATUS_FILE"
        if [ "$kind" = "P" ]; then echo "$a $b"; else echo "$a"; fi
    elif [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
        echo "Backup running (preparing)..."
    else
        echo "No backup is running."
        [ -f "$LOG_FILE" ] && echo "Last: $(grep -v '^ ' "$LOG_FILE" | tail -1)"
    fi
}

# Opens a Terminal window that shows live progress (only for background runs).
# Uses a .command file, so no extra macOS permission is needed.
open_progress_window() {
    [ "$PROGRESS_WINDOW" = "true" ] || return 0
    [ "$PROGRESS_OPENED" = 1 ] && return 0
    [ "$APP_UI" = 1 ] && return 0              # the Raw Backup app shows progress itself
    [ -t 1 ] && return 0                       # already running in a terminal
    command -v open >/dev/null 2>&1 || return 0
    PROGRESS_OPENED=1
    local f="$HOME/Library/Application Support/raw-backup/Raw-backup progress.command"
    mkdir -p "$(dirname "$f")" 2>/dev/null || return 0
    printf '#!/bin/bash\nexec /bin/bash %q --watch\n' "$SCRIPT_PATH" > "$f" && chmod 755 "$f" || return 0
    open -a Terminal "$f" >/dev/null 2>&1 &
}

# The progress window: redraws every second until the backup has finished,
# then shows a summary of this run.
watch_progress() {
    local start_lines kind label long bar pct dh th sp eta fd ft
    printf '\033]0;%s\007' "$APP"
    start_lines=$( (wc -l < "$LOG_FILE") 2>/dev/null || echo 0 ); start_lines=${start_lines// /}
    if ! backup_running; then
        echo "No backup is running."
        return 0
    fi
    while backup_running; do
        printf '\033[H\033[J'
        printf '%s – backup in progress\n\n' "$APP"
        if [ -f "$STATUS_FILE" ] && IFS=$'\t' read -r kind label long bar pct dh th sp eta fd ft _ < "$STATUS_FILE"; then
            if [ "$kind" = "P" ]; then
                printf '  %s\n\n' "$label"
                printf '  [%s] %s%%\n\n' "$bar" "$pct"
                printf '  %s of %s\n' "$dh" "$th"
                printf '  %s files of %s\n' "$fd" "$ft"
                printf '  Speed: %s\n' "$sp"
                printf '  Time:  %s\n' "$eta"
            else
                printf '  %s\n' "$label"
            fi
        else
            printf '  Preparing...\n'
        fi
        printf '\n\n  You can close this window - the backup continues in the background.\n'
        printf '  Wait for the "done" notification before unplugging the drive.\n'
        sleep 1
    done
    printf '\033[H\033[J'
    printf '%s – finished\n\n' "$APP"
    tail -n +"$((start_lines + 1))" "$LOG_FILE" 2>/dev/null \
        | grep -E 'copied and verified|uploaded in|up to date|ERROR|INTERRUPTED|skipped|not reachable|Mismatches|Repaired|Ejected|Stopped' \
        | grep -v '0 files (0 B) copied' | cut -c22- | sed 's/^/  /'
    watch_offer_check
}

# At the end of the progress window: offer to check uploads made in fast mode.
# Waits without a time limit, so you can press Y later on a better connection.
watch_offer_check() {
    local files bytes key
    while :; do
        IFS=$'\t' read -r files bytes <<< "$(bash "$SCRIPT_PATH" --pending 2>/dev/null)"
        if ! [ "${files:-0}" -gt 0 ] 2>/dev/null; then
            printf '\n  You can close this window.\n'; return 0
        fi
        printf '\n  %s uploaded files (%s) on the NAS have not been checked yet.\n' "$files" "$(human "${bytes:-0}")"
        printf '  Checking reads them back from the NAS - best on a fast connection.\n\n'
        printf '  Press Y to check now - or leave this window open and press Y later,\n'
        printf '  when you are on a better connection. Any other key skips.\n'
        printf '  (Any time later:  raw-backup.sh --nas --verify-new)\n\n'
        read -r -s -n 1 key || return 0
        case "$key" in
            [yYjJ]) printf '\n'; bash "$SCRIPT_PATH" --nas --verify-new ;;
            *) printf '  Not checked now. You can close this window.\n'; return 0 ;;
        esac
    done
}

# ---------------------------------------------------------------- copy + verify

# Copies one file via a temporary name, verifies with SHA-256, two attempts.
copy_verified() {  # $1 = relative path
    local rel="$1" s="$SRC/$1" d="$DEST/$1" dir tmp hs hd attempt size fast=0
    dir=$(dirname "$d")
    tmp="$dir/.$(basename "$d")$PARTIAL_SUFFIX"
    if [ ! -f "$s" ]; then log "SKIPPED (no longer in source): $rel"; return 0; fi
    mkdir -p "$dir" || { log "ERROR: cannot create folder $dir"; return 1; }

    for attempt in 1 2; do
        is_mounted || { log "ERROR: lost $VOLUME_NAME during copy"; return 2; }
        rm -f "$tmp"
        # shellcheck disable=SC2086
        if cp $CP_OPTS "$s" "$tmp" 2>>"$LOG_FILE" && touch -r "$s" "$tmp" && mv -f "$tmp" "$d"; then
            hs=$(hash_of "$s")
            if [ "$JOB_IS_NET" = 1 ] && [ "$NAS_VERIFY_AFTER_COPY" != "true" ] && [ "$FORCE_VERIFY" != 1 ]; then
                fast=1
                # Fast mode: no read-back over the network. Compare sizes only; the
                # source checksum is saved so --nas --verify-all can check the copy later.
                [ "$(file_size "$d")" = "$(file_size "$s")" ] && hd="$hs" || hd="size-mismatch"
            else
                hd=$(hash_of "$d")
            fi
            if [ -n "$hs" ] && [ "$hs" = "$hd" ]; then
                size=$(file_size "$d")
                [ "$fast" = 1 ] && printf '%s\t%s\n' "$size" "$rel" >> "$PENDING_FILE"
                COPIED=$((COPIED + 1))
                COPIED_BYTES=$((COPIED_BYTES + size))
                printf '%s  %s\n' "$hs" "$rel" >> "$NEW_HASHES"
                return 0
            fi
            log "WARNING: checksum mismatch (attempt $attempt): $rel"
        else
            log "WARNING: copy failed (attempt $attempt): $rel"
        fi
    done
    rm -f "$tmp"
    log "ERROR: could not copy and verify: $rel"
    return 1
}

# Merges new checksums into the manifest (replacing old lines for the same file)
merge_manifest() {
    [ -s "$NEW_HASHES" ] || return 0
    # Move the new checksums aside first: parallel uploads may append while we merge
    mv -f "$NEW_HASHES" "$JW/new.merging" && : >> "$NEW_HASHES"
    touch "$MANIFEST"
    awk 'FILENAME == ARGV[1] { upd[substr($0, 67)] = 1; next }
         !(substr($0, 67) in upd)' "$JW/new.merging" "$MANIFEST" > "$JW/manifest.new"
    cat "$JW/new.merging" >> "$JW/manifest.new"
    sort -k2 "$JW/manifest.new" > "$JW/manifest.sorted" \
        && cp "$JW/manifest.sorted" "$MANIFEST.tmp" && mv -f "$MANIFEST.tmp" "$MANIFEST"
    rm -f "$JW/new.merging"
}

# Like run_copy_list, but copies up to $1 files at the same time (NAS uploads).
# Each copy runs in its own subshell; results are counted here when it finishes.
run_copy_list_parallel() {  # $1 = max at once, $2 = file with relative paths
    local max="$1" s rel size rc eof=0 stop=0 busy k=0 last_poll=$SECONDS b r
    local spid=() ssize=() srel=() spart=()
    for ((s = 0; s < max; s++)); do spid[s]=""; ssize[s]=0; srel[s]=""; spart[s]=0; done
    exec 5< "$2"
    while :; do
        busy=0
        for ((s = 0; s < max; s++)); do
            if [ -n "${spid[s]}" ]; then
                if kill -0 "${spid[s]}" 2>/dev/null; then busy=$((busy + 1)); continue; fi
                wait "${spid[s]}"; rc=$?
                spid[s]=""
                PROG_INFLIGHT=$((PROG_INFLIGHT - spart[s])); spart[s]=0
                case $rc in
                    0) COPIED=$((COPIED + 1)); COPIED_BYTES=$((COPIED_BYTES + ssize[s])) ;;
                    2) stop=1 ;;
                    *) FAILED=$((FAILED + 1)) ;;
                esac
                progress_add "${ssize[s]}"
                k=$((k + 1)); [ $((k % 100)) -eq 0 ] && merge_manifest
            fi
            if [ -z "${spid[s]}" ] && [ $stop -eq 0 ] && [ $eof -eq 0 ]; then
                if IFS= read -r -u 5 rel; then
                    if [ -n "$rel" ]; then
                        ssize[s]=$(file_size "$SRC/$rel")
                        srel[s]="$rel"
                        ( copy_verified "$rel" ) &
                        spid[s]=$!
                        busy=$((busy + 1))
                    fi
                else
                    eof=1
                fi
            fi
        done
        if [ $busy -eq 0 ] && { [ $eof -eq 1 ] || [ $stop -eq 1 ]; }; then break; fi
        # Every 2 s: count what has been written of the files in progress, so the
        # progress moves while big files upload (not only when a file is done)
        if [ $((SECONDS - last_poll)) -ge 2 ]; then
            last_poll=$SECONDS
            for ((s = 0; s < max; s++)); do
                [ -n "${spid[s]}" ] || continue
                r="${srel[s]}"
                b=$(file_size "$DEST/$(dirname "$r")/.$(basename "$r")$PARTIAL_SUFFIX")
                [ "$b" -gt "${ssize[s]}" ] && b=${ssize[s]}
                PROG_INFLIGHT=$((PROG_INFLIGHT - spart[s] + b)); spart[s]=$b
            done
            progress_show
        fi
        sleep 0.1
    done
    exec 5<&-
    progress_end
    [ $stop -eq 1 ] && return 2
    return 0
}

run_copy_list() {  # $1 = file with relative paths, one per line
    local rel rc size k=0
    while IFS= read -r -u 3 rel; do
        [ -n "$rel" ] || continue
        size=$(file_size "$SRC/$rel")
        copy_verified "$rel"; rc=$?
        if [ $rc -eq 2 ]; then progress_end; return 2; fi
        [ $rc -eq 0 ] || FAILED=$((FAILED + 1))
        progress_add "$size"
        # Save checksums every 100 files, so a long run that is stopped keeps them
        k=$((k + 1)); [ $((k % 100)) -eq 0 ] && merge_manifest
    done 3< "$1"
    progress_end
    return 0
}

# ---------------------------------------------------------------- modes

# Works out what needs copying -> $JW/tocopy.lst, PLAN_FILES, PLAN_BYTES.
PLAN_FILES=0; PLAN_BYTES=0
plan_job() {
    list_files "$SRC" > "$JW/src.lst" 2> "$JW/src.err"
    if [ -s "$JW/src.err" ]; then
        log "WARNING while reading source:"; cat "$JW/src.err" >> "$LOG_FILE"
    fi
    if [ ! -s "$JW/src.lst" ]; then
        log "Source $SRC is empty or unreadable - skipping to be safe."
        notify "$APP: $JOB_LABEL" "Source folder is empty or unreadable. See the log."
        return 1
    fi
    [ -d "$DEST" ] && list_files "$DEST" > "$JW/dst.lst" 2>/dev/null || : > "$JW/dst.lst"

    # Compare size + modification time. Output: size<TAB>path
    awk -F'\t' -v tol="$MTIME_TOLERANCE" '
        { p = $0; sub(/^[^\t]*\t[^\t]*\t/, "", p); sub(/^\.\//, "", p); m = int($2) }
        FILENAME == ARGV[1] { dsz[p] = $1; dmt[p] = m; next }
        { if (!(p in dsz) || dsz[p] != $1 || dmt[p] - m > tol || m - dmt[p] > tol)
              print $1 "\t" p }
    ' "$JW/dst.lst" "$JW/src.lst" | sort -t "$(printf '\t')" -k2 > "$JW/tocopy.tmp"
    mv -f "$JW/tocopy.tmp" "$JW/tocopy.lst"

    PLAN_FILES=$(wc -l < "$JW/tocopy.lst" | tr -d ' ')
    PLAN_BYTES=$(awk -F'\t' '{ s += $1 } END { printf "%.0f", s }' "$JW/tocopy.lst")
    log "[$JOB_LABEL] Source: $(wc -l < "$JW/src.lst" | tr -d ' ') files. To copy: $PLAN_FILES files ($(human "$PLAN_BYTES"))."

    # Mirror jobs: files on the copy that are no longer in the source. Output: size<TAB>path
    : > "$JW/todelete.lst"
    if [ "${JOB_MIRROR[$JOB_IDX]}" = 1 ]; then
        awk -F'\t' '
            { p = $0; sub(/^[^\t]*\t[^\t]*\t/, "", p); sub(/^\.\//, "", p) }
            FILENAME == ARGV[1] { src[p] = 1; next }
            !(p in src) { print $1 "\t" p }
        ' "$JW/src.lst" "$JW/dst.lst" | sort -t "$(printf '\t')" -k2 > "$JW/todelete.lst"
        [ -s "$JW/todelete.lst" ] && log "[$JOB_LABEL] Mirror: $(wc -l < "$JW/todelete.lst" | tr -d ' ') files on the copy are no longer in the source ($(human "$(awk -F'\t' '{ s += $1 } END { printf "%.0f", s }' "$JW/todelete.lst")"))."
    fi
    return 0
}

# Removes folders on the copy that no longer exist in the source, once they are empty
# (apart from Finder's .DS_Store / ._ files).
remove_gone_dirs() {
    local dir
    (cd "$DEST" && find . -mindepth 1 -type d 2>/dev/null) | { grep -Ev "$EXCLUDE_RE" || true; } \
        | sed 's|^\./||' | sort -r | while IFS= read -r dir; do
        [ -n "$dir" ] || continue
        [ -d "$SRC/$dir" ] && continue
        find "$DEST/$dir" -maxdepth 1 -type f \( -name .DS_Store -o -name '._*' \) -delete 2>/dev/null
        rmdir "$DEST/$dir" 2>/dev/null && log "    removed folder: $dir"
    done
    return 0
}

# Mirror jobs: delete files on the copy that are no longer in the source.
# Safety: nothing is deleted if part of the source could not be read, and you are
# asked first if more than MIRROR_MAX_DELETE_PERCENT % of the copy would go.
mirror_delete() {
    if [ -s "$JW/src.err" ]; then
        log "[$JOB_LABEL] Mirror: part of the source could not be read - nothing deleted this time."
        run_event mirror_unreadable
        return 0
    fi
    if [ ! -s "$JW/todelete.lst" ]; then remove_gone_dirs; return 0; fi
    local n bytes total pct sz rel
    n=$(wc -l < "$JW/todelete.lst" | tr -d ' ')
    bytes=$(awk -F'\t' '{ s += $1 } END { printf "%.0f", s }' "$JW/todelete.lst")
    total=$(wc -l < "$JW/dst.lst" | tr -d ' ')
    pct=$(( total > 0 ? n * 100 / total : 100 ))
    if [ "$pct" -gt "$MIRROR_MAX_DELETE_PERCENT" ]; then
        status_note "Waiting for your answer: delete $n files from $VOLUME_NAME?" mirrorask "$n" "$bytes"
        if ! ask_choice "Delete $n files ($(human "$bytes")) from $VOLUME_NAME that are no longer in $(basename "$SRC")? That is $pct% of the copy." "Keep them" "Delete"; then
            log "[$JOB_LABEL] Mirror: $n files ($pct% of the copy) NOT deleted - you chose to keep them (or did not answer)."
            run_event mirror_kept "$n" "$pct"
            notify "$APP: $JOB_LABEL" "Kept $n files that are no longer in $(basename "$SRC") ($pct% of the copy)."
            return 0
        fi
    fi
    status_note "[$JOB_LABEL] Removing $n files that are no longer in the source..." mirrordelete "$n" "$bytes"
    log "[$JOB_LABEL] Mirror: deleting $n files ($(human "$bytes")) that are no longer in the source:"
    cut -f2 "$JW/todelete.lst" | sed 's/^/    - /' >> "$LOG_FILE"
    : > "$JW/deleted.paths"
    while IFS=$'\t' read -r -u 3 sz rel; do
        [ -n "$rel" ] || continue
        is_mounted || { log "ERROR: lost $VOLUME_NAME while deleting"; return 2; }
        if rm -f -- "$DEST/$rel" 2>>"$LOG_FILE" && [ ! -e "$DEST/$rel" ]; then
            DELETED=$((DELETED + 1)); DELETED_BYTES=$((DELETED_BYTES + sz))
            printf '%s\n' "$rel" >> "$JW/deleted.paths"
        fi
    done 3< "$JW/todelete.lst"
    # Forget their checksums
    if [ -s "$JW/deleted.paths" ] && [ -f "$MANIFEST" ]; then
        awk 'FILENAME == ARGV[1] { d[$0] = 1; next } !(substr($0, 67) in d)' "$JW/deleted.paths" "$MANIFEST" > "$JW/manifest.mirror" \
            && cp "$JW/manifest.mirror" "$MANIFEST.tmp" && mv -f "$MANIFEST.tmp" "$MANIFEST"
    fi
    remove_gone_dirs
    return 0
}

do_sync() {
    local dry="$1"
    # The NAS step may already have planned this job (to ask before uploading)
    if [ -f "$JW/tocopy.lst" ]; then
        PLAN_FILES=$(wc -l < "$JW/tocopy.lst" | tr -d ' ')
        PLAN_BYTES=$(awk -F'\t' '{ s += $1 } END { printf "%.0f", s }' "$JW/tocopy.lst")
    else
        plan_job || return 1
    fi
    local n="$PLAN_FILES" need_bytes="$PLAN_BYTES" free_kb

    if [ "$dry" = "true" ]; then
        [ -t 1 ] || echo "[$JOB_LABEL] $n files to copy ($(human "$need_bytes")):"
        cut -f2 "$JW/tocopy.lst" | sed 's/^/    /'
        if [ -s "$JW/todelete.lst" ]; then
            echo "[$JOB_LABEL] Mirror - would delete $(wc -l < "$JW/todelete.lst" | tr -d ' ') files no longer in the source:"
            cut -f2 "$JW/todelete.lst" | sed 's/^/    - /'
        fi
        return 0
    fi
    if [ "${JOB_MIRROR[$JOB_IDX]}" = 1 ]; then
        mirror_delete; local mrc=$?
        [ $mrc -eq 2 ] && return 2
    fi
    [ "$n" -gt 0 ] || { log "[$JOB_LABEL] Everything is up to date."; return 0; }

    free_kb=$(df -k "$VOLUME" | awk 'NR == 2 { print $4 }')
    if [ -n "$free_kb" ] && [ "$(awk -v n="$need_bytes" -v f="$free_kb" 'BEGIN { print (n / 1024 > f * 0.98) ? 1 : 0 }')" = "1" ]; then
        log "ERROR: not enough space on $VOLUME_NAME. Need $(human "$need_bytes"), free $(human $((free_kb * 1024)))."
        notify "$APP: $VOLUME_NAME is full" "Need $(human "$need_bytes"), only $(human $((free_kb * 1024))) free."
        return 1
    fi

    notify "$APP: $JOB_LABEL" "Copying $n files ($(human "$need_bytes"))..."
    open_progress_window
    cut -f2 "$JW/tocopy.lst" > "$JW/tocopy.paths"
    progress_start "Copying" "$n" "$need_bytes"
    local rc
    if [ "$JOB_IS_NET" = 1 ] && [ "${NAS_PARALLEL:-1}" -gt 1 ] 2>/dev/null; then
        run_copy_list_parallel "$NAS_PARALLEL" "$JW/tocopy.paths"; rc=$?
    else
        run_copy_list "$JW/tocopy.paths"; rc=$?
    fi
    merge_manifest
    [ $rc -eq 2 ] && return 2
    return 0
}

do_verify_all() {
    log "[$JOB_LABEL] Full check started (reading back the entire copy)..."
    notify "$APP: $JOB_LABEL" "Full check of the copy started..."
    open_progress_window
    touch "$MANIFEST"
    list_files "$DEST" > "$JW/dst.lst"
    awk -F'\t' '{ p = $0; sub(/^[^\t]*\t[^\t]*\t/, "", p); sub(/^\.\//, "", p); print p }' "$JW/dst.lst" \
        | sort > "$JW/dst.paths"

    # 1. Drop manifest lines for files no longer on the drive
    awk 'FILENAME == ARGV[1] { have[$0] = 1; next } (substr($0, 67) in have)' \
        "$JW/dst.paths" "$MANIFEST" > "$JW/manifest.present"

    # 2. Read back every file and compare with its stored checksum
    local checked bad=0 rel
    checked=$(wc -l < "$JW/manifest.present" | tr -d ' ')
    # File sizes in manifest order, for the progress bar
    awk -F'\t' 'FILENAME == ARGV[1] { p = $0; sub(/^[^\t]*\t[^\t]*\t/, "", p); sub(/^\.\//, "", p); sz[p] = $1; next }
                 { k = substr($0, 67); print ((k in sz) ? sz[k] : 0) }' "$JW/dst.lst" "$JW/manifest.present" > "$JW/sizes"
    local total_bytes line sz
    total_bytes=$(awk '{ s += $1 } END { printf "%.0f", s }' "$JW/sizes")
    : > "$JW/bad.paths"
    # shasum is a Perl script; without autoflush results arrive in bursts and progress stutters
    printf 'package RawBackupAutoflush; $| = 1; 1;\n' > "$JW/RawBackupAutoflush.pm"
    progress_start "Checking" "$checked" "$total_bytes"
    exec 4< "$JW/sizes"
    while IFS= read -r line; do
        IFS= read -r -u 4 sz || sz=0
        case "$line" in
            *": OK") ;;
            *) printf '%s\n' "${line%%: FAILED*}" >> "$JW/bad.paths" ;;
        esac
        progress_add "$sz"
    done < <(cd "$DEST" && PERL5LIB="$JW" PERL5OPT="-MRawBackupAutoflush" \
                 shasum -a 256 -c "$JW/manifest.present" 2>/dev/null)
    exec 4<&-
    progress_end
    is_mounted || { log "ERROR: $VOLUME_NAME was disconnected during the check"; return 2; }
    bad=$(grep -c . "$JW/bad.paths" || true)

    # 3. Files on the drive without a checksum: compare with source and add
    awk '{ print substr($0, 67) }' "$JW/manifest.present" | sort > "$JW/known.paths"
    comm -23 "$JW/dst.paths" "$JW/known.paths" > "$JW/unknown.paths"
    local unknown=0 hs hd
    while IFS= read -r -u 3 rel; do
        [ -n "$rel" ] || continue
        unknown=$((unknown + 1))
        [ -f "$SRC/$rel" ] || continue     # only on the drive (deleted from source) - left alone
        hs=$(hash_of "$SRC/$rel"); hd=$(hash_of "$DEST/$rel")
        if [ "$hs" = "$hd" ]; then
            printf '%s  %s\n' "$hd" "$rel" >> "$NEW_HASHES"
        else
            echo "$rel" >> "$JW/bad.paths"; bad=$((bad + 1))
        fi
    done 3< "$JW/unknown.paths"

    cp "$JW/manifest.present" "$MANIFEST.tmp" && mv -f "$MANIFEST.tmp" "$MANIFEST"
    merge_manifest

    log "[$JOB_LABEL] Checked $checked files against checksums, $unknown without a previous checksum. Mismatches: $bad."

    # 4. Repair mismatching files from the source
    if [ "$bad" -gt 0 ]; then
        log "Mismatching files:"; sed 's/^/    /' "$JW/bad.paths" >> "$LOG_FILE"
        local before=$FAILED rb
        rb=$(while IFS= read -r rel; do file_size "$SRC/$rel"; done < "$JW/bad.paths" | awk '{ s += $1 } END { printf "%.0f", s }')
        progress_start "Repairing" "$bad" "$rb"
        run_copy_list "$JW/bad.paths" || return 2
        merge_manifest
        local unrepaired=$((FAILED - before))
        log "[$JOB_LABEL] Repaired $((bad - unrepaired)) of $bad mismatching files."
        if [ $unrepaired -gt 0 ]; then
            notify "$APP: ERROR" "$unrepaired damaged files on $VOLUME_NAME could not be repaired. See the log."
        else
            notify "$APP: $JOB_LABEL" "Check done: $bad damaged files found and copied again."
        fi
    fi
    date +%s > "$LAST_VERIFY_FILE"
    if [ "$JOB_IS_NET" = 1 ] && [ "$FAILED" -eq 0 ]; then rm -f "$PENDING_FILE"; fi
    return 0
}

# Prints the unchecked uploads of a pending file as "size<TAB>path", one per file
pending_clean() {
    [ -s "$1" ] || return 0
    awk -F'\t' 'NF >= 2 { s[$2] = $1 } END { for (k in s) print s[k] "\t" k }' "$1"
}

# Prints "files<TAB>bytes" of unchecked uploads for all NAS jobs (no NAS access needed)
pending_total() {
    local i
    for ((i = 0; i < JOB_COUNT; i++)); do
        [ "${JOB_NET[$i]}" = 1 ] || continue
        set_job "$i"; pending_clean "$PENDING_FILE"
    done | awk -F'\t' '{ n++; s += $1 } END { printf "%d\t%.0f\n", n, s }'
}

# Rewrites the pending file without the paths listed in $JW/done.paths
pending_finish() {
    touch "$JW/done.paths"
    awk -F'\t' 'FILENAME == ARGV[1] { d[$0] = 1; next } !($2 in d)' "$JW/done.paths" "$JW/pending.lst" > "$JW/pending.keep"
    if [ -s "$JW/pending.keep" ]; then cp "$JW/pending.keep" "$PENDING_FILE"; else rm -f "$PENDING_FILE"; fi
}

# Checks only the files uploaded in fast mode that have not been checked yet:
# reads each back from the NAS and compares with the saved checksum. Damaged files
# are uploaded again, this time with a full check.
do_verify_pending() {
    PV_CHECKED=0; PV_BAD=0; PV_FIXED=0
    pending_clean "$PENDING_FILE" | sort -t "$(printf '\t')" -k2 > "$JW/pending.lst"
    local n bytes sz rel exp hd
    n=$(grep -c . "$JW/pending.lst" || true)
    if [ "$n" -eq 0 ]; then log "[$JOB_LABEL] No unchecked uploads."; rm -f "$PENDING_FILE"; return 0; fi
    bytes=$(awk -F'\t' '{ s += $1 } END { printf "%.0f", s }' "$JW/pending.lst")
    log "[$JOB_LABEL] Checking $n uploaded files ($(human "$bytes")) against checksums..."
    touch "$MANIFEST"
    awk -F'\t' 'FILENAME == ARGV[1] { h[substr($0, 67)] = substr($0, 1, 64); next }
                { print $1 "\t" $2 "\t" (($2 in h) ? h[$2] : "-") }' "$MANIFEST" "$JW/pending.lst" > "$JW/pending.join"
    : > "$JW/done.paths"; : > "$JW/bad.paths"
    progress_start "Checking" "$n" "$bytes"
    while IFS=$'\t' read -r -u 3 sz rel exp; do
        if ! is_mounted; then
            progress_end; log "ERROR: lost $VOLUME_NAME during the check"; pending_finish; return 2
        fi
        if [ ! -f "$DEST/$rel" ]; then
            echo "$rel" >> "$JW/done.paths"          # no longer on the NAS - nothing to check
        else
            [ "$exp" != "-" ] || exp=$(hash_of "$SRC/$rel")
            hd=$(hash_of "$DEST/$rel")
            if [ -n "$hd" ] && [ "$hd" = "$exp" ]; then echo "$rel" >> "$JW/done.paths"
            else echo "$rel" >> "$JW/bad.paths"; fi
        fi
        PV_CHECKED=$((PV_CHECKED + 1))
        progress_add "$sz"
    done 3< "$JW/pending.join"
    progress_end

    PV_BAD=$(grep -c . "$JW/bad.paths" || true)
    if [ "$PV_BAD" -gt 0 ]; then
        log "Damaged on the NAS:"; sed 's/^/    /' "$JW/bad.paths" >> "$LOG_FILE"
        local before=$FAILED rb rc
        rb=$(while IFS= read -r rel; do file_size "$SRC/$rel"; done < "$JW/bad.paths" | awk '{ s += $1 } END { printf "%.0f", s }')
        progress_start "Repairing" "$PV_BAD" "$rb"
        FORCE_VERIFY=1; run_copy_list "$JW/bad.paths"; rc=$?; FORCE_VERIFY=0
        awk '{ print substr($0, 67) }' "$NEW_HASHES" >> "$JW/done.paths"   # repaired + fully checked
        merge_manifest
        PV_FIXED=$((PV_BAD - (FAILED - before)))
        pending_finish
        [ $rc -eq 2 ] && return 2
        return 0
    fi
    pending_finish
    return 0
}

verify_due() {
    local days="$FULL_VERIFY_DAYS" last now
    [ "$JOB_IS_NET" = 1 ] && days="$NAS_FULL_VERIFY_DAYS"
    [ "$days" -gt 0 ] 2>/dev/null || return 1
    now=$(date +%s)
    # First run: everything just copied is already verified - start the clock now
    if [ ! -f "$LAST_VERIFY_FILE" ]; then echo "$now" > "$LAST_VERIFY_FILE"; return 1; fi
    last=$(cat "$LAST_VERIFY_FILE" 2>/dev/null || echo 0)
    [ $((now - last)) -ge $((days * 86400)) ]
}

# Runs one job in the given mode. Returns 0 ok, 1 error, 2 drive disconnected.
run_job() {
    local mode="$1" start=$SECONDS rc=0 did_verify=false
    FAILED=0; COPIED=0; COPIED_BYTES=0; DELETED=0; DELETED_BYTES=0
    JW="$WORK/job$JOB_IDX"; mkdir -p "$JW"
    [ "$mode" = "sync" ] || rm -f "$JW/tocopy.lst"
    NEW_HASHES="$JW/new.sha256"; : > "$NEW_HASHES"
    [ "$JOB_IS_NET" = 1 ] && mkdir -p "$PENDING_DIR"

    if [ ! -d "$SRC" ]; then
        log "ERROR: source folder $SRC does not exist."
        notify "$APP: ERROR" "Source folder $SRC not found."
        return 1
    fi
    if [ "$mode" = "dry" ]; then do_sync true; return $?; fi
    if ! mkdir -p "$DEST" "$META" 2>>"$LOG_FILE"; then
        log "ERROR: cannot write to $VOLUME (see macOS permissions in the README)"
        notify "$APP: ERROR" "Cannot write to $VOLUME_NAME. See the log."
        return 1
    fi
    migrate_legacy_meta
    find "$DEST" -name "*$PARTIAL_SUFFIX" -type f -delete 2>/dev/null

    log "=== Start ($mode): $SRC -> $DEST"
    status_note "[$JOB_LABEL] Preparing (comparing files)..." prepare
    case "$mode" in
        verify) do_verify_all; rc=$?; did_verify=true ;;
        verifynew) do_verify_pending; rc=$? ;;
        sync)
            do_sync false; rc=$?
            if [ $rc -eq 0 ] && verify_due; then do_verify_all; rc=$?; did_verify=true; fi
            ;;
    esac

    local secs=$((SECONDS - start)) summary
    if [ "$mode" = "verifynew" ]; then
        if [ "$PV_BAD" -eq 0 ]; then summary="Checked $PV_CHECKED uploaded files: all OK ($((secs / 60)) min $((secs % 60)) s)."
        else summary="Checked $PV_CHECKED uploaded files: $PV_BAD damaged, $PV_FIXED uploaded again and checked."; fi
    elif [ "$JOB_IS_NET" = 1 ] && [ "$NAS_VERIFY_AFTER_COPY" != "true" ] && [ "$mode" = "sync" ]; then
        summary="$COPIED files ($(human "$COPIED_BYTES")) uploaded in $((secs / 60)) min $((secs % 60)) s (not checked yet: run --nas --verify-new)."
    else
        summary="$COPIED files ($(human "$COPIED_BYTES")) copied and verified in $((secs / 60)) min $((secs % 60)) s."
    fi
    [ "$DELETED" -gt 0 ] && summary="$summary $DELETED files ($(human "$DELETED_BYTES")) no longer in the source were deleted (mirror)."
    [ "$did_verify" = true ] && summary="$summary Full check done."

    if [ $rc -eq 2 ]; then
        if [ "$JOB_IS_NET" = 1 ]; then
            notify "$APP: INTERRUPTED" "Lost the connection to $VOLUME_NAME. The upload continues next time."
        else
            notify "$APP: INTERRUPTED" "$VOLUME_NAME was disconnected. The backup continues next time it is plugged in."
        fi
        summary="INTERRUPTED. $summary"
    elif [ $rc -ne 0 ] || [ $FAILED -gt 0 ]; then
        notify "$APP: ERROR" "[$JOB_LABEL] $FAILED files failed. See ~/Library/Logs/raw-backup.log"
        summary="ERROR ($FAILED files). $summary"
        rc=1
    else
        notify "$APP done ✓" "[$JOB_LABEL] $summary"
    fi
    log "[$JOB_LABEL] $summary"
    local fast=0
    [ "$JOB_IS_NET" = 1 ] && [ "$NAS_VERIFY_AFTER_COPY" != "true" ] && [ "$mode" = "sync" ] && fast=1
    # J job isNAS mode rc copied bytes deleted delbytes failed secs fullcheck checked bad fixed fast
    RUN_RECORDS="$RUN_RECORDS$(printf 'J\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' \
        "$JOB_LABEL" "$JOB_IS_NET" "$mode" "$rc" "$COPIED" "$COPIED_BYTES" "$DELETED" "$DELETED_BYTES" \
        "$FAILED" "$secs" "$did_verify" "$PV_CHECKED" "$PV_BAD" "$PV_FIXED" "$fast")"$'\n'
    is_mounted && printf '%s  %s  %s  %s\n' "$(date '+%Y-%m-%d %H:%M')" "$(hostname -s)" "$SRC -> $DEST_SUBDIR" "$summary" >> "$HISTORY"
    return $rc
}

usage() {
    cat <<EOF
Usage: raw-backup.sh [--nas] [option]

  (no option)    run every USB job whose drive is mounted and verify each copy
                 (this is what runs automatically). Afterwards NAS jobs run if
                 NAS_UPLOAD is "ask" (you get a question) or "auto".
  --nas          run the NAS jobs now, without asking. Combine with --dry-run
                 or --verify-all to use those on the NAS jobs.
  --dry-run      show what would be copied, change nothing
  --verify-all   read back the ENTIRE copy and compare with stored checksums;
                 damaged files are copied again
  --verify-new   check only the files uploaded to the NAS in fast mode that have
                 not been checked yet (implies --nas)
  --status       show progress of a running backup
  --watch        show live progress of a running backup until it finishes
  --list         show configured jobs and whether their drives/NAS are available
  --help         this text

Jobs are defined in $CONFIG_FILE
Nothing is deleted from a drive or NAS unless its job is marked 'mirror'.
EOF
}

# Runs the NAS jobs. $1 = mode (sync/dry/verify), $2 = "ask" to ask before uploading.
# Returns 0 when all went well (or there was nothing to do), 1 otherwise.
run_nas_jobs() {
    local mode="$1" ask="$2" i url mp rc overall=0 n=0 files=0 bytes=0 runnable=" "
    local unreachable=$'\n' failed_mount=$'\n'
    JOB_LABEL=""; JOB_IS_NET=1
    status_note "Checking the NAS..." nascheck
    if [ "$mode" = "verifynew" ]; then
        local pf
        pf=$(pending_total); pf="${pf%%$'\t'*}"
        if [ "${pf:-0}" -eq 0 ]; then log "All uploads to the NAS are already checked."; return 0; fi
    fi

    for ((i = 0; i < JOB_COUNT; i++)); do
        [ "${JOB_NET[$i]}" = 1 ] || continue
        url="${JOB_VOL[$i]}"; set_job "$i"
        if [ "$mode" = "verifynew" ] && [ ! -s "$PENDING_FILE" ]; then continue; fi
        n=$((n + 1))
        case "$unreachable$failed_mount" in *$'\n'"$url"$'\n'*) continue ;; esac

        mp=$(net_find_mount "$url")
        if [ -z "$mp" ]; then
            if ! reachable "$url"; then
                log "[$JOB_LABEL] NAS not reachable - skipped this time."
                run_event nas_unreachable
                unreachable="$unreachable$url"$'\n'; continue
            fi
            if ! mp=$(net_mount "$url"); then
                log "[$JOB_LABEL] ERROR: could not mount $url (is the password saved in the keychain?)"
                run_event nas_mount_failed
                failed_mount="$failed_mount$url"$'\n'; overall=1; continue
            fi
            NAS_MOUNTED_BY_US="$NAS_MOUNTED_BY_US$mp"$'\n'
        fi
        JOB_MP[i]="$mp"; set_job "$i"
        runnable="$runnable$i "

        # Plan now, so the question can say how much will be uploaded
        if [ "$ask" = "ask" ] && [ "$mode" = "sync" ] && [ -d "$SRC" ]; then
            JW="$WORK/job$i"; mkdir -p "$JW"
            if plan_job; then files=$((files + PLAN_FILES)); bytes=$((bytes + PLAN_BYTES)); fi
        fi
    done

    [ "$n" -gt 0 ] || { { [ -t 1 ] || [ "$REQUEST_MODE" = 1 ]; } && echo "No NAS jobs configured."; return 0; }
    if [ "$runnable" = " " ]; then
        local why="not reachable"; [ "$failed_mount" != $'\n' ] && why="could not be mounted"
        notify "$APP" "NAS $why - skipped. Run with --nas later."
        net_unmount_ours
        return $overall
    fi

    if [ "$ask" = "ask" ] && [ "$mode" = "sync" ]; then
        if [ "$files" -eq 0 ]; then
            log "NAS: everything is already up to date."
            run_event nas_uptodate
            net_unmount_ours
            return $overall
        fi
        JOB_LABEL=""
        status_note "Waiting for your answer: upload $files files ($(human "$bytes")) to the NAS?" nasask "$files" "$bytes"
        if ! ask_upload "Upload $files files ($(human "$bytes")) to the NAS now?"; then
            log "NAS: upload of $files files ($(human "$bytes")) skipped (not now). Run 'raw-backup.sh --nas' later."
            run_event nas_skipped "$files" "$bytes"
            net_unmount_ours
            return $overall
        fi
    fi

    for ((i = 0; i < JOB_COUNT; i++)); do
        case "$runnable" in *" $i "*) ;; *) continue ;; esac
        set_job "$i"
        run_job "$mode"; rc=$?
        [ $rc -eq 0 ] || overall=1
    done
    net_unmount_ours
    return $overall
}

# ---------------------------------------------------------------- main

run_main() {
    local mode="sync" target="usb" arg
    for arg in "$@"; do
        case "$arg" in
            --nas)         target="nas" ;;
            --dry-run|-n)  mode="dry" ;;
            --verify-all)  mode="verify" ;;
            --verify-new)  mode="verifynew"; target="nas" ;;
            --pending)     load_jobs; pending_total; exit 0 ;;
            --status)      show_status; exit 0 ;;
            --watch)       watch_progress; exit 0 ;;
            --list)        load_jobs; list_jobs; exit 0 ;;
            -h|--help)     usage; exit 0 ;;
            *)             echo "Unknown option: $arg" >&2; usage; exit 64 ;;
        esac
    done

    load_jobs
    RUN_MODE="$mode"
    app_running && APP_UI=1

    local i any=false
    if [ "$target" = "usb" ]; then
        # launchd starts the script on EVERY mount - exit quietly if none of our drives is there
        for ((i = 0; i < JOB_COUNT; i++)); do
            [ "${JOB_NET[$i]}" = 1 ] && continue
            is_mounted "$VOLUMES_ROOT/${JOB_VOL[$i]}" && { any=true; break; }
        done
        if [ "$any" = false ]; then
            { [ -t 1 ] || [ "$REQUEST_MODE" = 1 ]; } && echo "None of the configured drives is mounted. (raw-backup.sh --list shows the jobs.)"
            exit 0
        fi
    fi

    if [ "$mode" != "dry" ]; then
        acquire_lock || { log "Another run is already in progress - exiting."; exit 0; }
    fi
    WORK=$(mktemp -d "${TMPDIR:-/tmp}/raw-backup.XXXXXX")
    trap '_rc=$?; write_last_run; save_progress; net_unmount_ours; cleanup; request_finish $_rc' EXIT
    trap 'log "Stopped by user."; run_event stopped; exit 130' INT TERM

    if [ "$target" = "nas" ]; then
        run_nas_jobs "$mode" "no-ask"; exit $?
    fi

    # Run every job whose drive is mounted. Repeat until no new drive has appeared,
    # so a drive plugged in while another is being backed up is not missed.
    local done_list=" " ran rc overall=0 ok_vols=$'\n' bad_vols=$'\n' v
    while :; do
        ran=false
        for ((i = 0; i < JOB_COUNT; i++)); do
            [ "${JOB_NET[$i]}" = 1 ] && continue
            case "$done_list" in *" $i "*) continue ;; esac
            set_job "$i"
            is_mounted || continue
            done_list="$done_list$i "; ran=true
            run_job "$mode"; rc=$?
            if [ $rc -eq 0 ]; then ok_vols="$ok_vols$VOLUME"$'\n'
            else bad_vols="$bad_vols$VOLUME"$'\n'; overall=1; fi
        done
        [ "$ran" = true ] && [ "$mode" != "dry" ] || break
    done

    # The USB drives are done - eject them before the (possibly slow) NAS upload
    if [ "$mode" = "sync" ] && [ "$EJECT_WHEN_DONE" = "true" ] && command -v diskutil >/dev/null; then
        sync
        while IFS= read -r v; do
            [ -n "$v" ] || continue
            case "$bad_vols" in *$'\n'"$v"$'\n'*) continue ;; esac
            is_mounted "$v" && diskutil eject "$v" >/dev/null 2>&1 && log "Ejected $v."
        done < <(printf '%s' "$ok_vols" | sort -u)
    fi

    if [ "$mode" = "sync" ]; then
        case "$NAS_UPLOAD" in
            ask)  run_nas_jobs sync ask    || overall=1 ;;
            auto) run_nas_jobs sync no-ask || overall=1 ;;
        esac
    fi
    exit $overall
}

# The app starts runs through a second LaunchAgent that calls "--request": the
# options are read from a file, output goes to request.out, and request.done gets
# the exit code. Runs therefore have the same macOS permissions as automatic ones.
main() {
    if [ "${1:-}" = "--request" ]; then
        local req="$SUPPORT_DIR/request.args" a args=()
        mkdir -p "$SUPPORT_DIR"
        if [ -f "$req" ]; then
            while IFS= read -r a || [ -n "$a" ]; do
                case "$a" in
                    --nas|--dry-run|--verify-all|--verify-new) args+=("$a") ;;
                esac
            done < "$req"
            rm -f "$req"
        fi
        REQUEST_MODE=1
        exec > "$SUPPORT_DIR/request.out" 2>&1
        trap 'request_finish $?' EXIT
        run_main ${args[@]+"${args[@]}"}
        exit $?
    fi
    run_main "$@"
}

main "$@"
