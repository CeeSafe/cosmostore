# CeeSafe gaps found while building CosmoStore

Issues found in CeeSafe 0.18.1 (`ceesafec --version`) while implementing the CosmoStore storage core,
for implementation in `~/dev/CeeSafe`. Each entry has the evidence, what CosmoStore does in the meantime,
and a suggested direction. Per CeeSafe's AGENTS.md, a missing feature is designed there spec-and-ADR first.

Priority: **P0** blocks a correct storage engine without C; **P1** costs correctness or much
boilerplate; **P2** ergonomics.

| # | Pri | Area | Summary |
|---|---|---|---|
| G1 | P0 | std/files | `File` cannot open an existing file for writing (`File.create` truncates) |
| G2 | P0 | std/files | No `fsync`/`fdatasync`/`F_FULLFSYNC`, no directory sync |
| G3 | P0 | std/files | No positional I/O (`pread`/`pwrite`) or seek |
| G4 | P0 | std/files | No file size (`fstat`) and no `truncate` |
| G5 | P0 | std/files | No `rename` |
| G6 | P1 | std/async | `AsyncFiles` has the same gaps as G1-G5 (open/create/read/write only) |
| G7 | P1 | language | `?` never converts error types; `Result` has no methods (`mapErr`, `isOk`) **Fixed by CeeSafe 0.95.57** (checked 6 Dec 2026: `Result.map` and `mapErr`) |
| G8 | P1 | std/collections | No ordered map; `String`/`Vector<u8>` are not `HashKey` (and the orphan rule stops users adding it) |
| G9 | P1 | std/crypto | No CRC32C, SHA-256, HMAC-SHA256 or MD5 in std; no CRC/SIMD intrinsics |
| G10 | P1 | std/time | No monotonic high-resolution clock (only `Clock.unixMillis`) |
| G11 | P1 | compiler | N0247 rejects a field of a reference returned by a method: `m.keyAt(0).name.view()` |
| G12 | P2 | language | No `assert`/`panic(message)` |
| G13 | P2 | language | Zero-length arrays rejected (`[0u8; 0]`); no empty-slice constant |
| G14 | P2 | core | Fixed arrays lack `readLE`/`writeLE` (slices have them) |
| G15 | P2 | tooling | `--sweep alloc` reports a test's own `!` unwraps as failures |
| G16 | P2 | tooling | Package C files are compiled from a temp copy, so `#include "x.h"` beside them fails |
| G17 | P2 | diagnostics | An N0247 error elsewhere in a function surfaces as a misleading N0265 (cannot infer `T`) |
| G18 | P2 | core | `Vector` has no `insert(at)`/`remove(at)` (needed for sorted vectors) |
| G19 | P1 | language | No way to move a value out of a `borrow mut` place (no `replace`/`take`/`swap` of values) |
| G20 | P2 | parser | `a as u64 < b` parses `<` as generic arguments (N0100 "expected '>'") |
| G21 | P1 | language/std | No safe process-wide table: arrays of atomics are rejected (N0259) and `Mutex` has no constant constructor **Fixed by CeeSafe 0.95.57** (checked 6 Dec 2026: arrays of atomics since 0.87.0, `Mutex.constant`) |
| G22 | P2 | parser | No explicit dereference: `let id = *m.keyAt(0);` is N0102, even though spec §13.3 writes `*r` |
| G23 | P2 | tooling | `ceesafe.toml` cannot require a compiler version, so an older ceesafec gives type errors instead of "needs 0.19.1". **Fixed in CeeSafe 0.20.0** (ADR 0076): CosmoStore's manifest says `ceesafec = ">=0.20.0"` |
| G24 | P1 | std/files | No free-space query (`statvfs`, `GetDiskFreeSpaceExW`): a store cannot learn how much room its volume has **Fixed in CeeSafe 0.21.0** (ADR 0077: `Directory.space`, `Console.flush`); CosmoStore uses it since ADR-0040 (12 Nov 2026) |
| G25 | P2 | std/console | No `Console.flush()`: standard output written before a SIGKILL is lost when it is redirected **Fixed in CeeSafe 0.21.0** (ADR 0077) |
| G26 | P3 | std/checksums | No CRC-32 (IEEE), the AWS CLI's `x-amz-checksum-crc32`: lib/std has CRC-32C and CRC-64/NVME only. CosmoStore computes it in CeeSafe (`src/storage/checksums/crc32.cee`) **Fixed in CeeSafe 0.87.0** (ADR 0194: `Crc32` on the CPU's CRC instructions, about 7 GB/s; `Sha1`); CosmoStore uses both and its own are gone |
| G27 | P2 | std/async-console | `AsyncConsole.writeError` fails when standard error is `/dev/null` (macOS), so a server that checks it exits under `2>/dev/null` |
| G28 | P2 | runtime/async | `Async.blocking` starts and joins a new OS thread for every call: no pool, so each blocking step costs a `pthread_create` and a join. **Fixed in CeeSafe 0.36.0** (ADR 0094: a pool of worker threads per `Async.run`, idle ones leaving after 10 s; a call 20–27 to 7–9 µs on Linux). CosmoStore builds with 0.36.0 since 11 Nov 2026 |
| G29 | P2 | lib/std | `OrderedMap` leaves nodes about half full when keys arrive in order, and reserves a full node's room for whole values: 2.6 times the entries' bytes for in-order inserts **Fixed in CeeSafe 0.87.0** (ADR 0194: edge splits; an in-order load of 1M entries 184 to 97 MB) |
| G30 | P2 | runtime/async | Waking a task always writes a byte to the executor's wake pipe, even from the executor's own thread: every `AsyncMutex` unlock with a waiter is a `write` system call |
| G31 | P2 | lib/std/checksums | `Crc32c` is software only (slicing-by-8, 1.5 GB/s on an M1): no way to use the CPU's CRC32C instructions (ARMv8 `crc32c`, x86 SSE4.2), 4.7 times faster in one chain. **Fixed in CeeSafe 0.30.0** (ADR 0089: the instruction where the CPU has it, asked at run time; `Crc32c.of` 1,652 to 8,147 MB/s on the M1). CosmoStore builds with 0.30.0 since 11 Nov 2026 |
| G32 | P2 | std/process | No way to read or raise the open-file limit (`getrlimit`/`setrlimit` `RLIMIT_NOFILE`): a server cannot lift its soft limit (256 on macOS) to the hard one at start, as servers usually do **Fixed in CeeSafe 0.41.0** (ADR 0104: `ProcessLimits.openFiles`, `raiseOpenFiles`, `IoError.TooManyOpenFiles`); `serve` raises its limit at start since 13 Nov 2026 |
| G33 | P1 | lib/std/crypto | No authenticated cipher (AES-256-GCM): S3 server-side encryption (ADR-0046) has nothing to seal an object's bytes with, and CosmoStore calls no C. Wanted on the CPU's AES and carry-less multiply instructions, with a constant-time fallback **Fixed in CeeSafe 0.45.0** (ADR 0135: `Aes256Gcm`, `ConstantTime.equal`); SSE-S3 on PutObject, GetObject and HeadObject since 14 Nov 2026 |
| G34 | P3 | lib/std/checksums | `HmacSha256` keeps its key XOR 0x5C in `outerKey` (and the inner pad's state in `inner`) and has no `drop` that wipes them: an SSE-C key used for an ETag (ADR-0046 §6), or a data key deriving a part key, stays in freed memory **Fixed in CeeSafe 0.85.1** (ADR 0194 §2.1: a wiping `drop` on ADR 0197's wipe, and `clone()`) |
| G35 | P2 | lib/std | No deflate or gzip (RFC 1951, 1952), nor the IEEE CRC-32 gzip uses **Fixed in CeeSafe 0.90.0** (ADR 0196 phase 1: `Deflate`, `Zlib`, `Gzip`, `Inflater`, `Deflater`); CosmoStore reads Avro and writes its inventory gzip with them, and its own inflater is gone |
| G36 | P1 | tooling/test | The generated test runner nests each test a level deeper in C: past about 256 tests, clang refuses it without `--cflag -fbracket-depth=1024` **Fixed for the harness in CeeSafe 0.85.1** (ADR 0195 §2.1.4: a function per test); CosmoStore's CI drops the flag. The structurer's, for user code, is in 0.87.0 (ADR 0195 §2.1.1 to §2.1.3) |
| G37 | P3 | language | No nested pattern through a reference payload: bind first, then match **Diagnostic fixed in CeeSafe 0.87.0** (ADR 0195 §2.2: no follow-on error, the two-step form named); **the pattern itself works in CeeSafe 0.95.57** (checked 6 Dec 2026: `Some(Node.Leaf(x))` through a borrowed optional) |
| G38 | P3 | diagnostics | `class` is reserved but means nothing, and a field named so gets an unclear error **Fixed in CeeSafe 0.87.0** (ADR 0195 §2.3: `class` is a name) |
| G39 | P2 | diagnostics/language | `borrow x` of an optional does not pass as `borrow T?`, and the error prints the same type twice (`.asBorrow()` does it) **Fixed in CeeSafe 0.87.0** (ADR 0195 §2.4: a borrowed optional is lent at a `borrow T?` parameter) |
| G40 | P2 | lib/std | No zstd, snappy or deflate codecs: compaction that re-encodes Parquet and Avro waits on them **Deflate fixed in CeeSafe 0.90.0** (ADR 0196 phase 1); snappy and zstd are its phases 2 and 3 |
| G41 | P3 | language | An array cannot hold atomics, or any type that is not Copy **Fixed in CeeSafe 0.87.0** (ADR 0198 phase 1: arrays of types without drop glue, `arrayFrom`); the master key's cells are `[AtomicU64; 4]` |
| G42 | P3 | language/runtime | A value with a wiping `drop` leaves its bytes behind when moved, and a growing vector frees its old buffer unwiped **Fixed in CeeSafe 0.87.0** (ADR 0197: `SecretHeap`, which wipes every block it frees or outgrows; `--scan-freed`) |
| G43 | P2 | runtime/C backend | The C compiler deletes a wiping `drop` (or any zeroing loop) of a value on the stack at `-O2`: a local `Aes256Gcm`'s schedule, and CosmoStore's own key wipes, may not be wiped at all **Fixed for lib/std in CeeSafe 0.85.1** (ADR 0197 §2.1: `ceesafe_wipe`); `Secret.wipe` is in 0.87.0 (ADR 0197 §2.2), and CosmoStore's 34 zeroing loops use it |
| G44 | P3 | lib/std/compress | `Deflate.decompress` refuses bytes after the stream's end, as ADR 0196 decides, with no whole-buffer form that says how much input it used: Python's Avro writer leaves 3 bytes of zlib's Adler-32 after each block, so CosmoStore steps an `Inflater` to read PyIceberg's files |
| G45 | P3 | CeeSafe.Web | A server's drain keeps its listener open, so new connections hang in the backlog rather than being refused **Fixed in CeeSafe 0.95.46** (ADR 0297: `AsyncTcpListener.stopAccepting`) **and CeeSafe.Web `b14efab`** (Web ADR 0028: `Incoming.stop()`, called when the drain starts); CosmoStore requires both since 2 Dec 2026 (ADR-0155 slice 1) |
| G46 | P1 | lib/std | `Directory.list` sorts its names with an insertion sort, quadratic: 158 s for 277k names, the open's orphan sweep **Fixed in CeeSafe 0.95.40** (an O(n log n) sort); CosmoStore requires it since 1 Dec 2026 (ADR-0151 slice 3) |
| G47 | P2 | lib/std | lib/std has AES-256-GCM only, and Iceberg Java encrypts a table's files with 16-byte keys by default **Fixed in CeeSafe 0.95.50** (ADR 0305: `Aes128Gcm` beside `Aes256Gcm`); CosmoStore requires it since 4 Dec 2026 (ADR-0169) |

