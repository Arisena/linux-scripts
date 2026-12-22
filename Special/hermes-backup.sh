#!/usr/bin/env bash
# hermes-backup.sh — snapshot the ~/.hermes "brain" to a backup destination.
#
# ALLOWLIST, not blocklist: only the paths listed in ALLOW are captured.  A new
# secret-bearing file appearing under ~/.hermes is therefore not picked up until
# someone deliberately adds it here.  The failure mode is a missing file, not a
# leaked key — which is the whole point, given that this tree holds API tokens,
# a secrets-manager session token, and provider credentials.
#
# The payload is gpg-encrypted to $RECIP, so the archive is safe at rest
# wherever it lands; the destination need not be trusted.
#
# Manual, run on demand.  Dated generations, pruned to the newest $KEEP.
#
# Overridable: HERMES DEST RECIP KEEP MIN_MB MIN_MEMBERS STAMP (DEST/RECIP via $SITE_CONF)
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

HERMES="${HERMES:-$HOME/.hermes}"
DEST="${DEST:-}"
RECIP="${RECIP:-}"
KEEP="${KEEP:-10}"
MIN_MB="${MIN_MB:-1}"             # refuse an archive smaller than this
MIN_MEMBERS="${MIN_MEMBERS:-50}"  # ...or with fewer tar members than this
STAMP="${STAMP:-$(date +%F-%H%M)}"
NAME="hermes-backup-$STAMP.tar.gz.gpg"

# ---- the allowlist ---------------------------------------------------------
# Relative to $HERMES.  Everything else is deliberately NOT captured, notably:
#   .env*  .env.bak-*  auth.json  credentials/  vault/  vaultwarden_cache.json
#   gateway-connection-tokens.json  .room-link-grant-secret  log_hash_salt
#   sessions/  .hermes_history  logs/  cache/  tools/  hermes-agent/
#   installs/  lsp/  runtime/  *.sock  *.lock  .disk_reserve  state.db-wal/-shm
ALLOW=(
  skills
  memories
  SOUL.md
  memory-notes.md
  config.yaml
  desktop-plugins
  ui-preferences.json
  tui-theme-boot.json
  channel_directory.json
)

# Junk that lives *inside* the allowlist and must not ride along.
ALLOW_EXCLUDE=(
  '.hub/'                 # 55 MB third-party catalog index cache, vs 6 MB of real skills
  '.curator_backups/'
  '.curator_ledger.jsonl'
)

# SQLite databases captured as consistent snapshots.  A live database copied
# raw can tear, because of the WAL — so these go through `sqlite3 .backup`.
SQLITE=(state.db)

die()  { printf 'hermes-backup: ERROR: %s\n' "$*" >&2; exit 1; }
warn() { printf 'hermes-backup: WARNING: %s\n' "$*" >&2; }
log()  { printf 'hermes-backup: %s\n' "$*"; }

# ---- secret tripwire -------------------------------------------------------
# Scans the staged payload for anything that looks like a live credential.
# Placeholders are tolerated on purpose: the skill docs contain ghp_xxxx… and
# sk-xxxx… examples, and a tripwire that cries wolf on those trains you to
# ignore it.  Files named in $2.. are reported but not fatal (the deliberate
# sqlite snapshot — history is *expected* to contain pasted keys).
scan_payload() {
  python3 - "$@" <<'PY'
import os, re, sys
root, info_only = sys.argv[1], set(sys.argv[2:])
pat = re.compile(
    r'(?<![A-Za-z0-9_-])('
    r'sk-[A-Za-z0-9_-]{20,}'
    r'|ghp_[A-Za-z0-9]{20,}'
    r'|xox[bp]-[A-Za-z0-9-]{10,}'
    r'|BW_SESSION=[A-Za-z0-9+/=]{16,}'
    r'|AKIA[0-9A-Z]{16}'
    r'|-----BEGIN [A-Z ]*PRIVATE KEY-----'
    r')')

def placeholder(tok):
    for pre in ('sk-', 'ghp_', 'xoxb-', 'xoxp-', 'BW_SESSION='):
        if tok.startswith(pre):
            body = tok[len(pre):]
            break
    else:
        body = tok
    return len(set(body)) <= 2          # ghp_xxxx…, sk-xxxx…

fatal, info = [], []
for dirpath, _dirs, files in os.walk(root):
    for fn in files:
        p = os.path.join(dirpath, fn)
        try:
            text = open(p, 'rb').read().decode('utf-8', 'ignore')
        except OSError:
            continue
        bucket = info if fn in info_only else fatal
        for m in pat.finditer(text):
            if placeholder(m.group(0)):
                continue
            bucket.append('%s: %s…' % (os.path.relpath(p, root), m.group(0)[:14]))

for h in fatal[:20]:
    print('  FATAL %s' % h)
for h in info[:10]:
    print('  info  %s (expected in history)' % h)
print('TRIPWIRE_FATAL=%d' % len(fatal))
print('TRIPWIRE_INFO=%d' % len(info))
PY
}

# ---- preflight: fail before touching anything ------------------------------
[ -n "$DEST" ] || die "no destination set — put DEST=/path/to/backups in $SITE_CONF"
[ -n "$RECIP" ] || die "no GPG recipient set — put RECIP=you@example.com in $SITE_CONF"
[ -d "$HERMES" ] || die "no such tree: $HERMES"
command -v rsync >/dev/null 2>&1 || die "rsync not found"
command -v pigz  >/dev/null 2>&1 || die "pigz not found"
command -v sqlite3 >/dev/null 2>&1 || die "sqlite3 not found"
gpg --list-keys "$RECIP" >/dev/null 2>&1 \
  || die "gpg cannot resolve recipient '$RECIP' — import that public key into your keyring"

