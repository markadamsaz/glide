// Turns the mic into 16 kHz mono 16-bit PCM in 100 ms chunks, plus a loudness level for the waveform ring.
class GlidePCM extends AudioWorkletProcessor {
  constructor() {
    super();
    this.ratio = sampleRate / 16000;
    this.pos = 0; this.sum = 0; this.cnt = 0;
    this.buf = new Int16Array(1600); this.n = 0;
    this.blocks = 0; this.energy = 0; this.eN = 0;
    this.port.onmessage = (e) => {
      if (e.data === 'flush' && this.n > 0) { this.post(); }
      if (e.data === 'start') { this.n = 0; this.pos = 0; this.sum = 0; this.cnt = 0; }
    };
  }
  post() {
    const out = this.buf.slice(0, this.n);
    this.port.postMessage(out.buffer, [out.buffer]);
    this.n = 0;
  }
  process(inputs) {
    const ch = inputs[0] && inputs[0][0];
    if (!ch) return true;
    for (let i = 0; i < ch.length; i++) {
      const x = ch[i];
      this.energy += x * x; this.eN++;
      // Box-filter decimation: average the input samples that fall into each 16 kHz output sample.
      this.sum += x; this.cnt++; this.pos += 1;
      if (this.pos >= this.ratio) {
        this.pos -= this.ratio;
        const v = Math.max(-1, Math.min(1, this.sum / this.cnt));
        this.sum = 0; this.cnt = 0;
        this.buf[this.n++] = v < 0 ? v * 0x8000 : v * 0x7fff;
        if (this.n === this.buf.length) this.post();
      }
    }
    if (++this.blocks % 6 === 0) {
      this.port.postMessage({ level: Math.sqrt(this.energy / Math.max(1, this.eN)) });
      this.energy = 0; this.eN = 0;
    }
    return true;
  }
}
registerProcessor('glide-pcm', GlidePCM);
