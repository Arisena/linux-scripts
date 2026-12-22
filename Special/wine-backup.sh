#!/usr/bin/env bash
# wine-backup.sh — snapshot the Wine AppData tree to a backup destination.
#
# Manual, run on demand.  Keeps exactly two generations at the destination:
#   wine-backup.tar.gz      (newest)
#   wine-backup-old.tar.gz  (previous)
#
# The archive is built locally and verified (size floor + full gzip/member
# integrity check) BEFORE anything at the destination is touched.  A failed,
# truncated, or empty run therefore never rotates away the last good copy.
#
# Overridable: SRC, DEST, NAME, MIN_MB, MIN_MEMBERS (DEST via $SITE_CONF)
set -euo pipefail

# ---- site configuration ----------------------------------------------------
# This script is published (forgejo → GitHub), so the site-specific values — the
# backup destination, and for hermes-backup the GPG recipient — are kept out of
# the repository.  Put them in a 0600 file outside any synced tree; it is
# sourced here if present.
#
# Write each value with `:=` so an exported variable still wins over the file:
#     : "${DEST:=/path/to/backups}"
# A plain `DEST=/path` would clobber a DEST you passed on the command line.
SITE_CONF="${SITE_CONF:-$HOME/.config/linux-scripts/$(basename "$0").conf}"
# shellcheck disable=SC1090
[ -r "$SITE_CONF" ] && . "$SITE_CONF"

SRC="${SRC:-$HOME/.wine/drive_c/users/$USER/AppData}"
DEST="${DEST:-}"
NAME="${NAME:-wine-backup.tar.gz}"
MIN_MB="${MIN_MB:-150}"            # refuse an archive smaller than this
MIN_MEMBERS="${MIN_MEMBERS:-100}"  # ...or with fewer tar members than this

OLD="${NAME%.tar.gz}-old.tar.gz"
TMP="$HOME/.${NAME}.part"

die() { printf 'wine-backup: ERROR: %s\n' "$*" >&2; exit 1; }
log() { printf 'wine-backup: %s\n' "$*"; }

# --- preflight: fail before touching anything -------------------------------
[ -n "$DEST" ] || die "no destination set — put DEST=/path/to/backups in $SITE_CONF"
[ -d "$SRC" ] || die "source tree missing: $SRC"
command -v pigz >/dev/null 2>&1 || die "pigz not found"

# The archive must leave the machine.  If the NFS mount is down, $DEST is just
# an empty directory on the root disk and the moves below would "succeed" while
# silently parking the only backup on the machine it came from — so require a
# different filesystem than $HOME.  (Device comparison rather than `mountpoint`
# so that a subdirectory of a mount — /mnt/nas/backups, say — still counts as
# off-machine.)  tmpfs is refused outright: it is RAM, and it does not survive a
# reboot.
[ -d "$DEST" ] || die "destination missing: $DEST — is the NAS mounted?"
DEST_FS=$(findmnt -no FSTYPE --target "$DEST" 2>/dev/null || echo unknown)
[ "$DEST_FS" != "tmpfs" ] || die "$DEST is on tmpfs (RAM) — that is not a backup"
[ "$(stat -c%d "$DEST")" != "$(stat -c%d "$HOME")" ] \
  || die "$DEST is on the same filesystem as \$HOME — is the NAS mounted?"

trap 'rm -f "$TMP"' EXIT
rm -f "$TMP"

# --- build ------------------------------------------------------------------
# tar exit 1 means "some files changed while we read them" (a game is running,
# say) — not fatal; the archive still gets verified below.  2+ is a real error.
log "archiving $SRC"
set +e
tar -c --use-compress-program=pigz \
    --exclude="Local/Temp" --exclude="Local/Low" --exclude="Soulframe" \
    --exclude="Nexon Games" --exclude="Microsoft" --exclude="vortex-updater" \
    --exclude="Vortex" --exclude="Dameware Remote Everywhere" --exclude="Battle.net" \
    -vf "$TMP" "$SRC"
rc=$?
set -e
case "$rc" in
  0) ;;
  1) log "tar reported warnings (files changed while reading) — continuing" ;;
  *) die "tar failed (exit $rc)" ;;
esac

# --- verify before rotating anything ---------------------------------------
[ -f "$TMP" ] || die "no archive produced"
SIZE=$(stat -c%s "$TMP")
SIZE_MB=$(( SIZE / 1048576 ))
log "built ${SIZE_MB} MB"
[ "$SIZE_MB" -ge "$MIN_MB" ] \
  || die "archive is ${SIZE_MB} MB, under the ${MIN_MB} MB floor — keeping the existing backup"

MEMBERS=$(tar -tzf "$TMP" | wc -l) || die "archive failed integrity check (tar -t)"
log "${MEMBERS} members"
[ "$MEMBERS" -ge "$MIN_MEMBERS" ] \
  || die "only ${MEMBERS} members, under the ${MIN_MEMBERS} floor — keeping the existing backup"

# --- swap in ---------------------------------------------------------------
if [ -f "$DEST/$NAME" ]; then
  log "rotating $NAME -> $OLD"
  mv -f "$DEST/$NAME" "$DEST/$OLD"
fi
mv -f "$TMP" "$DEST/$NAME"

LANDED=$(stat -c%s "$DEST/$NAME")
[ "$LANDED" -eq "$SIZE" ] || die "size mismatch after copy: $LANDED != $SIZE"
log "done: $DEST/$NAME (${SIZE_MB} MB)"
