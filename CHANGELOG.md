# Changelog

## [0.7.1]

### Changed
- zstd one-shot `decompress` decodes every frame in the buffer, including
  skippable frames before or after the payload: `compress(a) + compress(b)`
  returns `a + b`. A truncated frame or trailing garbage raises `DataError`.
- zstd input without a content size (Deflater output) is decoded straight into
  the result string in steps. Steps big enough to matter run without the GVL
  (or on a fiber worker), judged by the output room as well as the input, so a
  small, highly compressible input no longer holds the GVL for its whole
  output. Memory and speed match 0.7.0; small frames reuse the thread's cached
  context.
- lz4 block streams keep reading after an end marker, in one-shot decoding,
  `Inflater`, `Reader` and format detection: concatenated streams return every
  payload. A missing end marker, a truncated block or trailing bytes raise
  `DataError`. Block headers are validated (compressed size within
  `LZ4_compressBound`) before the payload is buffered, and a block must decode
  to exactly its declared size.
- lz4 frame decoding decodes every concatenated frame (and skips skippable
  frames) instead of returning only the first one. Garbage after the last frame
  or a truncated frame raises `DataError`.
- `compress("", algo: :lz4)` (block format) is the 4-byte end marker. The
  13-byte empty block written by 0.7.0 still decodes everywhere: one-shot,
  `Inflater`, `Reader`, and inside a concatenation.
- brotli `decompress` and `Inflater#write` raise `DataError` for bytes after the
  end of the stream (brotli has no concatenation). A truncated brotli stream
  raises `DataError` with an explicit message.
- `Reader` remembers a stream data error: `read`, `gets`, `readline` and
  `each_line` raise the same `DataError` again. Other errors are not remembered.
  `eof?` is true after a `read` that reaches the end of the stream.
- `Reader#read` and `#gets` are try-locked: a second fiber or thread that calls
  them while a call is in progress gets `StreamError` before it reads from the
  IO, so it can no longer take a chunk of the owner's stream.
- A `Deflater`/`Inflater` whose `write`, `flush`, `finish` or `reset` raised
  (a `DataError` mid-stream, a memory error, an interrupt such as `Fiber#raise`
  or `task.stop` while a fiber worker ran) is marked unusable: further `write`,
  `flush` and `finish` raise `StreamError` until a successful `reset` (or
  `close`). Before, the next call was accepted although the codec had already
  consumed input whose output was lost, which silently corrupted the stream.
  A `StreamError` precondition (closed, finished, concurrent call) or a
  conversion error from `to_str` does not mark the stream.
- `reset` reopens a closed `Deflater`/`Inflater`.

### Fixed
- Input strings are pinned for the whole `compress`, `decompress`,
  `Deflater#write` and `Inflater#write` call, including work done without the
  GVL or on a fiber worker. Frozen strings need no lock, so any number of
  threads and fibers can read one string at once. A mutable string is
  temporarily locked (a concurrent mutation raises in the mutator); if it is
  already locked by another call, the codec reads a frozen snapshot of the same
  buffer instead of failing.
- A fiber waiting for a fiber worker no longer unwinds while the worker still
  runs when it is interrupted twice (`Fiber#raise`, `task.stop` plus a timeout).
  Before, the worker could read or write freed memory and crash the process.
  The second interrupt is delivered once the worker has finished.
- `Inflater` accepts output that lands exactly on `max_output_size` when the
  rest of the stream arrives in a later `write`, for brotli and lz4 (zstd
  already did).
- `BrotliDecoderAttachDictionary` failures raise `DataError` from one-shot
  decompress, `Inflater.new` and `Inflater#reset`. `reset` builds the new
  brotli encoder or decoder (with its dictionary) before dropping the old one,
  so a failure never leaves a NULL context that the next call would use.
- `Deflater` with a brotli dictionary no longer reads freed memory: the brotli
  encoder keeps a pointer to the prepared dictionary, which was destroyed right
  after attaching it. Writes could crash the process (present since before
  0.7.1). The prepared dictionary now lives as long as the deflater.
- `close` followed by `reset` and `write` no longer crashes (zstd, brotli):
  `reset` used to clear the closed flag without recreating the freed context.
