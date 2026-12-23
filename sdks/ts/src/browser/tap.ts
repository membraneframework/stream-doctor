declare const currentFrame: number;
declare class AudioWorkletProcessor {
  readonly port: MessagePort;
}
declare function registerProcessor(name: string, processor: typeof AudioWorkletProcessor): void;

registerProcessor(
  "stream-doctor-tap",
  class extends AudioWorkletProcessor {
    process([input]: Float32Array[][], [output]: Float32Array[][]) {
      input.forEach((channel, i) => output[i].set(channel));
      if (input[0]) this.port.postMessage([currentFrame, input[0]]);
      return true;
    }
  }
);
