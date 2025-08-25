import Foundation
import Accelerate
import AVFoundation

// MARK: - CLI

struct OboeLab {
    /// Program entry point.
    ///
    /// Discussion:
    /// Calls `run()` and exits the process with a non-zero code on error after
    /// printing a concise diagnostic to stderr. This mirrors typical UNIX CLI behavior.
    ///
    /// - Throws: Never (errors are handled internally and cause `exit(1)`).
    ///
    /// Example:
    /// ```bash
    /// ./OboeLab synth --f0 440 --dur 2 --partials "1:1,2:0.35,3:0.28@3.01"
    /// ```
    static func main() {
        do {
            try run()
        } catch {
            fputs("Error: \(error)\n", stderr)
            exit(1)
        }
    }

    /// Parse the top-level command and dispatch to subcommands.
    ///
    /// Discussion:
    /// Accepts `synth` or `analyze` followed by their specific options. If no command
    /// is provided, prints usage. Unknown commands cause a diagnostic and exit.
    ///
    /// - Throws: `CLIError` propagated from subcommands for invalid options or values.
    static func run() throws {
        var args = Array(CommandLine.arguments.dropFirst())
        guard let cmd = args.first else { printUsage(); return }
        args.removeFirst()

        switch cmd {
        case "synth":   try SynthCLI.run(args: args)
        case "analyze": try AnalyzeCLI.run(args: args)
        case "--help", "-h", "help": printUsage()
        default:
            fputs("Unknown command: \(cmd)\n\n", stderr)
            printUsage()
            exit(2)
        }
    }

    /// Print CLI usage and options for `synth` and `analyze`.
    ///
    /// Discussion:
    /// Mirrors the README options table and serves as the built-in help.
    static func printUsage() {
        print("""
        OboeLab – reverse-engineer instrument timbre (Swift + Accelerate)

        Usage:
          OboeLab synth   [options]     # additive synthesis -> WAV + spectrum
          OboeLab analyze [options]     # spectral analysis of WAV

        synth options:
          --f0 <hz>                Fundamental frequency (default 440)
          --dur <sec>              Duration seconds (default 2.0)
          --fs <hz>                Sample rate (default 44100)
          --partials "<spec>"      k:amp[@ratio], e.g. "1:1,2:0.2,3:0.1@3.01"
          --noise <amp>            Gaussian noise amplitude (default 0)
          --adsr "A,D,S,R"         Sec,sec,level,sec (default 0.02,0.12,0.8,0.2)
          --vibratoHz <hz>         Vibrato frequency (default 0)
          --vibratoCents <cents>   Vibrato depth ±cents (default 0)
          --tremoloHz <hz>         Tremolo frequency (default 0)
          --tremoloDepth <0..1>    Tremolo depth (default 0)
          --out <wav>              Output WAV (default oboe.wav)
          --csv <csv>              Spectrum CSV (default spectrum.csv)
          --peaks <n>              Top-N peaks to print (default 10)

        analyze options:
          --in <wav>               Input WAV path
          --fs <hz>                Override sample rate (optional)
          --win <n>                FFT window size (pow2, default auto)
          --peaks <n>              Top-N peaks to show (default 12)
          --f0 <hz>                Known fundamental (optional)
          --csv <csv>              Spectrum CSV (default spectrum.csv)
        """)
    }
}

// MARK: - Synthesis CLI

