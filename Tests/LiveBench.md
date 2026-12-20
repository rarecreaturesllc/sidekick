# Live command benchmark

The 0.2.41 corpus updates one expected result. “Open a new tab and then go to github.com” requires one URL action because it already opens a new tab. Regenerate cached results from earlier versions.

Run these commands in the Sidekick checkout. They do not send commands, record audio or inspect document or screen contents.

```sh
python3 -B scripts/bench-live.py --legacy-only --split all
python3 -B scripts/bench-live.py --reuse-legacy
python3 -B scripts/bench-live.py --reuse-legacy --split holdout
python3 -B scripts/bench-live.py --reuse-legacy --split all --strict
```

The baseline is the bundled 0.2.15 Freefall Python interpreter. Its installed instant matcher must have the same SHA-256 as revision `905197d`. Pass `--python /path/to/brain/python/bin/python3` if needed. The reference run writes `.build/bench-legacy.json`. `--reuse-legacy` verifies the recorded source hash, corpus and pass count. The native run uses a standalone optimized Swift executable containing just the router, typed actions and test adapter. It does not bring up the Live session. Every run writes `.build/bench-results-<split>.json` and separate misclassification records with synthetic texts only.

The 1,922 unique English fixtures were authored by an independent evaluator from the acceptance brief before consulting the new Swift recognition rules. They use parameterized variants, including several forms of politeness, irregular spelling, quantities, uncommon phrasings, compounds and intentionally ambiguous, negative or hazardous input. The expected labels were frozen before the first run. The split reserves approximately 25% using SHA-256 of each utterance. Individual holdout utterances are withheld from feedback until the final measurement. Both splits share underlying linguistic templates. Neither is a statistical estimate of production traffic.

## Scoring

* A positive fixture requires matching the expected ordered command labels and parameters. App names compare case-insensitively with canonical aliases. The bare URL root accepts an optional slash. Literal text must be preserved. Page scrolling is graded by direction. Three Swift notches equal one ordinary relative scroll, including when a repeated scroll is dispatched as a single larger command. Repeated commands require the intended number of ordered actions. Stop, stop listening and cancellation are grouped as emergency stop for scoring. Open-ended waits and pauses are equivalent. Detailed runtime semantics require separate integration tests.
* A negative fixture requires **no immediate action**. Both clarification and routing to the planner count as deferral. This distinction does not imply the planner is safe to act on the request. Authorization, downstream interpretation and execution require independent checks.
* Overall accuracy combines exact positive matches with correctly deferred negatives. Positive exact rate uses all positive fixtures. Precision uses all nonempty predicted actions or controls. False-positive rate uses negative fixtures. False-rejection rate uses positive fixtures that yielded no action. The remaining wrong actions are counted separately. `--strict` exits nonzero on wrong actions or false positives.
* Planner percentage is the share of inputs routed to the next tier. For legacy this is a miss in `instant.match`. For Swift it is the explicit planner case. A clarification is counted separately. The comparison measures potential planner avoidance at the routing boundary. It does not count actual model calls, prove native dispatch, imply that every legacy miss would have required inference, or assume that each native match would succeed.

## Timing

* The same shuffled corpus, warmup and 8 measured passes run in both implementations. Durations exclude result normalization and JSON I/O. p50/p95/p99 use nearest rank. The old matcher receives Safari as its app hint to enable browser shortcuts. Swift classifies intent before the executor checks which app is actually in front. Matching is measured before permissions, native validation, execution, focus checks and retries in both paths.
* The cold fixture is a single first invocation of “Open Safari.” in a fresh process. Python module import is timed separately. These are not end-to-end app cold starts. Cached filesystem and system service state, OS scheduling, hardware and thermal pressure can all change results.
* The passive context test queries frontmost identity and cycles through four known bundle IDs via NSWorkspace. Only elapsed times and success counts are returned. Repeated reads within one process may be cached. The combined metadata fixture routes four requests, reads descriptors, and performs one passive context lookup for each fixture. It never opens, controls or verifies an app. Stop timing refers to classification latency only.
* `python3 scripts/bench-live-idle.py` samples main process CPU time and RSS for one minute. Run with comparable UI state and an idle Mac. It cannot verify the absence of interaction or account for helper processes or GPU work. `python3 scripts/bench-live-history.py` aggregates existing diagnostic stage timestamps without emitting event details. Historical samples may span versions, commands and different system states. They are descriptive, not a paired benchmark.

## Measurements on 17 December 2026

Both runs used the same 1,922 English inputs, including 1,419 positive commands and 503 that should defer. Each matcher processed 15,376 warm requests. The Swift regression run includes the post-holdout fix for web searches containing commands.

