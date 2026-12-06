#!/usr/bin/env bash
# Backs up every app's signing keys (each exists as one copy on this PC) into
# one encrypted archive on a drive the owner chooses: a USB drive, then a
# second copy kept off-site. Only reads the keys: it never moves, changes or
# deletes one, and never writes one unencrypted anywhere.
#
#   bash scripts/backup-keys.sh <folder on the backup drive>     e.g. /e/v15-keys
#   bash scripts/backup-keys.sh --list                           only the files it would take
#
# The keys: each project's state/*.pem|*.key|*.p12|*.pw|*.keystore* and any
# *.keystore* at a project's top (star.keystore), under ~/projects and
# ~/projects/archived; projects named in $ROOT/.key-backup-skip (one folder name
# a line, kept on this PC, not in a repo) are left out.
# The archive is a tar, encrypted with GnuPG (Git's gpg) as AES-256 under a
# passphrase only the owner knows (asked twice, never stored or cached).
# After writing it, the archive is decrypted again and checked against the
# keys on disk byte for byte (a SHA-256 of the whole tar); a mismatch deletes
# the bad archive and fails.
#
# Restore (on any machine with gpg; Git for Windows has it), into an empty folder:
#   gpg -d v15-keys-<date>.tar.gpg | tar -xf -
# which recreates <project>/state/... as it was; copy back only what's lost.
# A new key strands every installed copy, so a lost key is restored, never remade.
#
# Env: V15_KEYS_ROOT (default ~/projects; the test points it at a stand-in),
# V15_KEYS_PASS (tests only; the owner types the passphrase), ALLOW_C=1 (tests:
# a destination on C:, the drive the keys are on, is refused otherwise).
set -euo pipefail
ROOT=${V15_KEYS_ROOT:-$HOME/projects}
die() { echo "backup-keys: $*" >&2; exit 1; }
command -v gpg > /dev/null || die "needs gpg (Git for Windows' Git Bash has it)"

# the keys, as paths relative to $ROOT, sorted (so two tars of them match)
keys() {
  (
    cd "$ROOT"
    for base in . archived; do
      [ -d "$base" ] || continue
      find "$base" -mindepth 2 -maxdepth 3 -type f \
        \( -path '*/state/*' \( -name '*.pem' -o -name '*.key' -o -name '*.p12' -o -name '*.pw' -o -name '*.keystore*' \) \
        -o -path "$base/*/*.keystore*" \) \
        -not -path '*/node_modules/*' -not -path '*/target/*' \
        2> /dev/null
    done | sed 's#^\./##' | LC_ALL=C sort -u \
      | awk 'BEGIN { while ((getline l < ".key-backup-skip") > 0) { sub(/\r$/, "", l); if (l != "") no[l] = 1 } }
             { split($0, p, "/"); top = (p[1] == "archived") ? p[2] : p[1]; if (!(top in no)) print }'
  )
}

mapfile -t FILES < <(keys)
[ "${#FILES[@]}" -gt 0 ] || die "no keys found under $ROOT"
if [ "${1:-}" = --list ]; then printf '%s\n' "${FILES[@]}"; echo "${#FILES[@]} files"; exit 0; fi

DEST=${1:?usage: backup-keys.sh <folder on the backup drive> | --list}
case "$DEST" in
  /c/* | /C/* | C:* | c:*) [ "${ALLOW_C:-0}" = 1 ] || die "$DEST is on C:, where the keys already are: choose the backup drive (e.g. /e/v15-keys)" ;;
esac
mkdir -p "$DEST" || die "can't make $DEST"
OUT="$DEST/v15-keys-$(date +%Y%m%d-%H%M%S).tar.gpg"
[ -e "$OUT" ] && die "$OUT exists"

echo "backing up ${#FILES[@]} key files from $ROOT:"
printf '  %s\n' "${FILES[@]}"

if [ -n "${V15_KEYS_PASS:-}" ]; then
  PASS=$V15_KEYS_PASS
else
  read -rsp "passphrase (12+ characters; keep it apart from the drive): " PASS; echo
  [ "${#PASS}" -ge 12 ] || die "the passphrase is shorter than 12 characters"
  read -rsp "again: " again; echo
  [ "$PASS" = "$again" ] || die "the two passphrases differ"
  unset again
fi

GPG=(gpg --batch --quiet --no-symkey-cache --pinentry-mode loopback --passphrase-fd 3)
tarball() { tar -cf - -C "$ROOT" --owner=0 --group=0 --numeric-owner -- "${FILES[@]}"; }

want=$(tarball | sha256sum | cut -d' ' -f1)
tarball | "${GPG[@]}" --symmetric --cipher-algo AES256 --s2k-mode 3 --s2k-digest-algo SHA512 \
  --s2k-count 65011712 --compress-algo none -o "$OUT" 3<<< "$PASS" \
  || { rm -f "$OUT"; die "encryption failed; nothing written"; }

got=$("${GPG[@]}" -d "$OUT" 3<<< "$PASS" | sha256sum | cut -d' ' -f1)
unset PASS
if [ "$got" != "$want" ]; then
  rm -f "$OUT"
  die "the archive didn't decrypt to the keys on disk; deleted it, nothing kept"
fi
echo "written and checked: $OUT ($(wc -c < "$OUT") bytes, ${#FILES[@]} files)"
echo "keep a second copy off-site; the passphrase goes nowhere near either drive"
