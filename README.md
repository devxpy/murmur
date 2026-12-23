# Murmur

[![Watch Murmur for Mac in action. Type with your voice. Your API keys. No Murmur server.](docs/murmur-cover.jpg)](https://github.com/user-attachments/assets/58e2582d-6f36-412d-9e58-9325eadde353)

**Bring your own API keys.** Murmur stores them on your Mac and streams audio directly to the transcription provider or gateway you choose. There’s no Murmur server in between.

<details>
<summary>▶ Watch the 32-second demo</summary>

https://github.com/user-attachments/assets/58e2582d-6f36-412d-9e58-9325eadde353

[Download the MP4](https://github.com/devxpy/murmur/raw/refs/heads/main/docs/murmur.mp4)

</details>

Hold **Left Option (⌥)** anywhere on macOS, speak, and watch a live transcript in a floating overlay. Let go and the text is pasted into the text field you were in when you pressed the key.

**Output ▸** in the menu bar switches to Hindi output modes, done natively by **Sarvam Saaras v4**'s speech model: *Hinglish (Roman Script)* uses `mode=translit` ("Main office pahunchne wala hoon…") and *Translate Hindi to English* uses `mode=translate`. While either is on, dictation goes to Sarvam whatever model is picked; *As Spoken* uses the picked model. Needs `SARVAM_API_KEY` in Settings.

**Pause Media While Dictating** (on by default) pauses whatever is in Now Playing (Spotify, Music, a YouTube tab…) once a recording passes 0.25 s, so ⌥-shortcuts don't blip it, and resumes it when the recording ends, but only if Murmur paused it. macOS 15.4+ only shows playback state to Apple-signed processes, so this runs MediaRemote inside a long-lived `osascript` JXA helper (`Media/MediaController.swift`).

**Double-tap** the key for hands-free mode: recording continues after you let go, and a single tap stops it and inserts the text. The audio from the first tap is kept, so nothing is cut off.

The push-to-talk key can be changed from the menu bar (**Push-to-Talk Key ▸**): one key (Left ⌥, the default, Right ⌥, Right ⌘, Right ⌃, Right ⇧, fn/🌐), two together (⌃⌥, ⌥⌘, ⌃⇧), or F13 / F18 / F19. Pressing another key while holding it cancels dictation, and the overlay only appears after 0.25 s, so shortcuts like ⌥← work without flashing it. Audio is captured from the moment the key goes down.

Choose a provider under **Transcription Model ▸** in the menu bar. Your Mac connects to it directly over WebSocket.

| Model | Connection | Word timings | Notes |
|---|---|---|---|
| ElevenLabs Scribe v2 Realtime (default) | `wss://api.elevenlabs.io/v1/speech-to-text/realtime` | yes | supports **Remove Filler Words** (`no_verbatim`) |
| Sarvam Saaras v4 | `wss://api.sarvam.ai/speech-to-text/ws`, `Api-Subscription-Key` header, base64 PCM in JSON | no | Indian languages; `translit` / `translate` / `codemix` modes; finals per VAD segment, no partials |
| Microsoft MAI-Transcribe-2-Streaming | `wss://<resource>.services.ai.azure.com/mai/v1/realtime` | no (highlight is estimated) | public preview; needs an Azure Foundry resource + deployment |
| xAI Grok Voice Transcribe 2.0 | `wss://api.x.ai/v1/stt` (binary PCM frames) | yes | needs an xAI key |
| Vercel AI Gateway: Gemini 3.5 Transcribe Live, Grok STT, GPT Live Transcribe, GPT Realtime Whisper, MAI-Transcribe-2, Scribe v2 Realtime | `wss://ai-gateway.vercel.sh/v4/ai/transcription-model?ai-model-id=…`, key in the `ai-gateway-auth.` WebSocket subprotocol | no | one `AI_GATEWAY_API_KEY`; protocol follows `@ai-sdk/gateway` 4.x |

Credentials for each model are entered in **Settings…** (⌘,) and stored in `~/Library/Application Support/Murmur/secrets.env` (mode 600). MAI-Transcribe-2 on OpenRouter was considered and skipped: it's batch-only (upload a finished file), with no streaming API.

## Behaviour

| Situation at key-down | On release |
|---|---|
| A text field is focused | Text is pasted **into that field**, even if you switched apps or fields while talking. Murmur brings that app back and refocuses that field first. |
| No text field is focused | The overlay stays up with the transcript (editable) and a **Copy** button. **Click or Tab into any text field** and it's inserted there. Esc or Close dismisses it. |
| Hotkey + another key (⌥+letter, ⌥⇧…) | Dictation is cancelled so normal shortcuts and special characters keep working. |
| Esc while recording | Cancels. |
| Quick tap of the hotkey (< 0.25 s) | Ignored. |

The target is captured once, at key-down, and never re-read. That's the fix for the "I switched apps to check something and the text landed in the wrong app" problem.

The overlay is a non-activating panel, so it never takes keyboard focus away from the field you're dictating into. In the pending state you can click into it to edit, and it still doesn't activate Murmur.

The menu bar item has a **History…** window (⌘Y) that lists every dictation with its transcript and recording. From there you can play, copy, reveal in Finder, delete, or search. History is stored locally: `~/Library/Application Support/Murmur/history.sqlite` holds the metadata and transcripts, and `…/Murmur/recordings/*.wav` holds the 16 kHz audio.

## Setup

```bash
scripts/make-signing-identity.sh         # once: stable signing so permission grants survive rebuilds
scripts/import-key.sh /path/to/.env      # ElevenLabs key → ~/Library/Application Support/Murmur/secrets.env
scripts/run.sh                           # builds build/Murmur.app and launches it
```

Then grant:
1. **Accessibility** (System Settings › Privacy & Security › Accessibility). This is needed to see the hotkey, read the focused field, and paste.
2. **Microphone**. You'll be prompted the first time.
3. Only if you switch the hotkey to fn: set **System Settings › Keyboard › "Press 🌐 key to" → Do Nothing**. Otherwise holding fn also opens the emoji picker or Apple Dictation.

API keys are stored in `~/Library/Application Support/Murmur/secrets.env` (mode 600). `ELEVENLABS_API_KEY` in the environment also works.

### Rebuilds and permissions

`build-app.sh` ad-hoc signs by default. macOS ties Accessibility grants to the signature, so **after every rebuild you have to re-enable Murmur under Accessibility**: remove it and add it again, or toggle it. To avoid this, make a self-signed code-signing certificate once (Keychain Access › Certificate Assistant › Create a Certificate…, type *Code Signing*), then build with:

```bash
MURMUR_SIGN_IDENTITY="Murmur Dev" scripts/run.sh
```

## Architecture

```
Sources/Murmur/
  App/
    DictationController.swift   state machine: idle → recording → finalizing → insert | pending
    AppDelegate.swift           menu bar item (hotkey picker, history), Edit menu for ⌘C/⌘V in the overlay
    AppSettings.swift           provider/language prefs + local secrets file
    Permissions.swift           Accessibility / mic / 🌐-key checks
  Input/GlobalInputMonitor.swift   listen-only CGEvent tap: hotkey down/up, chords, Esc, clicks, Tab
  Input/Hotkey.swift               push-to-talk choices: single modifiers, two-modifier combos, function keys
  Audio/AudioCapture.swift         AVAudioEngine → mono PCM16 at provider sample rate, 100 ms chunks
  Transcription/
    TranscriptionProvider.swift    provider/session protocols + ProviderRegistry
    ElevenLabsRealtimeProvider.swift
    AzureMAIRealtimeProvider.swift  OpenAI-Realtime-style protocol (session.update / append / commit)
    SarvamRealtimeProvider.swift    Saaras v4; mode follows Output (translit = Hinglish, translate = English)
  Insertion/
    FocusTarget.swift              snapshot focused app/element via AX; restore focus later
    TextInserter.swift             paste via ⌘V, then restore the previous clipboard
  Overlay/                         NSPanel + SwiftUI view (listening / hands-free / pending / error)
  History/                         SQLite store, WAV writer, History window
  App/Log.swift                    ~/Library/Logs/Murmur.log (no transcript text)
```

### Adding a transcription provider

Implement two small protocols and register the provider:

```swift
protocol TranscriptionProvider {
    var displayName: String { get }
    var sampleRate: Double { get }          // audio is delivered as mono PCM16 at this rate
    func makeSession(onEvent: @escaping (TranscriptionEvent) -> Void) throws -> TranscriptionSession
}

protocol TranscriptionSession: AnyObject {
    func sendAudio(_ pcm16: Data)           // any thread
    func finish()                           // flush → .committed… → .finished
    func cancel()
}
// Events: .partial(String) replaces the live tail, .committed(String) appends, .error, .finished
```

Then add a `ProviderDescriptor` to `ProviderRegistry.all` listing the credential fields it needs. Settings and the menu-bar picker pick it up automatically. Deepgram, AssemblyAI, OpenAI Realtime, Gladia and Speechmatics all fit this shape over a WebSocket. A local whisper.cpp or Apple `SpeechAnalyzer` provider fits it too.

LiveKit was considered and left out on purpose. Its STT plugins run inside a LiveKit *agent server*, which would add a server hop and latency to every dictation. If you ever want it, it can be just another `TranscriptionProvider`.

### ElevenLabs specifics

- `wss://api.elevenlabs.io/v1/speech-to-text/realtime?model_id=scribe_v2_realtime&audio_format=pcm_16000&commit_strategy=manual`, with an `xi-api-key` header.
- Audio is buffered locally until `session_started`, so recording starts the instant the key goes down, with no connection delay.
- On release Murmur sends a commit and waits for that commit's `committed_transcript`. In testing the final text arrived about 0.4 s after release.
- Long dictations are committed early, at the first quiet chunk after 20 s (forced at 45 s), so partials stay short.

## Not done yet / ideas

- Smart spacing/capitalisation based on the text before the caret.
- Transcript history window.
- Paste uses the ⌘V keycode, which assumes a QWERTY-style ⌘ layout.