/// CLI implementation for the `synth` subcommand.
enum SynthCLI {
    /// Run additive synthesis with command-line options.
    ///
    /// Discussion:
    /// Parses numeric options (sample rate, frequency, duration), a partials spec
    /// string, noise/ADSR, vibrato/tremolo, then synthesizes a waveform and writes
    /// a WAV and spectrum CSV. Also prints the top-N peaks for quick inspection.
    ///
    /// Parameters:
    /// - args: Arguments following `synth`.
    ///
    /// Throws:
    /// - `CLIError` for unknown options or malformed values.
    /// - Rethrows I/O errors when writing WAV/CSV.
    static func run(args: [String]) throws {
        var fs = 44_100.0, f0 = 440.0, dur = 2.0
        var partialSpec = "1:1.0,2:0.2,3:0.1@3.01"
        var noiseAmp = 0.0
        var adsr: (Double, Double, Double, Double) = (0.02, 0.12, 0.8, 0.2)
        var vibratoHz = 0.0, vibratoCents = 0.0
        var tremoloHz = 0.0, tremoloDepth = 0.0
        var outPath = "oboe.wav", csvPath = "spectrum.csv"
        var topN = 10

        var it = args.makeIterator()
        while let k = it.next() {
            switch k {
            case "--fs":            fs = Double(it.next()!)!
            case "--f0":            f0 = Double(it.next()!)!
            case "--dur":           dur = Double(it.next()!)!
            case "--partials":      partialSpec = it.next()!
            case "--noise":         noiseAmp = Double(it.next()!)!
            case "--adsr":          adsr = parseADSR(it.next()!)
            case "--vibratoHz":     vibratoHz = Double(it.next()!)!
            case "--vibratoCents":  vibratoCents = Double(it.next()!)!
            case "--tremoloHz":     tremoloHz = Double(it.next()!)!
            case "--tremoloDepth":  tremoloDepth = Double(it.next()!)!
            case "--out":           outPath = it.next()!
            case "--csv":           csvPath = it.next()!
            case "--peaks":         topN = Int(it.next()!)!
            default: throw CLIError("Unknown synth option: \(k)")
            }
        }

        let n = Int((dur * fs).rounded())
        let partials = try parsePartials(partialSpec)

        let sig = synthAdditive(
            n: n, fs: fs, f0: f0,
            partials: partials,
            noiseAmp: noiseAmp,
            adsr: adsr,
            vibratoHz: vibratoHz,
            vibratoCents: vibratoCents,
            tremoloHz: tremoloHz,
            tremoloDepth: tremoloDepth
        )

        try writeWAV16Mono(path: outPath, fs: fs, x: sig)
        print("Wrote \(outPath)")

        let (freqs, mags) = magnitudeSpectrum(x: sig, fs: fs)
        try writeSpectrumCSV(path: csvPath, freqs: freqs, mags: mags)
        print("Wrote \(csvPath) with \(mags.count) points (0–\(Int(fs/2)) Hz).")

        let peaks = topPeaks(freqs: freqs, mags: mags, count: topN, minHz: 50, maxHz: fs/2 - 1)
        print("Top \(topN) spectral peaks:")
        for (f, a) in peaks {
            print(String(format: "  %8.2f Hz  mag %.5f", f, a))
        }
    }

    /// Parse an ADSR spec string into `(A,D,S,R)`.
    ///
    /// Discussion:
    /// Accepts comma-separated values in seconds for A, D, R and a unitless sustain level S.
    /// Missing components are defaulted.
    ///
    /// Parameters:
    /// - s: String like "0.02,0.12,0.8,0.2".
    ///
    /// Returns: `(attackSec, decaySec, sustainLevel, releaseSec)`.
    static func parseADSR(_ s: String) -> (Double,Double,Double,Double) {
        let p = s.split(separator: ",").map { Double($0.trimmingCharacters(in: .whitespaces)) ?? 0 }
        return (p[safe:0] ?? 0.02, p[safe:1] ?? 0.12, p[safe:2] ?? 0.8, p[safe:3] ?? 0.2)
    }
}

// MARK: - Analyze CLI

/// CLI implementation for the `analyze` subcommand.
enum AnalyzeCLI {
    /// Analyze a WAV to compute a single-sided magnitude spectrum, print peaks,
    /// estimate harmonics, and emit a suggested `--partials` string.
    ///
    /// Parameters:
    /// - args: Arguments following `analyze`.
    ///
    /// Throws:
    /// - `CLIError` for missing `--in` or unknown options; rethrows I/O errors.
    static func run(args: [String]) throws {
        var inPath: String?
        var fsOverride: Double?
        var nFFT: Int?
        var topN = 12
        var f0Known: Double?
        var csvPath = "spectrum.csv"

        var it = args.makeIterator()
        while let k = it.next() {
            switch k {
            case "--in":     inPath = it.next()
            case "--fs":     fsOverride = Double(it.next()!)!
            case "--win":    nFFT = Int(it.next()!)!
            case "--peaks":  topN = Int(it.next()!)!
            case "--f0":     f0Known = Double(it.next()!)!
            case "--csv":    csvPath = it.next()!
            default:         throw CLIError("Unknown analyze option: \(k)")
            }
        }
        guard let path = inPath else { throw CLIError("--in <wav> required") }

        let (fs, mono) = try readWAVMono(path: path, fsOverride: fsOverride)

        let n = mono.count
        let pow2 = 1 << Int(floor(log2(Double(max(256, n)))))
        let N = nFFT.map { nearestPow2($0) } ?? min(pow2, 1<<18)

        let x = Array(mono.prefix(N))
        let (freqs, mags) = magnitudeSpectrum(x: x, fs: fs)
        try writeSpectrumCSV(path: csvPath, freqs: freqs, mags: mags)
        print("Analyzed \(path) @ \(Int(fs)) Hz; FFT \(freqs.count*2) -> wrote \(csvPath).")

        let peaks = topPeaks(freqs: freqs, mags: mags, count: topN, minHz: 50, maxHz: fs/2 - 1)
        print("Top \(topN) spectral peaks:")
        for (f, a) in peaks {
            print(String(format:"  %8.2f Hz  mag %.5f", f, a))
        }

        let f0 = f0Known ?? (peaks.first { $0.0 >= 80 && $0.0 <= 1200 }?.0 ?? peaks.first?.0 ?? 440)
        print(String(format: "Estimated fundamental f0 ≈ %.2f Hz (override with --f0)", f0))

        let model = estimateHarmonics(freqs: freqs, mags: mags, f0: f0, maxHarmonics: 12)
        let partialString = modelToPartialString(model: model)
        print("Suggested --partials:")
        print("  \(partialString)")
    }
}