- `Writer#close` releases the deflater and an owned IO when `finish` cannot
  complete, then raises that error. A later `close` does nothing. A `close`
  that overlaps an operation already in progress leaves the writer open.
- The gem builds from a path that contains spaces: paths written into the
  Makefile are relative to the build directory.

### Internal
- Overlapping `Deflater`/`Inflater` operations are rejected with an atomic
  try-lock; the dictionary CDict/DDict caches publish with compare-and-swap.
- The thread-cached zstd decompression context is leased with a try-lock; a
  caller that finds it busy gets a private context.

## [0.7.0]

### Changed
- Update vendored zstd to 1.6.0, including upstream fixes for streaming
  decompression, dictionary compression and dictionary training. Compressed
  output and trained dictionaries were byte-identical to 1.5.7 in our tests, and
  data stays compatible in both directions. Rebuild and redeploy the
  PostgreSQL extension and the MySQL UDF to get the decoder fixes in the database.
- Streaming decoders reject truncated input: `Inflater#finish` and `Reader`
  (`read`, `read(length)`, `gets`, `each_line`) raise `MultiCompress::DataError`
  when a zstd, brotli or lz4 stream ends early. They used to return the partial
  output as if it were complete.
- zstd input without a declared content size (written by `Deflater`/`Writer` or
  other streaming encoders): `MultiCompress.decompress` now decodes every
  concatenated frame and raises `DataError` for a truncated frame or for garbage
  after a frame. It used to return partial output, only the first frame, or
  ignore the garbage. The one-shot path for a first frame with a declared content
  size still decodes only that frame and rejects concatenated frames. `Inflater#write`
  no longer drops the rest of a chunk after a zstd frame ends.
- A frame compressed with a zstd dictionary always needs `dictionary:` to decode.
  It could previously decode without one if the same thread had just decoded a
  streaming frame with that dictionary.
- `Inflater` reports a corrupted zstd dictionary as `Dictionary is corrupted`
  instead of `Allocation error` (zstd 1.6.0). `compress`/`decompress` still raise
  `MemError` ("failed to create cdict/ddict") for such a dictionary.

### Fixed
- Use-after-free of a zstd dictionary: decoding a frame without content size left
  its `DDict` referenced on the thread-local decompression context, and a later
  one-shot `decompress` on that thread read it after GC had freed the
  `Dictionary`. One-shot decoding now passes the dictionary explicitly, and the
  context is reset on every exit, including exceptions.
- Vendored codec symbols are private in the Ruby extension and the MySQL UDF
  (the PostgreSQL extension already used an export map). A zstd already loaded in
  the process, such as the system libzstd pulled in by `mysql2` or linked into
  mysqld 8, can no longer replace the bundled implementation. zstd's weak
  `ZSTD_trace_*` hooks are compiled out.
- `script/sanitize.sh` builds an ASAN/UBSAN-instrumented extension. mkmf ignores
  `CFLAGS` from the environment, so the script used to run the suite on an
  uninstrumented build.

## [0.6.1]

### Changed
- Update vendored Brotli to 1.2.1, including the upstream security fix for an
  out-of-bounds write.
- Refactor Ruby streaming, database, and deployment code into focused modules and
  collaborators without changing the public API.
- Use a consistent singleton-method style and accessor macros for internal
  configuration and adapter state.

## [0.6.0]

### Added
- **MCDB2** — opt-in dictionary-backed SQL-readable envelopes for a homogeneous
  `bytea`/`LONGBLOB` column. MCDB1 remains immutable and dictionary-free.
- **`MultiCompress::Database::Dictionary`** — strict zstd dictionary wrapper with
  a signed-bigint-compatible application registry id, non-zero zstd DictID and
  SHA-256 fingerprint. `MultiCompress::Database.compress(..., dictionary:)`
  emits the 27-byte MCDB2 envelope.
- **Dictionary registry generator** — `multi_compress db registry postgres|mysql`
  emits append-only registry/head DDL, metadata validation and freeze triggers.
- **Dictionary readable views** — `multi_compress db view ... --dictionary-table
  ... --dictionary-id-column ...` emits an INNER JOIN view that supplies the
  registry dictionary to native decoder functions. MySQL output requests
  `ALGORITHM=MERGE SQL SECURITY DEFINER`.