## Status (2026-11-06)

CeeSafe 0.19.0 (its ADR 0075) addressed every finding, and CosmoStore now uses the fixes:
- `durable_shim.c` is gone: `durable.cee` is built on `File`/`Directory` (G1–G5).
- `@from` variants replaced the `jio`/`jalloc`/`sj`/`salloc`/`metaAlloc` adapters (G7). `sio` stays, because it
  maps a corrupt read to `DataCorrupt`.
- lib/std's `Crc32c` and `Md5` replaced CosmoStore's own, and the generated table is gone (G9).
- The fault registry is static arrays of atomics, with no `unsafe` (G21).
- `replace` removed `ObjectWriter`'s copies (G19), arrays call `writeLE` directly (G14), and the benchmark times
  with `Clock.monotonicNanos` (G10).

Where CeeSafe differs from the suggestions below:
- G7 has no `map`/`mapErr`.
- G13 is `[]` as an empty slice, not `[T; 0]`.
- G21 has no `Mutex.constant`.
- G15 counts unwraps anywhere in a test file as the tests' own.

Not used yet:
- `OrderedMap` (G8), for the LIST index (ROADMAP M4).
- `AsyncFiles` (G6), for the async server.

The migration found that `File`'s positional methods needed `borrow mut this`, which CosmoStore's shared read paths
can't give. CeeSafe 0.19.1 (ADR 0075 §8) relaxes them to `borrow this`, so CosmoStore needs ceesafec 0.19.1 or
later; G23 covers the manifest's missing way to say so.

## Status at CeeSafe main, v0.84.1 (2026-11-21)

An audit of every gap against CeeSafe's `main`, by reading it and by compiling repros with ceesafec 0.84.1, found
29 fixed, 2 partly fixed and 11 open. The open and partly fixed ones are proposed as CeeSafe ADRs 0194 to 0198, at
the owner's word ("Before proceeding, we need to tackle your findings in CeeSafe"), in the worktree
`~/dev/CeeSafe-wt-gaps`, branch `adr/0194-0198-cosmostore-gaps`.

- **Fixed since this log was written:**
  - **0.19 to 0.21:** G6 (async file I/O through `Async.blocking`), G10 to G14, G18 to G20, G22 (prefix `*`),
    G24, G25.
  - **Later releases:** G27 (0.44.1), G28 (0.36.0), G30 (0.55.1, for the case logged), G31 (0.30.0), G32 (0.41.0),
    G33 (0.45.0).
- **Partly fixed:**
  - G7: no `map` or `mapErr` on `Result`.
  - G21: static arrays of atomics are in, but `Mutex.constant` is not.
- **Open, and the ADR each is proposed in:**
  - **ADR 0194, small library fixes:**
    - G34: `HmacSha256` has no wiping `drop`.
    - G26: no CRC-32 (IEEE) or SHA-1.
    - G29: `OrderedMap` nodes end half full after in-order inserts.
  - **ADR 0195, the test runner and three diagnostics:**
    - G36: still fails at 0.84.1, `bracket nesting level exceeded maximum of 256`.
    - G37, G38, G39.
  - **ADR 0196:** G35 and G40, the codecs.
  - **ADR 0197:** G42, secret memory, and G43, found while drafting it.
  - **ADR 0198:** G41, arrays of non-Copy types.

## Details

### G1–G5: durable file primitives (P0)

**Evidence.** `guide/builtins.md` "`File`, `TcpListener` and `TcpStream`" and `spec/type-system.md` §26.3:
`File.open` (read only), `File.create` (created **or truncated**), `File.remove`, `f.read`, `f.write`.
`File.kind` (§26.8) and `Directory.create/remove/list/temporary/current` (§26.10) exist. There is no way to:
reopen a journal for appending (G1), make data durable (G2), read or write at an offset (G3), learn or set a
file's length (G4), or atomically replace a file (G5). `grep -l "fsync\|pread\|rename" runtime/` finds none.

**Why it matters.** Without G2, no storage engine can promise that an acknowledged write survives power loss.
Without G1/G3/G4, crash recovery can't truncate a torn tail or read a record in place.

**Workaround.** `src/storage/io/durable_shim.c` (about 130 lines, documented contract) plus the safe
wrapper `src/storage/io/durable.cee` (`DurableFile`, `Fs`).

