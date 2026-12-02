# validator-wrapper 1.0.79+ halves concurrent throughput against Ontoserver

**Status:** root-caused and measured here; not yet reported upstream.
**Effect:** ~1.95x slower at conc=10 from 1.0.79 onward. Validation results unchanged.
**Action taken:** chart held at **1.0.78** (`values.yaml`, `values-prod.yaml`).

> Read this before bumping `inferno.validatorImageUri`. The pin is a deliberate hold,
> not neglect.

> **Update 2026-12-02:** wrapper **1.0.86** (core 7.0.3) still sends no cache id to
> Ontoserver, but no longer pays for it: after the first validation of a session it
> makes no terminology calls at all, and it was faster than 1.0.78 in every interleaved
> run, with identical AU Core results. See [section 6](#6-wrapper-1086-core-703-2026-12-02).

---

## 1. What changed upstream

[validator-wrapper#247](https://github.com/hapifhir/org.hl7.fhir.validator-wrapper/pull/247),
released in **1.0.79**, upgrades `org.hl7.fhir.core` **6.9.7 → 6.9.11** and calls
`TerminologyClientContext.setCanUseCacheId(true)` at startup.

Quoting the PR's own description of the new core behaviour:

> Older FHIR Core clients generated arbitrary `cache-id` values and sent them as
> operation parameters. The updated terminology server only accepts cache identifiers it
> created through `$cache-control`. [...] FHIR Core 6.9.11 implements the new protocol:
> 1. Detect whether the server advertises `$cache-control`.
> 2. Call `$cache-control` to start a cache.
> 3. Receive a server-issued cache identifier.
> 4. Send that identifier as the `X-Cache-Id` HTTP header.
> 5. **Stop generating or sending arbitrary cache IDs as operation parameters.**

Step 5 is the problem. The legacy path was **removed**, not kept as a fallback.

## 2. Why it hurts us specifically

The change was made for **tx.fhir.org**, which adopted the new protocol. We point at
**`tx.dev.hl7.org.au`**, which is **Ontoserver 6.25.2** and does **not** advertise
`$cache-control`. Verified from its CapabilityStatement (2026-07-25):

```
$ curl -s "https://tx.dev.hl7.org.au/fhir/metadata?_summary=true"
software: Ontoserver® 6.25.2
server-level operations: closure, convert, diff, versions, x-load-package
                         ^ no cache-control
```

So from 1.0.79 the client finds no `$cache-control`, declines to fall back, and sends no
cache id at all. Server-side terminology caching is effectively **off**, and every code
check pays a full round trip. That is the opposite of the intent, for any
Ontoserver-backed deployment.

This matters here more than most: `docs/validator-benchmarking.md` already established
that terminology round trips, not CPU, are the concurrency limiter for this validator
(conc=10 on a large bundle: ~13s tx-warm vs ~180s tx-cold at only ~1.7/3 cores).

## 3. Measurements

All on the same chart, same `-Xmx5g`, same warm session, same 23KB AU PS bundle,
batches interleaved so terminology-server drift affects arms equally.

**Version bisect**, all on one node (m6a.xlarge, 4 vCPU) — conc=10 mean wall:

| wrapper | core | conc=10 |
|---|---|---|
| 1.0.78 | 6.9.7 | **2.58s** |
| **1.0.79** | **6.9.11** | **4.82s** ← regression enters |
| 1.0.81 | 6.9.12 | 4.91s |

1.0.79 and 1.0.81 agree within 2%; 1.0.80's core 6.9.12 bump contributes nothing
measurable. The whole cost arrives with #247.

**Crossover**, versions swapped between two previews to separate wrapper from hardware:

| conc=10 mean | 1.0.78 | 1.0.81 |
|---|---|---|
| m6a.large (2 vCPU) | 2.64s | 5.25s |
| m6a.xlarge (4 vCPU) | 2.58s | 4.91s |

The cost follows the **version**: 1.0.78 varies 2% across node types, 1.0.81 varies 6%,
and 1.0.81 is ~1.95x 1.0.78 on both. **1.0.78 won all 12 paired rounds.** Node type
accounts for at most ~6%.

**Not affected:**

- **Cold start** — warm PVC, cold session, 3 cycles per arm: 1.0.81 `60.1 / 52.5 / 52.7`
  vs 1.0.78 `48.3 / 49.1 / 54.3`, overlapping. In the crossover the slower cold start
  followed the *node*, so cold start is hardware-bound, not version-bound.
- **Correctness** — identical 53-issue outcomes on all 24 conc=10 batches, and a full
  AU Core v2.1.0-draft run gives **487 pass / 20 fail / 26 skip** on both 6.9.7 and
  6.9.12. Zero engine reloads, zero profile-resolve errors.

**`TERMINOLOGY_CLIENT_USE_CACHE_ID` does not rescue it.** Disabling it on 1.0.81 makes
things *worse* (conc=10 ~4.62s vs ~3.10s in that pairing), consistent with it disabling
the mechanism outright rather than restoring the legacy path. The chart exposes the knob
(`validator.terminologyClientUseCacheId`) but leaves it unset.

## 4. Options

1. **Add `$cache-control` to Ontoserver.** `tx.dev.hl7.org.au` is CSIRO/AEHRC's own
   server and the Ontoserver team is reachable. This unblocks the entire 1.0.79+ line for
   every Ontoserver-backed deployment, not just ours, and is arguably where the gap now
   sits given tx.fhir.org has moved. **Preferred.**
2. **Upstream fix in `org.hl7.fhir.core`** — retain the legacy client-generated cache-id
   path when the server does not advertise `$cache-control`, instead of disabling caching.
   Correct, but slower to land and needs a reproduction outside our deployment.
3. **Stay on 1.0.78.** What we do today. Costs nothing measurable: results are identical
   and cold start is unaffected. The only thing forgone is core 6.9.12, which brought no
   AU Core behaviour change we can observe.

Note that 1.0.78 is not merely "old": it carries the `ReentrantLock` + 5-minute cooldown
around the heap-pressure engine reload that 1.0.68 lacked, which is why the hold is at
.78 specifically and not further back.

## 5. Before reporting upstream

- Reproduce against a non-Ontoserver server lacking `$cache-control` so the report does
  not depend on our deployment.
- Capture the actual tx request volume (1.0.78 vs 1.0.79) to evidence the mechanism
  directly rather than inferring it from wall time. Our evidence is wall-clock plus the
  CapabilityStatement, which is strong but circumstantial about the request path.
- Confirm current `main` still removes the fallback; this was verified at 6.9.11/6.9.12
  only.

## 6. Wrapper 1.0.86 (core 7.0.3), 2026-12-02

Re-measured ahead of a prod deploy, against 1.0.78 (core 6.9.7) and 1.0.79 (core 6.9.11)
as controls. Image contents verified: 1.0.86 ships `org.hl7.fhir.validation` 7.0.3 on
Temurin 17.0.21 with `-XX:-UseBASE64Intrinsics` in its `CMD`.

**Where:** a 12-core Apple silicon laptop running the amd64 images under emulation, on
a shared machine (load average 4 to 26 during runs), reaching `tx.dev.hl7.org.au`
(Ontoserver 6.28.2, still no `$cache-control`) over the internet. Absolute times are
therefore not comparable with sections 3 and 4; the arms were interleaved so drift
affects them equally. This setup did **not** reproduce the 1.0.79 slowdown of section 3
(1.0.79 was no slower than 1.0.78 here), so the 1.0.78 vs 1.0.86 comparison below should
be read as "on the same machine, interleaved", not as a reproduction of the cluster
figures.

**Mechanism.** The core source at 7.0.3 still starts a cache only through
`$cache-control` and has no fallback, and the wire agrees. With `txLog` on, one cold
plus 5 warm plus 20 concurrent validations of the 23KB AU PS bundle:

| wrapper | tx calls | with `cache-id` | calls after the first validation |
|---|---|---|---|
| 1.0.78 | 160 | 98 | 2 to 3 per validation |
| 1.0.79 | 157 | 0 | 2 to 3 per validation |
| 1.0.86 | 90 | 0 | **0** |

1.0.78 and 1.0.79 re-ask the server a few `$validate-code` questions on every
validation (with and without the cache id respectively). 1.0.86 answers every repeat
from its own cache, so the missing server-side cache no longer costs anything in steady
state; it only touches the server while building a session.

**Direct, the section 3 method** (one warm session, the AU PS bundle, `-Xmx3g`, three
interleaved rounds per version, 8 batches of conc=10 each):

| wrapper | first call (cold) | warm conc=1 median | conc=10 batch mean, steady median |
|---|---|---|---|
| 1.0.78 | 113 / 129 / 140 s | 1.35 s | 10.6 s |
| 1.0.79 | 121 / 126 / 128 s | 1.68 s | 7.6 s |
| 1.0.86 | 80 / 69 / 61 s | 0.89 s | **2.5 s** |

All 774 responses (258 per version) returned the same 46-issue outcome.

**End to end:** AU Core v2.0.0 (425 tests) through Inferno (`f68c435` image) against a
local HAPI loaded with au-fhir-test-data v2.0.0, fresh stack per pair, a cold run then a
warm run in the same stack, interleaved 78, 86, 86, 78, then one more pair at `-Xmx4g`:

| wrapper | heap | cold run | warm run | validation tests, cold / warm |
|---|---|---|---|---|
| 1.0.78 | 3g | 608 s, 614 s | 205 s, 229 s | 391 / 89 s, 404 / 101 s |
| 1.0.86 | 3g | 387 s, 364 s | 167 s, 123 s | 189 / 28 s, 188 / 27 s |
| 1.0.78 | 4g | 561 s | 165 s | 358 / 78 s |
| 1.0.86 | 4g | 294 s | 128 s | 168 / 18 s |

Results: 408 pass / 14 fail / 3 skip on both versions. The only result that differed
between runs was the Location validation test, which failed on one 1.0.78 pair and on
one 1.0.86 pair because `tx.dev.hl7.org.au` intermittently returned
`JpaSystemException` / `OntoserverException` / `UnexpectedRollbackException`; direct
probes at the same time got the same JDBC error on about half of plain
`ValueSet/$validate-code` calls, with or without a cache id. The one deterministic text
change is that 7.0.3 reports the failed fetch of `http://hl7.org.au/fhir/ereq/...`
profiles as `https://...` (same severity).

**Memory.** Heap used after a forced full GC with one AU Core v2.0.0 engine: 1.0.78
about 3.07 GiB (the whole 3g heap, and the same at 4g), 1.0.86 about 1.58 GiB. For the
AU PS engine: 2.35 GiB vs 1.31 GiB. This figure includes softly reachable caches, so it
is an upper bound on the live set, but 1.0.86 holds about half of what 1.0.78 does.
Dev has run 1.0.86 at `-Xmx3g` since 2026-11-24 with no restarts.

**Other changes in 1.0.79 to 1.0.86 that matter here:** the session cache, reload
threshold and `TERMINOLOGY_CLIENT_USE_CACHE_ID` environment variables are unchanged; the
wrapper's `Cache size:` lines moved to debug (the core's `Cached session exists` lines
remain); core 7.x refuses to fetch from non-public addresses (a terminology server on a
private IP or `host.docker.internal` is rejected), which does not affect
`tx.dev.hl7.org.au`.

Raw data and scripts were kept with the session that produced them, not in this repo.
