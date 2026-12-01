package expo.modules.audioroute

import android.content.Context
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.MediaRecorder
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.util.Base64
import java.nio.ByteBuffer
import java.nio.ByteOrder
import expo.modules.kotlin.modules.Module
import expo.modules.kotlin.modules.ModuleDefinition

class ExpoAudioRouteModule : Module() {
  private var audioManager: AudioManager? = null
  private var deviceCallback: AudioDeviceCallback? = null

  // Native microphone capture. When the effects web view opened the mic itself,
  // Chromium put the phone in call mode, which lowered and thinned the music (and
  // switching back mid-recording could crash). Recording here keeps the phone in
  // normal media mode; the samples are streamed into the effects web view.
  private val micLock = Any()
  private var recorder: AudioRecord? = null
  private var micThread: Thread? = null
  @Volatile private var micRunning = false

  override fun definition() = ModuleDefinition {
    Name("ExpoAudioRoute")

    Events("onAudioRouteChange", "onMicData", "onMicStopped")

    AsyncFunction("startMicCaptureAsync") {
      return@AsyncFunction startMic()
    }

    AsyncFunction("stopMicCaptureAsync") {
      stopMic()
      return@AsyncFunction true
    }

    OnDestroy {
      stopMic()
    }

    OnCreate {
      audioManager = appContext.reactContext?.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
    }

    AsyncFunction("getCurrentRouteAsync") {
      return@AsyncFunction currentRoute()
    }

    AsyncFunction("preferBuiltInMicrophoneAsync") {
      val manager = audioManager
      val builtInAvailable = manager?.getDevices(AudioManager.GET_DEVICES_INPUTS)?.any {
        it.type == AudioDeviceInfo.TYPE_BUILTIN_MIC
      } == true

      // Android's WebView owns the AudioRecord created by getUserMedia(), so an
      // Expo module cannot force its preferred device. The embedded Web API path
      // selects a built-in input by deviceId before processing begins.
      return@AsyncFunction mapOf(
        "applied" to false,
        "available" to builtInAvailable,
        "platform" to "android",
        "reason" to "webview_device_selection_required"
      )
    }

    // Chromium's WebView puts the phone in call mode when getUserMedia() opens
    // the microphone, which lowers and reroutes the music. Return to normal
    // media playback; the microphone keeps recording in normal mode.
    AsyncFunction("keepMusicPlaybackAsync") {
      val manager = audioManager ?: return@AsyncFunction mapOf("applied" to false, "reason" to "no_audio_manager")
      if (manager.mode != AudioManager.MODE_NORMAL) {
        manager.mode = AudioManager.MODE_NORMAL
      }
      return@AsyncFunction mapOf("applied" to true, "route" to currentRoute())
    }

    OnStartObserving {
      startListening()
    }

    OnStopObserving {
      stopListening()
    }
  }

  private fun startMic(): Map<String, Any> {
    stopMic()
    val manager = audioManager
    if (manager != null && manager.mode != AudioManager.MODE_NORMAL) {
      manager.mode = AudioManager.MODE_NORMAL
    }

    val channel = AudioFormat.CHANNEL_IN_MONO
    val encoding = AudioFormat.ENCODING_PCM_16BIT
    val rate = intArrayOf(48000, 44100).firstOrNull {
      AudioRecord.getMinBufferSize(it, channel, encoding) > 0
    } ?: return mapOf("started" to false, "reason" to "no_supported_sample_rate")
    val minBuffer = AudioRecord.getMinBufferSize(rate, channel, encoding)
    val chunk = rate / 25 // 40 ms per message
    val bufferBytes = maxOf(minBuffer, chunk * 2 * 4)

    val record = try {
      // MIC (not VOICE_COMMUNICATION): no call-style echo cancelling, no call mode.
      AudioRecord(MediaRecorder.AudioSource.MIC, rate, channel, encoding, bufferBytes)
    } catch (e: SecurityException) {
      return mapOf("started" to false, "reason" to "permission_denied")
    } catch (e: Exception) {
      return mapOf("started" to false, "reason" to (e.message ?: "create_failed"))
    }
    if (record.state != AudioRecord.STATE_INITIALIZED) {
      record.release()
      return mapOf("started" to false, "reason" to "init_failed")
    }

    // The phone's own mic picks up less of the music than a headset mic.
    manager?.getDevices(AudioManager.GET_DEVICES_INPUTS)
      ?.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_MIC }
      ?.let { try { record.setPreferredDevice(it) } catch (_: Exception) {} }