**Suggested API** (ADR-002 in CosmoStore records the semantics that are needed):
```
File.openWith(path, OpenOptions { read, write, create, createNew, append }) -> Result<File, IoError>
f.readAt(mut buffer, offset: u64) -> Result<usize, IoError>
f.writeAllAt(bytes, offset: u64) -> Result<void, IoError>
f.syncData() -> Result<void, IoError>   // fdatasync; F_FULLFSYNC on macOS; FlushFileBuffers on Windows
f.syncAll()  -> Result<void, IoError>   // fsync
f.length() -> Result<u64, IoError>;  f.setLength(n) -> Result<void, IoError>
File.rename(from, to) -> Result<void, IoError>      // atomic replace where the OS supports it
Directory.sync(path) -> Result<void, IoError>       // POSIX: open(O_DIRECTORY)+fsync; Windows: documented no-op or FlushFileBuffers on a dir handle
```
Points that need a spec decision:
- macOS `fsync` does not flush the drive cache, so `syncData` must use `F_FULLFSYNC`, falling back to
  `fsync` only on `ENOTSUP`.
- After a failed fsync, Linux may have dropped the dirty pages ("fsyncgate"). The doc should say a failed
  sync leaves the file's durable contents unknown.
- `EINTR` should be retried inside the runtime.
- Windows semantics need defining.

### G6: async file I/O (P1)

`spec/api/std.md` `AsyncFiles` has only `open`, `create`, `read` and `write`. A storage server on the async
runtime needs G1–G5 as async operations: io_uring `IORING_OP_FSYNC` and positional reads/writes, or a
blocking pool elsewhere. Until then, CosmoStore's journal is synchronous.

### G7: error conversion (P1)

**Evidence.** `spec/type-system.md` around line 889 (N0261: `?` needs the *same* error type). `Result` has no
methods (`error[N0234]: type 'Result<…>' has no methods; 'mapErr' cannot be called on it`). An optional has
no `okOr`.

**Cost.** Every module wraps errors by hand with generic adapters (`jio`, `jalloc` in `journal.cee`; `sj`,
`salloc` in `object_store.cee`; `metaAlloc` in `model.cee`). Code reads as `jio(file.size())?` instead of
`file.size()?`.

**Suggested.** `Result.mapErr(f)`, `isOk()`, `isErr()`, `ok()`; `T?.okOr(e)`. Ideally also a conversion
interface that `?` uses (`interface FromError<E>`), so `?` lifts `IoError` into a caller's error enum.

### G8: ordered map, and hashing strings (P1)

There is `HashMap` but no ordered map (B-tree or skip list). S3 listing needs ordered prefix and range
iteration, so CosmoStore v0 scans and sorts the whole index for each LIST (`listObjects` in
`object_store.cee`). Separately, `String` and `Vector<u8>` don't implement `HashKey` (`lib/std/collections.cee`
around line 129 lists only integers and bool). The orphan rule (`guide/generics.md` "An impl lives in the
package that declares the interface or the type") stops a user package from adding it, so every user writes
a wrapper struct (`IndexKey`, `BucketKey`).

**Suggested.** `impl HashKey` for `String`, `Vector<u8>` (and arrays of bytes), plus `BTreeMap<K, V>`
with `range(from, to)`, `seek(key)` and ordered iteration.

### G9: checksums and crypto (P1)

S3 needs CRC32C and CRC64NVME (checksum headers), MD5 (ETag, Content-MD5), SHA-256 and HMAC-SHA256 (SigV4).
`grep -rli sha256 lib/` finds nothing. CosmoStore has software CRC32C (slicing-by-8) and MD5. A std
implementation could use SSE4.2 `crc32` / ARMv8 `crc32c` instructions, which would need an intrinsics story.

### G10: monotonic clock (P1)

`Clock.now()` / `Clock.unixMillis()` and `UnixTime.millis()` are wall-clock milliseconds. Latency histograms
(p99 targets) and deadlines need a monotonic nanosecond clock, e.g. `Clock.monotonicNanos()`.

### G11: borrowing a field through a returned reference (P1, compiler)

Minimal repro (CeeSafe 0.18.1):
```ceesafe
struct K { name: Vector<u8>; }
impl HashKey<K> for K {
    fn hash(borrow this, h: borrow mut Hasher) { h.bytes(this.name.view()); }
    fn sameAs(borrow this, other: borrow K) -> bool => this.name.view() == other.name.view();
}
fn main() {
    var m = HashMap<K, u32>.create();
    var n = Vector<u8>.create();
    n.push(1)!;
    m.put(K { name: n }, 7)!;
    let length = m.keyAt(0).name.view().length;   // error[N0247]
    Console.writeLine(length);
}
```
`keyAt` returns `borrow(this) K`, so `m.keyAt(0).name` *is* "a place reached through a reference", which the
diagnostic itself says is allowed. Workaround: `let k = m.keyAt(0); k.name.view()`.

### G12–G18 (P2)

- **G12.** No `assert(cond)` or `panic("msg")`. Invariants become `checkedTruncate<u32>(x)!` or are only
  documented.
- **G13.** `[0u8; 0]` is N0259; an empty slice is spelled `buf[0..0]`.
- **G14.** `[u8; 64]` has no `readLE`/`writeLE` (N0234). You must write `let w = borrow mut h[..]; w.writeLE(…)`.
- **G15.** `ceesafec test --sweep alloc` treats a test's own `!` unwraps as sweep failures (580 of 639 runs for
  the store tests). Real leaks or crashes are hidden in the noise. Suggestion: report panics whose location is
  in the test function itself separately, or offer `Check`-style helpers that pass `AllocError` through.
- **G16.** C files listed in `c = [...]` are compiled from a temporary copy, so `#include "durable_shim.h"`
  next to the `.c` file fails until `include-dirs` names the source directory. Either compile in place or
  document it in `guide/packages.md`.
- **G17.** In `object_store.cee`, N0247 errors in one function also produced `error[N0265]: cannot infer 'T'
  for 'salloc'` on unrelated lines. Writing `salloc<void>` was then N0226, which has no way out. The N0265
  disappeared once the N0247s were fixed, so this is a cascade, and those follow-on diagnostics should be
  suppressed.
- **G18.** `Vector` has `push`, `pop`, `truncate` and `swap`, but no `insert(at, x)` or `remove(at)`.

### G19: moving out of a mutable place (P1)

