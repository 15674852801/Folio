#!/usr/bin/env python3
"""
Studio-grade 48kHz stereo soundtrack & frame-synced tactile UI SFX synthesizer
for Folio macOS Flagship Promo Video (52.0s @ 60fps, 120 BPM exact).
"""

import os
import wave
import numpy as np
from scipy.signal import butter, filtfilt, lfilter

SR = 48000
DURATION = 52.0
FPS = 60.0
BPM = 120.0
BEAT_SEC = 60.0 / BPM  # 0.500s exact
N_SAMPLES = int(SR * DURATION)

rng = np.random.default_rng(20261125)


def midi_to_hz(m: float) -> float:
    return 440.0 * (2.0 ** ((m - 69.0) / 12.0))


def lowpass(sig: np.ndarray, cutoff: float, order: int = 3) -> np.ndarray:
    nyq = 0.5 * SR
    b, a = butter(order, min(0.98, max(0.001, cutoff / nyq)), btype="low")
    return lfilter(b, a, sig)


def bandpass(sig: np.ndarray, low: float, high: float, order: int = 2) -> np.ndarray:
    nyq = 0.5 * SR
    b, a = butter(order, [max(0.001, low / nyq), min(0.98, high / nyq)], btype="band")
    return lfilter(b, a, sig)


def highpass(sig: np.ndarray, cutoff: float, order: int = 2) -> np.ndarray:
    nyq = 0.5 * SR
    b, a = butter(order, min(0.98, max(0.001, cutoff / nyq)), btype="high")
    return lfilter(b, a, sig)


def add_stereo(buf: np.ndarray, start_sec: float, sig_l: np.ndarray, sig_r: np.ndarray | None = None, gain: float = 1.0):
    if sig_r is None:
        sig_r = sig_l
    i0 = int(round(start_sec * SR))
    if i0 >= N_SAMPLES:
        return
    if i0 < 0:
        sig_l = sig_l[-i0:]
        sig_r = sig_r[-i0:]
        i0 = 0
    n = min(len(sig_l), N_SAMPLES - i0)
    if n <= 0:
        return
    buf[i0 : i0 + n, 0] += sig_l[:n] * gain
    buf[i0 : i0 + n, 1] += sig_r[:n] * gain


