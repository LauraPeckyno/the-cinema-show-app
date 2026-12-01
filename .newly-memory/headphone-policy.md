---
name: headphone-policy
description: "Any headphones (wired, Bluetooth, USB) allow mic + music; only confirmed no-headphones stops all sound; prefer the phone's own mic"
metadata:
  node_type: memory
  type: project
  originSessionId: 92dcbb50-157b-4eda-8856-c31381529c4e
  modified: 2026-12-01T21:49:22.446Z
---

Requested 2026-11-05. Any connected headphones (wired, Bluetooth A2DP/HFP/LE, USB, hearing aids) count as connected and the mic and music play normally. The "Headphones Disconnected" prompt appears, stopping both music and mic, only when the phone confirms there are no headphones (the reading must hold for 1.5 s and be re-checked). The mic should always prefer the phone's built-in mic over headset/earbud mics, because those leak the music and cause feedback.
**Why:** short route changes during mic start-up used to misread Bluetooth headphones as unplugged and stop the app.
**How to apply:** keep this logic in hooks/use-headphone-detection.ts, the ExpoAudioRoute module (iOS sets the preferred input to builtInMic; HFP stays off) and preferBuiltInMic in the mic-passthrough WebView.
**Lesson (corrected 2026-11-10):** on iPhone, WebKit's mic switches the session to call-style audio, which makes music thin and quiet. keepMusicPlaybackAsync MUST reset to playAndRecord with mode .default (only when it differs) after the mic opens. Removing that brought the thin music back. What must never happen while recording is changing the preferred input (setPreferredInput). Do that only before getUserMedia. Leaving Now Playing must stop the mic (beforeRemove plus unmount cleanup), or Android errors on the next track.
**Update 2026-11-22:** the user still heard ducked, tinny music on iPhone (WebKit getUserMedia uses voice processing, and that ducks all other app audio). iOS now records natively: startMicCaptureAsync starts an AVAudioEngine with voice processing off, using AVAudioSinkNode, and streams base64 Int16 as onMicData into the web view (useNativeInput/pushMic feed the same effect chain). getUserMedia is only the fallback. The user confirmed the iPhone works perfectly, so do not change the iOS path.
**Update 2026-12-01:** Android had the same problem: Chromium's getUserMedia used call mode, which thinned and lowered the music, and crashes followed. Android now records natively too: the Kotlin startMicCaptureAsync uses AudioRecord with source MIC, 48k/44.1k, the built-in mic preferred, MODE_NORMAL, and 40 ms base64 chunks. It goes into the same useNativeInput/pushMic path, with a deeper buffer on Android (NATIVE_BUFFER_ARGS ", 0.1, 0.3, 0.1"). getUserMedia is the fallback. The user requires the music to stay unchanged whatever the mic and effects are doing.