// MARK: - Core DSP

/// Parse a partial specification string into `(k, amplitude, ratio)` tuples.
///
/// Discussion:
/// The input consists of comma-separated terms in the form `k:amp[@ratio]`,
/// where `k` is the harmonic index, `amp` is linear amplitude, and `@ratio`
/// optionally provides an inharmonic multiplier relative to `f0` (defaults to `k`).
/// An empty string yields a single fundamental `(1, 1.0, 1.0)`.
///
/// Parameters:
/// - spec: Partial specification string, e.g., "1:1.0,2:0.2,3:0.1@3.01".
///
/// Returns: Array of tuples for use by the synthesizer.
///
/// Throws: `CLIError` if a token is malformed.
func parsePartials(_ spec: String) throws -> [(k: Int, amp: Double, ratio: Double)] {
    if spec.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return [(1,1.0,1.0)]
    }
    var out: [(k:Int, amp:Double, ratio:Double)] = []
    for token in spec.split(separator: ",") {
        let t = token.trimmingCharacters(in: .whitespaces)
        let parts = t.split(separator: ":")
        guard parts.count >= 2 else { throw CLIError("Bad partial: \(t)") }
        let k = Int(parts[0]) ?? 1
        let rest = String(parts[1])
        let ampRatio = rest.split(separator: "@")
        let amp = Double(ampRatio[0]) ?? 0.0
        let ratio = ampRatio.count > 1 ? (Double(ampRatio[1]) ?? Double(k)) : Double(k)
        out.append((k, amp, ratio))
    }
    return out
}

/// Generate an additive sinusoidal signal with optional noise, ADSR, vibrato, and tremolo.
///
/// Discussion:
/// - Each partial oscillates at `ratio * f0` with linear amplitude `amp`.
/// - Vibrato depth is specified in cents and converted to multiplicative deviation:
///   `depth = 2^(vibratoCents/1200) - 1` applied to instantaneous phase increment.
/// - Tremolo is applied as an LFO in the amplitude domain with depth in [0,1].
///
/// Parameters:
/// - n: Number of output samples.
/// - fs: Sample rate in Hz.
/// - f0: Fundamental frequency in Hz.
/// - partials: `(k, amplitude, ratio)` list; omit `@ratio` to use harmonic `k`.
/// - noiseAmp: Standard deviation of zero-mean Gaussian noise to add after synthesis.
/// - adsr: Envelope parameters (A seconds, D seconds, S level, R seconds).
/// - vibratoHz: Vibrato LFO frequency in Hz.
/// - vibratoCents: Peak vibrato depth in cents.
/// - tremoloHz: Tremolo LFO frequency in Hz.
/// - tremoloDepth: Tremolo depth in [0,1].
///
/// Returns: Synthesized mono signal of length `n`.
func synthAdditive(
    n: Int, fs: Double, f0: Double,
    partials: [(k:Int, amp:Double, ratio:Double)],
    noiseAmp: Double,
    adsr: (A:Double, D:Double, S:Double, R:Double),
    vibratoHz: Double, vibratoCents: Double,
    tremoloHz: Double, tremoloDepth: Double
) -> [Double] {
    var x = [Double](repeating: 0, count: n)
    let twoPi = 2.0 * Double.pi

    let vibDepth = pow(2.0, vibratoCents/1200.0) - 1.0
    var vibPhase = 0.0
    let vibInc = twoPi * vibratoHz / fs

    let env = adsrEnvelope(n: n, fs: fs, A: adsr.A, D: adsr.D, S: adsr.S, R: adsr.R)

    var phase = [Double](repeating: 0, count: partials.count)
    var inc   = [Double](repeating: 0, count: partials.count)
    for i in 0..<partials.count {
        let freq = partials[i].ratio * f0
        inc[i] = twoPi * freq / fs
    }

    for t in 0..<n {
        let vib = (vibratoHz > 0 ? sin(vibPhase) * vibDepth : 0.0)
        vibPhase += vibInc
        if vibPhase > twoPi { vibPhase -= twoPi }

        var s = 0.0
        for (j, p) in partials.enumerated() {
            phase[j] += inc[j] * (1.0 + vib)
            if phase[j] > twoPi { phase[j] -= twoPi }
            s += p.amp * sin(phase[j])
        }

        let trem = (tremoloHz > 0 ? (1.0 - tremoloDepth) + tremoloDepth * (0.5 * (sin(twoPi * tremoloHz * Double(t)/fs) + 1.0)) : 1.0)
        x[t] = env[t] * trem * s
    }

    if noiseAmp > 0 {
        var noise = gaussianNoise(count: n, sigma: noiseAmp)
        vDSP_vaddD(x, 1, &noise, 1, &x, 1, vDSP_Length(n))
    }
    return x
}

