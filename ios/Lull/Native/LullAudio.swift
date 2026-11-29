import AVFoundation
import os

/// Native sound: the soundscapes, generative music and tones run here (not in the web view),
/// so they keep playing with the screen locked and fade out on the sleep timer.
/// Touch sounds (pops, splits, blubs and stir notes) play here too, so they're instant and never go missing.
/// The breath sound stays in the lamp.
@MainActor
final class LullAudio {
    static let shared = LullAudio()

    private let engine = AVAudioEngine()
    private var node: AVAudioSourceNode?
    private let synth: Synth
    private var timer: DispatchSourceTimer?
    private var running = false, starting = false
    /// Starting the audio hardware can take a moment, so it happens here instead of on the main thread
    /// (keeps the lamp from stuttering at launch).
    private let audioQ = DispatchQueue(label: "lull.audio", qos: .userInitiated)
    var onNote: ((Double) -> Void)?

    private var on = false, music = "off", musicVol: Float = 0.55
    private var nextNote = 2.0
    private var lastPhaseAt = Date.distantPast
    var sleepAt: Date?

    private static let penta: [Float] = [73.42, 82.41, 92.5, 110, 123.47, 146.83, 164.81, 185, 220, 246.94, 293.66, 329.63, 369.99, 440]
    private static let scapeNames = ["drone": "Drone", "underwater": "Underwater", "rain": "Rain", "ocean": "Ocean", "off": "Lull"]

