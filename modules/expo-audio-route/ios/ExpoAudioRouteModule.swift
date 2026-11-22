import ExpoModulesCore
import AVFoundation

public class ExpoAudioRouteModule: Module {
  private var routeChangeObserver: NSObjectProtocol?

  // Native microphone capture (iOS). WebKit's getUserMedia records through Apple's
  // voice-processing unit, which ducks and thins every other sound in the app, the
  // music included. Recording here, with voice processing off, leaves the music
  // untouched; the samples are streamed to the effects web view.
  private var micEngine: AVAudioEngine?
  private var micWanted = false
  private var micSampleRate: Double = 0
  private var micPending: [Int16] = []
  private let micLock = NSLock()
  private let micSendQueue = DispatchQueue(label: "cinemashow.mic.send")
  private var micObservers: [NSObjectProtocol] = []
  private var micRestartTimes: [Date] = []

  // Every kind of personal listening device iOS reports: wired, Lightning/USB-C,
  // and all Bluetooth profiles (A2DP music, HFP headset, LE audio).
  private static let wiredPorts: Set<AVAudioSession.Port> = [.headphones, .headsetMic, .usbAudio]
  private static let bluetoothPorts: Set<AVAudioSession.Port> = [.bluetoothA2DP, .bluetoothLE, .bluetoothHFP]

  public func definition() -> ModuleDefinition {
    Name("ExpoAudioRoute")

    Events("onAudioRouteChange", "onMicData", "onMicStopped")

    AsyncFunction("startMicCaptureAsync") { () -> [String: Any] in
      self.micWanted = true
      self.micRestartTimes = []
      do {
        try self.configureSession()
        _ = self.preferBuiltInMic()
        let rate = try self.startMicEngine()
        return ["started": true, "sampleRate": rate]
      } catch {
        self.micWanted = false
        self.stopMicEngine()
        return ["started": false, "reason": error.localizedDescription]
      }
    }

    AsyncFunction("stopMicCaptureAsync") { () -> Bool in
      self.micWanted = false
      self.stopMicEngine()
      return true
    }

    OnDestroy {
      self.micWanted = false
      self.stopMicEngine()
    }

    AsyncFunction("getCurrentRouteAsync") {
      return self.currentRoute()
    }

    AsyncFunction("preferBuiltInMicrophoneAsync") { () -> [String: Any] in
      do {
        _ = try self.configureSession()
        return self.preferBuiltInMic()
      } catch {
        return [
          "applied": false,
          "available": false,
          "platform": "ios",
          "reason": "\(error.localizedDescription)"
        ]
      }
    }

    // When the effects web view opens the microphone, WebKit switches the shared
    // session to call-style audio (voice processing, earpiece routing), which makes
    // the music quiet and thin. Put the session back into music playback: the same
    // play-and-record category in the default (music) mode, high-quality Bluetooth,
    // loudspeaker instead of earpiece. The preferred input is deliberately NOT
    // touched here: switching the mic while it records cuts the recording off.
    AsyncFunction("keepMusicPlaybackAsync") { () -> [String: Any] in
      let session = AVAudioSession.sharedInstance()
      do {
        let changed = try self.configureSession()
        if !self.headphonesConnected(),
           session.currentRoute.outputs.first?.portType == .builtInReceiver {
          try session.overrideOutputAudioPort(.speaker)
        }
        return ["applied": true, "changed": changed, "mode": session.mode.rawValue, "route": self.currentRoute()]
      } catch {
        return ["applied": false, "reason": error.localizedDescription]
      }
    }

    OnStartObserving("onAudioRouteChange") {
      self.startListening()
    }

    OnStopObserving("onAudioRouteChange") {
      self.stopListening()
    }
  }

  private enum MicError: LocalizedError {
    case noInput
    var errorDescription: String? { "No microphone input is available" }
  }