/// Construct a discrete ADSR envelope of length `n` samples with linear segments.
///
/// Returns: Envelope values in [0,1] sized as A+D+S+R ≈ n (truncated/padded to n).
func adsrEnvelope(n: Int, fs: Double, A: Double, D: Double, S: Double, R: Double) -> [Double] {
    let aN = Int(max(1, (A*fs).rounded()))
    let dN = Int(max(1, (D*fs).rounded()))
    let rN = Int(max(1, (R*fs).rounded()))
    let sN = max(0, n - (aN + dN + rN))

    var env: [Double] = []
    if aN > 0 {
        let rise = (0..<aN).map { Double($0)/Double(max(1,aN-1)) }
        env += rise
    }
    if dN > 0 {
        let dec = (0..<dN).map { 1.0 - (1.0 - S) * (Double($0)/Double(max(1,dN-1))) }
        env += dec
    }
    if sN > 0 { env += [Double](repeating: S, count: sN) }
    if rN > 0 {
        let rel = (0..<rN).map { S * (1.0 - Double($0)/Double(max(1,rN-1))) }
        env += rel
    }
    if env.count < n { env += [Double](repeating: 0.0, count: n - env.count) }
    return Array(env.prefix(n))
}

/// Generate zero-mean Gaussian noise using the Box–Muller transform.
///
/// Parameters:
/// - count: Number of samples.
/// - sigma: Standard deviation.
///
/// Returns: Noise vector of length `count`.
func gaussianNoise(count: Int, sigma: Double) -> [Double] {
    var out = [Double]()
    out.reserveCapacity(count)
    while out.count < count {
        let u1 = max(Double.random(in: 0..<1), 1e-12)
        let u2 = Double.random(in: 0..<1)
        let r = sqrt(-2.0 * log(u1))
        let theta = 2 * Double.pi * u2
        out.append(r * cos(theta) * sigma)
        if out.count < count { out.append(r * sin(theta) * sigma) }
    }
    return out
}

