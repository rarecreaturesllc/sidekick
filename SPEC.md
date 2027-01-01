# Sidekick for macOS

Product specification · Local beta 0.2.35 · 17 December 2026

## Installation and local Live

- Ship a branded disk image with one installer. Verify, install and launch in the correct input-method location automatically. Check that the running process matches the signed payload, including when macOS relaunches an old process during installation. Preserve existing user data and refuse unknown replacements. Never require a shell or manual file management.
- Start the resumable guide with the recommended local Live model and a visible Dictation only button. Dictation only skips the Live download, speech qualification and screen permissions. Offer Add Live later. Guide microphone, text input, shortcut recovery and, for Live, screen visibility, password masking and Drive stop permissions. Explain each request before invoking macOS. Link to the correct settings page, recheck status, and allow skipping. Dictation works independently. A permission grant never starts a session.
- Qualify installed audio-capable models on device using three fixed synthesized English clips, exact word and final punctuation checks, the 180 ms warmed Return deadline, streaming Apple Speech preview and Metal memory headroom for concurrent planning. Use the same approved engine in both modes. The check establishes readiness for these clips only. Recheck after a model revision, OS, hardware or app build change.
- Offer a Parakeet V3 download only for Dictation only or if the selected Live model lacks audio input or fails qualification. Reuse existing compatible files. Never download either model without a click.
- Read hardware locally. Use chip, unified memory, Metal working-set budget and GPU cores to recommend a 4-bit MLX download. The M6 with 32 GB gets Gemma 4 26B MoE. The top tier requires 32 GB, 20 GB of Metal budget and at least 10 GPU cores when known. E4B needs 16 GB and 9 GB of Metal budget. E2B needs 8 GB and 5 GB of budget. Show lighter choices. Treat thresholds as estimates until measured on target Macs.
- Install only on request, check free space, resume partial downloads, verify pinned hashes, and publish complete snapshots atomically. Bundle the runtime. Keep inference local by default. Hosted providers require explicit opt-in on each launch, a provider key (or, for ChatGPT, the user's own signed-in Codex CLI) and sharing consent. Never fail over to cloud.
- All models receive finalized local speech and screen context. The 26B model has no audio encoder. For native image and app sound together, offer E4B or E2B. App audio is off by default. Limit audio to the selected application when specified, exclude Sidekick, label the scope, and stop capture with the session. Never treat app sound as authorization.
- Release checks include a clean account, permission refusal and relaunch, interrupted downloads, offline inference with actual weights, screen and audio isolation, Drive emergency stop, signed upgrades and notarization.

## Distribution

Sign the application, bundled runtimes, frameworks, launcher, uninstallers and installer with Developer ID Application, hardened runtime and secure timestamps. Sign the disk image. Submit the app, installer and DMG to Apple and attach the accepted tickets to each distribution layer. Check the final read-only mounted image with Gatekeeper and validate the signed payload and its installation hash. Keep normal macOS launch and privacy consent dialogs intact.

## Removal and app discovery

Install a launcher in the user’s Applications folder. Preserve the input method’s canonical location. Include Uninstall Sidekick.app under Contents/Helpers and sign the launcher and uninstaller with the same Apple team for Peel. Keep the uninstall action out of Sidekick’s interface. Launching the external helper must open an explicit confirmation. Cancel by default. Refuse active sessions, unverified installs and links. Disable the Sidekick input source and login item before quitting. Wait for exit, then move verified components, transcripts, models, temporary audio, planner files, caches and receipts to Trash. Reset only Sidekick preference domains. Preserve unrelated files, Yappy and shared model caches. New Parakeet downloads belong under Sidekick’s own model directory. Verify in a temporary home with unrelated files and hostile links.

## Two modes

| Mode | What happens when I speak? | Desktop UI |
| --- | --- | --- |
| **Dictation** | My words become text at the cursor. | The companion, draggable editable recorder and dictation settings. |
| **Live** | Sidekick can talk with me, understand my screen and act on my requests. | The anchored companion, status controls and click feedback. |

For example, saying “Click Save” in Dictation enters those words, subject to normal transcription punctuation. In Live, Sidekick can click Save and show a ping. A partial transcript never triggers a click.

### Switching modes

Use one companion with a single, always-available Dictation / Live switch beside the companion. One click selects the mode without opening Settings or relaunching. Keep the companion, editable recorder, layout and saved positions consistent. Use the character theme for the Dictation label and recorder controls. Use a contrasting Live accent for each theme. Pair Ocean Blue with orange, Mint with rose, Tangerine with blue and Violet with lime. Apply it to the mode label, waveform, confirmation controls and screen sharing indicator. Pair the accent with a text label so mode is clear without color. Keep mode identification visible through listening, working and completion.

The user chooses the mode. Never infer intent from speech, the foreground app or a failed insertion. In Dictation, preserve Yappy’s exact text-entry workflow. In Live, speech goes to the assistant for conversation and screen control. Selecting the other mode never sends a draft or executes a command.

Keep idle switching immediate once permissions are set up. The dedicated Dictation shortcut always invokes Dictation. Only one mode owns the microphone at a time. Finish or cancel the current turn before switching. Stop Live screen access and pending actions before entering Dictation. Keep unfinished text recoverable in its original mode. Ignore late results from the previous session.

## Dictation · Yappy feature parity

Use [rarecreaturesllc/yappy at 445b42a](https://github.com/rarecreaturesllc/yappy/tree/445b42aeeb118299861ed8424ef28e410a4d380d) as the initial source baseline (v0.5.7, Apple silicon, macOS 26+). **Preserve every Yappy dictation feature, setting and default within Sidekick.** Sidekick adds shared filler-word removal after recognition. The checklist below does not limit parity. The pinned implementation governs details omitted here. Review later upstream changes before advancing the pin.

Import the original Swift, Objective-C input bridge, recorder and settings components, dependencies and notices directly from the repository. Keep upstream files unchanged wherever possible. Put Sidekick wiring in adapters. Limit any required differences to integration such as app identity, packaging, input-source registration, permissions, lifecycle, routing, shared speech access and update ownership. Document each difference against the pin. Preserve signed update checks without installing a standalone Yappy build over Sidekick.

Sidekick owns the app identity. Reuse Yappy’s clean layout, interaction details, accessibility and recovery behavior. The Yappy name, dog mascot, artwork and exact palette are reference material, not requirements. Use one companion for both Dictation and Live. “Live text” is a speech preview available in both modes.

### Shared recorder and settings

Right-click the companion to show Settings, Orb and Pip with the current character checked.

When the gate asks about a low-risk plain Return solely because the focus report is missing, recheck the frontmost app and its current field. Allow recognized search and browser address fields and routine Spotify or Apple Music selections, including when those media apps expose no focused element. Recheck the target and focus right before every Return. Keep Dictation separate.

Live never asks to confirm an action the user requested. In Drive, a step the safety gate asks about runs without a prompt when it is an ordinary step of the task, after a recheck of the target. System Settings is driven like any other app, by native steps and the planner. Passwords, Keychain Access and system security prompts are excluded from both. Close, quit, delete and send run only when the user's own request names them (one verb table in LiveIntent.swift). Otherwise, refuse the step, end the task and say what was not done and what to say. Never allow purchases, payments or credentials, even when asked. When unsure, refuse and report instead of asking. Stop on steps whose typed text the gate cannot check. In Background, stop at any step the gate asks about. Before closing a window, saving, renaming or creating a folder, show a 1.5-second notice that "stop" or Esc cancels. Keep the start-of-Live consent, trusted project code review, objective reviews and MCP lookup approval.

Live defaults to Drive and requires explicit consent and macOS permissions. Listen continuously through planning and execution. Separate utterances on pauses and queue up to eight follow-ups in order. A finished utterance that refers to the running planner task becomes part of that task's request; one the task could no longer take is queued as its own. Keep recent requests and outcomes in memory only, for at most 30 minutes, and clear them on Stop. Clear pending actions on failure or stop. End capture on pause, stop, sleep, permission loss or switch to Dictation. Keep controls reachable on hover.

Both modes use the same speech implementation and core speech preferences. Offer the same movable transcript box in Live, independently of the companion. Drag its header or waveform during recording without stealing focus from the destination. Remember relative placement on the display under the pointer. Clicking the words enters editing without stopping the microphone. Support selection, Backspace, replacement, manual typing and ⌘A then Delete. Preserve edits as speech continues and through final recognition. Never act on an unfinished edit. Hide live text retains the timer and waveform.

Dictation targets a text field. Live targets the conversation. Keep native insertion, Submit on Return, Dictation history and the Dictation shortcut scoped to Dictation. Live must never pass a conversational Return through to another app.

### Finishing Dictation

| Input | Result |
| --- | --- |
| ⌥ Space again in Toggle mode, configured shortcut finish, release in Hold mode or checkmark | Insert only, even when Submit on Return is enabled. |
| Return or keypad Enter with Submit on Return off (default) | Insert only. |
| Return or keypad Enter with submission enabled, filled paper plane and verified insertion | Insert and let the field handle that same key. This can send the entire draft in chat or start a new line in a document. |
| Browser, click into preview even without edits, connecting (outlined plane), no plane or slow finalization | Disable submission for that attempt. Withhold Return if verification fails. Retain the transcript for recovery if insertion cannot be confirmed. |
| Escape or discard | Cancel without insertion or submission. |

### Parity checklist

- **Setup and controls.** Preserve model download and progress, microphone onboarding, automatic input-source enablement, direct typing permission guidance and sample insertion without history. Keep the Dictation, Insertion, History and Settings pages. Preserve the audio-reactive menu bar indicator, Reduce Motion behavior, window toggle, context menu and manual start.
- **Shortcuts.** Default to ⌥ Space with ⇧⌥ Space and ⌃⌥ Space alternatives. Preserve registration, conflict handling and rollback. Keep Toggle by default, Hold, Auto with the 300 ms threshold, queued starts during finalization, Escape cancellation and the five-minute recording limit.
- **Recorder.** Preserve the timer, waveform, editable preview, checkmark, discard, optional stop sound, top/bottom placement and draggable recorder with relative position on the pointer’s display. Keep selection, replacement, deletion and fresh speech segments after corrections. Preserve edits through finalization. Finishing an empty draft saves and inserts nothing. Hide live text skips preview recognition while retaining the timer and waveform.
- **Text only.** No assistant interpretation, paraphrasing, screen capture or desktop control. Native dictation requires no Live permissions or account. Direct typing uses the same macOS Accessibility permission as Live, without starting screen sharing. Preserve normal recognition punctuation. Keep audio in memory and transcription on device.
- **Insertion.** Use Yappy’s InputMethodKit path, target validation, connection reuse, keyboard restoration, adjacent spacing, Unicode handling and exact selection replacement. Respect focus changes. Keep native insertion free of simulated keystrokes and paste. Preserve automatic reconnection, uncertain-delivery guidance, Retry, explicit Copy, six-dot text drag and dismissal. Avoid duplicate delivery. Only explicit Copy replaces clipboard contents.
- **Direct typing.** Try native input on installation and verify the enabled source independently of the API result. If unavailable, offer the system Accessibility permission on the voice page. Avoid any requirement to search for a keyboard or sign out. Support one direct write at a verified, empty selection in an editable field. Never retry an ambiguous write automatically. Preserve the draft for explicit recovery in unsupported apps. For ChatGPT use Unicode events addressed to the focused process and verify caret progress. Allow opt-in direct Return only after verifying the same editor, inserted text and final caret.
- **Return.** Return, keypad Enter, the shortcut and checkmark retain upstream behavior. Submit on Return stays off by default. Preserve the opt-in paper-plane readiness states and verified native Return handling. Browsers, edited previews, checkmark and shortcut remain insert-only. Withhold Return on timeout. Submission is the editor’s response to the user’s keypress.
- **History.** Preserve local sandboxed transcripts, search with ⌘F, expansion, reuse, copy, individual deletion and immediate Delete All including filtered results. Keep Off, 1 day (default), 2 days, 7 days and Forever. Preserve expiry, immediate pruning and clearing when disabled. Never mix Live conversations into this history.
- **Preferences.** Preserve System, Light and Dark, launch at login, startup window, automatic and manual update checks, all recorder settings and upstream defaults.

Behavior and layout references from the reviewed revision · [Home](https://github.com/rarecreaturesllc/yappy/blob/445b42aeeb118299861ed8424ef28e410a4d380d/docs/yappy.png) · [Recorder](https://github.com/rarecreaturesllc/yappy/blob/445b42aeeb118299861ed8424ef28e410a4d380d/docs/live.png) · [Insertion](https://github.com/rarecreaturesllc/yappy/blob/445b42aeeb118299861ed8424ef28e410a4d380d/docs/insertion.png) · [History](https://github.com/rarecreaturesllc/yappy/blob/445b42aeeb118299861ed8424ef28e410a4d380d/docs/history.png) · [Settings](https://github.com/rarecreaturesllc/yappy/blob/445b42aeeb118299861ed8424ef28e410a4d380d/docs/settings.png)

## Shared speech for Dictation and Live

Reuse [Speech.swift](https://github.com/rarecreaturesllc/yappy/blob/445b42aeeb118299861ed8424ef28e410a4d380d/Sources/Speech.swift) and [Session.swift](https://github.com/rarecreaturesllc/yappy/blob/445b42aeeb118299861ed8424ef28e410a4d380d/Sources/Session.swift) through one shared speech service. Keep the original [dependency pins](https://github.com/rarecreaturesllc/yappy/blob/445b42aeeb118299861ed8424ef28e410a4d380d/Package.swift). Avoid separate recognizers, downloads or model caches per mode.

1. Share microphone setup, capture, level metering, sample conversion, speech trimming, short-clip padding, cancellation and error handling. Warming the model never activates the mic.
2. Use Yappy’s on-device US English Apple SpeechAnalyzer preview path for responsive partial text. Carry over asset selection, preview visibility, live corrections and segment boundaries. Drive the waveform in the transcription bar from actual microphone levels in both modes.
3. Finalize each utterance locally with the qualified MLX speech worker or Parakeet V3 via FluidAudio. Preserve download progress, local cache, launch warm-up and five-minute idle unload. Share Yappy’s completed Apple Speech fallback and audio replay behavior if the selected recognizer fails or returns empty. Never promote an incomplete preview to a finished turn.
4. Apply corrections once. Automatically remove clear spoken fillers such as “um” and “uh” on device in both modes, including fallback transcripts. Clean only recognized speech at finalization. Preserve manual edits, quoted words and ambiguous or meaningful uses such as “I like it.” Repair spacing and punctuation affected by removal without rewriting the sentence.
5. Deliver a nonempty final result exactly once to the owning mode. Dictation uses Yappy’s native insertion and history. Live sends the turn to the conversation, without inserting it into the foreground field or submitting Return. Discarded, empty or stale turns trigger no action. If only fillers remain before cleanup, do not insert, submit, save history or send a Live turn.

Keep transcription local in both modes. Explain any separate Live sharing of conversation text or screen context before activation. Dictation must work independently when Live is unavailable or screen and control permissions are denied.

## Companion appearance

Offer exactly two characters and four shared color themes. Default to Orb in Ocean Blue and follow the system appearance.

| Character | Shape | Voice response |
| --- | --- | --- |
| Orb | Glass sphere | Waveform in the transcription bar |
| Pip | Miniature retro computer with a glowing display and block feet | Waveform in the transcription bar |

Choose **Ocean Blue**, **Mint**, **Tangerine** or **Violet** once for both characters. The theme colors the companion, Dictation waveform, working effects, settings and setup. Update the sidebar, backgrounds, selected buttons, switches, links and icons immediately. Adjust accent brightness for light and dark appearances and preserve warning colors. Switching characters retains the active theme. Changing themes preserves the character, animations and behavior. Keep mode accents on the labeled switch.

System, Light and Dark are independent appearance settings. Preserve character, theme and appearance across mode changes and relaunches.

## Menu bar

Show a 22-point template image that follows the selected character immediately, including during an active turn. Orb uses a round outline. Pip uses a screen with two feet. Both adapt to the system menu bar appearance. Blink briefly every four seconds at rest, react to microphone levels while listening, animate a three-dot wave while thinking and rotate three arcs while working. Keep the recording dot visible during actual capture. Reduce Motion freezes each expression. Preserve left-click settings and the right-click menu.

## Shared companion · Dictation and Live

Keep the same companion visible in both modes. Switching modes updates the label, accent and mode-specific controls in place without moving, hiding or duplicating the companion. The recorder and companion have independent saved positions.

In Dictation, show listening feedback during capture, transcription progress during finalization and insertion or recovery status afterward. Keep the editable recorder and insertion controls available. The companion never enables screen capture, assistant interpretation or desktop actions in Dictation.

Live supports ongoing voice conversation, typed input, screen-aware assistance and requested desktop actions in the style of Skydive and Freefall. Show microphone, screen access and task state distinctly. Provide mute, pause, stop and end-session controls. Ending Live releases capture and stops further actions.

- **Position.** The companion starts beneath the notch, or at top center on a display without one. Drag to reposition it. Remember the location across sessions, keep it reachable after display changes and use Option-double-click to reset. Double-click to flag an issue. Its position is independent of Sidekick’s recorder. Only user repositioning moves it during a task.
- **Size.** In both modes, drag the upper-right handle on Orb or Pip inward to shrink or outward to enlarge. Reveal only the upper-right handle on hover. Dragging the body still moves the companion. Keep proportions fixed, the opposite corner anchored and the companion within the visible desktop. Scale the character and effects together while keeping text and controls readable. Preserve the chosen size across characters, themes, mode switches and relaunches. Option-double-click resets position only.
- **Idle.** Hide the controls until hover. Allow 550 ms to reach the controls from the character, then fade out over 210 ms. Cancel the fade on re-entry. Respect Reduce Motion. Keep a display badge visible if screen sharing continues. Use subtle breathing, occasional blinks and gentle eye tracking toward the mouse pointer. No camera tracking.
- **Listening.** Scale the Dictation transcript, Live pill and replies with Orb or Pip, keeping text legible at both size limits. Keep Dictation editable and independently draggable. Live shows a single waveform pill six points below the character. Show “Listening” on detected speech, then a short progress label such as “Thinking…” or “Opening Safari”. Use the actual command event and avoid echoing typed content, paths or URLs. Honor Reduce Motion. Keep the display indicator during screen sharing. At rest show only the waveform and “Listening”. Replace the label briefly with action progress. Expand the same pill on hover to reveal the Live selector, sharing indicator, pause and stop. Keep controls accessible with VoiceOver and honor Reduce Motion. Keep routine action logs out of reply cards. Hovering the character must never expose a second control panel during capture. Click the waveform or progress to expand the editable transcript and collapse after the turn. Preserve Hide live text. Neither character has listening rings or side marks.
- **Live Quick Commands.** Route final speech and typed commands through the same parser. Handle Stop, Cancel, Pause, Wait and Resume immediately. Prefer exact app and field identities, native actions and verified shortcuts for routine requests. Never turn partial speech, quoted examples, negation or an ambiguous target into an action.
- **Verification.** Verify the expected app, window, field, selection and outcome again at the point where each matters. Confirm web controls in the owning browser window, including WebKit child processes. A posted event is distinct from an observed result. Never replay an unconfirmed click, insertion or send. Report an unfinished or exhausted planner as incomplete.
- **Extended tasks.** In Live settings, review a timed natural-language goal, a list of steps or a saved plan. Keep the action list, target applications, restrictions, optional repeat interval and deadline visible before allowing work. Accept proposed local model steps only if the native parser can validate them. Keep Dictation separate. A check may inspect local resources and the specified app without starting a queue. A delivery test requires its own explicit confirmation and sends at most one identifiable message to the displayed destination.
- **Delivery checks.** Report route matches and unique project-specific new-chat controls separately. Distinguish a busy chat, an unreadable editor, a placeholder, actual draft text and attachments. Use only fixed categories and counts for diagnostics. A reviewed single-message test may use an already focused, verified new chat in the specified destination. If the prompt disappears while typing, recheck the same editor, parent controls, project, focus and exact text. Preserve drafts and verify the resulting ticket and distinct conversation. Checking destinations alone never proves delivery.
- **Unsent test drafts.** If the app confirms a control check stopped before any submission, offer a separate review of the same exact test in the same project. Preserve the original receipt. Recheck the ticket, draft, caret, window and controls before dispatch. Never clear, retype or repeat an uncertain message. Choose a single submission method. A recognized chat editor with an enabled Send button that offers no press action may use a verified Return. Never send a key after attempting a button press.
- **Continuity.** Persist a private, authenticated checkpoint before each effect and after the observation. Hold one execution lease. On recovery require fresh approval for the remaining time, corroborate pending results and block dependent steps when the prior outcome is uncertain. A local plan supplies schedule, instructions, pass priorities, evidence requirements and destination bindings. Keep project names, repository contents, account and dates out of the execution engine.
- **Interrupted checks.** Let a slow file or permission request wait for at most ten seconds during plan inspection. Cancel promptly and ignore late results. Leave the response to macOS permission dialogs to the user.
- **Focus and session controls.** After a review, let the settings window relinquish focus before selecting the approved app. Confirm the owning process and window before typing. Keep End session available as long as the microphone is listening, including between requests.
- **Stopping safely.** Double Escape must stop Drive while waiting or between turns and discard queued commands. Suspend voice-driven work if microphone access fails or secure input takes over. To resume, verify the next eligible action against its own app. Let the user end a saved task explicitly and keep the report, the original checkpoint and any unresolved ticket.
- **Evidence.** Require the receipt, passing log and tested revision to agree before marking a project ready. Verify the entire revision again during handoff. Conflicting, stale, skipped or missing checks need review.
- **Local checks.** Explain when a visual check requires the approved window to be in front. Count visual calls, cached image decisions, time and observed model memory. Discard the cached decision at the end of the task. Verify the exact loaded address using the visible top-level page after a browser navigation.
- **Conversation work.** Verify the authorized app, selected project, exact conversation, blank editor and matching submission control. Verify all inserted text. Require an exact ticket on the final assistant line, an idle app and matching local evidence for the corresponding assignment and revision. A user echo, elapsed timer or disappearing spinner is insufficient. Avoid duplicate submissions across restarts. Never approve a security prompt or select a different destination to make progress.
- **Destination checks.** A typed check from idle Live settings must preserve local Drive permissions and scope without starting the microphone or requiring a downloaded model. Report route matches separately from delivery. Ask before sending the single test message in a new conversation. Identify a unique selectable conversation after the matching reply. If a multi-project task loses that identity, pause and retain the ticket for recovery. An editor that loses its welcome heading while typing must still match the exact original project, pane, field and text.
- **Reporting and control.** Keep task state and diagnostics local. Show current progress and time remaining. Use adaptive waits without repeated model calls. Observe stop, double Escape, changing permissions and lock or sleep. The user's own typing and clicking is not a stop: wait for them to pause before acting. Reconcile each project checkpoint against its local checkout. Preserve interrupted work, group the handoff by review status, and report missing usage data explicitly. Never publish a local result automatically.
- **Thinking.** Glance upward with a soft violet shimmer.
- **Working.** Rotate three theme-colored arcs around the stationary companion. In Live only, aim the eyes toward the target. Replace Listening in the same compact pill with a short, silent action label such as “Opening Safari”, “Focusing Search”, “Clicking Next” or “Checking reply”. Keep the final label visible for about a second, then resume Listening or fade out when idle. A new action replaces the old label immediately. Keep speech, drafts, filenames, URLs, prompts and raw action traces out of these labels. Reading assistant answers aloud is a separate opt-in setting. A typed check without a microphone shows just the compact text, with no microphone or waveform.
- **Visible clicks.** In Live Drive, move the actual macOS pointer smoothly to the verified control. Use a short 100–200 ms glide for ordinary distances. Check the target and pointer again before acting. Yield to physical input: abandon a gesture the user interrupts, release held keys and buttons, and act again only after they pause, on a frame newer than their input. Stop on cancellation, loss of focus or a changed target. Keep one activation per click and draw a click-through ring in the current Live accent at the point. Support screens to either side and above the main display. Reduce Motion uses immediate placement and a stationary ring. Keyboard shortcuts, app launches and read-only checks do not invent clicks. Dictation, Background and Simulate never take the pointer. Keep Orb or Pip anchored, with no extra cursor or trail.
- **Rechecking delivery.** If the original test is open, Check may inspect the existing ticket against its local receipt without activating, navigating or submitting anything. Require the exact test, separate reply, corroborating project and speaker evidence, and two stable observations. Report missing thread identity separately. Never turn a recheck into authorization to send or start work.
- **Paused and done.** Amber pause indicator while paused. Brief green success feedback and happy eyes after verified completion, then idle. Show failures distinctly. Respect Reduce Motion with static state cues.

## Replacing the standalone Yappy app

Sidekick absorbs all Yappy functionality and owns installation, input-source registration, settings and updates. Neither mode may require a separate Yappy installation or process.

Keep Yappy intact until the integration passes the checks below. Verify Sidekick on a Mac without Yappy installed. For existing users, preserve preferences and unexpired local history under the existing retention policy. Keep existing Sidekick data and its original expiration dates. Omit the standalone app importer. Verify native insertion with Yappy stopped before removal. Only then uninstall the standalone Yappy app and retire its obsolete registrations without disrupting Sidekick or the user’s keyboard. Recheck dictation after removal. This applies to the installed app only, leaving the source repository intact.

## Integration acceptance

- In Dictation and Live, verify that Orb and Pip show listening feedback only in the transcription bar. Confirm working arcs and Live click pings still appear during actions.

- Resize Orb and Pip in both directions during listening and working. Verify body dragging only moves, upper-right grip dragging only resizes, and size persists after switching modes and relaunching.

- Preview all 8 character and theme combinations in Light and Dark at desktop size. Verify eye tracking, readable mode labels, contrast and preserved preferences.

- Drag the companion in Dictation, switch to Live and back, then relaunch. Verify one companion at the saved position throughout, with the correct mode and controls. Moving the recorder must leave the companion in place.

- Compare a pinned Yappy build and Sidekick Dictation side by side in both appearances. Compare behavior and settings while allowing Sidekick branding. Exercise setup, editing during speech, hidden preview, shortcuts, Return safeguards, retry, history and preferences. Run [upstream checks](https://github.com/rarecreaturesllc/yappy/blob/445b42aeeb118299861ed8424ef28e410a4d380d/check.sh) and [cross-app release checks](https://github.com/rarecreaturesllc/yappy/blob/445b42aeeb118299861ed8424ef28e410a4d380d/docs/RELEASING.md) against the integration.
- In each mode, drag the recorder while speaking, replace a phrase, then continue speaking. Verify the correction survives exactly once and the recorder reopens at its saved relative position. In Dictation, exercise every finish path above with an existing draft, including clicking into the preview without changing it.
- In both modes verify “Um, I like the blue one” becomes “I like the blue one”, a manually typed “um” survives, and filler-only speech produces no output even with Submit on Return enabled.
- Test identical speech clips through both modes, including short audio, corrections, silence, unavailable preview and Parakeet failure. Verify one model download, equivalent recognition and independent destinations.
- Say “Click Save” in both modes. Verify text-only delivery in Dictation, and a stationary companion with a single target ping for a successful Live click. Repeat after dragging the companion and relaunching.
- Switch modes during capture, finalization and insertion recovery. Verify no lost draft, leaked screen capture, double microphone capture, unintended submission or action from a stale result.

Preserve Yappy’s Dictation behavior when changing Live activation, turn boundaries, providers or action approvals.

## Beta diagnostics

- Record per-task events locally for 24 hours in Dictation and Live. Carry the same identifier across speech recognition, Live planning, control and completion. Show simulated actions and planner-reported completion distinctly. Record setup, voice checks and downloads.
- Double-click Orb or Pip, use ⌘⇧F12 where available, or select Report an Issue from the status menu. Keep the previous Live task as the target while hands-free listening restarts. Show an amber acknowledgement with optional categories. Allow retroactive flags, notes and deletion in Diagnostics.
- Separate user reports from suspected failures. Look for repeats within 90 seconds, transcript corrections, cancellations, a first ⌘Z within five seconds of insertion when permitted, action loops, errors, timeouts and unfinished tasks on relaunch. A planner success cannot establish that the user got the desired result.
- Retain confirmed reports until removed. Leave request text off by default. Export the retained records and system context in a local ZIP on request. Never upload automatically. Remove the private diagnostics directory during uninstall.