- **Native MCDB2 readers** for PostgreSQL and MySQL 5.7: dictionary reference,
  dictionary SHA-256/DictID helpers, validity check and dictionary decode functions.
  They use bounded DDict caches keyed by dictionary id + SHA-256 and verify bytes
  before cache reuse.
- **`multi_compress_db_original_size(blob)`** on PostgreSQL and MySQL for optional
  size-aware administrative filtering.
- PostgreSQL 17 and MySQL 5.7 E2E coverage for dictionary registry validation,
  generated INNER JOIN views, wrong-dictionary rejection and plan shape checks.

### Changed
- PostgreSQL deployment `make enable` upgrades an existing extension before
  refreshing grants, so reader deployment precedes MCDB2 writes.
- MySQL UDF upgrade now preserves registrations for all MCDB1 and MCDB2 functions.

### Notes
- A dictionary is application data, not part of a DBA reader archive. It must stay
  immutable and be backed up/replicated with every payload that references it.
- After the first MCDB2 write, retain a 0.6 reader on every reader host until all
  MCDB2 rows have been retired; a 0.5 reader cannot decode version 2 envelopes.

## [0.5.0]

- MCDB1 now rejects trailing bytes, skippable frames, and concatenated zstd frames.

### Fixed
- Pin the MySQL 5.7 Docker acceptance target to the official linux/amd64 image digest.


### Added
- **Casual database deployment bundles** — `multi_compress db package postgres`
  and `multi_compress db package mysql` build a version-locked tarball directly
  from the installed gem. A DBA extracts it on the database host and uses
  `make verify`, `make doctor`, `sudo make install`, and `make enable` instead
  of cloning the repository or manually locating/copying a `.so`.
- **Readable-view generator** — `multi_compress db view postgres|mysql` emits
  safely quoted, migration-ready views for DBeaver. MySQL output always converts
  UDF output through `utf8mb4`.
- **Database envelope v1 (`MCDB1`)** — a frozen, self-describing storage format
  (`docs/database-envelope-v1.md`): 19-byte header (magic/version/codec/flags/
  original_size/crc32) + a zstd frame. zstd-only, UTF-8 text without NUL bytes, 16 MiB cap, no
  dictionaries/base64. Corruption raises in Ruby and PostgreSQL; MySQL returns
  `NULL` and exposes `multi_compress_db_is_valid(blob) = 0` for diagnostics.
- **`MultiCompress::Database`** — narrow Ruby writer/reader for `MCDB1`
  (`compress`/`decompress`/`valid?`), independent of ActiveRecord. Validates
  UTF-8 and size on write; requires exactly one zstd frame and verifies size +
  CRC-32 on read.
- **MySQL 5.7 UDF** (`mysql_udf/`) — a separate native target (not built by the
  gem) implementing the same `MCDB1` contract in C over the vendored zstd, with
  `multi_compress_db_version()`, `multi_compress_db_is_valid(blob)`, and
  `multi_compress_db_decompress(blob)`, plus SQL install/uninstall/views,
  a Makefile, a real-MySQL Docker acceptance script, and a Ruby↔C parity
  harness.
- **PostgreSQL extension** (`postgres_extension/`) — a PGXS target over the
  same shared C decoder, exposing the matching `version`, `is_valid(bytea)`, and
  `decompress(bytea)` SQL functions through `CREATE EXTENSION multi_compress`.
  It includes SQL/view templates and a Docker e2e gate.
- Golden fixtures (`test/fixtures/database_v1/`) shared by the Ruby tests and the
  C parity harness, proving both implementations agree byte-for-byte.

### Notes
- The 16 MiB cap and CRC-32 check are enforced identically in Ruby, the MySQL
  UDF, and the PostgreSQL extension. The CRC-32 matches `MultiCompress.crc32`
  (zlib/IEEE). MCDB1 payload text must be valid UTF-8 without NUL bytes so it
  maps safely to PostgreSQL `text`.
- The ActiveRecord adapter remains experimental pending real Rails integration
  tests; the `MCDB1` path does not depend on it.