    private init() {
        let sr = AVAudioSession.sharedInstance().sampleRate
        synth = Synth(sampleRate: Float(sr > 0 ? sr : 48000))
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            guard let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
            MainActor.assumeIsolated { self?.restartIfNeeded() }
        }
    }

    func configureSession() {
        audioQ.async {
            let ses = AVAudioSession.sharedInstance()
            try? ses.setCategory(.playback, mode: .default, options: [])
            // a roomier audio buffer: when a menu makes the phone briefly busy, the sound keeps flowing
            // instead of stuttering (Lull's sounds are slow and soft, so the extra ~40 ms isn't noticeable)
            try? ses.setPreferredIOBufferDuration(0.046)
        }
    }

    // MARK: settings from the lamp
    private var lastVolume: Float = 0.8
    /// The app is being quit: stop the sound now and hand the audio back to the system.
    func shutdown() {
        on = false; synth.masterT = 0
        engine.stop(); running = false; timer?.cancel(); timer = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
    /// Play / pause from outside the lamp (the Live Activity button, or the sleep timer running out).
    /// The web lamp can be asleep in the background, so the sound is switched right here, natively.
    func setPlaying(_ v: Bool) {
        on = v
        synth.masterT = v ? lastVolume * 0.9 : 0
        NowPlaying.shared.playing = v && lastVolume > 0.001
        if v { startEngine() } else { stopEngineSoon() }
        onPlayingChanged?(v)
    }
    var onPlayingChanged: ((Bool) -> Void)?

    func update(on: Bool, volume: Float, ambVol: Float, scape: String, music: String, musicVol: Float, hz: Double, hzVol: Float) {
        self.on = on; self.music = music; self.musicVol = musicVol; self.lastVolume = volume
        synth.masterT = on ? volume * 0.9 : 0
        synth.ambT = ambVol * 1.4
        synth.setScape(scape)
        synth.musicT = musicVol * 1.5
        synth.hzFreqT = Float(hz)
        synth.hzT = hz > 0 ? hzVol * 1.2 : 0
        NowPlaying.shared.scapeName = Self.scapeNames[scape] ?? "Lull"
        NowPlaying.shared.playing = on && volume > 0.001
        if on { startEngine() } else { stopEngineSoon() }
    }

    func breathPhase(_ ph: Int) {
        lastPhaseAt = Date()
        if ph == 0, on, music == "bowl" { play("bowl", Self.pick(0, 6), 0.8); nextNote = 9 }
    }
    func chime() { if on { play("bowl", Self.penta[5], 0.9) } }
    /// the breath sound: soft air that swells while the lava breathes (gain and pitch arrive ~7 times a second)
    func breath(gain: Float, freq: Float) {
        synth.brT = on ? gain : 0; synth.brFT = max(120, freq)
        if gain > 0 { startEngine() }
    }

    // MARK: touch sounds (mirror the lamp's web synth)
    private static let scale: [Float] = [220, 261.63, 293.66, 329.63, 392, 440, 523.25, 587.33, 659.25]
    func fx(_ k: String, size: Float, merge: Bool, y: Float, style: String, vol: Float) {
        guard on, vol > 0.001 else { return }
        startEngine()
        let sr = synth.sr
        // a pitch slide from one frequency to another over `secs`
        func slide(_ v: inout Voice, _ from: Float, _ to: Float, _ secs: Float) {
            v.glide = powf(to / from, 1 / (secs * sr)); v.glideN = secs * sr
        }
        switch k {
        case "plip":                                   // a bubble pops: a tiny rising blip
            var v = Voice.partials([(900, 0.05 * vol, 0.12)], attack: 0.005, sr: sr)
            slide(&v, 900, 1700, 0.06); v.dest = 1; synth.add(v)
        case "bloop":                                  // a blob splits: two quick rising bloops
            for i in 0..<2 {
                let f0 = (160 + (1 - size) * 260) * (i == 1 ? 1.5 : 1)
                var v = Voice.partials([(f0, (i == 1 ? 0.1 : 0.2) * vol, 0.32)], attack: 0.012, sr: sr)
                slide(&v, f0, f0 * 2.3, 0.14); v.delay = Float(i) * 0.08 * sr; v.dest = 1; synth.add(v)
            }
        case "blub":                                   // blobs merge: a thick, low, sagging blub
            let base = 55 + (1 - size) * 75 + Float.random(in: 0...12)
            let parts: [(Float, Float, Float)] = [(0, 1, 0.34), (0.11, merge ? 0.72 : 1.35, 0.14)]
            for (dly, mul, pk) in parts {
                let f0 = base * mul * 1.6
                var v = Voice.partials([(f0, pk * vol, 0.42)], attack: 0.02, sr: sr)
                slide(&v, f0, f0 * (merge ? 0.55 : 0.8), 0.32); v.delay = dly * sr; v.dest = 1; synth.add(v)
            }
        case "note":                                   // stirring: a note from the scale, higher near the top
            let S = Self.scale, f = S[max(0, min(S.count - 1, Int((1 - y) * Float(S.count))))]
            var v: Voice
            switch style {
            case "glass": v = Voice.partials([(f * 2, 0.05 * vol, 1.8), (f * 5.52, 0.012 * vol, 0.7)], attack: 0.004, sr: sr)
            case "soft": v = Voice.partials([(f * 0.5, 0.09 * vol, 2.6), (f * 1.5, 0.006 * vol, 1.6), (f * 2.5, 0.002 * vol, 1)], attack: 0.18, sr: sr)
            default: v = Voice.partials([(f, 0.07 * vol, 2.2), (f * 2.005, 0.015 * vol, 1.4)], attack: 0.06, sr: sr)
            }
            v.dest = 2; synth.add(v)
        default: break
        }
    }

    // MARK: engine
    private func startEngine() {
        if running || starting { return }
        let s = synth
        let fmt = AVAudioFormat(standardFormatWithSampleRate: Double(s.sr), channels: 2)!
        if node == nil {
            let n = Self.makeNode(s, fmt)
            engine.attach(n)
            engine.connect(n, to: engine.mainMixerNode, format: fmt)
            node = n
        }
        starting = true
        let eng = engine
        audioQ.async { [weak self] in
            var ok = true
            do {
                try AVAudioSession.sharedInstance().setActive(true)
                eng.prepare()
                try eng.start()
            } catch { ok = false }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.starting = false
                    self.running = ok
                    if ok { self.startTimer() }
                }
            }
        }
    }
    private var stopWork: DispatchWorkItem?
    /// built outside the main actor: this block runs on the real-time audio thread
    nonisolated private static func makeNode(_ s: Synth, _ fmt: AVAudioFormat) -> AVAudioSourceNode {
        AVAudioSourceNode(format: fmt) { _, _, frameCount, abl -> OSStatus in
            let bufs = UnsafeMutableAudioBufferListPointer(abl)
            guard bufs.count >= 2, let l = bufs[0].mData?.assumingMemoryBound(to: Float.self),
                  let r = bufs[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            s.render(Int(frameCount), l, r)
            return noErr
        }
    }
    private func stopEngineSoon() {
        stopWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.on, self.running else { return }
                self.engine.pause(); self.running = false; self.timer?.cancel(); self.timer = nil
            }
        }
        stopWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: w)
    }
    private func restartIfNeeded() {
        guard on else { return }
        running = false; starting = false
        startEngine()
    }

    // MARK: the slow generative player + sleep fade (runs every 0.1 s, also in the background)
    private func startTimer() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 0.1, repeating: 0.1)
        t.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.tick(0.1) } }
        t.resume(); timer = t
    }
    private func tick(_ dt: Double) {
        if let at = sleepAt, Date() > at {
            let left = 1 - Date().timeIntervalSince(at) / 40
            synth.sleepT = Float(max(0, left))
            // faded all the way out: actually stop, so the phone isn't playing silence all night
            // (the fade stays at zero until the sound is switched on again, so nothing swells back up)
            if left <= 0 { sleepAt = nil; if on { setPlaying(false) }; return }
        } else if on { synth.sleepT = 1 }
        guard on, music != "off", musicVol > 0.001 else { return }
        nextNote -= dt
        guard nextNote <= 0 else { return }
        let P = Self.penta
        switch music {
        case "bowl":
            if Date().timeIntervalSince(lastPhaseAt) > 15 { play("bowl", Self.pick(0, 7), 1) }
            nextNote = 8 + Double.random(in: 0...7)
        case "piano":
            let i = Int.random(in: 3...10); play("piano", P[i], 1)
            if Double.random(in: 0...1) < 0.35 { after(0.38) { $0.play("piano", P[min(i + 2, 13)], 0.7) } }
            nextNote = 2.4 + Double.random(in: 0...3.6)
        case "harp":
            let i = Int.random(in: 4...9), n = Int.random(in: 2...4)
            for k in 0..<n { after(Double(k) * 0.23) { $0.play("harp", P[min(i + k, 13)], Float(0.8 - Double(k) * 0.12)) } }
            nextNote = 3.5 + Double.random(in: 0...4)
        case "pad":
            play("pad", Self.pick(0, 5), 1)
            nextNote = 8 + Double.random(in: 0...4)
        default: break
        }
    }
    private func after(_ s: Double, _ f: @escaping (LullAudio) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + s) { [weak self] in MainActor.assumeIsolated { if let self { f(self) } } }
    }
    private static func pick(_ lo: Int, _ hi: Int) -> Float { penta[Int.random(in: lo..<hi)] }

    // one instrument note (mirrors the lamp's web synth), and a glow in the lava
    private func play(_ kind: String, _ f: Float, _ vel: Float) {
        let sr = synth.sr
        switch kind {
        case "bowl":
            let ms: [Float] = [1, 2.76, 5.4, 8.93], amps: [Float] = [0.1, 0.04, 0.018, 0.007]
            synth.add(Voice.partials((0..<4).map { (f * 2 * ms[$0], amps[$0] * vel, 9 - ms[$0] * 0.6) }, attack: 0.02, sr: sr))
            synth.add(Voice.partials((0..<4).map { (f * 2 * ms[$0] * 1.003, amps[$0] * vel * 0.6, max(1, 8 - ms[$0] * 0.6)) }, attack: 0.02, sr: sr))
        case "piano":
            synth.add(Voice.partials([(f * 2, 0.11 * vel, 3.4), (f * 6, 0.11 / 9 * vel, 2.2), (f * 10, 0.11 / 25 * vel, 1.4), (f * 4, 0.025 * vel, 1.4)], attack: 0.006, sr: sr))
        case "harp":
            synth.add(Voice.partials([(f * 2, 0.09 * vel, 2.2), (f * 6, 0.015 * vel, 0.6), (f * 4, 0.02 * vel, 0.9)], attack: 0.003, sr: sr))
        case "pad":
            for (i, m) in [Float(1), 1.5, 2].enumerated() {
                synth.add(Voice.pad(f * m * powf(2, Float(i - 1) * 6 / 1200), peak: 0.03 * vel, sr: sr))
            }
        default: return
        }
        onNote?(Double(kind == "pad" ? 0.5 : 0.8) * Double(vel))
    }
}

