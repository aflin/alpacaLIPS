#!/bin/bash
# One command for cron: republish the corpus, but only if something
# upstream actually moved.
#
#   tools/weekly-refresh.sh [--publish DIR] [--check-only] [--no-publish]
#
# Kiwix keeps the last dump or two of each archive, so the corpus goes
# stale by being left alone. This asks whether anything has moved, and
# does nothing at all if nothing has -- which is the common case and the
# whole point: a rebuild costs the best part of a day.
#
# WHAT IT COSTS WHEN SOMETHING HAS MOVED, measured on by:
#
#   fetch     as long as the new dumps take (a Wikipedia maxi is 119 GiB)
#   import    re-extract and re-import only the retired collections
#   merge     ~4 h -- all 227 tables, because replacing one collection's
#             rows means dropping corpus and merging it again
#   index     ~4.5 h
#   pack      ~2 h, then ~20 min to upload
#
# So a week where nothing moved costs ten HTTP requests, and a week where
# something did costs roughly eleven hours plus the download.
#
# NOTHING PUBLISHED IS DISTURBED UNTIL THE LAST STEP. The dated payload
# and the pointer that names it stay exactly as they are while the corpus
# is dropped and rebuilt, so an install downloading throughout this is
# unaffected, and a failure anywhere leaves the previous corpus published.
#
# IT TAKES THE NEWS LOCK. The news build measures its window against the
# corpus, which this drops for hours; sharing the lock makes those runs
# skip cleanly ("another run still holds the lock") instead of failing
# against a missing table.
set -eu

HERE=$(cd "$(dirname "$0")/.." && pwd)
cd "$HERE"

PUBLISH=""
CHECK_ONLY=0
DO_PUBLISH=1
while [ $# -gt 0 ]; do
    case $1 in
        --publish)    PUBLISH=${2:?--publish needs a directory}; shift 2 ;;
        --check-only) CHECK_ONLY=1; shift ;;
        --no-publish) DO_PUBLISH=0; shift ;;
        -h|--help)    sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown option $1" >&2; exit 2 ;;
    esac
done

# Same inference news-cron.sh uses, for the same reason.
if [ -z "$PUBLISH" ] && [ -r config.local.sh ]; then
    PUBLISH=$(sed -n 's/^DOWNLOAD_DIR=//p' config.local.sh |
              sed 's/^\${[A-Z_]*:-//; s/}$//' | tr -d '"' | head -1)
fi
PUBLISH=${PUBLISH:-$HERE/downloads/alpacalips}
# Exported so --publish means what it says. build.sh and publish-r2.sh
# each resolve DOWNLOAD_DIR for themselves from config.local.sh, so
# without this the flag would steer this script's pool path and disk
# check while the payload was still staged and uploaded somewhere else.
export DOWNLOAD_DIR="$PUBLISH"
KIWIX_POOL=${KIWIX:-$PUBLISH/archives}