Repro (0.18.1):
```ceesafe
struct W { buf: Vector<u8>; }
fn takeIt(w: borrow mut W) -> Vector<u8> {
    let held = w.buf;              // error[N0251]: cannot move a 'Vector<u8>' out of the value 'w' refers to
    w.buf = Vector<u8>.create();
    return held;
}
```
Vectors have no `swapWith`, and there is no `replace(place, value)` or `take(place)` (the equivalent of
Rust's `mem::replace`/`mem::take`). A type with a `drop` block also can't give fields up by value (N0252), so
a consuming `finish(this)` is impossible. `ObjectWriter.finish` (`src/storage/extent/extent.cee`) therefore
**copies** its inline buffer (up to 128 KiB) and extent list instead of moving them. Suggested: a built-in
`replace(borrow mut place, value) -> T` (with `take` for types that have a default), which is sound because
the place is never left empty.

### G20: `as` followed by `<` (P2)

`fn f(a: usize, b: u64) -> bool => a as u64 < b;` is `error[N0100]: expected '>', found ';'`: the `<` after the
type is read as the start of generic arguments. `(a as u64) < b` works. Either parse `as T <` as a
comparison when `T` takes no type parameters, or give a diagnostic that suggests the parentheses.

### G21: a process-wide table without `unsafe` (P1)

Repro (0.18.1):
```ceesafe
static SLOTS: [AtomicU64; 4] = [AtomicU64.constant(0); 4];
// error[N0259]: array and slice elements must be Copy types in v0; 'AtomicU64' is not Copy
static TABLE: Mutex<Vector<u64>> = Mutex<Vector<u64>>.create(Vector<u64>.create());
// error[N0205]: expected 'Mutex<Vector<u64>>', found 'Result<Mutex<Vector<u64>>, AllocError>'
```
Scalar statics of atomics work (`static N: AtomicU64 = AtomicU64.constant(0)`). But a *table* of shared state has
two ways in, and both are blocked: an array of atomics, or a `Mutex` around a collection. Neither is a static
initialiser (spec §39.4). CosmoStore's fault-injection registry (`src/storage/io/faults.cee`, ADR-0004) is
therefore a `static mut` struct of plain arrays. Every access goes through an accessor whose `unsafe` block argues
single-threaded use. That argument is true today, but it is what CeeSafe exists to check.

Suggested:
- allow arrays of non-`Copy` element types in statics when the repeat operand is a `@constant` call (each element
  is built at compile time, so there is no copy);
- give `Mutex<T>` an `@constant` constructor for a `T` that has one. An empty `Vector` needs no allocation, so
  `Vector.empty()` could be `@constant`;
- or offer `@threadLocal static` for single-thread state like this.

### G22: explicit dereference (P2)

```ceesafe
var m = HashMap<u64, bool>.create();
m.put(7, true)!;
let id = *m.keyAt(0);          // error[N0102]: expected expression, found '*'
let id: u64 = m.keyAt(0);      // works: auto-deref where a u64 is expected (§13.3)
```
Auto-deref covers most cases. But copying a `Copy` value out of a reference into an un-annotated `let` needs a
type annotation, which is easy to miss because the spec's own prose spells the read as `*r`. Suggested: accept
prefix `*` on a reference to a `Copy` type, or add a diagnostic that suggests the annotation.

### G23: a package cannot require a compiler version (P2)

Found with CeeSafe 0.19.1 on 2026-11-06. CosmoStore needs 0.19.1, because `File.readAt` and the others take
`borrow this` from that release on. With 0.19.0, `ceesafec check` reports 12 errors in `src/storage/io/durable.cee`,
the first being `error[N0248]: cannot borrow 'this.file' as mutable: it is behind a shared reference`. Nothing in them
says that a newer compiler would accept the package. The manifest's `[package]` keys are `name`, `version`, `kind`,
`profile`, `float`, `kernel`, `trusted`, `sources`, `tests` and `c` (`src/packages/manifest.cee` around line 316).
None of them names a compiler version.

Repro: run `~/.ceesafe/bin/ceesafec-0.19.0 check` in this repository at f5a3d9f.

Suggested: a `ceesafec = ">=0.19.1"` key in `[package]`. A compiler older than the requirement then stops with one
diagnostic naming both versions, before checking anything. `ceesafec fetch` could also check it for dependencies.

### G24: no free-space query (P1)

Found with CeeSafe 0.20.0 on 2026-11-06 while building ADR-0006's space reserve. The guide's `File` and `Directory`
tables, and type-system.md §26.3 and §26.10, list no way to ask how many bytes a volume has free or in total.
`grep -rn "statvfs\|statfs\|GetDiskFreeSpace" runtime/ lib/` in CeeSafe finds nothing. A storage engine has to stop
writing before `ENOSPC` while there is still room to write deletes and compaction copies. Without this, CosmoStore
can only take a configured `capacityBytes`, which is wrong whenever the volume is shared or resized.

Workaround: `StoreConfig.capacityBytes`, set by the operator (ADR-0006).

Suggested: `Directory.space(path) -> Result<VolumeSpace, IoError>` in lib/std, with `VolumeSpace { total: u64, free:
u64, available: u64 }` (`available` being what an unprivileged process may use). It would be `statvfs` on POSIX and
`GetDiskFreeSpaceExW` on Windows, with an async form in `AsyncFiles`.

### G25: no way to flush standard output (P2)

Found with CeeSafe 0.20.0 on 2026-11-06. Lines that the soak test wrote with `Console.writeLine`, redirected to a file
and followed by a SIGKILL, were all lost: three killed runs left 0-byte output files. The only flush is implicit:
`Console.writeError` flushes standard output first (type-system.md §26.3), and there is no `Console.flush()`. A
long-running server that is killed loses its last log lines in the same way.

Repro: a program that does `Console.writeLine("x");` and then loops forever, run as `prog > out &`, then `kill -9`;
`out` is empty.

Workaround: the soak writes its lines to standard error (`soakEmit` in `src/soak.cee`).

Suggested: `Console.flush()` and `AsyncConsole.flush()`. Line buffering when standard output is not a terminal would
also do, at a throughput cost.

### G26: no CRC-32 (IEEE) in lib/std (P3)

Found with CeeSafe 0.21.0 on 2026-11-07, while writing the S3 layer (ADR-0008). S3's flexible checksums are CRC-32,
CRC-32C, CRC-64/NVME, SHA-1 and SHA-256; the AWS CLI and boto3 use CRC-32 when asked for a checksum without an
algorithm. lib/std has `Crc32c` and `Crc64Nvme` (ADR 0075) but not CRC-32 with the IEEE polynomial (0xEDB88320,
reflected), nor SHA-1.

Workaround: `src/storage/checksums/crc32.cee` (moved from `src/s3/` with ADR-0015), a table-driven CRC-32 in plain CeeSafe, checked against the standard vector
(`"123456789"` gives `0xCBF43926`). No C, no `unsafe`; it is only slower than a hardware or slicing-by-8 version.

Suggested: `Crc32` beside `Crc32c` in lib/std, with the same `create`/`update`/`finish`/`of`, and `Sha1` for S3's
`x-amz-checksum-sha1`. Still missing in CeeSafe 0.77.1 (19 Nov 2026), so SHA-1 is now the same kind of workaround:
`src/storage/checksums/sha1.cee`, FIPS 180-4 in plain CeeSafe, checked against FIPS 180's four vectors (ADR-0090
§4).

### G27: `AsyncConsole.writeError` fails on `/dev/null` (P2)

Found with CeeSafe 0.23.0 on macOS on 2026-11-08. `cosmostore serve … 2>/dev/null` exited at once with status 1:
`serveOn` returned the error of its startup notice. With standard error a file or a pipe, the same binary served.

Repro (`ceesafec build main.cee -o g27`):

```
async fn note() -> i32 {
    match (await AsyncConsole.writeError("hello\n")) {
        Ok() => { return 0; }
        Err(_) => { return 1; }
    }
}

fn main() {
    Process.exit(Async.run(note()));
}
```

`./g27 2>/dev/null` exits 1, and `./g27 2>err.txt` exits 0 and writes `hello`. The likely cause is that the async
console registers the descriptor with kqueue, which refuses character devices such as `/dev/null`.

Workaround: CosmoStore ignores the result of its startup notice (`src/s3/serve.cee`), as it already did for its
error log lines.

Suggested: when a descriptor cannot be polled, AsyncConsole should fall back to a blocking write on the blocking
pool. Writing to `/dev/null` never blocks.

### G28: `Async.blocking` has no thread pool (P2)

**Evidence.** `runtime/hosted/ceesafe_rt_async.c`: `ceesafe_async_blocking_start` calls `ceesafe_thread_start(body,
arg)` for each call, and `ceesafe_async_blocking_ready` joins the thread. A 4-second `sample` of `cosmostore serve`
under 32 concurrent 0-byte PUTs (M4 slice 2, ADR-0022) shows 579 distinct worker threads. In the event loop's
thread, `pthread_create` and `pthread_join` (with their `mach_vm_map`/`mach_vm_deallocate` of the stack) account for
about 60 of the 1,600 samples in the request path.

**On Linux, 1 MiB GETs** (11 Nov 2026, `docs/benchmarks/2026-11-11-get-1mib-profile.md`): at concurrency 32 on two
pinned cores, `clone` and `pthread_create` were 15% of the event loop's samples (9 of 60). The event loop was never
idle, so this bounds the throughput directly.

**Why it matters.** A storage server sends every store call and every body step through `Async.blocking` (N0295
requires it), so a small request makes four or five of them. Thread creation then costs about as much as the work.

**Repro.** Any loop of `await Async.blocking(() => 0)` in `Async.run`, and count the threads with `ps -M` or `sample`.

**Suggested.** A small pool of reusable workers, growing up to a bound and parking idle threads, as Tokio's
`spawn_blocking` and libuv's thread pool do. The semantics need not change: each call still runs on some thread
other than the event loop's.

**Fixed in CeeSafe 0.36.0** (2026-11-11, ADR 0094). Each `Async.run` keeps a pool of worker threads for its blocking
calls, shared by `Async.runWorkers`' workers and reused from call to call; a worker idle for 10 seconds ends, and the
rest are joined when the run ends. No bound on concurrent calls, so the semantics are unchanged. A loop of
`Async.blocking` calls on Linux goes from 20–27 to 7–9 µs a call (14–17 to 4–6 µs from 32 tasks). CosmoStore
(b712ef8, server on two pinned cores, `tools/perf_gate.sh`, 5 rounds): small GETs at concurrency 32 1.43 times the
throughput, 1 MiB PUTs 1.28 times (p99 0.82 times), small writes 1.07 to 1.10 times; 1 MiB GETs at 32 about 839 to
1,073 a second. CosmoStore moved to 0.36.0 the same day.