/// One sounding note: up to four decaying sine partials, or a slow pad.
struct Voice {
    var freq = SIMD4<Float>(repeating: 0), amp = SIMD4<Float>(repeating: 0), decay = SIMD4<Float>(repeating: 1), phase = SIMD4<Float>(repeating: 0)
    var attack: Float = 1, age: Float = 0, isPad = false, peak: Float = 0
    var glide: Float = 1, glideN: Float = 0      // per-sample pitch multiplier, for how many samples
    var delay: Float = 0                         // samples of silence before it starts
    var dest: UInt8 = 0                          // 0 music, 1 touch sound (dry), 2 touch note (with echo)

    static func partials(_ p: [(Float, Float, Float)], attack: Float, sr: Float) -> Voice {
        var v = Voice()
        for (i, x) in p.prefix(4).enumerated() {
            v.freq[i] = x.0; v.amp[i] = x.1
            v.decay[i] = expf(logf(1e-4) / (max(x.2, 0.05) * sr))   // like an exponential ramp to silence
        }
        v.attack = max(1, attack * sr)
        return v
    }
    static func pad(_ f: Float, peak: Float, sr: Float) -> Voice {
        var v = Voice(); v.freq[0] = f; v.isPad = true; v.peak = peak; return v
    }
}

/// The sample-by-sample synthesiser. Targets are set from the main thread; render runs on the audio thread.
final class Synth {
    let sr: Float
    // targets
    var masterT: Float = 0, ambT: Float = 1, musicT: Float = 0.8, hzT: Float = 0, hzFreqT: Float = 0, sleepT: Float = 1
    var brT: Float = 0, brFT: Float = 500      // breath sound: loudness and pitch
    private var scapeT = SIMD4<Float>(1, 0, 0, 0)           // drone, underwater, rain, ocean
    // smoothed values
    private var master: Float = 0, amb: Float = 1, mus: Float = 0.8, hzG: Float = 0, hzF: Float = 0, sleep: Float = 1
    private var scapeG = SIMD4<Float>(0, 0, 0, 0)
    // incoming notes
    private let inbox = OSAllocatedUnfairLock(initialState: [Voice]())
    private var voices: [Voice] = []
    private var spare: [Voice] = { var a = [Voice](); a.reserveCapacity(32); return a }()