## [0.4.0]

### Added
- **`multi_compress` command-line tool.** Gzip-style file (de)compression with
  `-a/--algo`, `-l/--level`, `-d/--decompress`, `-o`, `-c/--stdout`, `-k/--keep`,
  `-f/--force`, `--max-output`. Streams through `Reader`/`Writer`, writes output
  atomically (temp + fsync + rename, directory fsync before removing the source),
  refuses `input == output` and `-o` with multiple inputs.
- **`MultiCompress::Codec`** — strict, self-describing compression envelope for
  values stored in a database. Always compresses (one storage format), 7-byte
  magic/version/algo header, strict decode (a corrupt envelope raises
  `DataError`, never silent passthrough), opt-in `legacy:` handling
  (`:reject` default, `:plain`, `{ compressed: :algo }`), `encode: :base64` for
  text columns (explicit `mc1:` prefix), locally-frozen `max_output_size`,
  configurable `encoding:` (validated on write), and optional `serializer:`
  (JSON/Marshal) for non-String values.
- **ActiveRecord integration** via `MultiCompress::ActiveRecordSupport::Type`
  (for `attribute`) and `::Coder` (for `serialize`). Opt-in `mutable:` enables
  in-place dirty tracking.

### Notes
- The CLI writes this gem's internal LZ4 block format with the **`.mclz4`**
  extension (not `.lz4`), since it is not interchangeable with the standard
  `lz4` CLI frame.
- `MultiCompress::Codec` treats one column as one fixed encoding. Use
  `encoding: Encoding::BINARY` (a `:binary`/`bytea` column) for arbitrary bytes.
- The AR `Type` default does not detect in-place mutation; reassign the
  attribute, or pass `mutable: true`.

## [0.3.5]

### Changed
- Lowered the minimum supported Ruby version to **2.7.1**.

### Fixed
- Made Fiber Scheduler integration conditional on the presence of Ruby's `ruby/fiber/scheduler.h` C API.
  Ruby 2.7.1 now builds and installs without the scheduler header; scheduler-aware execution remains enabled automatically on supported newer Rubies.

### Notes
- On Ruby 2.7.1, all public compression, decompression, streaming, dictionary, and IO APIs are available.
  Fiber Scheduler coordination is unavailable on that runtime, so operations use the existing direct/NOGVL execution paths.

## [0.3.4]

### Changed
- Improved one-shot Zstd performance by reusing per-thread CCtx/DCtx.
- On deterministic arm64-darwin benchmarks, total zstd roundtrip improved by ~11–19% on ~10KB payloads,
  ~1–4% on medium payloads, and ~2–6% on log-like large payloads, with identical compressed sizes.

## [0.3.3]

### Changed
- Updated vendored native libraries to **zstd 1.5.7** and **brotli 1.2.0**.
- Updated README / GET_STARTED examples so documented runtime versions match `MultiCompress.version(...)`.
- Added third-party license notices for the vendored C libraries.

## [0.3.2]

### Changed
- Micro-optimization

## [0.3.1]

### Fixed
- Data race fix

## [0.3.0]

### Added
- `MultiCompress.configure` with global decompression defaults:
  - `config.max_output_size` for one-shot `MultiCompress.decompress`
  - `config.streaming_max_output_size` for `MultiCompress::Inflater` / `MultiCompress::Reader`
- Per-call `max_output_size:` overrides continue to work and now take precedence over global defaults

### Changed
- One-shot and streaming decompression now use separate defaults out of the box:
  - one-shot `max_output_size`: `512MB`
  - streaming cumulative `max_output_size`: `2GB`
- Size limits are now the primary default UX for decompression while the existing ratio guard behavior remains unchanged.
- Reader/Writer IO parity was tightened for stream wrappers:
  - `Reader#read(n)` now returns `nil` at EOF
  - `Reader#gets` correctly preserves multi-byte separators
  - `Reader#each_chunk` no longer yields an empty trailing chunk at EOF
  - `Writer#puts` now flattens nested arrays like `IO#puts`

## [0.2.4]

### Added
 - Keyword validation

