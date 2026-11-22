import { NativeModule, requireNativeModule } from "expo";
import {
  AudioRoute,
  BuiltInMicrophonePreferenceResult,
  ExpoAudioRouteModuleEvents,
} from "./ExpoAudioRoute.types";

declare class ExpoAudioRouteModule extends NativeModule<ExpoAudioRouteModuleEvents> {
  getCurrentRouteAsync(): Promise<AudioRoute>;
  preferBuiltInMicrophoneAsync(): Promise<BuiltInMicrophonePreferenceResult>;
  keepMusicPlaybackAsync(): Promise<{ applied: boolean; route?: AudioRoute; reason?: string }>;
  /** iOS only: record the mic natively (voice processing off) and stream it as onMicData. */
  startMicCaptureAsync?(): Promise<{ started: boolean; sampleRate?: number; reason?: string }>;
  stopMicCaptureAsync?(): Promise<boolean>;
}

// This call loads the native module object from the JSI.
export default requireNativeModule<ExpoAudioRouteModule>("ExpoAudioRoute");
