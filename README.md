# spkrdump

Record “what’s playing on the speakers” (system output) on modern macOS using **Core Audio process taps** and write it to a **WAV** file.

- Output: `/tmp/system.wav`
- Format: PCM16, interleaved (stereo in the current tap configuration)
- Requires: macOS **14.2+** (process taps API), Xcode/Command Line Tools

## Build

```sh
make
```

This builds the `spkrdump` binary.

## Run

### Recommended (permission prompt works)

System audio taps require the system to grant “system audio recording” permission.
macOS only prompts reliably when your executable is associated with an app bundle that
contains `NSAudioCaptureUsageDescription`.

This repo includes a minimal app bundle target:

```sh
make app
./SpkrDump.app/Contents/MacOS/spkrdump
```

It writes `/tmp/system.wav`. Stop with `Ctrl-C`.

### CLI binary (may produce silence if not permitted)

```sh
./spkrdump
```

If you run this outside an app bundle and macOS hasn’t granted permission, the file can be
all zeros (silence). The program prints a warning in this case.

## Debug / Stats

Enable extra stderr debug output and terminal-visible stats:

```sh
spkrdump_DEBUG=1 ./SpkrDump.app/Contents/MacOS/spkrdump
```

What you get:

- Creation progress (tap/aggregate IDs, tap format)
- A `stats:` line every 5 seconds
  - `in_ca`: bytes delivered by CoreAudio into the IOProc
  - `enq`: bytes successfully queued into the ring buffer
  - `drop`: bytes dropped when the ring buffer is full
  - `written`: bytes written to disk
  - `nonzero`: whether any non-zero PCM sample has been observed

Note: normal logs use `os_log`, which goes to **Unified Logging**, not your terminal.
You can stream them with:

```sh
log stream --style compact --predicate 'subsystem == "spkrdump" AND category == "main"'
```

## How It Works

At a high level:

1. **Create a process tap**
   - Uses `CATapDescription` (currently a *stereo global tap* excluding no processes).
   - Calls `AudioHardwareCreateProcessTap(...)` to create a Tap (`AudioObjectID`).
   - Reads the tap’s stream format via `kAudioTapPropertyFormat`.
   - Reads the tap’s **UID** via `kAudioTapPropertyUID`.

2. **Create a private aggregate device that contains the tap**
   - Builds a `CFDictionary` describing the aggregate device.
   - Important detail: the `kAudioAggregateDevice*Key` / `kAudioSubTap*Key` values in
     `AudioHardware.h` are **C-string macros** (e.g. `"taps"`, `"uid"`), so the code wraps them
     with `CFSTR(...)` when using them as dictionary keys.
   - Sets:
     - `kAudioAggregateDeviceTapListKey` to include the tap UID
     - `kAudioAggregateDeviceIsPrivateKey` to keep it process-local
     - `kAudioAggregateDeviceTapAutoStartKey` so starting waits for tapped audio

3. **Start IO on the aggregate device**
   - Registers an IOProc callback with `AudioDeviceCreateIOProcID`.
   - Starts the device with `AudioDeviceStart`.

4. **Convert samples and write a WAV**
   - The IOProc receives float or PCM16 frames depending on tap format.
   - Converts float → PCM16, interleaves if needed, and pushes bytes into a lock-free
     single-producer/single-consumer ring buffer.
   - A writer thread drains the ring buffer and appends to `/tmp/system.wav`.
   - On shutdown, it drains for a short timeout and finalizes the WAV header.

## Stopping / Shutdown

Stop with `Ctrl-C` (SIGINT) or `kill -TERM <pid>`.

Shutdown sequence:

- Stop CoreAudio device
- Drain ring buffer for up to ~3 seconds
- Finalize WAV header (fixes RIFF/data chunk sizes)

## Troubleshooting

### WAV file is silence

Most common causes:

- You didn’t grant system audio recording permission.
  - Use the app bundle flow:
    ```sh
    make app
    ./SpkrDump.app/Contents/MacOS/spkrdump
    ```
  - macOS should prompt the first time. If you denied it previously, reset permissions in
    System Settings → Privacy & Security.

- You’re recording while nothing is playing.
  - Try a known sound:
    ```sh
    afplay /System/Library/Sounds/Glass.aiff
    ```

### I don’t see stats in my terminal

- `os_log` output goes to Unified Logging.
- For terminal stats, run with `SPKRDUMP_DEBUG=1`.

### Stats show `in_ca>0` but `nonzero=no`

That usually indicates CoreAudio is delivering frames but the tap is still effectively muted/denied
(or the tapped stream is silence). Running via the app bundle and granting permission is the first
thing to verify.

## Files

- `spkrdump.m` — implementation
- `Makefile` — build + `make app` bundle
- `spkrdump-Info.plist` — contains `NSAudioCaptureUsageDescription`
- `sign.zsh` — ad-hoc codesign helper (optional)
