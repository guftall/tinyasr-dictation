class Capture extends AudioWorkletProcessor {
  constructor() {
    super()
    this.buffer = new Int16Array(2400)
    this.used = 0
    this.port.onmessage = () => {
      this.done = true
      if (this.used) this.port.postMessage(this.buffer.slice(0,this.used))
      this.port.postMessage(null)
    }
  }
  process(inputs) {
    if (this.done) return false
    for (const f of inputs[0][0] || []) {
      this.buffer[this.used++] = Math.max(-32768, Math.min(32767, f*32768))
      if (this.used === this.buffer.length) {
        this.port.postMessage(this.buffer)
        this.used = 0
      }
    }
    return true
  }
}
registerProcessor('capture', Capture)
