# 6. A cleaner that does not block foreground I/O

Status: Proposed. Fork branch `feat/mode10` (OCF `feat/cleaner-nonblocking`); analysis in ceph-ops
`analyses/opencas-cleaner-locking-2026-12-16.md`.

## Context

One ALRU pass with `flush-max-buffers` 8192 stalled I/O on the cache for several seconds and made `casadm -P` hang.
Four separate causes (lab VM, mode.9): M1 `alru_clean` holds the global metadata lock exclusive while the cache reads
of the batch are submitted (3 to 4 s on all CPUs); M2 the cleaner's core writes run on a foreground I/O queue and sleep
in writeback throttling (7 to 10 s on one CPU); M3 the cache-line RD locks of the whole batch are held for the whole pass
(5 to 7 s waits for writes to those lines); M4 `ocf_cleaner_run` holds the management lock exclusive for the pass.
The mitigation so far is `flush-max-buffers` 512.

## Decision

No module parameter; all four changes are unconditional. They apply to different callers of `ocf_cleaner_fire`
(ALRU and ACP passes, management flush, LRU eviction cleaning, `ocf_engine_clean`):

- D1: for ALRU only, the exclusive access to the metadata covers only collection and sort, and the cleaner is fired
  after it. The list is not stable after that, so lines that were unmapped or whose core went away are skipped when the
  requests are populated, and `_ocf_cleaner_check_map` revalidates core, line and dirty under the line lock. ACP and
  LRU eviction cleaning never held the exclusive access. Management flush still does: `_ofc_flush_container_step`
  holds it around the fire of each portion, so the first sub-request starts under it (later ones are queued and start
  without it).
- D2: the cleaner has its own I/O queue and thread per cache, used by the ALRU and ACP passes (`cleaner.io_queue`).
  Management flush runs its stages on the management queue; eviction cleaning and `ocf_engine_clean` stay on the queue of
  the request that triggered them.
- D3: core writes are submitted after the hash-bucket lock is dropped; the dirty ranges of a line are computed under it
  into a stack array sized for the largest line, so there is no allocation and no fallback. This is in
  `utils_cleaner.c`, so it applies to every caller.
- D4: the sub-requests of one `ocf_cleaner_fire` run one after another, so only the lines of the running sub-request
  are locked. Also in `utils_cleaner.c`, so every caller. A sub-request is 128 lines, or 1024 when the call has over
  4096 lines. An I/O error in a sub-request does not stop the later ones; the call completes once, with the error.

M4 stays: flush and purge hold the management read lock and rely on excluding the cleaner.

## Consequences

- Lab (763, null_blk): all-CPU stall 3 to 7 s to about 0.15 s, single-CPU stall 7 to 10 s to about 0.25 s, line-lock
  waits 5 to 7 s to about 0.14 s; the 1 GiB drain time is unchanged. `casadm -P` still waits for the pass.
- Crash ordering is unchanged: data is written and flushed to the core before the line is marked clean, per sub-request.
- Eviction and engine cleaning (`ocf_engine_clean`) still run on the foreground queue of the request that triggered them.
- The cache has CPUs+1 queues (`cas_clq_<n>` thread); `ocf_parallelize` takes one more shard.
- Every sub-request flushes the core on its own, in series: more flushes at small batches. With 64 KiB lines and 4096
  lines or fewer per call, 128 flushes per GiB cleaned (2048 per GiB with 4 KiB lines).
- Memory: all sub-request buffers of a call are allocated up front and held until their request ends (512 MiB for 8192
  lines of 64 KiB, 32 MiB for 8192 lines of 4 KiB).
