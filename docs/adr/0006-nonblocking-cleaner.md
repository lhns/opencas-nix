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

No module parameter; all four changes are unconditional. D1: the exclusive access covers only collection and sort, the
cleaner is fired after it (`_ocf_cleaner_check_map` revalidates core, line and dirty under the line lock). D2: the
cleaner has its own I/O queue and thread per cache. D3: core writes are submitted after the hash-bucket lock is dropped
(dirty ranges are computed under it). D4: the sub-requests of one `ocf_cleaner_fire` run one after another, so only
the lines of the running sub-request are locked. M4 stays: flush and purge hold the management read lock and rely on
excluding the cleaner. This applies to every `ocf_cleaner_fire` caller (ALRU, ACP, management flush, eviction cleaning).

## Consequences

- Lab (763, null_blk): all-CPU stall 3 to 7 s to about 0.15 s, single-CPU stall 7 to 10 s to about 0.25 s, line-lock
  waits 5 to 7 s to about 0.14 s; the 1 GiB drain time is unchanged. `casadm -P` still waits for the pass.
- Crash ordering is unchanged: data is written and flushed to the core before the line is marked clean, per sub-request.
- Eviction and engine cleaning (`ocf_engine_clean`) still run on the foreground queue of the request that triggered them.
- The cache has CPUs+1 queues (`cas_clq_<n>` thread); `ocf_parallelize` takes one more shard.
- Every request flushes the core on its own, in series: more flushes at small batches (128 per GiB at 4096 or fewer).
- Memory: all sub-request buffers of a pass are allocated up front and held until their request ends (512 MiB at 8192).