    // noise
    private var rng: UInt32 = 0x9E3779B9, brown: Float = 0
    // drone
    private let droneF: [Float] = [55, 82.41, 110.2, 164.8, 220.4], droneA: [Float] = [0.45, 0.3, 0.22, 0.12, 0.05]
    private var dronePh = [Float](repeating: 0, count: 5), droneL = [Float](repeating: 0, count: 5), droneLR: [Float]
    private var droneFilt = Biquad(), droneNoise = Biquad()
    // underwater / rain / ocean
    private var uwF = Biquad(), humPh: Float = 0
    private var rainH = Biquad(), rainL = Biquad(), rainR = Biquad()
    private var ocL = Biquad(), ocH = Biquad()
    // tone
    private var hzPh = SIMD4<Float>(repeating: 0)
    // breath
    private var brG: Float = 0, brF: Float = 500, brBP = Biquad()
    // echo for music
    private var echo: [Float], echoI = 0, echoLP = Biquad()
    private var t: Double = 0, ctl = 0

    init(sampleRate: Float) {
        sr = sampleRate
        droneLR = (0..<5).map { _ in Float.random(in: 0.04...0.13) }
        echo = [Float](repeating: 0, count: Int(sampleRate * 0.37))
        droneNoise.set(.lowpass, 420, 0.707, sr)
        rainH.set(.highpass, 1400, 0.707, sr); rainL.set(.lowpass, 7000, 0.707, sr); rainR.set(.lowpass, 500, 0.707, sr)
        ocH.set(.highpass, 2200, 0.707, sr)
        echoLP.set(.lowpass, 1600, 0.707, sr)
        voices.reserveCapacity(64)
    }

