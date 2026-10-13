#!/usr/bin/env bash
#
# Losslessly transcode JPEG files to JPEG XL, preserving all information.
#
# For each JPEG, this:
#   1. Transcodes to .jxl with cjxl --lossless_jpeg=1 (repacks DCT coefficients;
#      no pixel re-encoding).
#   2. PROVES losslessness: reconstructs the JPEG with djxl and compares it
#      byte-for-byte against the original. Anything short of a byte-identical
#      match is treated as a failure.
#   3. Preserves macOS created + modified timestamps when it can; over a
#      network share (SMB) it falls back to copying the modification time
#      (POSIX touch -r). Also copies extended attributes (Finder tags,
#      comments). Timestamp preservation is best-effort and never blocks
#      completion -- the photo's real capture date lives in EXIF inside the
#      file regardless.
#   4. Only with --delete, and only after the byte-identical check passes,
#      removes the original.
#
# EXIF/XMP/ICC and the exact original JPEG bytes are reconstructable from the
# .jxl, so a passing round-trip means zero information loss.
#
# By default a .jxl is kept only if it is actually smaller than the source JPEG
# (lossless transcoding can occasionally produce a LARGER file -- e.g. for tiny
# thumbnails or already-optimized/progressive JPEGs). When it is not smaller the
# original JPEG is kept instead. Pass --allow-larger to keep every .jxl.
#
# Usage:
#   ./convert.sh [options] PATH [PATH ...]
#
# Each PATH may be a JPEG file or a directory. Directories are searched
# recursively for *.jpg / *.jpeg (case-insensitive); anything else (videos,
# RAW, PNG, HEIC, symlinks, ...) is left untouched.
#
# Options:
#   --delete       Remove each original after a verified round-trip -- including
#                  files already converted by an earlier run (it re-verifies the
#                  existing .jxl against the original first).
#   --no-xattr     Do not copy extended attributes to the .jxl.
#   --force        Overwrite an existing .jxl output.
#   --allow-larger Keep the .jxl even when it is not smaller than the source.
#   --dry-run, -n  Preview the plan and the real space saving (it transcodes
#                  into scratch space to measure, but changes none of your files).
#   -h, --help     Show this help.
#
# Examples:
#   ./convert.sh photo.jpg                       # a single file
#   ./convert.sh .                               # this directory, recursively
#   ./convert.sh --delete ~/Pictures             # whole library, remove verified originals
#   ./convert.sh --dry-run --delete ~/Pictures   # preview that plan, change nothing

set -euo pipefail

delete_original=0
copy_xattr=1
force=0
dry_run=0
allow_larger=0

die()  { printf 'error: %s\n' "$1" >&2; exit 1; }
warn() { printf 'skip: %s\n'  "$1" >&2; }
note() { printf 'note: %s\n'  "$1" >&2; }

usage() { sed -n '2,/^set -euo/{/^set -euo/!p;}' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

# --- parse arguments ---------------------------------------------------------
targets=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --delete)       delete_original=1 ;;
    --no-xattr)     copy_xattr=0 ;;
    --force)        force=1 ;;
    --allow-larger) allow_larger=1 ;;
    --dry-run|-n)   dry_run=1 ;;
    -h|--help)      usage 0 ;;
    --)         shift; targets+=("$@"); break ;;
    -*)         die "unknown option: $1 (try --help)" ;;
    *)          targets+=("$1") ;;
  esac
  shift
done