### G29: `OrderedMap` is half empty after in-order inserts (P2)

**Evidence.** `lib/std/ordered_map.cee`: a full node (31 entries) splits at its middle, and every node's
`keys` and `values` vectors are allocated with room for 32. Inserting keys in order fills only the rightmost node,
so every node it leaves behind stays at half. Measured with `ceesafec build` and `/usr/bin/time -l`: 1,000,000
entries of `OrderedMap<u64, [u8; 64]>` (72 bytes each) peak at 184 MB inserted in order, and 128 MB in a scrambled
order. CosmoStore's index (ADR-0026) took 575 MiB at 1M objects with versions stored in the nodes, against 350 MiB
as a `HashMap`. Its fill writes keys in order, and recovery inserts a checkpoint's entries in key order.

**Why it matters.** Loading a map from sorted data (a checkpoint, a snapshot, a bulk import) is the common way to
build a large one, and it gives the worst fill.

**Repro.** Put 1,000,000 `u64` keys from 0 upward into an `OrderedMap<u64, [u8; 64]>`, then the same keys scrambled
(`i * 2654435761 % 4294967311`), and compare peak footprints.

**Suggested.** Split unevenly when the insert is at the right edge of the tree, keeping the left node full, as
many B-tree implementations do for appends. Alternatively, offer a bulk load from sorted input that packs nodes.
Allocating a node's vectors for its current count, not for 32, would also bound the waste for large values.

### G30: a same-thread wake writes to the wake pipe (P2)

**Evidence.** `runtime/hosted/ceesafe_rt_async.c`: `cee_wake_task` always calls `cee_poke`, which `write`s a byte
to `exec->wake_pipe[1]`. `AsyncMutexGuard`'s drop (`lib/std/channel.cee`) unlocks with `token.trySend(0)`, and
`ceesafe_chan_end_send` wakes every waiter through `cee_chan_changed`. So with tasks waiting, each unlock is a system
call, though the waker is the event loop itself. A 5-second `sample` of `cosmostore serve` under 128 concurrent
128-byte PUTs (ADR-0031) puts about 530 of the event loop's 1,930 busy samples (27%) in that `write`, under the two
unlocks of the store's `AsyncMutex` each PUT makes. With G28 avoided for small PUTs, it is the largest overhead left.

**Why it matters.** An `AsyncMutex` shared by many tasks on one loop is the natural way to guard state in async
code; under contention every unlock pays a kernel round trip for a wake that needs none.

**Repro.** In `Async.run`, spawn 100 tasks that each lock one `AsyncMutex<u64>` 1,000 times and, holding it,
`await Async.blocking(() => 0)` (so the others queue on the lock), then increment it. `sample` the process: the
event loop's thread shows `write` under `ceesafe_chan_end_send`.

**Suggested.** When `cee_wake_task` runs on the executor's own thread, mark the task runnable without poking: the
loop checks its run queue before it blocks in `kevent`. Only a wake from another thread needs the pipe (and one
`write` per loop iteration is enough: skip it while a poke is already pending).

### G31: no hardware CRC32C (P2)

**Evidence.** `lib/std/checksums.cee`: `Crc32c.update` is slicing-by-8 over eight 256-entry tables, with a bounds
check on each lookup. CosmoStore verifies an extent's CRC32C as it reads it (ADR-0003). A 5-second `sample` of
`cosmostore serve` under 8 concurrent 1 MiB GETs on an M1 (ADR-0034) puts 740 to 811 of about 2,000 to 2,900 busy
samples in `Crc32c.update`, more than the socket's `sendmsg` (430 to 534). With the buffer zeroing and a worker thread per GET gone, it is the largest cost of a large GET. The same
checksum is computed over every PUT's bytes.

**Why it matters.** A storage server checks every byte it reads and writes. With the CPU's instruction (ARMv8
`crc32cx`, x86 SSE4.2 `crc32q`, 8 bytes per instruction) the check would cost a fraction of what it does.
G9 noted the missing intrinsics; this is what they cost.

**Repro.** `Crc32c.of` over a 64 MiB buffer, 20 times, timed with `Clock.monotonicNanos`: 1.5 GB/s on an M1 (best
of five runs). The same loop in C with `__crc32cd` (`clang -O2 -march=armv8-a+crc`), one dependency chain: 7.0 GB/s,
4.7 times; interleaving three chains, as zlib and others do, is faster still. Both measured on a loaded machine (load
average 60), best of five.

**Suggested.** An intrinsic or a lib/std path that uses the instruction when the target has it (`__crc32cd` on
AArch64 with the CRC extension, `_mm_crc32_u64` on x86-64 with SSE4.2), with the table as the fallback. A safe
`Crc32c.update` keeps its signature, so callers need no change.

**Fixed in CeeSafe 0.30.0** (2026-11-11, ADR 0089). Two hosted runtime functions: one asks the CPU or system once
(`cpuid`, `sysctlbyname`, `getauxval`), the other runs `crc32q` or `crc32cx`. `Crc32c.update` uses them where the
instruction exists and the tables elsewhere, with the same API and results. The repro above gives 8,147 MB/s against
1,652 with 0.29.0 (M1, one chain). CosmoStore moved to 0.30.0 (and CeeSafe.Web `82a3a73`) the same day.

### G32: no open-file limit (P2)

**Evidence.** On an Intel Mac mini over ssh (`ulimit -n` 256, macOS's default soft limit; the hard limit is
unlimited, `kern.maxfilesperproc` 122,880), `cosmostore serve` under 128 concurrent 256 KiB PUTs needs more than 256
descriptors: 128 sockets, an extent file for each upload in progress, the journal's segments and the listener. An
open failed with `EMFILE` and the journal fail-stopped (`docs/benchmarks/2026-11-12-mac-mini-intel.md`). With
`ulimit -n 10240` the same load ran clean. lib/std has no `Process` or `System` call that reads or sets
`RLIMIT_NOFILE`. `EMFILE` reaches a caller only as `IoError.Other(24)`, the platform's errno number.

**Why it matters.** A server opens a descriptor per connection and per open file. Servers raise their soft limit to
the hard one at start (nginx's `worker_rlimit_nofile`, Go's runtime does it since 1.19) because the soft default is
far below what they need; without it, the operator has to know to run `ulimit -n` first, and the failure shows up only
under load.

**Repro.** Under `ulimit -n 256`, a CeeSafe program that opens 300 files (`File.openRead` of one file, kept in a
`Vector`) fails at about the 250th; it has no way to learn the limit beforehand or to raise it.

**Suggested.** `Process.openFileLimit() -> Result<OpenFileLimit, IoError>` with the soft and hard limits, and
`Process.raiseOpenFileLimit(to: u64)` (up to the hard limit; on Windows, `_setmaxstdio` or a no-op where handles are
not limited). A named `IoError` kind for "too many open files" would let a caller tell a shortage it may wait out from a failed
disk without a platform's errno number.

**Fixed in CeeSafe 0.41.0** (2026-11-13, ADR 0104, accepted by the owner as proposed). lib/std's
`ProcessLimits.openFiles()` reads the soft and hard limits, `raiseOpenFiles(to)` raises the soft one (clamped on Apple
systems to `kern.maxfilesperproc`), and `IoError.TooManyOpenFiles` names `EMFILE` and `ENFILE`. `cosmostore serve`
raises its limit at start and logs it; `IoFailure` maps the new variant to `EMFILE`, so ADR-0039's 503 holds.

### G33: no authenticated cipher (P1)

**Evidence.** `lib/std/checksums.cee` has `Crc32c`, `Crc64Nvme`, `Md5`, `Sha256` and `HmacSha256`, and
`lib/std/host.cee` has `Random.fill` from the system's cryptographic source. Nothing in lib/core or lib/std
encrypts: no AES, no GCM, no ChaCha20-Poly1305, and no key derivation beyond HMAC. CeeSafe.Web's `web_tls` reaches
OpenSSL for TLS records only and exports no cipher. CosmoStore's M5 item 4 is S3 server-side encryption (SSE-S3 and
SSE-C, ADR-0046), which S3 defines as AES-256: an object's bytes sealed under a data key, the data key sealed under
a master key or the request's. CosmoStore calls no C and has no `unsafe`, so it cannot reach OpenSSL itself.

