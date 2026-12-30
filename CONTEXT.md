# Context

Domain vocabulary for Hearsay. Names here are the words to use in code, tests,
and architecture reviews.

## Core nouns

- **Recording session** — one call, from start to saved note. Owns the audio tracks
  (system + mic; mic only in person) and the metadata gathered along the way. (`RecordingSession`)
- **Source** — where a call comes from: manual, in person, Slack huddle, Teams call,
  Google Meet.
  (`RecordingSource`)
- **Transcript** — the merged, speaker-labelled segments produced from the recorded tracks.
  (`[TranscriptSegment]`)
- **Note** — the markdown file written to the vault: front matter, summary, transcript.
- **Vault** — the user's chosen output folder (often an Obsidian vault).

## Modules

- **Transcript builder** — turns the recorded tracks into one speaker-labelled
  transcript. Owns the recipe: on a call, transcribe each track, diarize the others track
  when asked, then merge; in person, transcribe the mic track and diarize it.
  Callers ask for a transcript and get one. (`TranscriptBuilder`)
- **Summary** — turns transcript segments into a short markdown summary via a local (Ollama)
  or cloud (Anthropic) summarizer. Owns segment-to-text flattening, prompt, and backend
  selection. (`Summary`, behind the `Summarizer` seam)
- **Note pipeline** — turns a finished recording session into a saved note. Owns the whole
  post-recording sequence — transcribe, review participants, summarize, render, write — and
  reports its stage and outcome. (`NotePipeline`)
  The pipeline stops at the written note. `RecordingController` owns what follows a
  save: marking the session `noted`, adding it to history, and archiving or deleting
  the audio.
- **Call presence detection** — decides when a call starts and ends across mic activity,
  output-stream activity, browser Meet tabs, and app termination. (`CallDetector`,
  `CallActivityMonitor`, `BrowserCallDetector`)
- **Capture** — `MicCapture` and `SystemAudioCapture` write the two tracks and report,
  once per recording, if either stops writing mid-call (`onInterrupted`), which the
  menu surfaces as a warning. Each file starts at its own first sample, so stopping
  returns both start times and the session keeps the gap (`systemTrackOffset`, in
  `session.json`). `TranscriptBuilder` shifts the call track by it before merging.
  `MicCapture` builds a fresh `AVAudioEngine` per recording
  and installs its tap through `ObjCException.catching`: AVAudioEngine raises on a bad
  format, and a raise unwinding through Swift corrupts the concurrency runtime.