/// Compute single-sided magnitude spectrum of real input.
///
/// Discussion:
/// Applies a Hann window, computes a radix-2 FFT via Accelerate vDSP, normalizes by 1/N,
/// and doubles interior bins to form a single-sided spectrum compliant with common DSP
/// conventions. Returns frequency bins (Hz) and magnitudes.
func magnitudeSpectrum(x: [Double], fs: Double) -> ([Double],[Double]) {
    let n = nearestPow2(x.count)
    var xw = Array(x.prefix(n))

    var win = [Double](repeating: 0, count: n)
    vDSP_hann_windowD(&win, vDSP_Length(n), Int32(vDSP_HANN_NORM))
    vDSP_vmulD(xw, 1, win, 1, &xw, 1, vDSP_Length(n))

    let log2n = vDSP_Length(Int(log2(Double(n))))
    guard let setup = vDSP_create_fftsetupD(log2n, FFTRadix(kFFTRadix2)) else { fatalError("FFT setup failed") }
    defer { vDSP_destroy_fftsetupD(setup) }

    var realp = [Double](repeating: 0, count: n/2)
    var imagp = [Double](repeating: 0, count: n/2)

    realp.withUnsafeMutableBufferPointer { rbuf in
        imagp.withUnsafeMutableBufferPointer { ibuf in
            var split = DSPDoubleSplitComplex(realp: rbuf.baseAddress!, imagp: ibuf.baseAddress!)

            var inter = [DSPDoubleComplex](repeating: .init(), count: n/2)
            for i in 0..<n/2 { inter[i] = DSPDoubleComplex(real: xw[2*i], imag: xw[2*i+1]) }
            inter.withUnsafeBufferPointer { ib in
                vDSP_ctozD(ib.baseAddress!, 2, &split, 1, vDSP_Length(n/2))
            }

            vDSP_fft_zripD(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
        }
    }

    let half = n/2
    var mags = [Double](repeating: 0, count: half + 1)
    mags[0] = abs(realp[0])
    if half > 1 {
        for k in 1..<half { mags[k] = hypot(realp[k], imagp[k]) }
        mags[half] = abs(imagp[0])
    }

    let scale = 1.0 / Double(n)
    vDSP_vsmulD(mags, 1, [scale], &mags, 1, vDSP_Length(mags.count))
    if half > 1 { for k in 1..<half { mags[k] *= 2.0 } }

    let df = fs / Double(n)
    let freqs = (0...half).map { Double($0) * df }
    return (freqs, mags)
}

/// Extract the top-N local maxima from a magnitude spectrum within a passband.
///
/// Notes:
/// - Enforces a minimum ~5 Hz spacing between kept peaks to avoid near-duplicates.
///
/// Returns: Array of `(frequencyHz, magnitude)` pairs sorted by magnitude descending.
func topPeaks(freqs: [Double], mags: [Double], count: Int, minHz: Double, maxHz: Double) -> [(Double, Double)] {
    var peaks: [(Double,Double)] = []
    let n = freqs.count
    for i in 1..<(n-1) {
        let f = freqs[i]
        if f < minHz || f > maxHz { continue }
        let m = mags[i]
        if m > mags[i-1] && m >= mags[i+1] { peaks.append((f, m)) }
    }
    peaks.sort { $0.1 > $1.1 }
    var result: [(Double,Double)] = []
    for p in peaks where result.allSatisfy({ abs($0.0 - p.0) >= 5.0 }) {
        result.append(p)
        if result.count == count { break }
    }
    return result
}

/// Estimate harmonic amplitudes and inharmonic ratios near integer multiples of `f0`.
///
/// Discussion:
/// For each harmonic index k, searches a bandwidth around k·f0 to find the maximum magnitude,
/// recording its frequency ratio (bestF/f0) and amplitude. Results are normalized to the k=1
/// amplitude if available.
func estimateHarmonics(
    freqs: [Double], mags: [Double], f0: Double, maxHarmonics: Int
) -> [(k:Int, amp:Double, ratio:Double)] {
    var out: [(k:Int, amp:Double, ratio:Double)] = []
    let nyq = freqs.last ?? 0
    for k in 1...maxHarmonics {
        let target = Double(k) * f0
        if target >= nyq - 1 { break }
        let bw = max(15.0, 0.01 * target)
        var bestF = target
        var bestM = 0.0
        for i in 0..<freqs.count {
            let f = freqs[i]
            if f < target - bw { continue }
            if f > target + bw { break }
            let m = mags[i]
            if m > bestM { bestM = m; bestF = f }
        }
        let ratio = bestF / f0
        out.append((k: k, amp: bestM, ratio: ratio))
    }
    if let idx = out.firstIndex(where: { $0.k == 1 }), out[idx].amp > 0 {
        let a0 = out[idx].amp
        out = out.map { (k:$0.k, amp:$0.amp / a0, ratio:$0.ratio) }
    }
    return out
}

/// Convert a harmonic model into a `--partials` string.
/// Omits `@ratio` when `abs(ratio - k) < 0.01`.
func modelToPartialString(model: [(k:Int, amp:Double, ratio:Double)]) -> String {
    model.map {
        if abs($0.ratio - Double($0.k)) < 0.01 {
            return "\($0.k):\(String(format:"%.3f",$0.amp))"
        } else {
            return "\($0.k):\(String(format:"%.3f",$0.amp))@\(String(format:"%.3f",$0.ratio))"
        }
    }.joined(separator: ",")
}

// MARK: - CSV

/// Write frequencies and magnitudes to a CSV file with header `frequency_hz,magnitude`.
/// - Throws: Propagates file system write errors.
func writeSpectrumCSV(path: String, freqs: [Double], mags: [Double]) throws {
    var s = "frequency_hz,magnitude\n"
    s.reserveCapacity(freqs.count * 24)
    for i in 0..<freqs.count { s.append("\(freqs[i]),\(mags[i])\n") }
    try s.write(to: URL(fileURLWithPath: path), atomically: true, encoding: .utf8)
}

// MARK: - WAV I/O

/// Write a 16-bit PCM mono WAV from a normalized signal in [-1, 1].
/// Applies a soft limit to keep peak amplitude below full-scale if needed.
/// - Throws: Propagates file system write errors.
func writeWAV16Mono(path: String, fs: Double, x: [Double]) throws {
    var s = x
    var maxabs = 1e-12
    vDSP_maxmgvD(s, 1, &maxabs, vDSP_Length(s.count))
    if maxabs > 0.99 {
        let g = 0.98 / maxabs
        vDSP_vsmulD(s, 1, [g], &s, 1, vDSP_Length(s.count))
    }
    var pcm = [Int16](repeating: 0, count: s.count)
    for i in 0..<s.count {
        let clamped = min(max(s[i], -1.0), 1.0)
        pcm[i] = Int16((clamped * 32767.0).rounded())
    }

    let byteRate = UInt32(Int(fs) * 2)
    let blockAlign: UInt16 = 2
    let dataSize = UInt32(pcm.count * MemoryLayout<Int16>.size)

    var header = Data()
    func put32(_ v: UInt32) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { header.append(contentsOf: $0) }
    }
    func put16(_ v: UInt16) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { header.append(contentsOf: $0) }
    }

    header.append("RIFF".data(using: .ascii)!)
    put32(36 + dataSize)
    header.append("WAVE".data(using: .ascii)!)
    header.append("fmt ".data(using: .ascii)!)
    put32(16)            // PCM header size
    put16(1)             // PCM
    put16(1)             // mono
    put32(UInt32(fs))    // sample rate
    put32(byteRate)      // byte rate
    put16(blockAlign)    // block align
    put16(16)            // bits/sample
    header.append("data".data(using: .ascii)!)
    put32(dataSize)

    var fileData = header
    pcm.withUnsafeBytes { raw in
        fileData.append(contentsOf: raw.bindMemory(to: UInt8.self))
    }
    try fileData.write(to: URL(fileURLWithPath: path))
}