  /// Starts recording from the current input with voice processing off. Returns the
  /// sample rate the samples are sent at.
  private func startMicEngine() throws -> Double {
    stopMicEngine()
    let engine = AVAudioEngine()
    let input = engine.inputNode
    if input.isVoiceProcessingEnabled {
      try? input.setVoiceProcessingEnabled(false)
    }
    let format = input.outputFormat(forBus: 0)
    guard format.sampleRate > 0, format.channelCount > 0 else { throw MicError.noInput }
    let rate = format.sampleRate
    let interleaved = format.isInterleaved
    let channels = Int(format.channelCount)
    let chunk = max(256, Int(rate * 0.02))

    let sink = AVAudioSinkNode { [weak self] _, frameCount, bufferList -> OSStatus in
      guard let self = self else { return noErr }
      let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferList))
      guard let first = buffers.first, let raw = first.mData else { return noErr }
      let samples = raw.assumingMemoryBound(to: Float.self)
      let count = Int(frameCount)
      let step = interleaved ? channels : 1
      var ready: [Int16]? = nil
      self.micLock.lock()
      for i in 0..<count {
        let v = max(-1, min(1, samples[i * step]))
        self.micPending.append(Int16(v * 32767))
      }
      if self.micPending.count >= chunk {
        ready = self.micPending
        self.micPending.removeAll(keepingCapacity: true)
      }
      self.micLock.unlock()
      if let ready = ready {
        self.micSendQueue.async {
          let data = ready.withUnsafeBufferPointer { Data(buffer: $0) }
          self.sendEvent("onMicData", ["data": data.base64EncodedString(), "rate": rate])
        }
      }
      return noErr
    }

    engine.attach(sink)
    engine.connect(input, to: sink, format: nil)
    engine.prepare()
    try engine.start()
    micEngine = engine
    micSampleRate = rate
    observeMicEngine(engine)
    return rate
  }

  private func stopMicEngine() {
    for observer in micObservers {
      NotificationCenter.default.removeObserver(observer)
    }
    micObservers = []
    if let engine = micEngine {
      engine.stop()
      micEngine = nil
    }
    micLock.lock()
    micPending.removeAll()
    micLock.unlock()
  }

  /// Route changes (headphones in or out), category changes and interruptions stop
  /// the engine. Bring it back while the mic should be on.
  private func observeMicEngine(_ engine: AVAudioEngine) {
    let center = NotificationCenter.default
    micObservers.append(center.addObserver(
      forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
    ) { [weak self] _ in
      self?.restartMic(after: 0.3)
    })
    micObservers.append(center.addObserver(
      forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
    ) { [weak self] note in
      guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
            AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
      self?.restartMic(after: 0.3)
    })
  }

  private func restartMic(after delay: Double) {
    guard micWanted else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
      guard let self = self, self.micWanted else { return }
      let now = Date()
      self.micRestartTimes = self.micRestartTimes.filter { now.timeIntervalSince($0) < 10 } + [now]
      if self.micRestartTimes.count > 6 {
        self.micWanted = false
        self.stopMicEngine()
        self.sendEvent("onMicStopped", ["reason": "interrupted"])
        return
      }
      do {
        try self.configureSession()
        _ = self.preferBuiltInMic()
        _ = try self.startMicEngine()
      } catch {
        self.restartMic(after: 0.6)
      }
    }
  }

  /// Play-and-record with high-quality Bluetooth (A2DP) output. HFP is left off on
  /// purpose so Bluetooth headphones keep music quality and never become the mic.
  @discardableResult
  private func configureSession() throws -> Bool {
    let session = AVAudioSession.sharedInstance()
    let options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetoothA2DP, .mixWithOthers]
    var changed = false
    if session.category != .playAndRecord || session.mode != .default || session.categoryOptions != options {
      try session.setCategory(.playAndRecord, mode: .default, options: options)
      changed = true
    }
    try session.setActive(true)
    return changed
  }

  /// Use the phone's own microphone instead of a headset or earbud mic: less
  /// leakage of the music back into the effects.
  private func preferBuiltInMic() -> [String: Any] {
    let session = AVAudioSession.sharedInstance()
    guard let builtInMic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) else {
      return ["applied": false, "available": false, "platform": "ios", "reason": "built_in_microphone_unavailable"]
    }
    if session.preferredInput?.uid == builtInMic.uid {
      return ["applied": true, "available": true, "platform": "ios", "reason": "built_in_microphone_preferred"]
    }
    do {
      try session.setPreferredInput(builtInMic)
    } catch {
      return ["applied": false, "available": true, "platform": "ios", "reason": error.localizedDescription]
    }
    let applied = session.preferredInput?.uid == builtInMic.uid
    return [
      "applied": applied,
      "available": true,
      "platform": "ios",
      "reason": applied ? "built_in_microphone_preferred" : "system_route_override"
    ]
  }

  /// True when any headphones are attached, even if iOS is momentarily routing
  /// sound elsewhere (it does while the microphone starts up).
  private func headphonesConnected() -> Bool {
    return connectedKind() != nil
  }

  private func connectedKind() -> String? {
    let session = AVAudioSession.sharedInstance()
    let outputs = session.currentRoute.outputs.map { $0.portType }
    let inputs = (session.availableInputs ?? []).map { $0.portType } + session.currentRoute.inputs.map { $0.portType }

    if outputs.contains(where: { Self.bluetoothPorts.contains($0) }) || inputs.contains(.bluetoothHFP) {
      return "bluetooth"
    }
    if outputs.contains(where: { Self.wiredPorts.contains($0) })
      || inputs.contains(.headsetMic)
      || inputs.contains(.usbAudio) {
      return "wiredHeadset"
    }
    return nil
  }

  private func currentRoute() -> String {
    if let kind = connectedKind() {
      return kind
    }
    let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
    guard let firstOutput = outputs.first else {
      return "speaker"
    }
    switch firstOutput.portType {
    case .builtInSpeaker, .builtInReceiver:
      return "speaker"
    default:
      // AirPlay, car audio, HDMI and the like: not headphones, but not the
      // phone's speaker either, so the app does not treat it as a disconnect.
      return "unknown"
    }
  }

  private func startListening() {
    routeChangeObserver = NotificationCenter.default.addObserver(
      forName: AVAudioSession.routeChangeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      guard let self = self else { return }
      let route = self.currentRoute()
      self.sendEvent("onAudioRouteChange", ["route": route])
    }
  }

  private func stopListening() {
    if let observer = routeChangeObserver {
      NotificationCenter.default.removeObserver(observer)
      routeChangeObserver = nil
    }
  }
}