mkdir -p "$HERE/notes"
LOG=$HERE/notes/weekly-refresh.log
log() { printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" >> "$LOG"; }
step() { log "=== $*"; }
fail() {                        # fail <what>
    log "FAILED -- $1"
    echo "alpacaLIPS weekly refresh failed: $1. See $LOG" >&2
    exit 1
}
if [ -f "$LOG" ] && [ "$(wc -c < "$LOG")" -gt 2000000 ]; then
    tail -n 2000 "$LOG" > "$LOG.trim" && mv -f "$LOG.trim" "$LOG"
fi

# Shared with news-cron.sh deliberately: see the header.
if command -v flock >/dev/null 2>&1; then
    exec 9>"$HERE/notes/.news-cron.lock"
    if ! flock -n 9; then
        log "skipped -- the news or refresh lock is held"
        exit 0
    fi
fi

log "start"

# ---- 1. has anything moved? ----------------------------------------
# Two checks, because the two collections are fetched by different paths:
# refresh-urls.sh walks the kiwix directory indexes for the 181 archives
# in kiwix-urls.txt plus the maxi list, and get-gutenberg.sh resolves the
# newest date PER SLICE, which no single dump date would describe.
step "checking upstream"
URLS_OUT=$(tools/download/refresh-urls.sh --list 2>&1) || fail "refresh-urls.sh --list"
MOVED=$(printf '%s\n' "$URLS_OUT" | sed -n 's/^\([0-9]\+\) moved.*/\1/p' | head -1)
GONE=$(printf '%s\n' "$URLS_OUT" | sed -n 's/.*, \([0-9]\+\) no longer listed.*/\1/p' | head -1)
MOVED=${MOVED:-0}; GONE=${GONE:-0}
printf '%s\n' "$URLS_OUT" | grep -E '^[0-9]+ moved|^  [a-z]' >> "$LOG" 2>/dev/null || true

# The maxi archives, reported separately by refresh-urls.sh and not
# counted in "N moved" because that file is hand-edited.
MAXI_NEW=$(printf '%s\n' "$URLS_OUT" \
    | grep -cE 'newest upstream is|NOT LISTED upstream any more' || true)
MAXI_NEW=${MAXI_NEW:-0}
if [ "$MAXI_NEW" -gt 0 ]; then
    printf '%s\n' "$URLS_OUT" \
        | grep -E 'newest upstream is|NOT LISTED upstream any more' >> "$LOG"
fi

GUT_NEW=0
if [ -x tools/get-gutenberg.sh ]; then
    GUT_LIST=$(tools/get-gutenberg.sh --list 2>/dev/null | grep -E '^gutenberg_.*\.zim$' || true)
    for g in $GUT_LIST; do
        [ -f "$KIWIX_POOL/$g" ] || { GUT_NEW=$((GUT_NEW + 1)); log "  gutenberg: $g is not in the pool"; }
    done
fi

log "  $MOVED moved, $GONE withdrawn upstream, $GUT_NEW new gutenberg slice(s), $MAXI_NEW maxi"
# A newer maxi needs maxijobs.js edited first, so it is reported and not
# acted on. Said on stderr too, which is what cron mails.
if [ "$MAXI_NEW" -gt 0 ]; then
    log "  a newer maxi archive exists -- edit maxijobs.js to take it, then re-run"
    echo "alpacaLIPS: $MAXI_NEW maxi archive(s) have a newer dump upstream." >&2
    echo "  Edit maxijobs.js to move them, then re-run. See $LOG" >&2
fi
if [ "$MOVED" -eq 0 ] && [ "$GUT_NEW" -eq 0 ]; then
    log "done -- nothing to rebuild from${MAXI_NEW:+ (maxi reported above)}"
    exit 0
fi
if [ "$CHECK_ONLY" -eq 1 ]; then
    log "done -- --check-only, so nothing was fetched"
    echo "alpacaLIPS: $MOVED archive(s) moved upstream, $GUT_NEW new gutenberg slice(s)." >&2
    exit 0
fi

# ---- 2. room to do it ----------------------------------------------
# The new dumps land beside the old ones and the rebuilt corpus beside
# nothing -- the old one is dropped first -- so the floor is the pool
# growth plus a corpus. Refuse early rather than fail deep.
FREE_DB=$(df -Pk "$HERE/build" | awk 'NR == 2 { print int($4 / 1048576) }')
FREE_POOL=$(df -Pk "$KIWIX_POOL" | awk 'NR == 2 { print int($4 / 1048576) }')
log "  free: ${FREE_DB} GiB where the database goes, ${FREE_POOL} GiB where archives go"
[ "${FREE_DB:-0}" -ge 300 ] || fail "only ${FREE_DB} GiB free for the database; 300 is the floor"
[ "${FREE_POOL:-0}" -ge 200 ] || fail "only ${FREE_POOL} GiB free for the archive pool; 200 is the floor"

# ---- 3. fetch what moved -------------------------------------------
step "moving the url list on"
tools/download/refresh-urls.sh >> "$LOG" 2>&1 || fail "refresh-urls.sh"

step "fetching new dumps"
./build.sh --yes fetch >> "$LOG" 2>&1 || fail "the fetch stage"
if [ "$GUT_NEW" -gt 0 ]; then
    step "fetching $GUT_NEW gutenberg slice(s)"
    tools/get-gutenberg.sh >> "$LOG" 2>&1 || fail "get-gutenberg.sh"
fi

# The importer refuses without notes/zim-meta.json and reads per-archive
# metadata from it, so it has to be rebuilt after anything new lands in
# the pool -- otherwise the import plans from a catalogue that predates
# the dumps it is meant to be importing.
step "re-reading the pool"
./build.sh --yes meta >> "$LOG" 2>&1 || fail "the meta stage"

# ---- 4. retire what the new dumps replace --------------------------
# Drops the staging table, forgets the archives that fed it, and deletes
# the staged JSONL -- that last one matters, because the staging name
# carries no date and the import would otherwise re-use the old
# extraction under the new archive's name.
step "retiring superseded tables"
rampart tools/replace-superseded.js --db "$HERE/build/corpus" --go >> "$LOG" 2>&1 \
    || fail "replace-superseded.js"

# ---- 5. re-import, re-merge, re-index ------------------------------
step "importing"
./build.sh --yes import >> "$LOG" 2>&1 || fail "the import stage"

# The merge sees a table it recorded has been re-imported, exits 2, and
# the stage then drops corpus and merges all 227 again. --yes answers the
# confirmation it asks before doing that.
step "merging (drops corpus and rebuilds it)"
./build.sh --yes merge >> "$LOG" 2>&1 || fail "the merge stage"

step "indexing"
./build.sh --yes index >> "$LOG" 2>&1 || fail "the index stage"

# ---- 6. the gate ---------------------------------------------------
# A corpus whose index did not finish packs cleanly, hashes correctly,
# unpacks fine, and answers every search with nothing. The only check
# that catches that is a search.
step "verifying"
rampart tools/verify-index.js --db "$HERE/build/corpus" >> "$LOG" 2>&1 \
    || fail "the corpus did not verify -- nothing was packaged or published"

# ---- 7. package and publish ----------------------------------------
step "packaging"
./build.sh --yes corpus package >> "$LOG" 2>&1 || fail "the corpus/package stages"

if [ "$DO_PUBLISH" -eq 1 ] && [ -x tools/publish-r2.sh ] \
   && command -v rclone >/dev/null 2>&1; then
    step "publishing"
    tools/publish-r2.sh -y >> "$LOG" 2>&1 \
        || fail "the upload -- the payload is staged in $PUBLISH but not published"
    CUR=$(cat "$PUBLISH/corpus-current.txt" 2>/dev/null || echo "?")
    log "done -- $CUR published"
else
    CUR=$(cat "$PUBLISH/corpus-current.txt" 2>/dev/null || echo "?")
    log "done -- $CUR staged in $PUBLISH, not uploaded"
fi
exit 0