/// Read a WAV file and return mono samples as doubles, averaging channels if needed.
/// The `fsOverride` only adjusts frequency labeling downstream; no resampling is done.
/// - Throws: I/O or decoding errors.
func readWAVMono(path: String, fsOverride: Double?) throws -> (fs: Double, mono: [Double]) {
    let url = URL(fileURLWithPath: path)
    let file = try AVAudioFile(forReading: url)
    let format = file.processingFormat
    let frames = AVAudioFrameCount(file.length)
    let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    try file.read(into: buf)

    let fs = fsOverride ?? format.sampleRate
    let ch = Int(format.channelCount)
    guard let channels = buf.floatChannelData else { throw CLIError("Failed to read audio samples") }
    let n = Int(buf.frameLength)
    var mono = [Double](repeating: 0, count: n)
    for c in 0..<ch {
        let p = channels[c]
        for i in 0..<n { mono[i] += Double(p[i]) }
    }
    if ch > 0 {
        let inv = 1.0 / Double(ch)
        vDSP_vsmulD(mono, 1, [inv], &mono, 1, vDSP_Length(n))
    }
    return (fs, mono)
}

// MARK: - Helpers

/// Simple error type representing user-facing CLI errors.
struct CLIError: Error, CustomStringConvertible { let description: String; init(_ d:String){description=d} }
/// Return the nearest power of two for `n >= 1`.
func nearestPow2(_ n: Int) -> Int { 1 << Int(round(log2(Double(max(1,n))))) }
/// Bounds-checked subscript to safely access arrays when parsing.
extension Array { subscript(safe idx: Int) -> Element? { (idx >= 0 && idx < count) ? self[idx] : nil } }

// Kick off (since we compiled with -parse-as-library)
OboeLab.main()