**Why it matters.** Encryption at rest is a line item of every production object store, and the cipher is the one
part of it an application should not write. A table-based AES in safe code leaks its key through cache timing; a
table-free one (bitsliced) is constant-time but runs at tens of MB/s, a fraction of what the journal and extents
carry (ADR-0034: 1 MiB GETs at over 1 GB/s); and GHASH without a carry-less multiply is slower still. Every CPU
CosmoStore targets has the instructions (AES-NI and PCLMULQDQ on x86-64, the AES and PMULL extensions on ARMv8),
which is how G31 ended for CRC32C. The owner chose this path over a cipher in CosmoStore's own code (13 Nov 2026).

**Repro.** There is nothing to call: `ceesafe_api` finds no `Aes`, `Gcm`, `ChaCha` or `Aead` in lib/core or
lib/std. A program that needs to seal a buffer under a key has to carry its own cipher.

**Suggested.** In lib/std, an AES-256-GCM that uses the CPU's instructions where the target has them and a
constant-time software path elsewhere, with one API:
- `Aes256Gcm.create(key: Slice<u8>) -> Aes256Gcm?` (null unless the key is 32 bytes), holding the expanded key and
  the GHASH key, wiped when it is dropped;
- `seal(borrow this, nonce: [u8; 12], associated: Slice<u8>, data: SliceMut<u8>) -> [u8; 16]`, in place, returning
  the tag;
- `open(borrow this, nonce: [u8; 12], associated: Slice<u8>, data: SliceMut<u8>, tag: [u8; 16]) -> bool`, in
  place, comparing the tag in constant time and leaving `data` unreadable (zeroed) when it is false.
Both without effects, so async code may call them, and checked against the NIST GCM vectors and Wycheproof's.
CosmoStore would seal 64 KiB chunks, so throughput on buffers of that size is what counts; anything near the
CRC32C rate (GB/s) keeps encryption off the profile. Two smaller things it would use beside it: a constant-time
`Bytes.equal` (CosmoStore has its own `sameSignature` for SigV4), and a way to wipe a `Vector<u8>` that held a key.

**In the meantime.** SSE requests stay NotImplemented. ADR-0046 fixes the formats and builds what does not need the
cipher (the key file, the request's fields, the stored envelope), so the cipher is one call away when it lands.

**Fixed in CeeSafe 0.45.0** (2026-11-14, ADR 0135, accepted by the owner as recommended). lib/std's
`Aes256Gcm.create(key)`, `seal(nonce, associated, data) -> [u8; 16]` and `open(nonce, associated, data, tag) -> bool`,
as suggested, with the key wiped on drop, and `ConstantTime.equal`. It runs on AES-NI and PCLMULQDQ on x86-64 and on
the AES and PMULL extensions on ARMv8 (about 3.1 GB/s on an M1, 2.6 GB/s on the Mac mini's i7-8700B, 1.4 GB/s on a
Ryzen under gcc), chosen by a CPU probe at run time, and on a constant-time CeeSafe path elsewhere (about 16 MB/s).
CosmoStore's `src/s3/sse.cee` seals and opens 64 KiB chunks with it; its tests check a sealed chunk and a wrapped
data key against Python's `cryptography`.

### G34: `HmacSha256` leaves its key in freed memory (P3)

**Evidence.** `lib/std/checksums.cee` (ceesafec 0.45.0): `struct HmacSha256 { inner: Sha256; outerKey: [u8; 64]; }`.
`outerKey` is the key, padded to a block, XOR 0x5C, so it gives the key back; `inner` has absorbed the key XOR
0x36. There is no `drop`, so both stay in memory freed with the value. `Aes256Gcm` wipes its key on drop (ADR 0135);
HMAC does not. CosmoStore keys an HMAC with an SSE-C customer's key (the ETag, ADR-0046 §6), with a data key (a
multipart part's key, §2), and with SigV4 signing keys.

**Why it matters.** CosmoStore wipes what it holds of an SSE-C key once a request is done (its fields, its buffers,
the sealer's copy); the HMAC's copy is out of its reach. The key is never written to disk, so this is about memory
read after the fact (a core dump, a later bug), not storage.

**Repro.** `var mac = HmacSha256.create(key[..]); mac.update(x); let d = mac.finish();` then drop `mac`: its
64-byte `outerKey` is left as it was.

**Suggested.** A `drop` on `HmacSha256` that zeroes `outerKey` and the inner `Sha256`'s state, as `Aes256Gcm`'s
does; or a `wipe()` callers can use. No API change.

### G35: no deflate or gzip in lib/std (P2)

**Evidence.** lib/std (ceesafec 0.54.0) has CRC32C, MD5, SHA-256 and AES-GCM but no deflate (RFC 1951), gzip
(RFC 1952) or the IEEE CRC-32 gzip uses. CeeSafe.Web's `web_ws` has a `Deflater` and an inflater, but for
WebSocket's permessage-deflate (one fixed-Huffman block, the sync flush's tail removed), not a finished stream, and
in a package CosmoStore's store has no business importing.

**Why it matters.** S3 inventory reports are gzip-compressed CSV (`*.csv.gz`, ADR-0074), and the tools that read them
expect gzip. CosmoStore writes valid gzip files of stored, uncompressed blocks (`gzipStored`, with its own CRC-32),
which every reader opens but which are as large as the CSV. Gzip `Content-Encoding` for responses, compressed
access logs and Parquet's codecs would want the same.

**Repro.** Look for `Deflate`, `Gzip`, `Crc32` (IEEE) in lib/std's API: none.

**Suggested.** `Deflate.compress(level)` / `Inflate` streams in lib/std (or `lib/compress`), with `Gzip` framing and
`Crc32` beside `Crc32c`; `web_ws` could then use it too.

**Meanwhile (19 Nov 2026).** Table maintenance (ADR-0086) must read Iceberg manifests, which PyIceberg deflates by
default. The owner chose to write the decoder here first: `src/s3/inflate.cee` is an RFC 1951 inflater (stored,
fixed and dynamic blocks, an output limit), tested against zlib's streams (`inflateZlibStreams`, `inflateRefusals`).
It is plain CeeSafe, with no C, and can move into lib/std as `Inflate` when lib/std takes this gap.

### G36: the generated test runner nests each test a level deeper (P1)

**Evidence.** `ceesafec test` (0.54.0 and 0.56.0) emits one C function, `ceeF_ceesafeTestMain`, in which each test's
dispatch sits inside the previous one's block: its bracket depth grows with the number of tests. CosmoStore's 303
tests reach 258. Clang's default `-fbracket-depth` is 256, so on GitHub's macos-15 runner the test program does not
compile: `main.c:412327:1045: fatal error: bracket nesting level exceeded maximum of 256`. Apple clang 21 locally
takes more, so it passed here. CosmoStore's CI has failed on it since 14 Nov (`708c2e8`, about 260 tests).

**Why it matters.** A package's tests stop compiling, on some C compilers, once it has about 250 of them. This has
nothing to do with what the tests do.

**Repro.** A package with 300 trivial `@test` functions: `ceesafec test --cflag -fbracket-depth=256` fails in the C
compiler; `--cflag -fbracket-depth=1024` passes.

**Suggested.** Emit the runner flat: one block per test in sequence (or a table of test functions and a loop), so its
depth is constant. CosmoStore's CI passes `--cflag -fbracket-depth=1024` until then.

### G37: no nested pattern through a reference payload (P3, language)

Found with CeeSafe 0.54.0 on 2026-11-19, while writing the Avro and Iceberg readers (ADR-0086); still so in 0.77.1.

**Evidence.** A function returns `borrow(a) Node?`, an optional reference. Matching it with
`Some(Node.Items(v)) => …` is N0205, "this payload is a reference ('borrow Node'): bind it and match on it
separately" (type-system.md §15.2). The compiler then also reports `cannot find 'v' in this scope` at the arm's
body, a follow-on error for a name the refused pattern would have bound.

**Why it matters.** Code that walks a parsed document (JSON, Avro) reaches a member through an optional reference
and wants one variant of it. Each such lookup needs a helper of its own, or a second `match` on a bound name:
`src/s3/avro.cee`'s `memberItems` and `memberMembers` exist only for this.

**Repro.**

```
enum Node { Items(Vector<u32>), Leaf(u32) }
fn first<region a>(all: borrow(a) Vector<Node>) -> borrow(a) Node? {
    if (all.length == 0) { return null; }
    return Some(borrow all[0]);
}
fn items<region a>(all: borrow(a) Vector<Node>) -> borrow(a) Vector<u32>? => match (first(all)) {
    Some(Node.Items(v)) => Some(v), // N0205, then N0200 "cannot find 'v'"
    _ => null,
};
```

**Suggested.**
- **The pattern:** let a pattern match through a reference payload, binding the inner payload as a reference of
  the same region (`v: borrow(a) Vector<u32>`). That is what the two-step form gives, and it moves nothing.
- **The diagnostic:** without that, drop the follow-on N0200 for names a refused pattern would have bound.

### G38: `class` is reserved but means nothing, and a field named so gets an unclear error (P3, diagnostics)

Found with CeeSafe 0.54.0 on 2026-11-19, while giving lifecycle transitions a storage class (ADR-0090); still so in
0.77.1.

**Evidence.**
- **`class`:** it is a reserved word (grammar.md §1.3), though CeeSafe has no classes. As a struct field, `class: u32`
  is N0107 "expected a field, 'fn' or 'const' in struct, found 'class'", which does not say it is reserved. Only a
  use of it in an expression says so (N0100 "… which is a reserved word: choose another name").
- **`own`:** another reserved word an S3 store wants as a name (an object's owner). It cost the same detour.

**Why it matters.** `class` is the natural name of S3's storage class (and of the type of anything), and the
field-position error sends one looking for a syntax mistake.

**Repro.** `struct T { class: u32; }` (N0107, no mention of the reserved word).

**Suggested.**
- **The error:** N0107 at a field, and at a parameter, should say the word is reserved, as N0100 does.
- **The reserved list:** consider releasing words the language does not use (`class`).

### G39: `borrow x` of an optional does not pass as `borrow T?`, and the error prints the same type twice (P2, diagnostics/language)

**Found:** CosmoStore M15 slices 2 and 4, 20 Nov 2026, three times. Still in 0.79.0.

**What happens.** A parameter `p: borrow String?` takes a borrow of an optional, but the call `f(borrow given)`, with
`given: String?`, is refused:

```
error[N0205]: expected 'borrow String?', found 'borrow (String?)'
```

- **The fix that works:** `f(given.asBorrow())`. The parameter's type parses as `(borrow String)?`, an optional
  borrow, and `asBorrow` makes one.
- **Why it costs time:** the two types print almost the same. Nothing says that `borrow String?` is an optional of a
  borrow, or suggests `asBorrow()`.

**Repro.**

```
fn lengthOf(s: borrow String?) -> usize => match (s) { Some(t) => t.length, null => 0 };
fn main() { let given: String? = null; let _ = lengthOf(borrow given); }
```

**Suggested.**
- **The diagnostic:** print the parameter's type with parentheses, `(borrow String)?`, and offer `given.asBorrow()`
  as a fix (`ceesafec fix` could apply it).
- **Or the language:** accept `borrow x` of an `x: T?` where `(borrow T)?` is expected, as the conversion is total.

### G40: no compression codecs in the libraries: zstd, snappy, deflate (P2, library)

**Found:** CosmoStore M16's design (ADR-0098), 20 Nov 2026. None in `lib/core`, `lib/kernel` or `lib/std` of 0.79.1.

**What happens.** Parquet and Avro files, as Iceberg's writers make them, compress with zstd (the default of
PyIceberg and Spark), snappy, or deflate/gzip.
- **What a CeeSafe program must do:** write its own decoders. CosmoStore already carries an inflate
  (`src/s3/inflate.cee`) for Avro's deflate blocks.
- **What it cost here:** compaction for S3 Tables was designed around never decompressing a page (ADR-0098 §1).
  Re-encoding Parquet would need zstd and snappy written from scratch.
- **Why C is no way out:** a C library is not an option either (no C in CosmoStore).

**Suggested.** `lib/std` codecs, decoder first:
- `Zstd.decompress` and `Snappy.decompress`;
- `Deflate.inflate` and `Gzip`;
- then their compressors, at least a fast level;
- all streaming, with a bound on the output (against decompression bombs).

### G41: an array cannot hold atomics, or any type that is not Copy (P3, language)

**Found:** CosmoStore M17 slice 5, 20 Nov 2026 (ceesafec 0.54.0).

**What happens.** A master key's 32 bytes were to live in `[AtomicU64; 4]`, so a key removed could be wiped while
readers without a lock still see its set. That is refused:

```
error[N0259]: array and slice elements must be Copy types in v0; 'AtomicU64' is not Copy
```

- **The workaround:** four named fields (`c0` to `c3`) and code that names each one. It works, but every loop over
  the cells is written out four times.
- **Why it matters here:** atomics are how CeeSafe shares mutable bytes without a lock, and fixed groups of them
  are common: words of a key, counters by kind.

**Repro.** `struct K { cells: [AtomicU64; 4]; }`

**Suggested.** Arrays of non-Copy element types, built by a literal or `[T; N].fill(f)`, read by index through a
reference. They need no Copy to be read in place.

### G42: a value with a wiping `drop` leaves its bytes behind when moved, and a growing vector frees its old buffer unwiped (P3, language/runtime)

**Found:** CosmoStore M20 slice 2, 21 Nov 2026 (ceesafec 0.54.0; the same at 0.59.0).

**What happens.**
- **A vector that grows** moves its elements with `ceesafe_realloc` (`runtime/core/ceesafe_rt_core.c`, line 168 at
  v0.54.0). The old block goes back to the allocator as it was, so a `Vector<MasterKey>` or `Vector<u8>` that
  held key bytes leaves a copy in freed memory.
- **Drops don't help:** a `drop` that wipes runs once, at the value's last place. Earlier places, such as the old
  buffer or a stack slot a value was returned from (`Aes256Gcm.create` returns its schedule by value), keep the
  bytes.
- **CosmoStore's workaround:** it reserves every vector of key bytes at its full size before writing one (the key
  file's keys, a set's copies, decoded key text), so none grows. That covers the vectors it makes, but not the
  library's or a moved value's stack slot.

