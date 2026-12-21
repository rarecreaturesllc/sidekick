<div align="center">

<img src="docs/icon.png" width="120" alt="Orb, the Sidekick companion">

# Sidekick for Mac

**Talk to your Mac. It types what you say and does what you ask.**

On-device dictation and a screen assistant in one app, for Apple silicon and macOS 26 or newer.

[**Download for Mac**](https://github.com/rarecreaturesllc/sidekick/releases/latest/download/Sidekick.dmg) · [Release notes](https://github.com/rarecreaturesllc/sidekick/releases/latest) · [Guide](docs/GUIDE.md)

</div>

[![Sidekick opens a site, answers a question about it, scrolls, searches Spotify, plays and pauses music, then quits Spotify](docs/media/demo.webp)](docs/media/demo.mp4)

<sub>Sidekick 0.2.41 on an M6 Mac with the smallest local model, Gemma 4 E2B. Each time shown is how long that request took. The clip runs at normal speed. Requests were entered as text for the recording, and private parts of the screen are blurred. [Watch the video](docs/media/demo.mp4). Version 0.2.41 is on its way; the current download is 0.2.40.</sub>

## Two ways to use it

**Dictation.** Click a text field, press **⌥ Space** and talk. Press it again and your words go in at the cursor. You can fix a word in the preview while you are still speaking.

**Live.** Say what you want done: “Go to cnbc.com”, “Open a new tab”, “Search Spotify for Radiohead”, “What does this button say?” Live keeps listening while it works, and you can keep using your Mac.

| Ask about what is on screen | Control your apps |
|---|---|
| ![Sidekick answers a question about a web page in a small bubble](docs/media/answer.jpg) | ![Sidekick searches for an artist in Spotify](docs/media/spotify.jpg) |

![The Live page with a finished answer, and the Companion page with Orb, Pip and four colors](docs/media/pages.png)

## Your screen and voice stay on your Mac

- Speech, text recognition and the Gemma 4 model run locally by default. You need a connection to download the models.
- Cloud providers are off every time the app opens. You can turn one on and add your own key.
- Passwords are masked before the planner sees the screen. The Passwords app and Keychain Access are off limits.
- Live runs the actions you name. It refuses to send, delete, discard or close anything you did not ask for, and it always refuses payments.
- Say “Stop listening”, press Stop or press Escape twice to end Live.

## Get started

1. [Download Sidekick.dmg](https://github.com/rarecreaturesllc/sidekick/releases/latest/download/Sidekick.dmg), open it and double-click **Install Sidekick**. The release is signed and notarized by Apple.
2. Pick a local model for Live, or choose **Dictation only**.
3. Allow the microphone and typing. For Live, also allow Screen Recording, Accessibility and Input Monitoring.
4. Press **⌥ Space** and say something.

| Live model | Download | Good for |
|---|---|---|
| Gemma 4 26B (MoE) | 15.4 GB | Complex screen tasks |
| Gemma 4 E4B | 5.2 GB | Screen questions and app sound |
| Gemma 4 E2B | 3.6 GB | The lightest option |

Sidekick checks your Mac and recommends one. The [guide](docs/GUIDE.md) covers every setting, the diagnostics log, MCP lookups and how to uninstall.

## Build it

You need Xcode 26 or newer and [uv](https://docs.astral.sh/uv/).

```sh
./build.sh
./check.sh
```

[Building Sidekick](docs/DEVELOPMENT.md) covers tests, signing and releases. [SPEC.md](SPEC.md) describes how it should behave.

## Credits

Sidekick builds on [Yappy](https://github.com/rarecreaturesllc/yappy) for dictation and [Freefall](https://github.com/walidboulanouar/freefall) for the planner. It also uses FluidAudio, Sparkle and Handy. [MIT License](LICENSE).
