# Reverie

A video editor for Apple silicon Macs, with an assistant that edits the timeline for you using Claude or ChatGPT.

Reverie is a native app: Swift, AVFoundation for decoding, one Metal pass per frame for every layer and effect, and the media engine for encoding. During playback and video export, frames stay in shared memory from decoder to GPU to encoder.

![The Reverie editor: media library, preview, colour controls and a timeline with captions, titles, video, narration and music](docs/images/editor.jpg)

## Build

Requires macOS 26 or later and the Xcode Command Line Tools (`xcode-select --install`). Full Xcode isn't needed.

```sh
./scripts/build_app.sh     # builds dist/Reverie.app
open dist/Reverie.app
```

The app is signed for local use only. To give it to someone else, sign and notarise it with your own Developer ID.

Optional: `brew install ffmpeg` lets Reverie import formats macOS can't open, such as MKV and WebM.

## How to use it

![A short tour of Reverie, from a new project to the finished film](docs/images/how-to-use.gif)

[Download the full video with sound](docs/how-to-use-reverie.mp4?raw=true) (1 min 26 s, 8 MB). GitHub doesn't play videos stored in a repository.

1. **Start a project.** Pick a shape: landscape, vertical, square, or match your first clip.
2. **Add your footage.** Drop videos, photos and music into the Media tab, or click **Import**.
3. **Build the timeline.** Drag clips down to it, or double-click one to add it at the playhead.
4. **Cut.** Drag a clip's edge to trim it. To take out a section, press S to split at the playhead on each side of it, then select that piece and press Delete. The gap closes by itself.
5. **Add transitions and looks.** Open **Effects**. Click a transition to put it on the nearest cut, or select a clip and click a look.
6. **Add a title.** Open **Titles**, pick a style and type your words in the panel on the right.
7. **Caption the speech.** Open **Words** and click **Transcribe**, then pick a caption style. **Cut “um”s** and **Cut pauses** tidy the speech.
8. **Or ask for it.** Press ⌘/ and describe the edit to Claude or ChatGPT. ⌘Z undoes the whole request.
9. **Export.** Press ⌘E, choose a format and click **Export**.

## Screenshots

**Ask for an edit.** The assistant works on your timeline and shows each step.

![Reverie with the assistant open. Claude has trimmed the clips, added crossfades and music, and listed each step](docs/images/assistant.jpg)

**Colour.** Looks are previewed on your own footage, with wheels and curves for fine control.

![The Effects tab with a grid of looks shown on a mountain clip, beside colour wheels and curves](docs/images/colour.jpg)

**Words.** Read the transcript, cut the video by deleting words, and style the captions.

![The Words tab with the transcript, beside the caption settings](docs/images/captions.jpg)

**Export.** HEVC, H.264, ProRes, GIF or sound only.

![The export window over the editor](docs/images/export.jpg)

The scenery and narration in the pictures and video were computer-generated for the demo.

## What it does

- **Timeline:** unlimited video and audio tracks, a magnetic main track, blade, ripple trim, slip, snapping, linked sound, markers, copy and paste of clips or their settings, 300 levels of undo, autosave.
- **Picture:** position, scale and rotation on the canvas or by number, crop, blend modes, 16 transitions, keyframes, speed from 0.1× to 16×, reverse, freeze frames.
- **Colour:** exposure to vibrance, colour wheels, curves, `.cube` LUTs, 14 looks, adjustment layers.
- **Effects:** green screen, background removal and blur for people, blur, glow, grain, vignette, borders, shadows and more.
- **Sound:** levels, fades, voice isolation, equaliser, compressor, a speech-level control that rescues quiet recordings without clipping, reverb, ducking, loudness targeting, beat markers, voiceover recording.
- **Music and sound effects:** six styles of music composed to the length of your video, and thirteen effects. Reverie makes them on your Mac, so there is nothing to license.
- **Words:** on-device transcription, cutting video by deleting words, pause and filler-word removal, fixing misheard words, animated captions with coloured key words, SRT import and export.
- **Framing:** stabilisation, subject-following reframing for vertical video, scene detection.
- **Export:** HEVC, 10-bit HEVC, H.264, ProRes 422 and 422 HQ, GIF, M4A and WAV.

Press ⌘? in the app for keyboard shortcuts.

## The assistant

Open it with ⌘/ and describe the edit. It works through the same operations as the interface, shows each step, and the whole request is one undo.

### Connect Claude or ChatGPT

Pick Claude or ChatGPT at the top of the assistant panel, then choose one of these:

- **Your account.** Click **Sign in** and use your email on the provider's own page in your browser. Requests count toward your Claude or ChatGPT plan. The provider's own program handles the sign-in and keeps the tokens: [Claude Code](https://code.claude.com/docs/en/setup) for Claude, [Codex](https://learn.chatgpt.com/docs/cli) for ChatGPT. If you already use either one, including its VS Code extension, Reverie finds it and offers the account that is signed in. Reverie turns off all of the program's own tools, so the assistant can only edit the open project.
- **An API key.** Billed separately by the provider and kept in the macOS keychain. Reverie also picks up `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, or a Claude Console sign-in:

  ```sh
  ant auth login   # or set ANTHROPIC_API_KEY, ant CLI: https://platform.claude.com/docs/en/cli-sdks-libraries/cli/quickstart
  ```

Account sign-in is for running Reverie yourself on your own Mac. [Anthropic](https://code.claude.com/docs/en/legal-and-compliance) and [OpenAI](https://learn.chatgpt.com/docs/app-server#auth-endpoints) both restrict it in products offered to other people, so read their terms before you distribute Reverie. API keys are the standard route there.

What leaves your Mac: your messages, the project's structure, transcripts, and still frames the assistant asks to look at. Media files are not uploaded. Nothing is sent unless you use the assistant or connect another AI app.

### Use it from Claude Code or another AI app

Turn on **Settings > Local AI apps** and run the command shown there. The server listens only on this Mac, needs a private token, and refuses requests from web pages. For apps that start servers as a command, use:

```sh
dist/Reverie.app/Contents/MacOS/reverie-cli mcp                          # edits the open app
dist/Reverie.app/Contents/MacOS/reverie-cli mcp --project film.reverie   # edits a file, no window
```

## Command line

```sh
reverie-cli tools                                   # list the editing tools
reverie-cli tool film.reverie get_project           # run one
reverie-cli ask film.reverie "Cut the pauses and add captions"   # have the assistant edit, using your signed-in account
reverie-cli export film.reverie film.mp4 --format hevc --quality high
reverie-cli bench footage.mp4                       # measure export speed on your Mac
```

## Code

| Folder | Contents |
| --- | --- |
| `Sources/ReverieCore/Model` | Project format and every edit operation, as plain value types |
| `Sources/ReverieCore/Engine` | Timeline compiler, Metal renderer, player |
| `Sources/ReverieCore/Export` | Export pipeline and frame grabs |
| `Sources/ReverieCore/Analysis` | Audio, speech and motion analysis |
| `Sources/ReverieCore/AI` | Editing tools, Claude and OpenAI clients, MCP server |
| `Sources/Reverie` | The app |
| `Sources/ReverieCLI` | `reverie-cli` |

To add something the assistant can do, add a `Tool` in `EditorTools.swift`. The chat, the MCP server and the command line all pick it up.

`./scripts/test.sh` generates test footage and runs all tests, including tests that drive the real interface. It needs ffmpeg.
