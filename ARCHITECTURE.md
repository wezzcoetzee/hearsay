# Architecture

Hearsay is a macOS menu-bar app that records Slack huddles, Teams calls, Google Meet and in-person meetings, transcribes them on the Mac, and writes a markdown note into a folder the user owns. It is a single Swift process with no server: state lives in local files, and the network is used only for model downloads and summaries.

[CONTEXT.md](CONTEXT.md) defines the domain terms, [PRODUCT.md](PRODUCT.md) the product commitments, [DESIGN.md](DESIGN.md) the UI rules, and [README.md](README.md) how to build and run it.

## Topology

```mermaid
flowchart LR
    Calls["Slack, Teams, browser"]

    subgraph App["Hearsay process"]
        UI["Menu, panels, windows"]
        Coord["AppCoordinator"]
        Detect["Detection"]
        Rec["RecordingController"]
        Capture["Capture"]
        Pipe["NotePipeline"]
        Trans["Transcription"]
        Sum["Summary"]
        Out["Output"]
    end

    subgraph Disk["On this Mac"]
        Work[("Recording folders")]
        Notes[("Notes folder")]
        Keep[("Audio folder")]
        Hist[("history.json")]
        Ollama["Ollama"]
    end

    Claude["Anthropic API"]

    Calls -->|"mic use, audio output, tab titles"| Detect
    Detect -->|"call seen or ended"| Coord
    UI -->|"start, stop, retry"| Rec
    Coord -->|"confirmed start, call quit"| Rec
    Rec -->|"start, stop"| Capture
    Calls -->|"call audio"| Capture
    Capture -->|"two tracks"| Work
    Rec -->|"stopped recording"| Pipe
    Pipe -->|"tracks"| Trans
    Trans -->|"segments"| Pipe
    Pipe -->|"named segments"| Sum
    Sum -->|"transcript, local backend"| Ollama
    Sum -->|"transcript, cloud backend"| Claude
    Pipe -->|"markdown"| Out
    Out --> Notes
    Rec -->|"kept audio"| Keep
    Rec --> Hist
```

All paths are under [Sources/Hearsay](Sources/Hearsay).

| Part | Job | Where |
|---|---|---|
| Menu, panels, windows | Menu-bar popover, onboarding, Settings, call prompt, recording panel, participant review | [App.swift](Sources/Hearsay/App.swift) and the view files beside it |
| AppCoordinator | Wires detection, the call prompt, the recorder and the windows together | [AppCoordinator.swift](Sources/Hearsay/AppCoordinator.swift) |
| Detection | Notices calls starting and ending, and reads participant names off the call window | [Detection](Sources/Hearsay/Detection) |
| RecordingController | Owns the current recording, Needs Attention, and everything after a note is saved | [RecordingController.swift](Sources/Hearsay/Capture/RecordingController.swift) |
| Capture | Writes the call track (ScreenCaptureKit) and the mic track (AVAudioEngine) | [Capture](Sources/Hearsay/Capture) |
| NotePipeline | Transcribe, review, summarize, render, write, in that order | [Pipeline](Sources/Hearsay/Pipeline) |
| Transcription | WhisperKit transcription, SpeakerKit diarization, track merging | [Transcription](Sources/Hearsay/Transcription) |
| Summary | Ollama or Anthropic summarizer behind one protocol | [Summary.swift](Sources/Hearsay/Summary/Summary.swift) |
| Output | Note rendering, history, audio archive, file naming | [Output](Sources/Hearsay/Output) |

Recording folders and `history.json` are in `~/Library/Application Support/Hearsay/`. Preferences and folder bookmarks are in `UserDefaults`; the Anthropic API key is in the Keychain.

`ObjCExceptionCatcher` ([Sources/ObjCExceptionCatcher](Sources/ObjCExceptionCatcher)) is a small Objective-C target that turns an AVFoundation exception into a Swift error.

## Main flow

A detected call with auto-detect on. A recording started from the menu joins at "start".

```mermaid
sequenceDiagram
    actor User
    participant Det as Detection
    participant Coord as AppCoordinator
    participant Rec as RecordingController
    participant Cap as Capture
    participant Pipe as NotePipeline

    Det->>Coord: call detected
    Coord->>User: prompt with countdown
    User->>Coord: Start Recording
    Coord->>Rec: start
    Rec->>Cap: record call and mic tracks
    loop every 20 s
        Rec->>Det: read participant names
    end
    Det->>Rec: call audio stopped or app quit
    Rec->>Cap: stop, return each track's start time
    Rec->>Pipe: run
    Pipe->>Pipe: transcribe, diarize, merge
    Pipe->>User: who was talking?
    User->>Pipe: names, or delete
    Pipe->>Pipe: summarize, render, write note
    Pipe->>Rec: saved
    Rec->>Rec: add to history, delete or archive audio
```

