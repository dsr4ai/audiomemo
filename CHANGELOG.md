# Changelog

## 1.1

- Recording no longer loses audio when you switch microphones or headphones mid-recording (for example Bluetooth headphones, or joining a video call). If writing ever fails, AudioMemo continues in a new segment and joins them when you stop.
- AudioMemo checks the saved file length against the recording time and tells you if they don't match.
- If nothing was heard on either track for 30 seconds, AudioMemo reminds you to check the microphone and recording permission.
- Better diagnostics in the debug log.

## 1.0

- First release: record the Mac's system sound and your microphone together, convert recordings to MP3, WAV, FLAC or AIFF, and send a recording to Osmi for a transcript with one click.