# The archive must leave the machine.  If the NFS mount is down, $DEST is just
# an empty directory on the root disk and the moves below would "succeed" while
# silently parking the only backup on the machine it came from — so require a
# different filesystem than $HOME.  (Device comparison rather than `mountpoint`
# so that a subdirectory of a mount still counts as off-machine.)  tmpfs is
# refused outright: it is RAM, and it does not survive a reboot.
# The directory itself need not exist yet: walk up to the nearest existing
# ancestor and check that, so `mkdir -p` can't create the destination in the
# wrong place when the NAS is down.
PROBE="$DEST"
while [ ! -d "$PROBE" ] && [ "$PROBE" != "/" ]; do PROBE=$(dirname "$PROBE"); done
[ -d "$PROBE" ] || die "cannot resolve a parent directory for $DEST"
DEST_FS=$(findmnt -no FSTYPE --target "$PROBE" 2>/dev/null || echo unknown)
[ "$DEST_FS" != "tmpfs" ] || die "$PROBE is on tmpfs (RAM) — that is not a backup"
[ "$(stat -c%d "$PROBE")" != "$(stat -c%d "$HOME")" ] \
  || die "$PROBE is on the same filesystem as \$HOME — is the NAS mounted?"
mkdir -p "$DEST"
STAGE=$(mktemp -d -p "$HOME" .hermes-backup.XXXXXX)
PAYLOAD="$STAGE/payload"
OUT="$STAGE/$NAME"
trap 'rm -rf "$STAGE"' EXIT

# ---- stage the allowlist ---------------------------------------------------
log "staging allowlist from $HERMES"
mkdir -p "$PAYLOAD"
EXC=(); for e in "${ALLOW_EXCLUDE[@]}"; do EXC+=(--exclude="$e"); done
PRESENT=(); for p in "${ALLOW[@]}"; do [ -e "$HERMES/$p" ] && PRESENT+=("$p"); done
[ "${#PRESENT[@]}" -gt 0 ] || die "none of the allowlist paths exist under $HERMES"
( cd "$HERMES" && rsync -a --relative "${EXC[@]}" "${PRESENT[@]}" "$PAYLOAD/" )
log "staged $(du -sh "$PAYLOAD" | cut -f1), $(find "$PAYLOAD" -type f | wc -l) files"

# ---- consistent snapshots of the live databases ----------------------------
for db in "${SQLITE[@]}"; do
  if [ -f "$HERMES/$db" ]; then
    log "snapshotting $db"
    sqlite3 "$HERMES/$db" ".backup '$PAYLOAD/$db'" \
      || die "sqlite3 .backup failed for $db"
  else
    warn "$db not present — skipping"
  fi
done

# ---- tripwire: refuse to archive anything that looks live ------------------
log "scanning staged payload for live credentials"
SCAN=$(scan_payload "$PAYLOAD" "${SQLITE[@]}")
printf '%s\n' "$SCAN" | grep -E '^  ' || true
FATAL=$(printf '%s\n' "$SCAN" | sed -n 's/^TRIPWIRE_FATAL=//p')
[ "${FATAL:-0}" -eq 0 ] \
  || die "$FATAL live-credential hit(s) in the payload — move them to Vaultwarden (or \${VAR} refs) and re-run"

# ---- archive + encrypt -----------------------------------------------------
log "archiving and encrypting to $RECIP"
tar -C "$STAGE" -c payload | pigz | \
  gpg --batch --yes --trust-model always --encrypt -r "$RECIP" -o "$OUT"

[ -f "$OUT" ] || die "no archive produced"
SIZE=$(stat -c%s "$OUT"); SIZE_MB=$(( SIZE / 1048576 ))
log "built ${SIZE_MB} MB"
[ "$SIZE_MB" -ge "$MIN_MB" ] \
  || die "archive is ${SIZE_MB} MB, under the ${MIN_MB} MB floor — keeping the existing backups"

# Verify by decrypting and listing: proves both the envelope and the tar are
# intact.  Needs the secret key; without it we can only check the envelope.
if gpg --list-secret-keys "$RECIP" >/dev/null 2>&1; then
  MEMBERS=$(gpg --batch --quiet -d "$OUT" | tar -tzf - | wc -l) \
    || die "archive failed round-trip verification (decrypt + tar -t)"
  log "${MEMBERS} members (round-trip verified)"
  [ "$MEMBERS" -ge "$MIN_MEMBERS" ] \
    || die "only ${MEMBERS} members, under the ${MIN_MEMBERS} floor — keeping the existing backups"
else
  warn "no secret key for $RECIP on this machine — envelope checked, contents not"
  gpg --list-packets "$OUT" 2>/dev/null | grep -q 'pubkey enc packet' \
    || die "archive is not a valid encrypted file"
fi

# ---- install, then prune to the newest $KEEP -------------------------------
mv -f "$OUT" "$DEST/$NAME"
chmod 600 "$DEST/$NAME"          # secret-bearing: never group/world readable
LANDED=$(stat -c%s "$DEST/$NAME")
[ "$LANDED" -eq "$SIZE" ] || die "size mismatch after copy: $LANDED != $SIZE"
log "installed $DEST/$NAME (${SIZE_MB} MB)"

mapfile -t STALE < <(find "$DEST" -maxdepth 1 -name 'hermes-backup-*.tar.gz.gpg' \
  -printf '%T@ %p\n' | sort -rn | awk -v k="$KEEP" 'NR>k {print $2}')
for f in "${STALE[@]:-}"; do
  [ -n "$f" ] || continue
  log "pruning $(basename "$f")"
  rm -f "$f"
done
log "holding $(find "$DEST" -maxdepth 1 -name 'hermes-backup-*.tar.gz.gpg' | wc -l) generation(s)"
