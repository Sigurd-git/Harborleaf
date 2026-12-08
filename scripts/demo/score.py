"""Render the electronic arrangement of Tide Canon. Music and recording: CC0 1.0."""
from __future__ import annotations

import argparse
import wave
from pathlib import Path
from xml.etree import ElementTree

import numpy as np

RATE = 48_000
DURATION = 42
BEAT = 60 / 120
OUTRO = 38.9
SHEET = Path(__file__).resolve().parents[2] / "docs/media/tide-canon.musicxml"
PITCH = {"C": 0, "D": 2, "E": 4, "F": 5, "G": 7, "A": 9, "B": 11}
DYNAMICS = {"p": .73, "mp": .87, "mf": 1.0}

# Bass root and upper voicing, in MIDI notes.
G6_9 = (31, (59, 62, 64, 69))
EM9 = (28, (55, 59, 62, 66))
CMAJ9 = (36, (55, 59, 62, 64))
D6_9 = (38, (57, 59, 64, 66))
BM11 = (35, (57, 62, 64, 66))

PROGRESSION = (
    (G6_9, "intro"), (EM9, "intro"),
    (CMAJ9, "drive"), (D6_9, "drive"), (G6_9, "drive"),
    (EM9, "drive"), (CMAJ9, "drive"), (D6_9, "drive"),
    (G6_9, "break"), (CMAJ9, "break"), (G6_9, "break"),
    (D6_9, "return"), (EM9, "drive"), (CMAJ9, "drive"),
    (BM11, "break"), (CMAJ9, "break"),
    (G6_9, "drive"), (EM9, "drive"), (CMAJ9, "drive"),
    (D6_9, "turn"),
)

# Positions are quarter-note beats within the bar. Each kick has a velocity.
DRUM_PATTERNS = {
    "intro": (((0, .66), (2.5, .52)), (3,), (.5, 1.5, 2.75, 3.5)),
    "drive": (((0, 1), (1.5, .63), (2.5, .92), (3.5, .61)), (1, 3),
              (.5, 1.25, 1.5, 2, 2.75, 3.5, 3.75)),
    "break": (((0, .67), (2.5, .47)), (2,), (1.5, 3.5)),
    "return": (((.75, 1), (2, .9), (3.5, .66)), (1, 3), (1.5, 2.75, 3.5, 3.75)),
    "turn": (((0, .76),), (1,), (.5, 1.5)),
}

# Beat, length in beats, and interval above the bass root.
BASS_PATTERNS = {
    "intro": ((.5, .83, 0), (2.75, .62, 0)),
    "drive": ((.125, .78, 0), (1.25, .33, 0), (1.875, .47, 0),
              (2.625, .53, 0), (3.375, .27, 12), (3.75, .23, 0)),
    "break": ((.125, 1.25, 0), (2.75, .72, 0)),
    "return": ((.875, .69, 0), (1.75, .43, 0), (2.5, .63, 0), (3.5, .36, 12)),
    "turn": ((.125, 1.34, 0),),
}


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


def time_axis(duration):
    return np.arange(round(duration * RATE)) / RATE


def phase_for(pitch, t):
    return 2 * np.pi * 440 * 2 ** ((pitch - 69) / 12) * t


def envelope(t, attack, release):
    return np.minimum(1, t / attack) * np.minimum(1, (len(t) / RATE - t) / release)


def add(stereo, start, tone, gain, pan=0):
    offset = round(start * RATE)
    count = min(len(tone), len(stereo) - offset)
    angle = (pan + 1) * np.pi / 4
    stereo[offset:offset + count] += tone[:count, None] * gain * np.array([np.cos(angle), np.sin(angle)])


def pluck(pitch, duration):
    t = time_axis(duration + .22)
    phase = phase_for(pitch, t)
    modulation = .64 * np.exp(-t / .085) * np.sin(2.006 * phase)
    tone = np.sin(phase + modulation) + .19 * np.sin(2.002 * phase) * np.exp(-t / .16)
    decay = np.exp(-t / .31 - np.maximum(0, t - duration) / .075)
    return tone * decay * envelope(t, .009, .045)


def pad(pitch, duration):
    t = time_axis(duration)
    phase = phase_for(pitch, t)
    tone = .54 * np.sin(phase) + .24 * np.sin(.997 * phase) + .19 * np.sin(1.003 * phase)
    tone += .13 * np.sin(2.001 * phase + .20 * np.sin(2 * np.pi * .54 * t))
    return tone * envelope(t, .17, .25)


def bass(pitch, duration):
    t = time_axis(duration + .055)
    phase = phase_for(pitch, t)
    harmonics = .42 * np.sin(2 * phase) + .21 * np.sin(3 * phase) + .09 * np.sin(4 * phase)
    tone = np.sin(phase) + np.exp(-t / .26) * harmonics
    return np.tanh(1.25 * tone) * envelope(t, .012, .065)


