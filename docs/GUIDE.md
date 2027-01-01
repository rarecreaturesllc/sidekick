# Sidekick guide

Everything the app does, in detail. For a quick start, see the [README](../README.md).

## Set up

1. Quit any other dictation app using the same shortcut.
2. Open **Sidekick.dmg**, double-click **Install Sidekick**, then click **Install Sidekick**. The installer checks the package, adds a launcher to your Applications folder, places the input method in your account and opens Sidekick. The distribution build uses Developer ID signing and Apple notarization. macOS may ask you to confirm the first launch and grant access to features you choose. If you have 0.2.35 or earlier, install this DMG once to enable Sparkle. Starting with 0.2.36, Sidekick checks for updates automatically by default and asks before installing. You can also choose **Check for Updates…** from the menu bar.
3. **Local model** comes first. Choose the recommended model or a lighter option and click Download. Sidekick verifies the files and checks speech support on this Mac. Downloads can resume after a restart. Alternatively, click **Dictation only** to skip both the Live download and screen permissions.
4. In **Voice & typing**, allow the microphone. Sidekick tries to enable native typing automatically. If Text input shows **Allow**, click it and approve Sidekick in the macOS permission pane. Keep your usual keyboard selected. If your Live model passes the speech check, there is no extra speech download. For Dictation only, Gemma 4 26B, or a model that cannot pass the check, Sidekick uses Parakeet V3. It reuses compatible cached files and offers Download when needed. Keep your normal keyboard selected. If macOS needs manual input source approval, open Keyboard settings from the guide. You may need to sign out and back in.
5. For Live, review **Screen access**. Only grant the access you need. Reopen Sidekick after any restart prompt. Use **Setup guide** in the sidebar to add Live later or revisit setup.
6. Click the menu bar face to open settings. Under **Companion**, choose Orb or Pip and a color. Settings follows the same theme in System, Light and Dark appearances.

Changing Orb or Pip in **Companion** immediately changes the menu bar icon. It blinks at rest, reacts to speech during recording, shows three moving dots while thinking and rotating arcs while working. Reduce Motion keeps the icons still. The dot beside the face indicates recording.

Drag the character to move it or drag its upper-right dot to resize it. Double-click to flag an issue. Option-double-click to recenter. Hover over Orb or Pip to reveal the controls. Click the mode name to switch without opening Settings. Dictation follows the character color and Live uses the complementary accent. The controls fade out when you move away. A display badge indicates ongoing screen sharing. Finish or discard an active recording first. Switching back to Dictation ends Live screen sharing.

## Dictation

The speech check uses three fixed English sentences synthesized locally. It checks the installed Apple Speech preview, verifies each word and terminal punctuation mark, and checks warmed completion against the 180 ms Return deadline. It also reserves GPU memory for concurrent screen planning. This is a short readiness check. It cannot establish general accuracy equivalence with Parakeet for every voice or accent. No microphone access or cloud service is used during evaluation. A passing result is linked to the model revision, hardware, OS and app build.

A qualifying Gemma model processes final speech in an isolated local worker with no planner tools. The worker reads the same weights as Live. Each process uses its own memory. A completed Apple Speech transcript can recover a failed turn in either mode.

Focus a text field and press **⌥ Space**. Click the preview to correct words while speaking. Drag the waveform to move the recorder independently. Press **⌥ Space** again or click the checkmark to insert. Escape discards. **Submit on Return** is opt-in. When the paper plane is filled, Return can submit the whole draft in a compatible app. Browsers and edited previews stay insert-only. Check the destination before retrying a partial insertion.

When native input is unavailable, direct typing uses the same Accessibility permission as Live. On newer systems this may appear as **System & App Protection Override**. ChatGPT uses direct typing. Enable **Settings → Submit on Return** to send with Return when Sidekick can verify the destination, text and caret. **⌥ Space** always inserts only. Use a supported text field with a blinking cursor and no selected text. If an app cannot accept direct typing, Sidekick keeps your transcript available to drag or copy. Test it under **Insertion → Try sample text**.

## Live

