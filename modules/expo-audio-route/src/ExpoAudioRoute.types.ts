export type ExpoAudioRouteModuleEvents = {
  onAudioRouteChange: (params: RouteChangeEvent) => void;
  /** iOS only: 16-bit little-endian mono samples, base64. */
  onMicData: (params: { data: string; rate: number }) => void;
  /** iOS only: recording stopped after repeated interruptions. */
  onMicStopped: (params: { reason: string }) => void;
};

export type RouteChangeEvent = {
  route: AudioRoute;
};

export type AudioRoute =
  | "speaker"
  | "wiredHeadset"
  | "bluetooth"
  | "unknown";

export type BuiltInMicrophonePreferenceResult = {
  applied: boolean;
  available: boolean;
  platform: "ios" | "android";
  reason?: string;
};
