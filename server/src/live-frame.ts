// 摄像头实时画面帧缓存：App 前台推帧，网页轮询或 MJPEG 流取帧。
// 只保留前后摄各一帧在内存中，服务重启即失效（App 会持续重推）。

interface LiveFrame {
  data: Buffer;
  capturedAt: string;
  deviceID: string | null;
  receivedAt: number;
}

const frames = new Map<string, LiveFrame>();
const MAX_FRAME_BYTES = 1_500_000;

export function putLiveFrame(side: string, data: Buffer, capturedAt: string, deviceID: string | null): void {
  if (side !== 'front' && side !== 'back') throw new Error('INVALID_SIDE');
  if (!Buffer.isBuffer(data) || data.length === 0 || data.length > MAX_FRAME_BYTES) throw new Error('INVALID_FRAME');
  frames.set(side, { data, capturedAt, deviceID, receivedAt: Date.now() });
}

export function getLiveFrame(side: string): LiveFrame | undefined {
  return frames.get(side === 'front' ? 'front' : 'back');
}

export function liveFrameInfo(): { frontAt: string | null; backAt: string | null; frontAge: number | null; backAge: number | null } {
  const info = (side: string) => {
    const frame = frames.get(side);
    return { at: frame?.capturedAt ?? null, age: frame ? Date.now() - frame.receivedAt : null };
  };
  const front = info('front');
  const back = info('back');
  return { frontAt: front.at, backAt: back.at, frontAge: front.age, backAge: back.age };
}

export function clearLiveFrames(): void {
  frames.clear();
}

export const liveFrameMaxBytes = MAX_FRAME_BYTES;