**Why it matters.** As with G34, the risk is memory read after the fact: a core dump, or a later bug. The keys
are never written to disk.

**Repro.** `var v = Vector<MasterKey>.create(); for (i in 0..64) { v.push(MasterKey.create(id(i), key(i)))!; }`
Every growth frees a block that still holds the keys pushed so far.

**Suggested.**
- **A secret vector:** a `Vector` constructor (or allocator) whose growth and free zero the old block first, for
  data the program marks as secret.
- **A wiping move:** a type attribute asking moves of the type to zero the place they leave.
- **Either one** would let a key type wipe every copy, not only its last.

### G43: a wipe of a stack value is optimised away (P2, runtime/C backend)

**Found:** while drafting CeeSafe ADRs 0194 and 0197, 21 Nov 2026 (ceesafec 0.84.1, Apple clang 21, arm64, `-O2`,
the default build).

**What happens.**
- **A struct with a wiping `drop`:** if its `drop` zeroes a `[u8; 32]` in a loop, the zeroing is gone from the
  object code when the value is a local. The stores are dead to the C compiler, since nothing reads them before the
  frame ends.
- **lib/std's `Aes256Gcm`:** a local one keeps its 304-byte schedule after `seal`. So ADR 0135's "wipes it when it is
  dropped" holds only for values on the heap.
- **A dropped `Vector<Key>`:** it was still zeroed, but only because the free could not be seen through on that path.
  With LTO it could be removed too.
- **CosmoStore's own wipes:** `KeyBytes`' self-wipe and the loops that zero key text or decoded bytes are plain
  stores, at the same risk.

**Why it matters.** A wipe the compiler deletes only looks like one. CosmoStore's M17 and M20 records of what is
wiped assume these stores happen.

**Repro.** A `struct K { b: [u8; 32]; drop { for (i in 0..32) { this.b[i] = 0; } } }` used as a local, built with
`ceesafec build`. The disassembly shows no store to `b` after its last use.

**Suggested.** CeeSafe ADR 0197's `ceesafe_wipe(p, n)` (zeroing followed by a compiler barrier) and a built-in
`Secret.wipe(mut place)`, used by lib/std's key holders and by CosmoStore's.

### G44: no whole-buffer decode that says how much input it used (P3, lib/std)