    func setScape(_ id: String) {
        scapeT = SIMD4<Float>(id == "drone" ? 1 : 0, id == "underwater" ? 1 : 0, id == "rain" ? 1 : 0, id == "ocean" ? 1 : 0)
    }
    func add(_ v: Voice) { inbox.withLock { if $0.count < 32 { $0.append(v) } } }

    @inline(__always) private func white() -> Float {
        rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5
        return Float(Int32(bitPattern: rng)) / 2_147_483_648
    }

    func render(_ n: Int, _ L: UnsafeMutablePointer<Float>, _ R: UnsafeMutablePointer<Float>) {
        // pick up new notes without allocating memory here (allocation on the audio thread causes clicks)
        inbox.withLockIfAvailable { st in
            if st.isEmpty { return }
            swap(&st, &spare)
        }
        if !spare.isEmpty {
            for v in spare where voices.count < 56 { voices.append(v) }
            spare.removeAll(keepingCapacity: true)
        }
        let twoPi: Float = 2 * .pi, inv = 1 / sr
        let kFast = 1 - expf(-1 / (0.15 * sr)), kSlow = 1 - expf(-1 / (1.4 * sr)), kMaster = 1 - expf(-1 / (0.5 * sr))
        let kBr = 1 - expf(-1 / (0.25 * sr))
        for i in 0..<n {
            // slowly changing things, every 64 samples
            if ctl == 0 {
                let ts = Float(t)
                droneFilt.set(.lowpass, max(120, 340 + 110 * sinf(twoPi * 0.035 * ts)), 0.8, sr)
                uwF.set(.lowpass, 230 + 70 * sinf(twoPi * 0.05 * ts), 1.2, sr)
                ocL.set(.lowpass, max(150, 650 + 380 * sinf(twoPi * 0.085 * ts)), 0.707, sr)
                brBP.set(.bandpass, brF, 0.7, sr)
            }
            ctl = (ctl + 1) & 63
            t += Double(inv)
            let ts = Float(t)

            master += (masterT - master) * kMaster
            sleep += (sleepT - sleep) * kFast
            amb += (ambT - amb) * kFast
            mus += (musicT - mus) * kFast
            scapeG += (scapeT - scapeG) * kSlow

            let w = white()
            // breath: band-passed air, eased so it never clicks
            brG += (brT - brG) * kBr
            brF += (brFT - brF) * kBr
            let br = brG > 1e-4 ? brBP.process(w) * brG : 0
            brown = (brown + 0.02 * w) / 1.02
            let b = brown * 3.5

            // ---- soundscape
            var sc: Float = 0
            if scapeG[0] > 1e-4 {
                var s: Float = 0
                for k in 0..<5 {
                    dronePh[k] += twoPi * droneF[k] * inv; if dronePh[k] > twoPi { dronePh[k] -= twoPi }
                    droneL[k] += twoPi * droneLR[k] * inv; if droneL[k] > twoPi { droneL[k] -= twoPi }
                    s += sinf(dronePh[k]) * droneA[k] * (1 + 0.5 * sinf(droneL[k]))
                }
                sc += scapeG[0] * 0.5 * (droneFilt.process(s) + 0.35 * droneNoise.process(b))
            }
            if scapeG[1] > 1e-4 {
                humPh += twoPi * 41 * inv; if humPh > twoPi { humPh -= twoPi }
                sc += scapeG[1] * (1.3 * uwF.process(b) + sinf(humPh) * (0.18 + 0.08 * sinf(twoPi * 0.08 * ts)))
            }
            if scapeG[2] > 1e-4 {
                sc += scapeG[2] * (rainL.process(rainH.process(w)) * (0.16 + 0.03 * sinf(twoPi * 0.11 * ts)) + 0.5 * rainR.process(b))
            }
            if scapeG[3] > 1e-4 {
                let swell = sinf(twoPi * 0.085 * ts)
                sc += scapeG[3] * (ocL.process(b) * max(0, 0.55 + 0.45 * swell) + ocH.process(w) * max(0, 0.04 + 0.035 * swell))
            }
            sc *= amb

            // ---- steady tone: two voices a hair apart, fading through silence when the pitch changes
            let hzTarget: Float = (hzF == hzFreqT) ? hzT : 0
            hzG += (hzTarget - hzG) * kFast * 0.3
            if hzG < 1e-4 && hzF != hzFreqT { hzF = hzFreqT; hzPh = .zero }
            var tone: Float = 0
            if hzG > 1e-4 && hzF > 0 {
                let fr = SIMD4<Float>(hzF - 0.9, hzF + 0.9, 2 * hzF - 1.8, 2 * hzF + 1.8)
                hzPh += fr * (twoPi * inv)
                for k in 0..<4 where hzPh[k] > twoPi { hzPh[k] -= twoPi }
                tone = (0.06 * (sinf(hzPh[0]) + sinf(hzPh[1])) + 0.012 * (sinf(hzPh[2]) + sinf(hzPh[3]))) * hzG
            }

            // ---- music voices and touch sounds
            var m: Float = 0, fd: Float = 0, fe: Float = 0
            var j = 0
            while j < voices.count {
                var v = voices[j]
                if v.age < v.delay { v.age += 1; voices[j] = v; j += 1; continue }
                var out: Float = 0, alive = true
                if v.isPad {
                    let A = 4 * sr, D = 7 * sr
                    let e: Float = v.age < A ? v.age / A : max(0, 1 - (v.age - A) / D)
                    v.phase[0] += twoPi * v.freq[0] * inv; if v.phase[0] > twoPi { v.phase[0] -= twoPi }
                    var s: Float = 0
                    for h in 1...6 { s += sinf(v.phase[0] * Float(h)) / powf(Float(h), 1.6) }
                    out = s * v.peak * e
                    alive = v.age < A + D
                } else {
                    let age = v.age - v.delay
                    let a = min(1, age / v.attack)
                    if age < v.glideN { v.freq *= v.glide }
                    v.phase += v.freq * (twoPi * inv)
                    for k in 0..<4 where v.phase[k] > twoPi { v.phase[k] -= twoPi }
                    out = (v.amp[0] * sinf(v.phase[0]) + v.amp[1] * sinf(v.phase[1]) + v.amp[2] * sinf(v.phase[2]) + v.amp[3] * sinf(v.phase[3])) * a
                    if age >= v.attack { v.amp *= v.decay }
                    alive = v.amp.max() > 1e-5
                }
                v.age += 1
                switch v.dest { case 1: fd += out; case 2: fe += out; default: m += out }
                if alive { voices[j] = v; j += 1 } else { voices.swapAt(j, voices.count - 1); voices.removeLast() }
            }
            m *= mus
            // a soft echo on the music
            let d = echo[echoI]
            let dl = echoLP.process(d)
            echo[echoI] = (m + fe) * 0.55 + dl * 0.42
            echoI += 1; if echoI >= echo.count { echoI = 0 }
            m += dl + fe + fd

            let x = tanhf((sc + tone + m + br) * master * sleep)
            L[i] = x; R[i] = x
        }
    }
}

/// Standard RBJ biquad filter.
struct Biquad {
    enum Kind { case lowpass, highpass, bandpass }
    var b0: Float = 1, b1: Float = 0, b2: Float = 0, a1: Float = 0, a2: Float = 0, z1: Float = 0, z2: Float = 0
    mutating func set(_ k: Kind, _ f: Float, _ q: Float, _ sr: Float) {
        let w = 2 * Float.pi * min(f, sr * 0.45) / sr, c = cosf(w), al = sinf(w) / (2 * q), a0 = 1 + al
        switch k {
        case .lowpass: b0 = (1 - c) / 2 / a0; b1 = (1 - c) / a0; b2 = b0
        case .highpass: b0 = (1 + c) / 2 / a0; b1 = -(1 + c) / a0; b2 = b0
        case .bandpass: b0 = al / a0; b1 = 0; b2 = -al / a0
        }
        a1 = -2 * c / a0; a2 = (1 - al) / a0
    }
    @inline(__always) mutating func process(_ x: Float) -> Float {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }
}
