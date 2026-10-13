# convert.sh — verified lossless JPEG → JPEG XL

A small Bash script to **losslessly** transcode JPEG files to [JPEG XL](https://jpeg.org/jpegxl/),
saving space without discarding a single byte of the original.

It uses `cjxl --lossless_jpeg=1`, which repacks the JPEG's existing DCT
coefficients with a better entropy coder — **no pixel re-encoding**. The exact
original JPEG (every byte, including EXIF/XMP/ICC) can always be reconstructed
with `djxl`, so the conversion is fully reversible.

What sets this apart from a one-liner is that it **proves** each conversion is
lossless before trusting it, and it is careful never to delete the last good
copy of an image.

## Features

- **Verified lossless.** After transcoding, it reconstructs the JPEG with `djxl`
  and compares it **byte-for-byte** (`cmp`) against the original. Anything short
  of a byte-identical match is treated as a failure.
- **Safe deletion.** With `--delete`, an original is removed *only* after its
  round-trip is verified. Deletion is decoupled from conversion, so the
  "convert now, delete later" workflow works (it re-verifies existing `.jxl`
  files before removing originals).
- **Crash-safe writes.** Each `.jxl` is written to a temp file and atomically
  renamed into place, so an interrupted run never leaves a half-written output.
- **Smaller-only by default.** Lossless transcoding occasionally produces a
  *larger* file (tiny thumbnails, already-optimized/progressive JPEGs). By
  default the `.jxl` is kept only if it actually saves space; otherwise the
  JPEG is kept. Override with `--allow-larger`.
- **Metadata preservation.** Restores macOS created + modified timestamps
  (falls back to copying the modification time via `touch -r` on network shares)
  and copies extended attributes (Finder tags, comments). The `.jxl` also gets
  the source file's permission bits.
- **Directory recursion.** Point it at files or directories; directories are
  searched recursively for `*.jpg`/`*.jpeg` (case-insensitive). Everything else
  (videos, RAW, PNG, HEIC, symlinks) is left untouched.
- **Space report.** Shows per-file savings and a total at the end.
- **Dry-run mode** that reports the *real* space saving — it transcodes into
  scratch space to measure, but changes none of your files (so it takes about as
  long as a real run).

## Requirements

- `bash` (3.2+, so the stock macOS shell works)
- [`libjxl`](https://github.com/libjxl/libjxl) — provides `cjxl` and `djxl`
  (`brew install jpeg-xl`; tested with 0.11)
- macOS only, for full created+modified timestamp fidelity (`GetFileInfo` /
  `SetFile` from the Xcode Command Line Tools). On other systems the
  modification time is preserved via `touch -r`; the capture date lives in EXIF
  inside the file regardless.

## Usage

```sh
./convert.sh [options] PATH [PATH ...]

./convert.sh photo.jpg                       # a single file
./convert.sh .                               # this directory, recursively
./convert.sh --delete ~/Pictures             # whole library, remove verified originals
./convert.sh --dry-run --delete ~/Pictures   # preview that plan, change nothing
```

Recommended workflow for a whole library:

```sh
./convert.sh --dry-run --delete ~/Pictures   # review the plan
./convert.sh --delete ~/Pictures             # apply
```

### Options

| Option | Description |
| --- | --- |
| `--delete` | Remove each original after a verified round-trip (also cleans up files already converted by an earlier run, re-verifying first). |
| `--no-xattr` | Do not copy extended attributes to the `.jxl`. |
| `--force` | Overwrite an existing `.jxl` (refuses if it doesn't reconstruct the source — collision guard). |
| `--allow-larger` | Keep the `.jxl` even when it is not smaller than the source. |
| `--dry-run`, `-n` | Preview the plan and the real space saving (transcodes into scratch to measure; changes nothing). |
| `-h`, `--help` | Show help. |

Exit status is non-zero if any file failed.

## Safety model

The script holds one invariant: **it never removes the last faithful copy of an
image.** Every deletion or overwrite is gated on a byte-exact `djxl` → `cmp`
verification, conversions are published atomically, and output-name collisions
(e.g. `a.jpg` + `a.JPEG` on a case-insensitive volume) are detected so a
`--force` run can't overwrite a different image's only copy.

That said: **keep a backup before running `--delete` on an irreplaceable
library**, and try a `--dry-run` (and a non-`--delete` pass on a sample) first.

## Notes & limitations

- **Browser/app support is growing but uneven.** Apple platforms support JXL;
  Chrome is re-introducing it. Because the transcode is reversible, you can
  always recover the exact JPEG with `djxl out.jxl original.jpg`.
- **Network shares (SMB/NAS):** runs, but the macOS *creation* date can't be set
  over SMB (modification time is preserved), and reading/writing every file over
  the wire is slow — converting on the device itself or staging locally is faster.
- **Apple Photos / managed libraries:** don't run it inside a `.photoslibrary`
  package; export to a plain folder first.
- Files that genuinely can't be losslessly transcoded are skipped, never
  silently re-encoded.

## License

No license is set yet — add one (e.g. MIT) before others reuse this.
