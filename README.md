## OboeLab synth

A tiny command-line synthesizer for generating tones and partials and exporting audio and analysis data.

### Prerequisites
- macOS with Swift (5.x or newer)

### Build
```bash
cd synth
swiftc -O OboeLab.swift -framework Accelerate -framework AVFoundation -o OboeLab
```

### Example: generate a mildly vibratoed tone
```bash
./OboeLab synth \
  --f0 440 --dur 2 \
  --partials "1:1.0,2:0.35,3:0.28@3.01" \
  --noise 0.03 \
  --vibratoHz 5.5 --vibratoCents 3 \
  --out mild_vib.wav --csv mild_vib.csv --peaks 10
```

### Notes
- The command above writes `mild_vib.wav` (audio) and `mild_vib.csv` (peak analysis; first 10 peaks).
- Keep the `--partials` list in quotes to avoid shell parsing issues.
- You can audition the result on macOS with:
```bash
afplay mild_vib.wav
```


### Partials syntax
- The `--partials` string is a comma-separated list of terms in the form `k:amp[@ratio]`.
  - **k**: harmonic index (1 = fundamental, 2 = second harmonic, ...)
  - **amp**: linear amplitude weight for that partial (e.g., `1.0`, `0.35`)
  - **@ratio** (optional): frequency ratio relative to `f0`. Defaults to `k` if omitted. Use non-integers to model slight inharmonicity or tuning stretch (e.g., `3.01`).

Examples:
```text
--partials "1:1.0,2:0.35,3:0.28"          # First three harmonics, perfectly harmonic
--partials "1:1.0,2:0.35,3:0.28@3.01"    # 3rd partial slightly stretched (3.01 × f0)
--partials "1:0.8,2:0.6@1.97,4:0.2"      # Custom mix; 3rd missing, 2nd slightly flat
```

Notes:
- Amplitudes are linear and summed; overall level is auto-limited to avoid clipping when writing WAV.
- Quoting the entire list is recommended so the shell does not split on commas or `@`.

### Usage and options
```text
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
```

### Analyze mode tips
- `analyze` prints the top spectral peaks and estimates a harmonic model relative to `--f0` (or an estimated `f0` if not provided).
- It also prints a suggested `--partials` string that you can copy back into `synth` for iterative refinement.

### Accelerate (vDSP) details
This project uses Apple's Accelerate framework (`import Accelerate`) for SIMD-optimized DSP:

- Windowing: `vDSP_hann_windowD` creates a Hann window which is applied with `vDSP_vmulD` before FFT to reduce spectral leakage.
- FFT: A radix-2 real FFT is performed using `vDSP_create_fftsetupD` (setup), `vDSP_ctozD` (interleaved-to-split conversion), and `vDSP_fft_zripD` (in-place real FFT).
- Magnitude spectrum: Magnitudes are computed from split-complex buffers, scaled by `1/N`, with interior bins doubled to produce a single-sided spectrum.
- Vector ops: `vDSP_vsmulD` is used for scaling, `vDSP_maxmgvD` for peak detection when normalizing, and `vDSP_vaddD` to add Gaussian noise efficiently.

Implementation notes:
- Power-of-two sizes: FFT length is coerced to a power of two for performance and API requirements.
- Reuse allocations where possible (FFT setup, windows, buffers) to minimize heap traffic in tight loops.
- Numeric type: This code uses Double-precision (`*D` APIs) for stability; for maximum throughput you can switch to Float (`*`) variants if precision needs allow.
- Single-sided scaling: After `1/N` normalization, interior FFT bins are doubled while DC and Nyquist are left unscaled; this matches common amplitude conventions for real-input spectra.

References:
- [Apple Accelerate Framework](https://developer.apple.com/accelerate/)
- [vDSP Overview](https://developer.apple.com/documentation/accelerate/vdsp)
- [Accelerate Sample Code](https://developer.apple.com/accelerate/sample-code/)