### Fixed
- Fixed gem packaging so vendored builds work correctly after installation.
  Previously, installed gems could incorrectly fall back to system libraries because
  `ext/multi_compress/vendor/.vendored` was not included in the packaged gem.
- Fixed vendored zstd build path in `extconf.rb`.

## [0.2.3]

### Changed
 - Constants

## [0.2.2]

### Added
- New decompression safeguards:
  - `max_output_size:` on `MultiCompress.decompress`, `MultiCompress::Inflater.new`, and `MultiCompress::Reader.open`
  - `max_ratio:` with default `1000` and trusted-input opt-out via `nil`
  - Cumulative streaming output budget enforcement
  - Dictionary file size cap (`32MB`) for `MultiCompress::Dictionary.load`
- New docs/code parity and limits tests
- Local `script/valgrind.sh` helper for developer verification (with Ruby VM suppressions)
- Local `script/sanitize.sh` helper for running ASAN/UBSAN checks on Linux
- Optional `./build.sh --test`, `./build.sh --valgrind`, and `./build.sh --sanitize` modes

### Changed
- Historical note for the 0.2.2 release line: vendored **zstd** was pinned to **1.5.2**.
  - This restored reliable `MultiCompress::Zstd.train_dictionary(...)` behavior on tested platforms at the time, including arm64-darwin.
  - Later releases moved forward after the native-library upgrade path was revalidated.

### Changed
- Documentation now matches current runtime behavior:
  - Ruby requirement is documented as `>= 3.1.0`
  - Supported named levels are `:fastest`, `:default`, and `:best`
  - Zstd `:best` is documented with the current runtime mapping (level 19)
  - LZ4 is documented as using a custom internal format that is not compatible with the standard `lz4` CLI

### Fixed
- Corrected dictionary training docs:
  - `MultiCompress::Zstd.train_dictionary` is documented as supported
  - `MultiCompress::Brotli.train_dictionary` is documented as unsupported in the current implementation

### Notes
- The default `max_ratio: 1000` is a user-visible behavior change. Workloads that legitimately expand beyond `1000:1` must pass `max_ratio: nil`.

## [0.2.1] — 2026-04-15
- Change version zstd "1.5.6" -> "1.5.7".
- Micro optimization.

## [0.2.0] — 2026-04-15

### Added
- **Fiber-friendly execution** 🎉: compression and decompression now cooperate with Ruby's `Fiber::Scheduler`, making MultiCompress safe to use under [async](https://github.com/socketry/async), [falcon](https://github.com/socketry/falcon), and any other scheduler-based runtime.
  - When a scheduler is active, CPU-heavy work is offloaded to a dedicated worker thread via `rb_thread_create`, while the calling fiber is parked with `rb_fiber_scheduler_block`. The scheduler is free to run other fibers (IO, timers, parallel compression) until the worker finishes and calls `rb_fiber_scheduler_unblock`.
  - Covers **all three algorithms** (`zstd`, `lz4`, `brotli`) and **both API shapes**:
    - One-shot `MultiCompress.compress` / `MultiCompress.decompress`
    - Streaming `MultiCompress::Deflater#write` / `MultiCompress::Inflater#write`
  - No API changes — the fiber-friendly path is selected automatically when a scheduler is detected.
  - Chunks smaller than 16 KB (`FIBER_STREAM_THRESHOLD`) stay inline to avoid pthread-create overhead for micro-workloads.
  - Outside of a scheduler, the previous `rb_thread_call_without_gvl` path is used unchanged.
- Generic `run_via_fiber_worker(scheduler, func, arg)` internal helper — encapsulates the pthread-worker + scheduler-block pattern and is reused across every fiber-friendly code path.
- New test suite `test/test_fiber_scheduler.rb` verifying scheduler progress during compress/decompress for every algorithm, in both one-shot and streaming modes.

### Changed
- `fiber_maybe_yield` now actually yields: previously it was a no-op counter; it now calls `Fiber.scheduler.yield` via `rb_funcall` when the byte threshold is crossed. Used for `lz4` streaming paths where pthread-per-block would be overkill.
- Streaming `Deflater#write` for zstd/brotli uses the fiber-worker path for chunks ≥ 16 KB; the old inline path is kept as a fallback for small chunks and when no scheduler is present.
- Streaming `Inflater#write` for zstd/brotli similarly routes chunks through the fiber-worker path when possible.
- LZ4 one-shot decompress loop extracted into `lz4_decompress_all_nogvl` so it can run on the worker thread with the GVL released.