def percussion():
    rng = np.random.default_rng(147)
    t = time_axis(.24)
    phase = 2 * np.pi * (51 * t + 99 * .021 * (1 - np.exp(-t / .021)))
    kick = np.sin(phase) * np.exp(-t / .078) * envelope(t, .003, .032)

    noise = rng.uniform(-1, 1, len(t))
    mid = np.convolve(noise, np.ones(4) / 4, mode="same") - np.convolve(noise, np.ones(21) / 21, mode="same")
    taps = sum(np.exp(-np.maximum(0, t - tap) / .012) * (t >= tap) for tap in (0, .011, .022))
    clap = (1.2 * mid * taps + .25 * mid * np.exp(-t / .068)) * envelope(t, .003, .035)
    clap += .23 * np.sin(2 * np.pi * 183 * t) * np.exp(-t / .027) * envelope(t, .002, .02)

    high = noise - np.convolve(noise, np.ones(5) / 5, mode="same")
    hat = high * np.exp(-t / .028) * envelope(t, .002, .04)
    open_hat = high * np.exp(-t / .075) * envelope(t, .004, .05)
    return kick, clap, hat, open_hat


def arrange_rhythm(harmony, drums):
    kick, clap, hat, open_hat = percussion()
    duck = np.ones(len(harmony))
    t = time_axis(.24)
    recovery = 1 - .26 * (1 - np.exp(-t / .006)) * np.exp(-t / .069)
    for bar, ((root, notes), pattern) in enumerate(PROGRESSION):
        start = bar * 4 * BEAT
        length = min(4 * BEAT, OUTRO - start)
        for pitch, pan in zip(notes, (-.68, -.25, .25, .68), strict=True):
            add(harmony, start, pad(pitch, length), .045, pan)
        for beat, length, interval in BASS_PATTERNS[pattern]:
            add(harmony, start + beat * BEAT, bass(root + interval, length * BEAT), .19)

        kicks, claps, hats = DRUM_PATTERNS[pattern]
        for beat, velocity in kicks:
            hit = start + beat * BEAT
            add(drums, hit, kick, .38 * velocity)
            offset = round(hit * RATE)
            duck[offset:offset + len(recovery)] *= recovery
        for beat in claps:
            add(drums, start + beat * BEAT + .007, clap, .13, .12)
        for index, beat in enumerate(hats):
            airy = len(hats) > 4 and beat == 3.5
            add(drums, start + beat * BEAT + .004 * (index % 2),
                open_hat if airy else hat, .065 if airy else .053, (-.32, .37)[index % 2])

    root, notes = G6_9
    add(harmony, OUTRO, bass(root, .9), .17)
    for pitch, pan in zip(notes, (-.68, -.25, .25, .68), strict=True):
        add(harmony, OUTRO, pad(pitch, 2.75) * np.exp(-time_axis(2.75) / 1.65), .05, pan)
    harmony *= duck[:, None]


def arrange_lead(stereo):
    sheet = ElementTree.parse(SHEET)
    for part, pan, gain in zip(sheet.findall("part"), (-.19, .28), (.175, .075), strict=True):
        for start, duration, pitch, strength in read_part(part, BEAT):
            add(stereo, start, pluck(pitch, .72 * duration), gain * strength, pan)

    # Short phrases leave room around the reconnect and review scenes.
    for start, notes in ((24, (67, 71, 74)), (26, (74, 76, 79)), (30, (76, 74, 71)),
                         (32.75, (67, 71, 74)), (34.5, (71, 69, 67)), (36.25, (74, 76, 79)),
                         (OUTRO, (67, 71, 74, 79))):
        for offset, pitch in zip((0, .375, .625, .875), notes):
            add(stereo, start + offset, pluck(pitch, .26), .14, -.13)

    dry = stereo.copy()
    for delay, gain in ((.037, .08), (.089, .052), (.375, .21), (.75, .074), (1.125, .024)):
        lag = round(delay * RATE)
        stereo[lag:] += gain * dry[:-lag, ::-1]


def compose():
    lead = np.zeros((DURATION * RATE, 2))
    harmony = np.zeros_like(lead)
    drums = np.zeros_like(lead)
    arrange_lead(lead)
    arrange_rhythm(harmony, drums)
    mix = np.tanh(1.25 * (lead + harmony + drums))
    fade = RATE // 3
    mix[-fade:] *= np.linspace(1, 0, fade)[:, None]
    return mix * (.87 / np.max(np.abs(mix)))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    target = parser.parse_args().output
    with wave.open(str(target), "wb") as output:
        output.setparams((2, 2, RATE, 0, "NONE", "not compressed"))
        output.writeframes((compose() * 32767).astype("<i2").tobytes())