**Found:** CosmoStore's move to ceesafec 0.90.0, 21 Nov 2026. The PyIceberg checks and two Avro tests failed.

**What happens.**
- **The cause:** Python's Avro writer, whose files PyIceberg writes, frames a `deflate` block as
  `zlib.compress(data)[2:-1]`. That drops zlib's 2-byte header but only one of the Adler-32's 4 bytes, so 3 bytes
  follow the raw stream.
- **lib/std's side:** `Deflate.decompress` refuses them as Malformed ("bytes after its end"), as ADR 0196 §2.5 says
  a decoder of untrusted bytes should.
- **CosmoStore's side:** its own inflater stopped at the stream's end. Since 0.90.0 it steps an `Inflater`, which
  reports what it read, and takes up to 4 bytes after the end (`src/s3/avro.cee`, `inflateAvroBlock`).

**Repro.** `Deflate.decompress(raw ++ [1, 2, 3], limit, mut out)` is `Err(Malformed)` for a valid raw stream `raw`.

**Suggested.** A whole-buffer form that returns the input it read, such as
`Deflate.decompressPrefix(input, limit, out) -> Result<usize, DecodeError>`, so a container format can decide what
follows. Avro's own spec says a block's data is "deflate-compressed", and Java's writer leaves no tail.

### G45: a server's drain keeps its listener open, so new connections hang rather than being refused (P3, CeeSafe.Web)

**Found:** CosmoStore's M43 exit review (M1), 1 Dec 2026, on the graceful stop of `serve` (ADR-0151).

**What happens.**
- `web_transport`'s `ConnectionServer.run` borrows its `Incoming` (the listener) for the whole run.
- Once the drain starts, its workers stop accepting, but the listening socket stays open until `run` returns, up to
  `graceMs` later.
- Meanwhile the kernel completes new clients' handshakes into the listen backlog, and nothing answers them. A
  client or a load balancer times out rather than getting a refused connection and trying another server at once.

**Repro.** Start a drain on a server with a request in flight that lasts a few seconds. `curl --max-time 2` to its
port gets no answer and no refusal (CosmoStore's `tools/stop_smoke.sh`, "a new request during the drain is not
served", passes only through its timeout).

**Suggested.** Close the listener when the drain starts: for example, `run` takes `Incoming` with a `close()` that
the drain's waiter calls. CeeSafe ADR 0126's `shutdown()` is for a blocking `TcpListener`; the async listener
CeeSafe.Web uses has nothing like it, so the fix may need lib/std as well.

**Fixed** in CeeSafe 0.95.46 (ADR 0297, `AsyncTcpListener.stopAccepting`) and CeeSafe.Web `b14efab` (Web ADR 0028:
`Incoming.stop()`, which `ConnectionServer.run` calls when the drain starts). `tools/stop_smoke.sh` now checks that a
connection made during the drain is refused at once (curl's exit 7 within 1 s). CosmoStore requires both since 2 Dec
2026 (ADR-0155 slice 1).

### G46: `Directory.list` sorts its names with an insertion sort, quadratic: 158 s for 277k names (P1, lib/std)

**Found:** CosmoStore's M43, 1 Dec 2026. A production store of 1.1 million objects took 85.8 s to open. ADR-0151's
open lines named the phase: the sweep of orphan extents, 83.7 s, which lists the store's extents directory (276,979
files) once.

**What happens.**
- `Directory.list` (lib/std `host.cee`, still so in 0.95.39) reads the names with `readdir`, then sorts them with an
  insertion sort. Its comment says the reason: lib/core's generic sort would be emitted in every hosted program.
- On names in no order, as random extent ids give, that is about n²/4 comparisons and swaps of `String`s: 19 billion
  for 277k names.
- Everything else in the sweep is linear: CosmoStore's map of live extents and its lookups take 19 ms together.

**Repro** (macOS, M1, ceesafec 0.95.38): 276,979 empty files named `ext-<16 random hex>.ce` in one directory.
- `Directory.list` takes **157,768 ms**.
- Parsing the names takes 16 ms, a `HashMap<u64, bool>` of the ids 13 ms, and a lookup of each 6 ms.
- The program: CosmoStore's session scratch `sweepbench/bench/src/main.cee`; the measurement is in ADR-0151.

**Suggested.**
- An O(n log n) sort in `list`: a merge sort or heap sort written for `Vector<String>` in `host.cee` is not generic,
  so nothing is emitted in other programs.
- Or `list` unsorted (`readdir`'s order), with `listSorted` beside it, and a `Directory.entries(path)` iterator for a
  caller that wants neither the sort nor the whole vector.
- CosmoStore's sweep needs no order.

### G47: lib/std has AES-256-GCM only, and Iceberg encrypts with 128-bit keys by default (P2, lib/std)

**Found:** CosmoStore's M52 (ADR-0169), 4 Dec 2026, reading Iceberg Java 1.10's encryption to compact tables it
encrypts.

**What happens.**
- `StandardEncryptionManager` makes each file's key `encryption.data-key-length` bytes long: 16 by default (AES-128),
  24 or 32.
  - Its manifests are AES-GCM streams (`AGS1`).
  - Its data files use Parquet's AES_GCM_V1 under the same key.
- lib/std's one cipher is `Aes256Gcm` (CeeSafe ADR 0135), so a default table's files cannot be read here.
- CosmoStore calls no C, and a cipher of its own would lack lib/std's CPU path and constant-time review.

**Suggested.** `Aes128Gcm` beside `Aes256Gcm`, the same surface, sharing GHASH and the counter mode.

**Fixed in CeeSafe 0.95.50** (ADR 0305, 4 Dec 2026): `Aes128Gcm`, on the CPU's AES instructions where it has them and
in constant-time CeeSafe elsewhere. CosmoStore requires 0.95.50 since then, and reads and writes Iceberg's 16-byte
keys (ADR-0169).

### G48: lib/std has no bzip2 decoder (P4, lib/std; nothing here waits on it)

**Found:** CosmoStore's M59 (ADR-0185), 6 Dec 2026, designing S3 Select, whose `InputSerialization` takes
`CompressionType` `NONE`, `GZIP` or `BZIP2`.

**What happens.**
- lib/std has `Gzip`, `Deflate`, `Zstd` and `Snappy` (CeeSafe ADR 0196), but no `Bzip2`:

  ```ceesafe
  fn main() {
      let r = Bzip2.decompress("x".bytes());
  }
  ```

  `ceesafec check` (0.95.63): `error[N0200]: cannot find 'Bzip2' in this scope`.
- CosmoStore calls no C, so S3 Select would have answered `NotImplemented` for a BZIP2 object. S3 Select was then
  not built (ADR-0185 rejected), so nothing here waits on it: a gap for other programs.

**Suggested.** A streaming `Bzip2` decoder in lib/std, beside `Gzip`: input in pieces, output in pieces, and a bound
on what one block may expand to (900 KB blocks, but a run-length stage that can grow them). An encoder is not needed
here.

## Not gaps (checked)

Things that worked well and are worth keeping:
- `extern "C"` with `@effects()` and the `Safety:` rule.
- `drop` blocks for file descriptors.
- `HashMap` with insertion-ordered iteration.
- `sortBy` with closures.
- `wrappingAdd`/`wrappingMul` and `checkedTruncate`.
- `@test` with leak detection, which caught nothing because nothing leaked.
- `ceesafec fmt`.
- Closures that capture state mutably across `Journal.open`'s replay callback.
- Scalar `static` atomics as failpoints (`static ARMED: AtomicU32 = AtomicU32.constant(0)`): no `unsafe`, and
  `ceesafec test` runs each test in its own process, so they don't leak between tests.
- `ceesafec check` checks `@test` functions too.
- Passing a named function as a `fn(StringView, borrow mut T)` parameter: this is how the fault sweeps take
  their workload.
- Moving a field out of a local struct that has no `drop` (`state = loaded.state`).
- N0295 follows `drop` blocks: an async fn that could drop an `ObjectWriter` (whose drop unlinked files) or a reader
  pin (whose drop took a `Mutex`) was refused, naming the chain. That found two real event-loop stalls before they
  ran; both drops now do no I/O and take no lock (ADR-0007 amendment, ADR-0008 §3).
- `Channel.trySend`/`tryRecv` have no effects, so a `drop` block may queue work for another owner.
- `Async.blocking` with closures that borrow the store mutably through an `AsyncMutexGuard`.
