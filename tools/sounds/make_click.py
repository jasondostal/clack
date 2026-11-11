#!/usr/bin/env python3
"""Synthesises Clack's key click (Clack/Resources/Sounds/key-click.wav).

A soft, short tactile click: a band-limited noise transient (the switch) over a
low decaying thump (the cap bottoming out), 30 ms, 44.1 kHz 16-bit mono. Made from
scratch here, so it is the project's own work, dedicated to the public domain (CC0).

    python3 tools/sounds/make_click.py   # needs numpy
"""
import pathlib
import wave

import numpy as np

RATE = 44100
n = int(RATE * 0.030)
t = np.arange(n) / RATE
rng = np.random.default_rng(7)  # deterministic: the same file every run

# Switch: white noise, high-passed (first difference) and smoothed, very fast decay.
noise = rng.standard_normal(n)
noise = np.diff(noise, prepend=0.0)
noise = np.convolve(noise, np.ones(3) / 3, mode="same")
click = noise * np.exp(-t / 0.0025)

# Bottom-out: a low sine with a quick pitch drop and a short decay.
freq = 190 + 260 * np.exp(-t / 0.004)
phase = 2 * np.pi * np.cumsum(freq) / RATE
thump = np.sin(phase) * np.exp(-t / 0.007)

signal = 0.55 * click / np.abs(click).max() + 0.45 * thump
# 1 ms fade-in and fade-out: no edges that pop.
ramp = int(RATE * 0.001)
signal[:ramp] *= np.linspace(0, 1, ramp)
signal[-ramp:] *= np.linspace(1, 0, ramp)
signal = signal / np.abs(signal).max() * 0.6  # soft: peak at -4.4 dBFS

out = pathlib.Path(__file__).resolve().parents[2] / "Clack/Resources/Sounds/key-click.wav"
out.parent.mkdir(parents=True, exist_ok=True)
with wave.open(str(out), "wb") as w:
    w.setnchannels(1)
    w.setsampwidth(2)
    w.setframerate(RATE)
    w.writeframes((signal * 32767).astype("<i2").tobytes())
print(out, n, "samples")
