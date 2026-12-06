"""Synthesize Tide Canon from its two written parts. Composition and recording: CC0 1.0."""
from __future__ import annotations

import argparse
import wave
from pathlib import Path
from xml.etree import ElementTree

import numpy as np

RATE = 48_000
DURATION = 42
SHEET = Path(__file__).resolve().parents[2] / "docs/media/tide-canon.musicxml"
PITCH = {"C": 0, "D": 2, "E": 4, "F": 5, "G": 7, "A": 9, "B": 11}
DYNAMICS = {"p": .73, "mp": .87, "mf": 1.0}


def read_part(part, beat):
    """Read onsets, lengths, MIDI pitches and expression from the engraved score."""
    divisions = int(part.findtext("measure/attributes/divisions"))
    elapsed = 0
    strength = DYNAMICS["mp"]
    for bar in part.findall("measure"):
        mark = bar.find("direction/direction-type/dynamics/*")
        if mark is not None:
            strength = DYNAMICS[mark.tag]
        position = 0
        for note in bar.findall("note"):
            length = int(note.findtext("duration"))
            pitch = note.find("pitch")
            if pitch is not None:
                number = 12 * (int(pitch.findtext("octave")) + 1) + PITCH[pitch.findtext("step")]
                number += int(pitch.findtext("alter", "0"))
                accent = 1.05 if position == 0 else (1 if position % divisions == 0 else .86)
                yield elapsed * beat / divisions, length * beat / divisions, number, strength * accent
            elapsed += length
            position += length


def felt_piano(frequency, duration):
    t = np.arange(round((duration + 1.0) * RATE)) / RATE
    phase = 2 * np.pi * frequency * t
    partials = (
        (.47 + .53 * np.exp(-2.25 * t)) * np.sin(phase)
        + .30 * np.exp(-1.60 * t) * np.sin(2.0007 * phase)
        + .13 * np.exp(-2.20 * t) * np.sin(3.002 * phase)
        + .048 * np.exp(-3.30 * t) * np.sin(4.006 * phase)
        + .025 * np.exp(-5.00 * t) * np.sin(5.011 * phase)
    )
    attack = 1 - np.exp(-t / .011)
    damp = np.exp(-.32 * t - np.maximum(0, t - .93 * duration) / .23)
    return partials * attack * damp * np.minimum(1, (len(t)/RATE - t) / .05)


def soft_reed(frequency, duration):
    t = np.arange(round((duration + .72) * RATE)) / RATE
    phase = 2 * np.pi * frequency * t
    phase += .085 * (1 - np.exp(-t / .52)) * np.sin(2 * np.pi * 4.9 * t)
    breath = (1 - np.exp(-t / .064)) * (.83 + .17 * np.exp(-.9 * t))
    release = np.exp(-np.maximum(0, t - .91 * duration) / .13)
    tone = np.sin(phase) + .17 * np.sin(3 * phase) + .065 * np.sin(2 * phase) + .035 * np.sin(5 * phase)
    return tone * breath * release * np.minimum(1, (len(t)/RATE - t) / .04)


def compose():
    sheet = ElementTree.parse(SHEET)
    beat = 60 / float(sheet.find(".//sound[@tempo]").get("tempo"))
    stereo = np.zeros((DURATION * RATE, 2))
    # The higher, left-hand sound states the subject. The lower, right-hand reed answers it.
    instruments = ((felt_piano, -.32, 1.0), (soft_reed, .34, .76))
    for part, (instrument, pan, gain) in zip(sheet.findall("part"), instruments, strict=True):
        angle = (pan + 1) * np.pi / 4
        placement = np.array([np.cos(angle), np.sin(angle)])
        for start, duration, number, strength in read_part(part, beat):
            tone = instrument(440 * 2 ** ((number - 69) / 12), duration)
            offset = round(start * RATE)
            count = min(len(tone), len(stereo) - offset)
            stereo[offset:offset + count] += (tone[:count] * strength * gain)[:, None] * placement

    # Synthesized room reflections keep the answer distinct without adding another melody.
    dry = stereo.copy()
    for delay, gain in ((.047, .09), (.107, .065), (.181, .045), (.297, .031), (.467, .018)):
        lag = round(delay * RATE)
        stereo[lag:] += gain * dry[:-lag, ::-1]
    stereo[-RATE//3:] *= np.linspace(1, 0, RATE//3)[:, None]
    return stereo * (.53 / np.max(np.abs(stereo)))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    target = parser.parse_args().output
    with wave.open(str(target), "wb") as output:
        output.setparams((2, 2, RATE, 0, "NONE", "not compressed"))
        output.writeframes((compose() * 32767).astype("<i2").tobytes())
