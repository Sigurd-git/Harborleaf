"""Synthesize the original 42-second Harborleaf score. Composition and master: CC0-1.0."""
from __future__ import annotations

import argparse
import wave
from pathlib import Path

import numpy as np

RATE = 48_000
DURATION = 42
BEAT = 60 / 72
# Bass, three inner voices, and a short answer to the preceding bar.
BARS = [
    (38, (57, 62, 66), ((.5, 69), (1.75, 66), (3, 64))),
    (43, (55, 59, 66), ((.75, 62), (2.5, 69))),
    (47, (57, 62, 66), ((0, 71), (1.5, 69), (2.75, 66))),
    (45, (57, 62, 64), ((.75, 64), (2, 62))),
    (42, (57, 62, 69), ((.25, 66), (1.75, 69), (3.25, 73))),
    (40, (55, 59, 66), ((.5, 71), (2.25, 67))),
    (43, (59, 62, 69), ((0, 66), (1.25, 62), (3, 64))),
    (45, (55, 61, 64), ((.5, 69), (2.75, 71))),
    (47, (57, 62, 66), ((.25, 74), (1.5, 69), (3.25, 66))),
    (43, (55, 59, 64), ((.5, 67), (2, 64), (3, 62))),
    (45, (57, 62, 64), ((.25, 64), (2.5, 61))),
    (38, (57, 62, 66), ((0, 62), (1.25, 69), (2.75, 74))),
]


def frequency(note: int) -> float:
    return 440 * 2 ** ((note - 69) / 12)


def mix(stereo, mono, start, pan):
    offset = round(start * RATE)
    count = min(len(mono), len(stereo) - offset)
    if count > 0:
        angle = (pan + 1) * np.pi / 4
        stereo[offset:offset + count, 0] += mono[:count] * np.cos(angle)
        stereo[offset:offset + count, 1] += mono[:count] * np.sin(angle)


def pluck(note: int, length: float):
    t = np.arange(round(length * RATE)) / RATE
    phase = 2 * np.pi * frequency(note) * t
    return (1 - np.exp(-110 * t)) * (
        np.sin(phase) * np.exp(-1.65 * t)
        + .29 * np.sin(phase * 2.001) * np.exp(-3.1 * t)
        + .12 * np.sin(phase * 3.006) * np.exp(-4.2 * t)
        + .035 * np.sin(phase * 5.01) * np.exp(-6.5 * t)
    ) * np.minimum(1, (length - t) * 8)


def swell(note: int, length: float, detune: float):
    t = np.arange(round(length * RATE)) / RATE
    envelope = np.minimum(1, t / .6) * np.minimum(1, (length - t) / .95)
    phase = 2 * np.pi * frequency(note) * t
    return envelope ** 1.4 * (.80 * np.sin(phase * detune) + .20 * np.sin(2 * phase * detune))


def compose():
    stereo = np.zeros((RATE * DURATION, 2))
    for bar, (bass, voicing, tune) in enumerate(BARS):
        start = bar * 4 * BEAT
        mix(stereo, .12 * swell(bass, 4.25 * BEAT, 1), start, 0)
        for index, note in enumerate(voicing):
            pan = (-.48, .12, .54)[index]
            mix(stereo, .042 * swell(note, 4.5 * BEAT, 1 + pan * .0012), start, pan)
        for index, beat in enumerate((.05, 1.0, 2.55)):
            note = voicing[(bar + index) % 3]
            mix(stereo, .052 * pluck(note, 2.1), start + beat * BEAT, (-.35, .34, -.2)[index])
        for index, (beat, note) in enumerate(tune):
            mix(stereo, .145 * pluck(note, 3.3), start + beat * BEAT, .08 + .13 * (-1) ** index)

    # A short stereo room, followed by a quiet, band-limited tide. All sounds are synthesized.
    dry = stereo.copy()
    for delay, gain in ((.091, .10), (.168, .075), (.274, .045), (.417, .025)):
        lag = round(delay * RATE)
        stereo[lag:] += gain * dry[:-lag, ::-1]
    t = np.arange(len(stereo)) / RATE
    rng = np.random.default_rng(48217)
    for side in range(2):
        grid = np.arange(0, DURATION + 1 / 460, 1 / 460)
        noise = np.interp(t, grid, rng.normal(0, 1, len(grid)))
        stereo[:, side] += .006 * (.5 + .5 * np.sin(2 * np.pi * t / 8.8 + .3 * side)) ** 2 * noise
    envelope = np.minimum(1, t / .75) * np.minimum(1, (DURATION - t) / 2.3) ** 1.6
    stereo *= envelope[:, None]
    return np.clip(stereo * (.51 / np.max(np.abs(stereo))), -1, 1)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    target = parser.parse_args().output
    with wave.open(str(target), "wb") as output:
        output.setparams((2, 2, RATE, 0, "NONE", "not compressed"))
        output.writeframes((compose() * 32767).astype("<i2").tobytes())