def soft_pad_chord(midi_notes: list[int], dur_sec: float, brightness: float = 1350.0) -> tuple[np.ndarray, np.ndarray]:
    n = int(SR * dur_sec)
    t = np.arange(n, dtype=np.float64) / SR
    left = np.zeros(n, dtype=np.float64)
    right = np.zeros(n, dtype=np.float64)

    for idx, m in enumerate(midi_notes):
        base_hz = midi_to_hz(m)
        # Detuned stereo voices for lush Apple-keynote warmth
        for detune_cents, pan in [(-7.5, 0.25), (0.0, 0.5), (7.5, 0.75)]:
            hz = base_hz * (2.0 ** (detune_cents / 1200.0))
            phase = 2.0 * np.pi * hz * t + rng.uniform(0, 2 * np.pi)
            # Warm analog blend (fundamental + soft saw harmonics)
            voice = (
                0.55 * np.sin(phase)
                + 0.24 * np.sin(2 * phase)
                + 0.12 * np.sin(3 * phase)
                + 0.06 * np.sin(4 * phase)
                + 0.03 * np.sin(5 * phase)
            )
            # Subtle slow chorus LFO
            lfo = 1.0 + 0.04 * np.sin(2 * np.pi * (0.35 + idx * 0.07) * t)
            voice *= lfo
            left += voice * (1.0 - pan)
            right += voice * pan

    left /= max(1, len(midi_notes) * 1.45)
    right /= max(1, len(midi_notes) * 1.45)

    # Smooth attack / release envelope
    att = min(int(0.45 * SR), n // 3)
    rel = min(int(0.65 * SR), n // 2)
    env = np.ones(n, dtype=np.float64)
    env[:att] = 0.5 - 0.5 * np.cos(np.pi * np.linspace(0, 1, att))
    env[-rel:] = 0.5 + 0.5 * np.cos(np.pi * np.linspace(0, 1, rel))

    left = lowpass(left * env, brightness, order=3)
    right = lowpass(right * env, brightness, order=3)
    return left, right


def synth_sub_bass(midi_note: int, dur_sec: float) -> np.ndarray:
    n = int(SR * dur_sec)
    t = np.arange(n, dtype=np.float64) / SR
    hz = midi_to_hz(midi_note)
    sig = 0.78 * np.sin(2 * np.pi * hz * t) + 0.22 * np.sin(4 * np.pi * hz * t)
    sig = np.tanh(sig * 1.25)
    att = int(0.035 * SR)
    rel = min(int(0.22 * SR), n // 2)
    env = np.ones(n, dtype=np.float64)
    env[:att] = np.linspace(0, 1, att)
    env[-rel:] = np.linspace(1, 0, rel) ** 1.5
    return lowpass(sig * env, 260.0, order=3)


def synth_glass_pluck(midi_note: int, dur_sec: float = 0.65, bright: float = 1.0) -> np.ndarray:
    n = int(SR * dur_sec)
    t = np.arange(n, dtype=np.float64) / SR
    hz = midi_to_hz(midi_note)
    # FM crystalline Rhodes/glass pluck
    mod_env = np.exp(-t * 14.0) * 1.65 * bright
    mod = np.sin(2 * np.pi * (hz * 2.0) * t) * mod_env
    carrier = np.sin(2 * np.pi * hz * t + mod)
    shimmer = 0.22 * np.sin(2 * np.pi * (hz * 3.0) * t) * np.exp(-t * 18.0)
    amp_env = (1.0 - np.exp(-t * 240.0)) * np.exp(-t * 5.2)
    return (carrier * 0.78 + shimmer) * amp_env


def synth_kick() -> np.ndarray:
    dur = 0.28
    n = int(SR * dur)
    t = np.arange(n, dtype=np.float64) / SR
    # Smooth pitch sweep 138Hz -> 46Hz
    freq = 46.0 + 92.0 * np.exp(-t * 36.0)
    phase = 2.0 * np.pi * np.cumsum(freq) / SR
    body = np.sin(phase) * np.exp(-t * 11.5)
    click = lowpass(rng.standard_normal(n), 2800.0) * np.exp(-t * 180.0) * 0.22
    sig = np.tanh((body + click) * 1.35)
    return sig


def synth_rim_snap() -> np.ndarray:
    dur = 0.14
    n = int(SR * dur)
    t = np.arange(n, dtype=np.float64) / SR
    noise = bandpass(rng.standard_normal(n), 1100.0, 5200.0, order=2)
    env = np.exp(-t * 38.0)
    wood = np.sin(2 * np.pi * 880.0 * t * np.exp(-t * 10.0)) * np.exp(-t * 65.0)
    return (noise * env * 0.65 + wood * 0.35)


def synth_hihat(open_hat: bool = False) -> np.ndarray:
    dur = 0.18 if open_hat else 0.055
    n = int(SR * dur)
    t = np.arange(n, dtype=np.float64) / SR
    noise = highpass(rng.standard_normal(n), 6800.0, order=2)
    decay = 16.0 if open_hat else 78.0
    env = (1.0 - np.exp(-t * 600.0)) * np.exp(-t * decay)
    return noise * env


# --- BESPOKE TACTILE UI SFX ---

def sfx_glass_click(pitch_hz: float = 1650.0) -> tuple[np.ndarray, np.ndarray]:
    dur = 0.08
    n = int(SR * dur)
    t = np.arange(n, dtype=np.float64) / SR
    ping = (
        0.65 * np.sin(2 * np.pi * pitch_hz * t)
        + 0.35 * np.sin(2 * np.pi * pitch_hz * 1.5 * t)
    ) * np.exp(-t * 75.0)
    tick = bandpass(rng.standard_normal(n), 2200.0, 6800.0) * np.exp(-t * 190.0) * 0.25
    sig = ping + tick
    return sig, sig * 0.94


def sfx_keycap_thock(pitch_hz: float = 520.0) -> tuple[np.ndarray, np.ndarray]:
    dur = 0.11
    n = int(SR * dur)
    t = np.arange(n, dtype=np.float64) / SR
    thump = np.sin(2 * np.pi * (pitch_hz * np.exp(-t * 28.0) + 120.0) * t) * np.exp(-t * 58.0)
    crisp = bandpass(rng.standard_normal(n), 1800.0, 5600.0) * np.exp(-t * 140.0) * 0.42
    # subtle upstroke echo 26ms later
    up_delay = int(0.026 * SR)
    up = np.zeros(n)
    if up_delay < n:
        up[up_delay:] = (crisp[: n - up_delay] * 0.45)
    sig = thump * 0.72 + crisp + up
    return sig, sig


def sfx_whoosh(dur_sec: float = 0.55, rising: bool = True) -> tuple[np.ndarray, np.ndarray]:
    n = int(SR * dur_sec)
    t = np.arange(n, dtype=np.float64) / SR
    white = rng.standard_normal(n)
    # Two overlapping filtered layers for smooth airy stereo whoosh
    lo = bandpass(white, 240.0, 1200.0, order=2)
    hi = bandpass(rng.standard_normal(n), 1400.0, 5400.0, order=2)
    env = np.sin(np.pi * (t / dur_sec)) ** 1.6
    if rising:
        hi_w = (t / dur_sec) ** 1.3
    else:
        hi_w = (1.0 - t / dur_sec) ** 1.3
    l_sig = (lo * (1.0 - 0.4 * hi_w) + hi * hi_w * 0.55) * env
    r_sig = np.roll(l_sig, int(0.006 * SR)) * 0.95
    return l_sig, r_sig


def sfx_shimmer_sweep(dur_sec: float = 1.45) -> tuple[np.ndarray, np.ndarray]:
    """Prismatic liquid-glass light sweep SFX for Act 7 Dark->Light morph."""
    n = int(SR * dur_sec)
    t = np.arange(n, dtype=np.float64) / SR
    notes = [74, 78, 81, 86, 88, 93]  # D5, F#5, A5, D6, E6, A6 (Dmaj9 shimmer)
    l_sig = np.zeros(n)
    r_sig = np.zeros(n)
    for i, m in enumerate(notes):
        hz = midi_to_hz(m)
        center = (i + 1) / (len(notes) + 1) * dur_sec * 0.72
        bell = np.exp(-((t - center) / 0.24) ** 2)
        tone = np.sin(2 * np.pi * hz * t) * bell
        pan = i / max(1, len(notes) - 1)
        l_sig += tone * (1.0 - pan * 0.7)
        r_sig += tone * (0.3 + pan * 0.7)
    air_l, air_r = sfx_whoosh(dur_sec, rising=True)
    return l_sig * 0.28 + air_l * 0.36, r_sig * 0.28 + air_r * 0.36


def sfx_chime(notes: list[int], dur_sec: float = 0.9) -> tuple[np.ndarray, np.ndarray]:
    n = int(SR * dur_sec)
    l_sig = np.zeros(n)
    r_sig = np.zeros(n)
    for i, m in enumerate(notes):
        offset = int(i * 0.055 * SR)
        rem = n - offset
        if rem <= 0:
            continue
        pluck = synth_glass_pluck(m, rem / SR, bright=1.25)
        pan = 0.35 + 0.3 * (i / max(1, len(notes) - 1))
        l_sig[offset:] += pluck * (1.0 - pan)
        r_sig[offset:] += pluck * pan
    return l_sig, r_sig


def add_stereo_delay(sig: np.ndarray, delay_l: float, delay_r: float, fb: float = 0.34, mix: float = 0.28) -> np.ndarray:
    out = sig.copy()
    dl = int(delay_l * SR)
    dr = int(delay_r * SR)
    wet = np.zeros_like(sig)
    # 4 clean ping-pong taps
    tap_l = sig[:, 0].copy()
    tap_r = sig[:, 1].copy()
    gain = fb
    for k in range(1, 5):
        sl = dl * k
        sr = dr * k
        if sl < len(sig):
            wet[sl:, 0] += (tap_r[:-sl] if k % 2 == 1 else tap_l[:-sl]) * gain
        if sr < len(sig):
            wet[sr:, 1] += (tap_l[:-sr] if k % 2 == 1 else tap_r[:-sr]) * gain
        gain *= fb * 0.85
    wet[:, 0] = lowpass(wet[:, 0], 4200.0, order=2)
    wet[:, 1] = lowpass(wet[:, 1], 4200.0, order=2)
    return out + wet * mix


def apply_lush_reverb(sig: np.ndarray, mix: float = 0.24) -> np.ndarray:
    """Clean multi-tap diffused algorithmic stereo reverb."""
    taps_l = [(0.031, 0.42), (0.059, 0.34), (0.103, 0.26), (0.167, 0.19), (0.241, 0.13), (0.337, 0.08)]
    taps_r = [(0.037, 0.40), (0.067, 0.32), (0.113, 0.25), (0.179, 0.18), (0.257, 0.12), (0.359, 0.07)]
    wet = np.zeros_like(sig)
    for d, g in taps_l:
        s = int(d * SR)
        wet[s:, 0] += sig[:-s, 0] * g + sig[:-s, 1] * (g * 0.3)
    for d, g in taps_r:
        s = int(d * SR)
        wet[s:, 1] += sig[:-s, 1] * g + sig[:-s, 0] * (g * 0.3)
    wet[:, 0] = lowpass(highpass(wet[:, 0], 180.0, 1), 4600.0, 2)
    wet[:, 1] = lowpass(highpass(wet[:, 1], 180.0, 1), 4600.0, 2)
    return sig * (1.0 - mix * 0.35) + wet * mix


def build_soundtrack():
    pad_bus = np.zeros((N_SAMPLES, 2), dtype=np.float64)
    bass_bus = np.zeros((N_SAMPLES, 2), dtype=np.float64)
    arp_bus = np.zeros((N_SAMPLES, 2), dtype=np.float64)
    drum_bus = np.zeros((N_SAMPLES, 2), dtype=np.float64)
    sfx_bus = np.zeros((N_SAMPLES, 2), dtype=np.float64)

    # Chord progression in D Major / B Minor (4 bars = 8.0s cycle, 26 bars total = 52.0s)
    # [Bm9, Gmaj9, Dmaj9, A6/9]
    chords = [
        ([47, 54, 57, 61, 62, 66], 35, [62, 66, 69, 73, 74, 78]),  # Bm9
        ([43, 50, 54, 57, 59, 66], 31, [59, 62, 66, 69, 71, 74]),  # Gmaj9
        ([50, 54, 57, 61, 64, 66], 38, [62, 66, 69, 73, 76, 78]),  # Dmaj9
        ([45, 52, 57, 59, 61, 64], 33, [61, 64, 69, 71, 73, 76]),  # A6/9
    ]

    # 1. Warm Pads & Sub Bass across all 26 bars (2.0s per bar)
    for bar in range(26):
        bar_t = bar * 2.0
        # Resolve on majestic Dmaj9 for Finale (bars 23.5..26 -> bar 24, 25)
        if bar >= 24:
            chord_notes, bass_note, arp_notes = chords[2]
        else:
            chord_notes, bass_note, arp_notes = chords[bar % 4]

        brightness = 1050.0 if bar < 2 else (1750.0 if bar < 23 else 1350.0)
        pad_gain = 0.22 if bar < 2 else (0.28 if bar < 23 else 0.30)
        if bar == 25:
            pad_gain = 0.20

        pl, pr = soft_pad_chord(chord_notes, 2.35 if bar < 25 else 2.0, brightness=brightness)
        add_stereo(pad_bus, bar_t, pl, pr, gain=pad_gain)

        # Sub Bass enters cleanly at bar 1 (2.0s, Hero Window reveal!) through bar 24
        if 1 <= bar <= 24:
            b_sig = synth_sub_bass(bass_note, 1.92 if bar < 24 else 2.8)
            add_stereo(bass_bus, bar_t, b_sig, b_sig, gain=0.29 if bar < 24 else 0.24)

        # Crystalline Glass Arpeggio (8th-note syncopated motif, enters bar 2 = 4.0s through bar 23)
        if 2 <= bar <= 23:
            pattern = [0, 2, 4, 3, 5, 3, 2, 4]
            for step, note_idx in enumerate(pattern):
                step_t = bar_t + step * 0.25
                if step_t >= 46.8:
                    break
                # Subtle organic velocity variation
                vel = 0.14 if step % 2 == 0 else 0.095
                if bar % 2 == 1 and step == 6:
                    vel *= 0.45
                m = arp_notes[note_idx % len(arp_notes)]
                pluck = synth_glass_pluck(m, dur_sec=0.58, bright=1.05)
                pan = 0.32 + 0.36 * ((step % 4) / 3.0)
                add_stereo(arp_bus, step_t, pluck * (1.0 - pan), pluck * pan, gain=vel)

    # 2. Crisp Minimalist Electronic Percussion Groove (4.0s .. 46.5s)
    kick_sig = synth_kick()
    rim_sig = synth_rim_snap()
    hh_closed = synth_hihat(open_hat=False)
    hh_open = synth_hihat(open_hat=True)

    # Track kick timestamps for smooth subtle sidechain ducking on pad bus
    kick_times: list[float] = []

    for bar in range(2, 23):
        bar_t = bar * 2.0
        # Kick on beats 1, 2.75 (modern subtle syncopation every 2nd bar), 3
        beats = [0.0, 1.0] if bar % 2 == 0 else [0.0, 0.75, 1.0]
        for b in beats:
            kt = bar_t + b
            if kt < 46.0:
                add_stereo(drum_bus, kt, kick_sig, kick_sig, gain=0.40)
                kick_times.append(kt)

        # Crisp organic rim snap on beats 2 & 4 (0.5s & 1.5s)
        for b in [0.5, 1.5]:
            rt = bar_t + b
            if rt < 46.0:
                add_stereo(drum_bus, rt, rim_sig * 0.96, rim_sig * 1.04, gain=0.22)

        # Delicate 16th-note micro-shaker hats
        for sixteenth in range(16):
            ht = bar_t + sixteenth * 0.125
            if ht >= 46.0:
                break
            is_open = (sixteenth == 14 and bar % 2 == 1)
            vel = [0.06, 0.025, 0.055, 0.03][sixteenth % 4]
            sig = hh_open if is_open else hh_closed
            pan = 0.42 if sixteenth % 2 == 0 else 0.58
            add_stereo(drum_bus, ht, sig * (1.0 - pan), sig * pan, gain=vel * (1.5 if is_open else 1.0))

    # Gentle sidechain breathing on pad bus tied to kick
    sc_env = np.ones(N_SAMPLES, dtype=np.float64)
    sc_len = int(0.18 * SR)
    sc_curve = 1.0 - 0.28 * np.exp(-np.linspace(0, 1, sc_len) * 6.0)
    for kt in kick_times:
        i0 = int(kt * SR)
        n = min(sc_len, N_SAMPLES - i0)
        if n > 0:
            sc_env[i0 : i0 + n] = np.minimum(sc_env[i0 : i0 + n], sc_curve[:n])
    pad_bus[:, 0] *= sc_env
    pad_bus[:, 1] *= sc_env

    # 3. Frame-Accurate Tactile UI Sound Effects (frame / 60.0s exact!)
    def at_frame(f: int) -> float:
        return f / FPS

    # Act 1 Hero (0..360)
    add_stereo(sfx_bus, at_frame(12), *sfx_chime([74, 81, 86], 1.2), gain=0.19)
    add_stereo(sfx_bus, at_frame(118), *sfx_whoosh(0.68, rising=True), gain=0.28)
    add_stereo(sfx_bus, at_frame(126), kick_sig, kick_sig, gain=0.35)

    # Act 2 Tree & Inspector (360..780)
    add_stereo(sfx_bus, at_frame(360 + 66), *sfx_glass_click(1520.0), gain=0.26)
    add_stereo(sfx_bus, at_frame(360 + 126), *sfx_glass_click(1760.0), gain=0.26)
    add_stereo(sfx_bus, at_frame(360 + 195), *sfx_glass_click(1980.0), gain=0.24)
    add_stereo(sfx_bus, at_frame(360 + 202), *sfx_whoosh(0.55, rising=False), gain=0.16)
    add_stereo(sfx_bus, at_frame(360 + 304), *sfx_keycap_thock(540.0), gain=0.34)
    add_stereo(sfx_bus, at_frame(360 + 308), *sfx_chime([78, 86], 0.65), gain=0.20)

    # Act 3 Three Views & Dual Pane (780..1200)
    add_stereo(sfx_bus, at_frame(780 + 112), *sfx_glass_click(1680.0), gain=0.26)
    add_stereo(sfx_bus, at_frame(780 + 214), *sfx_keycap_thock(480.0), gain=0.38)
    add_stereo(sfx_bus, at_frame(780 + 216), *sfx_whoosh(0.52, rising=True), gain=0.24)
    add_stereo(sfx_bus, at_frame(780 + 286), *sfx_glass_click(1480.0), gain=0.22)
    add_stereo(sfx_bus, at_frame(780 + 362), *sfx_chime([74, 78, 81], 0.65), gain=0.21)

    # Act 4 True Cmd+X & Transfer Queue (1200..1620)
    add_stereo(sfx_bus, at_frame(1200 + 86), *sfx_keycap_thock(610.0), gain=0.40)
    add_stereo(sfx_bus, at_frame(1200 + 88), *sfx_glass_click(2100.0), gain=0.22)
    add_stereo(sfx_bus, at_frame(1200 + 190), *sfx_keycap_thock(520.0), gain=0.40)
    add_stereo(sfx_bus, at_frame(1200 + 224), *sfx_whoosh(0.45, rising=True), gain=0.22)
    add_stereo(sfx_bus, at_frame(1200 + 228), *sfx_chime([81, 86], 0.55), gain=0.18)

    # Act 5 Context Menu & Batch Rename (1620..2040)
    add_stereo(sfx_bus, at_frame(1620 + 36), *sfx_glass_click(1600.0), gain=0.28)
    add_stereo(sfx_bus, at_frame(1620 + 158), *sfx_keycap_thock(540.0), gain=0.36)
    add_stereo(sfx_bus, at_frame(1620 + 168), *sfx_whoosh(0.46, rising=True), gain=0.22)
    # Subtle soft typing clicks during live Diff
    for tf in [198, 206, 214, 222, 242, 250, 258, 266, 274]:
        add_stereo(sfx_bus, at_frame(1620 + tf), *sfx_keycap_thock(680.0 + (tf % 5) * 30), gain=0.14)
    add_stereo(sfx_bus, at_frame(1620 + 348), *sfx_glass_click(1880.0), gain=0.28)
    add_stereo(sfx_bus, at_frame(1620 + 356), *sfx_chime([74, 78, 86], 0.85), gain=0.24)

    # Act 6 Cmd+K & Synced Terminal (2040..2460)
    add_stereo(sfx_bus, at_frame(2040 + 34), *sfx_keycap_thock(500.0), gain=0.40)
    for tf in [64, 76, 88, 100]:
        add_stereo(sfx_bus, at_frame(2040 + tf), *sfx_keycap_thock(700.0), gain=0.15)
    add_stereo(sfx_bus, at_frame(2040 + 164), *sfx_keycap_thock(460.0), gain=0.36)
    add_stereo(sfx_bus, at_frame(2040 + 166), *sfx_whoosh(0.50, rising=True), gain=0.24)
    add_stereo(sfx_bus, at_frame(2040 + 224), *sfx_glass_click(1750.0), gain=0.24)
    add_stereo(sfx_bus, at_frame(2040 + 312), *sfx_chime([78, 81, 88], 0.72), gain=0.20)

    # Act 7 Unified VFS & Liquid Glass Light/Dark Morph (2460..2820)
    add_stereo(sfx_bus, at_frame(2460 + 8), *sfx_glass_click(1640.0), gain=0.22)
    add_stereo(sfx_bus, at_frame(2460 + 104), *sfx_glass_click(1900.0), gain=0.26)
    add_stereo(sfx_bus, at_frame(2460 + 206), *sfx_shimmer_sweep(1.50), gain=0.42)

    # Act 8 Finale Lockup (2820..3120)
    add_stereo(sfx_bus, at_frame(2820 + 10), *sfx_chime([62, 69, 74, 78, 81, 86], 2.4), gain=0.26)

    # 4. Spatial FX: Stereo Ping-Pong Delay on Arp, Lush Reverb on Pad + Arp + SFX
    arp_wet = add_stereo_delay(arp_bus, delay_l=0.375, delay_r=0.25, fb=0.35, mix=0.38)
    pad_wet = apply_lush_reverb(pad_bus, mix=0.32)
    arp_wet = apply_lush_reverb(arp_wet, mix=0.26)
    sfx_wet = apply_lush_reverb(sfx_bus, mix=0.18)

    # 5. Master Sum & Mastering Chain
    master = pad_wet + bass_bus + arp_wet + drum_bus + sfx_wet

    # Gentle DC / sub-rumble filter at 28Hz
    master[:, 0] = highpass(master[:, 0], 28.0, order=2)
    master[:, 1] = highpass(master[:, 1], 28.0, order=2)

    # Smooth fade-in (0.35s) and graceful finale fade-out (49.2s .. 52.0s)
    fi_n = int(0.35 * SR)
    fo_start = int(49.2 * SR)
    master[:fi_n] *= np.linspace(0.0, 1.0, fi_n)[:, None]
    fo_curve = np.cos(np.linspace(0, np.pi / 2, N_SAMPLES - fo_start)) ** 1.4
    master[fo_start:] *= fo_curve[:, None]

    # Warm soft-knee mastering limiter targeting -1.2 dBFS peak
    peak = np.max(np.abs(master)) + 1e-9
    master = np.tanh((master / peak) * 1.18)
    final_peak = np.max(np.abs(master)) + 1e-9
    master = master * (0.87 / final_peak)

    # Export 16-bit PCM Stereo WAV
    out_path = os.path.join(
        os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
        "public",
        "soundtrack.wav",
    )
    pcm = np.clip(master * 32767.0, -32767, 32767).astype(np.int16)
    with wave.open(out_path, "wb") as wf:
        wf.setnchannels(2)
        wf.setsampwidth(2)
        wf.setframerate(SR)
        wf.writeframes(pcm.tobytes())

    rms_db = 20.0 * np.log10(np.sqrt(np.mean(master ** 2)) + 1e-12)
    print(f"Generated studio soundtrack: {out_path}")
    print(f"Duration: {DURATION:.2f}s | SR: {SR}Hz | Stereo 16-bit | RMS: {rms_db:.1f} dBFS | Size: {os.path.getsize(out_path)/1024/1024:.2f} MB")


if __name__ == "__main__":
    build_soundtrack()
