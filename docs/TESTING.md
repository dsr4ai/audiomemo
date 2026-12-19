# Test standards

All numbers come from scripts in this repository; the raw measurements and listening files are kept outside the repo.

## Automated

| Test | Command | Pass criteria |
|---|---|---|
| Core unit tests | `make -C core test` | FFT, leveler (slow attack, no noise amplification), limiter (peak ≤ -1 dBFS), AEC synthetic (echo ≥ 20 dB, near-end unchanged, double talk ≥ -3 dB, background floor within 3 dB) |
| Alternating speaker/speech | `python3 scripts/alternating_test.py 4 [--mix|--mute]` | voice vs system within ±6 dB, peak ≤ -1 dBFS, muted track silent |
| AEC on a real take | `python3 scripts/aec_capture.py <dir>` then `python3 scripts/aec_eval.py <take.caf> <out>` | see below |
| Recording integrity (no hardware) | `scripts/recording_integrity_test.sh` (~70 s) | file duration ≥ 95 % of wall-clock time for: steady recording, input switch (1.5 s and 8 s rebuild), five switches, output change, a write failure with automatic new segment + merge, a 30 s gap filled without overflow; plus a characterization test that the old one-shot 30 s write overflows with -66570 |

## Echo canceller quality bar

"It should sound like only the microphone was on, with a natural, steady room background."

| Metric | Target |
|---|---|
| Echo component reduction (loudspeaker only) | ≥ 20 dB (minimum 15 dB) |
| Near-end only | level change ≤ 1 dB, no band change |
| Double talk | near-end level ≥ -3 dB, no dropouts |
| Soft voice (-15 dB) under echo | ≤ 3 dB loss, no holes |
| High frequencies (4–8 / 8–12 kHz) | loss ≤ 3 dB |
| Background floor while the speaker plays | within 3 dB of the room floor per band; no pumping, no musical noise |
| Other apps' volume | unchanged (≤ 0.5 dB) |
| CPU | < 10 % of one core |

### Status (2026-10-20, MacBook Pro built-in speakers, noisy room)

| Metric | Result | |
|---|---|---|
| Echo reduction | 19–22 dB (loud playback), 10–18 dB (quiet playback near the room level) | partial |
| Near-end only | 0.0 dB | pass |
| Double talk | -1.2 dB mean, but 12 % of frames > 6 dB low | **fail** |
| Soft voice | no holes; residual echo still audible above 8 kHz | **fail** |
| Background floor | 4–11 dB below the room floor in 0.5–4 kHz | **fail** |
| Other apps' volume | 0.0 dB difference | pass |
| CPU | ~2 % (offline), ~5 % live | pass |

Because of the failures, echo cancellation ships **off by default** (Settings › Echo cancellation).


## Recording integrity (device changes, write failures)

Rule: **the saved file must be at least 95 % as long as the time the user recorded** (pause excluded). The app checks this itself on every save (`verify:` line in `debug.log`; a notice appears when the file is short) and a watchdog repairs the three known failure modes while recording:

| Failure | Repair |
|---|---|
| `ExtAudioFileWriteAsync` returns an error (-66570 buffer overflow; every later write fails too) | close the broken file (keeps what was written), open a new segment, fill the time in between with silence; segments are merged on stop (kept as separate files if the merge fails) |
| No capture callbacks for ≥ 5 s (input device vanished, tap died) | rebuild tap + aggregate device (at most every 10 s), fill the gap |
| Output device changed and the silent-output engine was stopped | restart `SilenceKeeper` (also on `AVAudioEngineConfigurationChange`) |

### Manual check with real devices (needs a person and Bluetooth earbuds)

1. Start AudioMemo with the built-in microphone, "Follow system" selected. Play any audio (a video) so both tracks have sound.
2. Record 2 minutes. At about 0:30 connect the earbuds (the app should switch to their microphone and show a notice). At about 1:00 take them out / disconnect (switches back). At about 1:30 change only the output device (System Settings › Sound › Output) to something else.
3. Stop. The recording list shows the length; it must be about 2:00 (±6 s). No notice about a short file should appear.
4. Open `~/Library/Logs/AudioMemo/debug.log` and look for the last `verify:` line: `ratio` must be ≥ 0.95 and there must be no `rotate:` or `watchdog:` lines (or, if there are, the ratio must still be ≥ 0.95).
5. Repeat once with the earbuds connected before pressing record and disconnected in the middle.

Automated stand-in on a machine with two input devices (built-in + any other, e.g. BlackHole or an iPhone microphone): `open AudioMemo.app --args -autotestSeconds 60 -autotestSwitchEvery 10` records 60 s and switches the input every 10 s; `-autotestInjectWriteFailure 20` additionally forces one write failure at 20 s. Check the `verify:` line in `debug.log`.
