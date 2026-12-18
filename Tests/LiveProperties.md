# Offline Live regression properties

Run `bash scripts/test-live-properties.sh` from the Sidekick root on macOS with Xcode and Python 3.9 or later. When Z3 is on the path, the command also checks the action-chain model in `Tests/LiveDriveInvariants.smt2`. It reports a skip if the solver is absent.

| Suite | Decision under test | Test boundary |
| --- | --- | --- |
| Dispatch | Fresh spoken choices, frontmost process identity and receipt history before edits | Synthetic foreground and native receipts |
| Grammar | Similar-sounding labels, request withdrawal and literal draft bytes | Spoken and typed transcripts |
| Display | Capture callback owner, display layout, sample time, invalid status and row storage | No real pixels read |
| Lifecycle | Model readiness, voice startup, replacement panels and recording time | Main-thread callbacks are driven explicitly |
| Sound | Application selection, clip lifetime and reply ownership | In-memory process and file doubles |
| Speech | Queue capacity, lost permission, supersession, negation and short controls | Scripted decoder output |
| Startup | Stop during enumeration, retry, registration and late stream launch | Simulated framework callbacks |
| Engine | Wait boundaries and authenticated recovery views | Private temporary files and a virtual clock |
| Executor | Held-key ownership, motion cancellation and focus loss between text chunks | Recording poster |

The Python fixtures compile the relevant Swift sections from this checkout with isolated dependencies. If a section moves, check the extraction boundaries against the new production code. A compiler or extraction error is a test infrastructure failure until a behavioral counterexample is demonstrated.

The symbolic model assumes serialized receipts and correctly classified action risks. Its induction step connects the stored verification flag to the number of unresolved dispatches. The two satisfiable examples demonstrate the old last-result rule and a focus change after the final observation. Physical microphone timing, compositor behavior and operating system delivery are outside these checks.