    try {
      record.startRecording()
    } catch (e: Exception) {
      record.release()
      return mapOf("started" to false, "reason" to (e.message ?: "start_failed"))
    }
    if (record.recordingState != AudioRecord.RECORDSTATE_RECORDING) {
      record.release()
      return mapOf("started" to false, "reason" to "mic_busy")
    }

    synchronized(micLock) {
      recorder = record
      micRunning = true
      val thread = Thread({ readMic(record, rate, chunk) }, "CinemaShowMic")
      micThread = thread
      thread.start()
    }
    return mapOf("started" to true, "sampleRate" to rate)
  }

  private fun readMic(record: AudioRecord, rate: Int, chunk: Int) {
    try {
      Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO)
    } catch (_: Exception) {}
    val samples = ShortArray(chunk)
    val bytes = ByteBuffer.allocate(chunk * 2).order(ByteOrder.LITTLE_ENDIAN)
    var failures = 0
    while (micRunning) {
      val read = try { record.read(samples, 0, chunk) } catch (_: Exception) { -1 }
      if (!micRunning) break
      if (read > 0) {
        failures = 0
        bytes.clear()
        for (i in 0 until read) bytes.putShort(samples[i])
        val encoded = Base64.encodeToString(bytes.array(), 0, read * 2, Base64.NO_WRAP)
        try {
          sendEvent("onMicData", mapOf("data" to encoded, "rate" to rate))
        } catch (_: Exception) {}
      } else if (read < 0) {
        failures++
        if (failures > 5) {
          micRunning = false
          try { sendEvent("onMicStopped", mapOf("reason" to "read_error_$read")) } catch (_: Exception) {}
          break
        }
        try { Thread.sleep(20) } catch (_: InterruptedException) { break }
      }
    }
  }

  private fun stopMic() {
    val record: AudioRecord?
    val thread: Thread?
    synchronized(micLock) {
      micRunning = false
      record = recorder
      thread = micThread
      recorder = null
      micThread = null
    }
    try { record?.stop() } catch (_: Exception) {}
    try { thread?.join(300) } catch (_: InterruptedException) {}
    try { record?.release() } catch (_: Exception) {}
  }

  private fun currentRoute(): String {
    val manager = audioManager ?: return "unknown"
    val devices = manager.getDevices(AudioManager.GET_DEVICES_OUTPUTS)

    for (device in devices) {
      when (device.type) {
        AudioDeviceInfo.TYPE_WIRED_HEADSET,
        AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
        AudioDeviceInfo.TYPE_USB_HEADSET,
        AudioDeviceInfo.TYPE_USB_DEVICE -> return "wiredHeadset"
        AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
        AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
        AudioDeviceInfo.TYPE_HEARING_AID,
        AudioDeviceInfo.TYPE_BLE_HEADSET,
        AudioDeviceInfo.TYPE_BLE_SPEAKER -> return "bluetooth"
      }
    }

    return "speaker"
  }

  private fun startListening() {
    if (deviceCallback != null) return

    deviceCallback = object : AudioDeviceCallback() {
      override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>?) {
        sendEvent("onAudioRouteChange", mapOf("route" to currentRoute()))
      }

      override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>?) {
        sendEvent("onAudioRouteChange", mapOf("route" to currentRoute()))
      }
    }

    audioManager?.registerAudioDeviceCallback(deviceCallback, Handler(Looper.getMainLooper()))
  }

  private fun stopListening() {
    deviceCallback?.let {
      audioManager?.unregisterAudioDeviceCallback(it)
    }
    deviceCallback = null
  }
}