| Measure | Freefall 0.2.15 | Swift router |
| --- | ---: | ---: |
| Exact commands | 299 / 1,419 | 1,418 / 1,419 |
| Deferrals on negatives | 486 / 503 | 503 / 503 |
| Wrong command on positives | 15 | 0 |
| Inputs sent to the next tier | 1,591 (82.78%) | 53 (2.76%) |
| Initial clarification candidates | 0 | 451 |
| Combined score | 40.84% | 99.95% |
| First match after import, ms | 0.164 | 2.131 |
| Warm p50 / p95 / p99, ms | 0.0023 / 0.0051 / 0.0078 | 0.0093 / 0.0215 / 0.0509 |

The narrow Python matcher was faster in-process. Its separate import took 11.84 ms. The gain from the Swift route is broader coverage before making a planner connection or attempting a more expensive inference. The first parser categorized 97.24% of inputs as actions, controls or clarification candidates. Of those candidates, 132 were routed to the local model to answer a question. Including 51 screen-planner requests and one local plan, 184 of 1,922 led to model paths. The remaining 1,738 (90.43%) avoided inference at the first decision. These figures describe an authorized local Drive session with app audio off. They exclude retries and follow-up calls. The passive route plus metadata test took 0.0098 / 0.0131 / 0.0210 ms warm across 600 requests. First observed frontmost identity and bundle resolution took 0.395 and 1.819 ms respectively.

The first frozen blind split scored 487 / 488 with one wrong action. The initial router interpreted a conjunction inside a search as an additional window operation. A subsequent routing fix defers that ambiguity, so the full regression run above includes one false rejection and no wrong actions. Repeated tests against these same cases are regression checks. The separate safety probes can be run with `scripts/bench-live-safety.sh`. Those checks only use synthetic inputs and disposable files. They exercise parsing, authorization and checkpoint validation independent of the UI.

## Opt-in local speech benchmark

Run `python3 -B scripts/bench-live-voice.py > .build/bench-voice.json` from an existing Apple silicon Sidekick release checkout on macOS 26. It needs the installed Samantha voice, the local Parakeet V3 cache and the previously built FluidAudio objects. It skips with a nonzero exit code when prerequisites are unavailable. No package manager, downloads, microphone, playback, user audio, saved transcripts, planner or command executor are used.

The standalone executable generates 24 fixed phrases at 160 and 205 words per minute via `/usr/bin/say -o`. The WAV files are 16 kHz mono, read into memory and removed. Two seconds of quiet are appended before the app's normal silence trim. The first clip is decoded separately to measure first-use costs, followed by all 48 clips. The outputs contain counts, timing statistics and zero-based fixture numbers from `Tests/LiveVoiceBenchmark.swift`. A wrong immediate action or text-only mismatch returns a nonzero status after writing the report.

* Compare `exactWords` to `examples` for exact case- and punctuation-normalized recognition. Divide `wordEdits` by `referenceWords` for corpus word error rate. Hesitations count in this raw transcription score. The decision score uses the same filler removal as an unedited Live turn.
* `exactCommand` counts exact positive matches including the target, parameter and control. `deferredNegative` counts negatives that yield no immediate command. A deferral to the planner is recorded without starting it. Wrong actions and misses are kept separate.
* `endpointTriggered` runs the unassisted Live endpoint detector on 20 ms blocks of the same fixture. `endpointAndRoute` counts both an endpoint and the expected route. This separate simulation does not gate the clips used to measure recognition. Apple Speech final cues and real microphone noise are absent.
* `warmMS` lists nearest-rank p50, p95 and p99 for each stage. The total includes audio trimming, Parakeet, cleanup and intent matching. It excludes synthesis, WAV file access, speaking time, end-of-speech waiting, application dispatch and verification. A process-local cold measurement can benefit from macOS system caches. The two rates of a single synthetic voice characterize this fixture only.

### Speech measurements on 17 December 2026

All 48 clean synthetic clips matched the normalized reference words (0 edits over 168 words). The router matched 40/40 commands and deferred 8/8 negatives with no planner handoffs. All 48 crossed the separate simulated endpoint threshold. The local model took 15.615 seconds to prepare in this process, followed by 60.74 ms for the first clip. The cold load dominates the first-use latency and may vary with Core ML caches.

| Warm stage in milliseconds | p50 | p95 | p99 |
| --- | ---: | ---: | ---: |
| Parakeet decode | 33.40 | 60.10 | 79.30 |
| Intent routing | 0.035 | 0.083 | 0.145 |
| Trim through routing | 33.44 | 60.18 | 79.41 |