[[ ${#targets[@]} -gt 0 ]] || usage 1
for t in "${targets[@]}"; do
  [[ -e "$t" ]] || die "no such file or directory: $t"
done
command -v cjxl >/dev/null        || die "cjxl not found (brew install jpeg-xl)"
command -v djxl >/dev/null        || die "djxl not found (brew install jpeg-xl)"
# SetFile/GetFileInfo (Xcode Command Line Tools) give full created+modified
# fidelity on local volumes. Without them -- or on network shares where they
# fail -- we still preserve the modification time via POSIX `touch -r`.
have_setfile=0
if command -v GetFileInfo >/dev/null && command -v SetFile >/dev/null; then have_setfile=1; fi

# Scratch space for reconstructions; cleaned up (along with any in-progress
# temp output) on normal exit or interruption.
workdir=$(mktemp -d "${TMPDIR:-/tmp}/jxlconv.XXXXXX")
recon_jpg="$workdir/recon.jpg"
current_tmp=""
cleanup() { [[ -n "$current_tmp" ]] && rm -f "$current_tmp"; rm -rf "$workdir"; }
trap cleanup EXIT
trap 'exit 130' INT TERM   # stop the whole run; the EXIT trap then cleans up

# First three bytes of every JPEG are FF D8 FF.
is_jpeg() { [[ "$(od -An -tx1 -N3 "$1" 2>/dev/null | tr -d ' \n')" == "ffd8ff" ]]; }

# File size in bytes (portable: BSD stat, then GNU stat).
filesize() { stat -f%z "$1" 2>/dev/null || stat -c%s "$1" 2>/dev/null; }

# Permission bits in octal (portable: BSD stat, then GNU stat).
filemode() { stat -f%Lp "$1" 2>/dev/null || stat -c%a "$1" 2>/dev/null; }

# Human-readable byte count (handles negatives).
human() {
  awk -v b="$1" 'BEGIN{
    neg=(b<0); if(neg) b=-b; split("B KB MB GB TB PB",u," "); i=1
    while (b>=1024 && i<6){ b/=1024; i++ }
    if (i==1) printf "%s%d %s",  (neg?"-":""), b, u[i]
    else      printf "%s%.1f %s",(neg?"-":""), b, u[i]
  }'
}

# Add a kept conversion (original bytes $1, new .jxl bytes $2) to the running
# totals. Called directly (not in a subshell) so the globals persist.
tally() { [[ -n "$1" && -n "$2" ]] && { saved_bytes=$((saved_bytes + $1 - $2)); orig_total=$((orig_total + $1)); }; return 0; }

# Copy all extended attributes from $1 to $2 (Finder tags, comments, ...).
copy_xattrs() {
  local src="$1" dst="$2" attr val
  while IFS= read -r attr; do
    [[ -z "$attr" ]] && continue
    val=$(xattr -p -x "$attr" "$src" 2>/dev/null) || continue
    xattr -w -x "$attr" "$val" "$dst" 2>/dev/null || true
  done < <(xattr "$src" 2>/dev/null)
}

# Best-effort timestamp preservation from $1 to $2. Must run while the source
# still exists (the fallback copies times from it). Returns:
#   0 = full: creation + modification (SetFile, local volumes)
#   2 = modification time only (POSIX touch -r; works over SMB/network)
#   1 = nothing preserved
preserve_times() {
  local src="$1" dst="$2" created modified
  if [[ $have_setfile -eq 1 ]] \
     && created=$(GetFileInfo -d "$src" 2>/dev/null) \
     && modified=$(GetFileInfo -m "$src" 2>/dev/null) \
     && [[ -n "$created" && -n "$modified" ]] \
     && SetFile -d "$created" -m "$modified" "$dst" 2>/dev/null; then
    return 0
  fi
  if touch -r "$src" "$dst" 2>/dev/null; then return 2; fi
  return 1
}

# Prove JXL file $1 reconstructs to a byte-exact copy of original $2. Returns:
#   0 = byte-identical    1 = could not reconstruct    2 = reconstructed but differs
verify_jxl() {
  rm -f "$recon_jpg"
  djxl "$1" "$recon_jpg" >/dev/null 2>&1 || return 1
  cmp -s "$2" "$recon_jpg" || return 2
  return 0
}

# Returns: 0 converted, 2 skipped (already done), 1 failed. Never exits.
convert_one() {
  local src="$1"
  if [[ "$src" == "$workdir"/* ]]; then return 2; fi   # never touch our own scratch
  # Benign skips (return 2): expected when sweeping a mixed tree, not failures.
  [[ -f "$src" ]]   || { warn "not a regular file: $src"; return 2; }
  is_jpeg "$src"    || { warn "not a JPEG (bad magic bytes): $src"; return 2; }

  local out="${src%.*}.jxl"
  [[ "$out" != "$src" ]] || { warn "output equals input: $src"; return 1; }

  # Output already exists from an earlier run -- don't re-encode.
  if [[ -e "$out" && $force -eq 0 ]]; then
    if [[ $delete_original -eq 0 ]]; then
      echo "already done (skip): $out"; return 2
    fi
    # --delete on an already-converted file. Keep just one file -- by default
    # the smaller one. We re-prove the existing .jxl reconstructs THIS original
    # byte-for-byte before removing anything (safer than a blind delete; the
    # size choice never discards an unverified file).
    local js jp; js=$(filesize "$out"); jp=$(filesize "$src")
    local keep_jxl=1
    [[ $allow_larger -eq 0 && -n "$js" && -n "$jp" && $js -ge $jp ]] && keep_jxl=0
    local delta=0; [[ -n "$jp" && -n "$js" ]] && delta=$((jp - js))
    if [[ $dry_run -eq 1 ]]; then
      if [[ $keep_jxl -eq 1 ]]; then
        tally "$jp" "$js"
        echo "would re-verify existing .jxl and remove original: $src (would save $(human "$delta"))"
      else
        echo "would remove larger .jxl and keep original: $src"
      fi
      return 0
    fi
    local vrc=0; verify_jxl "$out" "$src" || vrc=$?
    if [[ $vrc -ne 0 ]]; then
      warn "existing .jxl does NOT reconstruct this original; keeping both: $src -> $out"
      return 1
    fi
    if [[ $keep_jxl -eq 1 ]]; then
      rm -f "$src" || { warn "re-verified but could not delete original: $src"; return 1; }
      tally "$jp" "$js"
      echo "ok (already converted, re-verified, original removed): $src (saved $(human "$delta"))"
      return 0
    fi
    rm -f "$out" || { warn "could not remove larger .jxl: $out"; return 1; }
    not_smaller=$((not_smaller+1))
    echo "kept original (existing .jxl was not smaller, removed it): $src"
    return 2
  fi

  # Fresh conversion. Both dry-run and real runs encode + verify + measure here,
  # so a dry run reports the REAL saving (and any real would-be failure). They
  # differ only in whether the result is published. In dry-run we encode into the
  # scratch dir, leaving the source tree completely untouched.
  local tmp
  if [[ $dry_run -eq 1 ]]; then
    tmp="$workdir/dry.jxl"; rm -f "$tmp"
  else
    # Real run: temp in the source dir so the publish is an atomic same-fs rename.
    # The final .jxl thus only ever exists complete and verified; an interrupted
    # run leaves a stray temp (auto-cleaned), never a half-written .jxl.
    current_tmp=$(mktemp "$(dirname "$src")/.jxltmp.XXXXXX") \
      || { warn "mktemp failed: $src"; return 1; }
    tmp="$current_tmp"
  fi

  # 1) lossless transcode (quiet; surface cjxl's own error only on failure)
  if ! cjxl --lossless_jpeg=1 "$src" "$tmp" >/dev/null 2>"$workdir/cjxl.err"; then
    warn "cjxl failed (not losslessly transcodable?): $src"
    [[ -s "$workdir/cjxl.err" ]] && sed 's/^/    cjxl: /' "$workdir/cjxl.err" >&2
    rm -f "$tmp"; current_tmp=""; return 1
  fi
  # 2) prove losslessness: reconstruct and compare byte-for-byte
  local vrc=0; verify_jxl "$tmp" "$src" || vrc=$?
  case $vrc in
    1) warn "djxl reconstruction failed: $src";           rm -f "$tmp"; current_tmp=""; return 1 ;;
    2) warn "ROUND-TRIP MISMATCH, nothing written: $src";  rm -f "$tmp"; current_tmp=""; return 1 ;;
  esac

  # 3) measure, then apply the size policy
  local js jp; js=$(filesize "$tmp"); jp=$(filesize "$src")
  local delta=0; [[ -n "$js" && -n "$jp" ]] && delta=$((jp - js))
  if [[ $allow_larger -eq 0 && -n "$js" && -n "$jp" && $js -ge $jp ]]; then
    rm -f "$tmp"; current_tmp=""
    not_smaller=$((not_smaller+1))
    local verb="kept"; [[ $dry_run -eq 1 ]] && verb="would keep"
    echo "$verb original (JXL not smaller: ${jp} -> ${js} bytes): $src"
    return 2
  fi

  # 4) dry-run: the .jxl would be kept; report the real saving and change nothing
  if [[ $dry_run -eq 1 ]]; then
    rm -f "$tmp"
    tally "$jp" "$js"
    if [[ $delete_original -eq 1 ]]; then
      echo "would convert + remove original: $src -> $out (would save $(human "$delta"))"
    else
      echo "would convert: $src -> $out (would save $(human "$delta"))"
    fi
    return 0
  fi

  # 5) atomically publish. If --force is about to overwrite an existing .jxl, make
  # sure that .jxl isn't a DIFFERENT image's only copy (e.g. a name collision
  # a.jpg vs a.JPEG on a case-insensitive volume) -- overwriting that would be
  # irreversible loss.
  if [[ -e "$out" ]] && ! verify_jxl "$out" "$src"; then
    warn "refusing to overwrite '$out': it does not reconstruct '$src' (name collision?); kept original"
    rm -f "$current_tmp"; current_tmp=""; return 1
  fi
  # mktemp creates the temp 0600; give it the source's mode before publishing so
  # the .jxl never appears with tighter permissions than the JPEG it replaces.
  # Best-effort, like the timestamps.
  local mode; mode=$(filemode "$src") && [[ -n "$mode" ]] && chmod "$mode" "$current_tmp" 2>/dev/null || true
  if ! mv -f "$current_tmp" "$out"; then
    warn "could not finalize output: $out"; rm -f "$current_tmp"; current_tmp=""; return 1
  fi
  current_tmp=""

  # Best-effort, non-fatal timestamp preservation (before any deletion, since
  # the fallback copies times from the source). Over SMB, SetFile usually can't
  # set the creation date, so we fall back to the modification time, which does
  # travel over the network. This never blocks completion.
  local trc=0; preserve_times "$src" "$out" || trc=$?
  case $trc in
    2) mtime_only=$((mtime_only+1));
       note "mtime preserved, creation date skipped (needs a local volume): $out" ;;
    1) no_ts=$((no_ts+1));
       note "could not preserve timestamps: $out" ;;
  esac

  [[ $copy_xattr -eq 1 ]] && copy_xattrs "$src" "$out"

  # 6) record savings, then delete only after a verified round-trip
  if [[ $delete_original -eq 1 ]]; then
    rm -f "$src" || { warn "verified but could not delete original: $src"; return 1; }
    tally "$jp" "$js"
    echo "ok (verified, original removed): $src -> $out (saved $(human "$delta"))"
  else
    tally "$jp" "$js"
    echo "ok (verified): $src -> $out (will save $(human "$delta"))"
  fi
  return 0
}

# Emit a NUL-delimited stream of files to process: directories are searched
# recursively for JPEGs; plain files are passed through as-is. NUL delimiting
# keeps spaces/newlines in names safe. `-type f` skips symlinks (so --delete
# never removes a link instead of its target).
enumerate() {
  local t
  for t in "${targets[@]}"; do
    if [[ -d "$t" ]]; then
      find "$t" -type f \( -iname '*.jpg' -o -iname '*.jpeg' \) -print0
    elif [[ -e "$t" ]]; then
      printf '%s\0' "$t"
    else
      warn "no such file or directory: $t"
    fi
  done
}

# --- main loop ---------------------------------------------------------------
# Read via process substitution (not a pipe) so the counters live in this
# shell and survive the loop.
ok=0; skipped=0; failed=0; mtime_only=0; no_ts=0; not_smaller=0; saved_bytes=0; orig_total=0
while IFS= read -r -d '' f; do
  rc=0; convert_one "$f" || rc=$?
  case $rc in
    0) ok=$((ok+1)) ;;
    2) skipped=$((skipped+1)) ;;
    *) failed=$((failed+1)) ;;
  esac
done < <(enumerate)

[[ $((ok + skipped + failed)) -eq 0 ]] && note "no JPEG files found under: ${targets[*]}"

echo "---"
if [[ $dry_run -eq 1 ]]; then
  echo "DRY RUN: would convert $ok, would skip $skipped, would fail $failed   (nothing was changed)"
else
  echo "converted: $ok   skipped: $skipped   failed: $failed"
fi
[[ $mtime_only -gt 0 ]]  && echo "  (of those, $mtime_only kept modification time only -- creation date not set, e.g. on SMB)"
[[ $no_ts -gt 0 ]]       && echo "  ($no_ts had no timestamps preserved)"
[[ $not_smaller -gt 0 ]] && echo "  ($not_smaller kept as JPEG -- JXL was not smaller; use --allow-larger to force conversion)"
if [[ $ok -gt 0 ]]; then
  if [[ $saved_bytes -lt 0 ]]; then
    if [[ $dry_run -eq 1 ]]; then
      echo "net change: library would GROW by $(human $((-saved_bytes))) (--allow-larger keeps larger .jxl files)"
    else
      echo "net change: library GREW by $(human $((-saved_bytes))) (--allow-larger kept larger .jxl files)"
    fi
  else
    pct=$(awk -v s="$saved_bytes" -v o="$orig_total" 'BEGIN{ printf "%.0f", (o>0 ? s*100/o : 0) }')
    if [[ $dry_run -eq 1 ]]; then
      echo "would save: $(human "$saved_bytes")  (${pct}% smaller across $ok file(s))"
    elif [[ $delete_original -eq 1 ]]; then
      echo "space saved: $(human "$saved_bytes")  (${pct}% smaller across $ok file(s))"
    else
      echo "space to be saved once originals are removed: $(human "$saved_bytes")  (${pct}% smaller across $ok file(s))"
    fi
  fi
fi
[[ $failed -eq 0 ]]