- **Detection.** `CallDetector` reacts to the default input device going live. It picks, in order: a frontmost Slack or Teams, a browser with a Google Meet code in a tab title, then a background Slack or Teams that is using the mic.
- **Two tracks.** On a call the mic track is "Me" without any diarization.
- **In person.** Only the mic is recorded and diarization always runs. There is no call detection or name reading.
- **Manual calls** have no target app: they capture all system audio and only stop when the user stops them. A detected call captures only its app, falling back to all system audio if ScreenCaptureKit does not list it.

## Lifecycle of a recording

Each recording folder carries its progress in `session.json`. Anything short of `noted` is listed under Needs Attention, including after a relaunch.

```mermaid
stateDiagram-v2
    [*] --> recording: "start"
    recording --> recorded: "stop, call ended or quit"
    recorded --> transcribed: "transcript.json saved"
    recording --> transcribed: "retry after a crash"
    transcribed --> noted: "note written"
    recorded --> noted: "note written, diarization failed"
    recording --> noted: "retry after a crash, diarization failed"
    noted --> [*]: "audio deleted or archived"
    recording --> [*]: "failed start or user deletes"
    recorded --> [*]: "user deletes"
    transcribed --> [*]: "user deletes"
```

A failure, cancel or **Name Later** does not change the state. The recording stays where it got to and a retry resumes from there.

## Boundaries and constraints

**Privacy and consent**

- A detected call is never recorded without a click. Menu recordings ask for consent once.
- Audio never leaves the Mac. The only content sent off it is the transcript, and only with the cloud summary backend and an API key. `Settings.cloudSummaryActive` drives the UI copy that says so, so a new network path has to be reflected there.
- Participant review runs before the summary, so a deleted call is never sent to a summarizer and the summary uses real names.
- Names read off the screen reach the note only if ticked, because a Slack window also shows channel names.

**Not losing a call**

- The mic track (`mic.caf`) is what makes a folder recoverable. Without it the folder is ignored at launch.
- The call track is written as fragmented m4a; an unfragmented one is unreadable after a crash.
- The two tracks start at different moments. The call transcript is shifted by `systemTrackOffset` before merging, and after diarization, which reads the file on its own timeline.
- A retry reuses `transcript.json`, so changing the model or diarization setting does not affect it. A transcript with failed diarization is not saved, so a retry tries again.
- If archiving fails, or **Keep audio** is on with no audio folder, the audio stays in the recording folder although the session is `noted`.
- Removing a history entry never deletes files.

**Concurrency and platform**

- The transcriber is not safe to run twice at once. A new run waits for a cancelled one to unwind, and a cancelled run must not touch controller state.
- `WhisperKit` must be loaded with `load: true`, or chunks of a long recording load the models concurrently and segfault.
- `MicCapture` builds a new `AVAudioEngine` for every recording and installs its tap through `ObjCException.catching`. A stale format raises an Objective-C exception that corrupts the Swift concurrency runtime.
- While recording, the app holds the mic open, so a quiet mic cannot signal the end of a call. The end comes from the call app's audio output stopping or the app quitting (the latter only with auto-detect on).
- Watching audio output needs macOS 14.4. On 14.0 to 14.3 a detected call does not stop when its audio does, and a background Slack or Teams counts as using the mic just by running.
- Ollama silently truncates a prompt that overflows its context window, so `num_ctx` is sized from the transcript, up to a 32,768-token cap.

**Releases**

- Pushing a `v*` tag builds and publishes a GitHub release through [release.yml](.github/workflows/release.yml) and [release.sh](Scripts/release.sh). Release builds are not notarized, and CI has no signing identity, so [sign.sh](Scripts/sign.sh) signs them ad-hoc.
- macOS ties permission grants to the code signature. Local builds use a self-signed certificate ([setup-signing.sh](Scripts/setup-signing.sh)) so grants survive rebuilds.

## Key decisions

| Chosen | Instead of | Why |
|---|---|---|
| Transcribe on the Mac | A cloud recorder | Users do not want their audio leaving the machine |
| Ask per call | Recording automatically | Recording a conversation needs consent |
| A plain markdown file in the user's folder | A record in a hosted workspace | The note belongs to the user |
| Poll the call app's audio output | Watching the mic | Our own recording keeps the mic busy, and the app's audio processes come and go mid-call |
| Look for a Meet code in browser tab titles | Treating a running browser as a call | An open browser is not a call |
| Self-signed certificate for local builds | Ad-hoc signing | Ad-hoc ties grants to the binary hash and re-prompts after every build |