Open **Live** in the sidebar and select **Demo** for a scripted, offline simulation. Enter a prompt and click Send. Demo uses blank frames and posts no input. For screen assistance, **On this Mac** runs Gemma directly in the bundled MLX runtime. An internet connection is required for initial downloads. Cloud providers are disabled on every launch. To use one, enable cloud providers, choose a provider, enter its key, and review sharing. **ChatGPT** needs no key: it plans with your own ChatGPT plan through the Codex CLI you signed in with, and your requests and screen go to OpenAI. Local failures never trigger a cloud fallback. Choose a target application to limit capture. Leaving the target blank shares the display. Review the disclosure before enabling sharing.

Sidekick selects from three pinned 4-bit MLX models using GPU and memory headroom. The recommendation is a hardware estimate. The M6 with 32 GB and a 12-core GPU defaults to [Gemma 4 26B A4B](https://huggingface.co/mlx-community/gemma-4-26b-a4b-it-4bit) at 15.4 GB. It understands screen images and transcribed requests. [E4B](https://huggingface.co/mlx-community/gemma-4-e4b-it-4bit) at 5.2 GB and [E2B](https://huggingface.co/mlx-community/gemma-4-e2b-it-4bit) at 3.6 GB also accept app sound. See [Google’s modality table](https://huggingface.co/google/gemma-4-26B-A4B-it) and [Gemma terms](https://ai.google.dev/gemma/terms).

**Include recent app audio** is optional and local to E4B and E2B. Audio capture starts on Send. A named app limits sound to that app. An empty target includes sound from all other apps. Live buffers up to ten seconds and passes each turn’s snapshot to the local model through a private temporary WAV file. Sidekick removes that file on normal completion or stop. A crash can leave a temporary file. Treat sound and screen content as untrusted.

- **Simulate** plans without acting. With a real provider, screen context still goes to the model.
- **Background** works in applications without taking over your pointer.
- **Drive** (default) operates the real keyboard and mouse. Press Escape twice to stop Drive.

Real screen sessions require Screen Recording and Accessibility (called System & App Protection Override on newer systems) for password masking. Drive also requires Input Monitoring. The selected provider receives finalized requests, screen images and accessibility context. Local transcription keeps microphone audio out of the planner. Screen sharing continues between turns until stopped. A display indicator shows when sharing is on.

With **On this Mac**, Live prepares the local model when listening starts on Macs with at least 16 GB of memory. Screen questions use the latest masked view, including follow-ups such as “What does this mean?” If a target app is selected, Live will refuse a missing view instead of sharing the whole display. With no target, the display follows the pointer when you interact. Pause or stop to clear the observation history.

Try “Read the text”, “What does this button say?” or “Read the top right corner”. Live uses local text recognition and focused controls when possible. Other questions stream a local model answer. When spoken replies are enabled, a new request can interrupt playback.

For “What just changed?”, Live compares the latest view with the preceding distinct view if both are available within five seconds. The two images stay in memory. Changes such as a pointer move can replace the earlier view. A capture interruption, monitor change or handoff to the action planner resets the comparison. Live can use one prior local question and answer for follow-ups for up to a minute. The answer currently displayed can remain visible longer.

Switch to **Live** and allow it once in Live settings. Sidekick listens continuously, including while an action runs. Pause between commands. Words about the running task change it ("make it red", "no, the second one", "also add the date"). Start with "after that" or "then" to line up something for later. Other follow-ups wait their turn. Sidekick remembers your last 12 requests for 30 minutes, in memory only, so "do the same for the other file" works. Stop clears them. If an action fails, repeat any queued instructions after checking the screen. Edited drafts require explicit confirmation. Sidekick runs the actions you name without asking again. It refuses to send, delete, discard or close anything you did not ask for, and it always refuses purchases, payments and passwords. Background noise and spoken replies can trigger the microphone. Pause or stop to end listening, or switch to Dictation. Resume manually after sleep.

Right-click Orb or Pip to open Settings or switch characters. Hover to reveal the Live controls.

## Screen details and checked steps

Try “Read the left sidebar” or “What’s in the center of my screen?” Sidekick crops a region from the current masked frame. For literal text, local OCR gets the first attempt. Regions are geometric estimates, so a sidebar may extend beyond the crop.

In **On this Mac** with **Drive** and app audio off, try “Verify Safari is running then verify within 12 seconds Safari window title contains Projects then scroll down”. Review the plan before starting. Each step waits for its prerequisite. Checks default to 30 seconds. You can also check a file with “Verify file /absolute/path/to/report.pdf”. Use only paths you want Sidekick to monitor.

Direct plans skip inference. To use a larger model for complex objective plans, select a smaller model and enable **Use a larger installed model for complex objective plans**. Sidekick picks the largest compatible model already installed. Model switching may add startup time. Screen answers continue using the selected model.

Diagnostics records step numbers, outcomes, timing and the inference path. If an approved edit or submission has no visible confirmation, check the app before trying again. For ordinary navigation, the planner can look for a different target.

## Dictation history

Local history defaults to one day. Change retention or clear transcripts in History. Speech audio is processed in memory. Filler cleanup runs on finalized text, preserving explicit edits and quoted words.

## Beta diagnostics

Double-click Orb or Pip, press **⌘⇧F12** when available, or right-click the menu bar icon and choose **Report an Issue…**. Choose an optional category in the amber confirmation. To report an earlier task, open **Diagnostics**, find the task and click **Flag**. Expand it to add a note about what you expected and what happened.

The beta keeps a rolling 24-hour activity log on this Mac. Confirmed reports stay until you delete them. Suspected issues include quick retries, edits, cancellations, failed actions, slow responses, action loops and tasks interrupted before relaunch. When Input Monitoring is already available, a same-app ⌘Z immediately after insertion can also mark a suspected issue. These signals can include intentional actions.

**Include dictation and Live request text** is off by default. Enable it before testing if you want the recognized requests in reports. Diagnostics excludes recordings, screenshots, clipboard contents and raw keystrokes. Use **Diagnostics → Export All…** to save a ZIP containing the activity timeline, flagged issues, notes and system details. Review it before sharing. The app never uploads this report. Turning off logging keeps existing reports. Delete All removes local diagnostics, leaving exported ZIPs and separate Dictation History intact.

## Optional MCP lookups

Only configure software you trust. The server runs as your user and may access files or the network. The server reports its own read-only status. Sidekick cannot enforce that claim.

Create a private file at `~/Library/Application Support/Sidekick/mcp.json` with permissions `0600`. Replace the example path and tool with a local MCP stdio server you have installed.

```json
{
  "weather": {
    "command": "/absolute/path/to/weather-server",
    "args": [],
    "tool": "forecast",
    "queryKey": "city"
  }
}
```

With **On this Mac**, **Drive** and Live permissions enabled, stop listening and turn off app audio. Type `/mcp weather San Francisco` in Live settings and choose **Send**. Inspect the server, tool and query before approving. For a tool that takes no arguments, omit `queryKey` and type only `/mcp alias`.

The bridge sends one literal string or no arguments. It requires a tool marked read-only, rejects a destructive flag, limits each request to eight seconds and displays up to 4,000 bytes of text. The result stays out of the planner. No tools are configured by default.

## Uninstall

Use Peel or open the embedded **Uninstall Sidekick.app**. End any live session, finish or discard the current draft, and pause downloads first. The confirmation defaults to Cancel. On confirmation, Sidekick turns off its input source and login item, quits, resets its preferences, and moves both app components and Sidekick-owned data to the Trash. This includes local history, model downloads and partials, planner data, logs, caches, and the installation receipts. Empty the Trash when ready to reclaim disk space.

The Applications launcher contains **Uninstall Sidekick.app** in Contents/Helpers. Peel can discover this bundle and check its signature. Use the embedded uninstaller to coordinate both components. Trashing only the launcher leaves the input method in place. Apple controls privacy permissions and the system’s input source listing. A sign-out may be needed to refresh the list. Shared FluidAudio caches, system speech assets and any disk image you downloaded stay intact.
