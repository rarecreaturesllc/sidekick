# Building Sidekick

## Local development and checks

Use Xcode 26 or newer with Swift 6.2+, the macOS SDK, uv and a graphical login. The first build downloads pinned Swift packages, a relocatable Python runtime and hash-locked dependencies.

```sh
./check.sh
./scripts/installer.sh
./scripts/dmg.sh
```

Use TEST_PARAKEET=1 ./check.sh to additionally test a locally cached Parakeet V3 model with synthesized speech. Run swift test --package-path Freefall/app --filter FreefallCoreTests for the upstream core tests. The development executable can use a local environment created with uv venv --python 3.13 Freefall/.venv and uv pip install --python Freefall/.venv/bin/python -e Freefall. The packaged app includes its own runtime.

The automated checks exercise isolated input clients, synthetic audio, idle controls, draft preservation, and an offline planner session. They do not establish real cross-application compatibility. Verify input registration, normal and modified Return, drag and resize, recovery and both modes across your actual apps. Verify sharing boundaries and cancellation with a non-sensitive test document. The installer accepts the recognized previous build or a matching installation receipt. It refuses unknown copies. The MLX tests use synthetic input and mock generation. Verify full-model inference and approved app sound capture before release.

### Live performance checks

After building, run the following checks with an installed model directory. The window check needs Screen Recording permission and displays a temporary test window. It captures only that window with a synthetic mask. It measures changes through the capture, text recognition and model pipelines. It does not measure microphone latency, speech playback or Accessibility-based password detection.

```sh
./scripts/test-live-properties.sh
./scripts/test-live-reason.sh --model "$MODEL_DIR"
./scripts/test-live-window.sh "$MODEL_DIR"
SIDEKICK_WINDOW_FIXTURE=1 swift test --package-path Freefall/app --filter Observation
```

In Live diagnostics, compare frame age, screen wait, first visible response and total latency separately. The first visible timing starts at request submission and ends when the answer is published to the UI.

### What the model processes may access

The local planner, question worker and speech worker start through `scripts/model-sandbox.sb`. macOS blocks their network access, child processes and access to your files. The planner can accept connections from this Mac. Sidekick does not start a local model if the limits cannot be applied. Cloud providers need the network and run without them. `./scripts/test-model-sandbox.sh PATH/TO/Resources/brain` checks each limit against the bundled runtime.

## Distribution build

Run `./scripts/release.sh` on a Mac with an authorized Developer ID Application identity and Apple notarization credentials. This explicitly submits the signed app archive, installer archive and disk image to Apple. It does not publish the release. With multiple identities, set `SIDEKICK_SIGN_ID` to the certificate fingerprint. Set `SIDEKICK_NOTARY_PROFILE` to a notarytool Keychain profile or supply `ASC_KEY_PATH`, `ASC_KEY_ID` and `ASC_ISSUER_ID` through your environment. Keep keys outside the repository.

The script signs nested binaries before their enclosing apps with hardened runtime and secure timestamps. It tests the signed local inference runtime and attaches notarization tickets to the apps before packaging. It verifies Gatekeeper acceptance, the mounted installer, extracted apps and ticket validity before replacing `dist/Sidekick.dmg`. Submission receipts are stored under `.build/notary`. Distribute the final DMG and its matching SHA-256 checksum. Loose build directories may acquire Finder metadata through file synchronization.

For Sparkle, publish the final stapled `.build/Sidekick.zip` alongside the DMG on the matching GitHub release. Generate the [appcast](../appcast.xml) with Sparkle’s `generate_appcast` using the Keychain account `com.rarecreaturesllc.inputmethod.sidekick` and the versioned release download URL. Verify the enclosure signature against `SUPublicEDKey` and check the public download before pushing the feed to main. Keep the signing key in Keychain.

Before shipping the first in-place upgrade from 0.2.36, test that the upgraded app refreshes its installation receipt and that the separate launcher, reinstall and uninstall paths still work. The DMG installer records both code hashes. Sparkle replaces only the input method bundle.

## Sources

- [Yappy 0.5.7](https://github.com/rarecreaturesllc/yappy/tree/445b42aeeb118299861ed8424ef28e410a4d380d) provides speech, dictation, native insertion, history and settings. Sidekick adds mode routing, companion UI, local cleanup, integration tests and packaging. This integration is based on the supplied repository.
- [Freefall](https://github.com/walidboulanouar/freefall/tree/301ada2acee930cbfc0c39f4c65ed1cbb7081da7) provides the Python planner, FreefallCore and FreefallClient. Sidekick uses its text-turn protocol instead of streaming raw microphone audio. Changes in ClientSession expose approvals and emergency stop to the host and isolate Demo from accessibility context. See [the MIT license](../Freefall/LICENSE).
- The bundle includes acknowledgments for Handy, Sparkle, FluidAudio and Freefall. Sidekick runs outside the macOS App Sandbox for desktop control. The original Yappy app is unchanged.

For a local Peel-compatible build, set SIDEKICK_HELPER_SIGN_ID to your authorized Apple Development signing identity’s SHA-1 fingerprint before running the build. The launcher and embedded uninstaller must carry matching team signatures for Peel to offer to open it. Without that setting, local builds use ad-hoc signatures. See [Peel 1.4.1 vendor removal checks](https://github.com/TuguiDragos/Peel/blob/v1.4.1/Packages/PeelCore/Sources/PeelCore/Removal/VendorRemoval.swift).

The installer script verifies the application from the archive in a temporary directory. Use the DMG when transferring builds through iCloud Drive or another file provider. Some providers add Finder metadata to app directories that can break a strict signature check. The test for spoken replies also handles the single-frame end marker emitted by macOS speech synthesis.