### Performance
- No regressions for the non-fiber case: all existing GVL-unlocking fast paths are preserved untouched.
- Under a fiber scheduler: compression no longer starves concurrent IO fibers. Previously, compressing 50 MB with `zstd` level 3 would block every other fiber in the reactor for the entire duration; now the reactor keeps servicing IO, timers, and other compute fibers throughout.
- Streaming threshold of 16 KB chosen empirically: below that, pthread-create overhead (~20-50μs) eats the gains; at 16 KB+ the fiber-friendly path is a near-free win.

### Upgrading
No code changes required. If you run under `Async`/`Falcon`/`Fiber::Scheduler`, you'll immediately get non-blocking compression. If you don't, behavior is identical to 0.1.2.

## [0.1.2] — 2026-04-14

### Fixed
- **LZ4 Streaming Correctness**: Fixed critical bug in LZ4 Inflater that caused incorrect decompression on large data (>1MB)
  - Removed complex streaming API (`LZ4_decompress_safe_continue`) that had implementation errors
  - Restored simple, reliable direct decompression (`LZ4_decompress_safe`)
  - All roundtrip tests now pass correctly
- **LZ4 Deflater Ring Buffer**: Fixed ring buffer management to prevent overflow
  - Added proper offset reset when approaching buffer limit
  - Improved memory safety

### Added
- **ZSTD Dictionary Training**: Added `MultiCompress::Zstd.train_dictionary(samples, size:)` method
  - Uses ZDICT API for optimal dictionary generation
  - Allows creating custom dictionaries for better compression on similar data
- **Memory Optimization Helpers**:
  - Added `rb_binary_str_buf_reserve()` for efficient pre-allocation
  - Added `grow_binary_str()` for safe capacity management

### Changed
- **Memory Efficiency**: Eliminated double-buffering in compress/decompress operations
  - ZSTD, LZ4, Brotli now write directly to Ruby strings when unlocking GVL
  - Reduced memory allocations and improved cache locality
- **Dictionary Support in Streaming**: Fixed dictionary reloading in `reset()` methods
  - Dictionaries are now properly saved as instance variables
  - `deflater.reset` and `inflater.reset` correctly restore dictionary state
- **Brotli Error Handling**: Added comprehensive error checking for dictionary operations
  - All Brotli API calls now verify success/failure
  - More informative error messages

### Performance Notes
- **LZ4 Streaming**: Slight performance regression on large chunks (128KB: ~40-50% slower decompression)
  - Trade-off for correctness: reliable decompression is prioritized over peak performance
  - Small chunks (4-32KB) maintain original performance
  - Overall impact minimal as streaming typically uses smaller chunks
- **Memory Usage**: Reduced due to elimination of intermediate buffers
- **Dictionary Operations**: Faster on repeated use due to improved caching

### Security
- Improved LZ4 format validation in `detect_algo()`
  - Now checks for proper tail marker (4 zero bytes)
  - Better protection against malformed data

## [0.1.1] — Unreleased

### Breaking Changes
- **REMOVED**: `MultiCompress::Dictionary.train` method - general dictionary training interface removed
- Dictionary training is now algorithm-specific to clarify capabilities

### Added
- `MultiCompress::Brotli.train_dictionary` - Brotli-specific dictionary training method
- Clear indication that only Brotli supports dictionary training in this implementation

### Changed
- Dictionary training API is now more explicit about which algorithms support it
- Improved API clarity by making training method algorithm-specific

## [0.1.0] — Unreleased

### Added
- One-shot compress/decompress for zstd, lz4, brotli
- Streaming API: Deflater, Inflater
- IO wrappers: Writer, Reader with block-style open
- Dictionary API skeleton (zstd, brotli)
- Auto-detect algorithm by magic bytes and file extension
- Named compression levels: :fastest, :default, :best
- CRC32 / Adler32 utility stubs
- Algorithm info: `.algorithms`, `.available?`, `.version`
