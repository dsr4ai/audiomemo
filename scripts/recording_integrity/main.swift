// Recording integrity tests that need no audio hardware.
// A fake "IO thread" writes 10 ms blocks in real time into SegmentedWriter while the test simulates what the app does
// when the input/output device changes: pause writes (gap), rebuild, fill the gap with silence; and when a write fails:
// rotate to a new segment and merge. Pass criteria: file duration >= 95 % of wall-clock recording time.
import AudioToolbox
import AVFoundation
import Foundation

let rate = 48000.0
let dir = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : NSTemporaryDirectory())
    .appendingPathComponent("recording-integrity-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
var failures = 0
func check(_ ok: Bool, _ msg: String) { print(ok ? "  PASS  \(msg)" : "  FAIL  \(msg)"); if !ok { failures += 1 } }

/// Fake IOProc: 480-frame blocks every 10 ms (absolute deadlines, so it keeps real time).
final class FakeIO {
    let w: SegmentedWriter
    private var running = true
    private let buf = UnsafeMutablePointer<Float>.allocate(capacity: 480 * 2)
    private var thread: Thread?
    var stalled = false     // simulate the graph being torn down: no callbacks at all
    init(_ w: SegmentedWriter) {
        self.w = w
        for i in 0..<480 { let v = Float(sin(Double(i) * 0.05)) * 0.1; buf[i * 2] = v; buf[i * 2 + 1] = v }
    }
    func start() {
        let t = Thread { [self] in
            var next = DispatchTime.now().uptimeNanoseconds
            while running {
                next += 10_000_000
                if !stalled { w.write(buf, frames: 480) }
                let now = DispatchTime.now().uptimeNanoseconds
                if next > now { usleep(UInt32((next - now) / 1000)) }
            }
        }
        t.qualityOfService = .userInteractive
        t.start(); thread = t
    }
    func stop() { running = false; usleep(30_000) }
}

func wall(since t0: Date) -> Double { Date().timeIntervalSince(t0) }
func report(_ name: String, file: Double, wall: Double) {
    let ratio = file / wall
    check(ratio >= 0.95, String(format: "%@: file %.2fs vs wall %.2fs (%.1f%%)", name, file, wall, ratio * 100))
}
func newWriter(_ name: String) -> (SegmentedWriter, URL) {
    let url = dir.appendingPathComponent("\(name).m4a")
    let w = SegmentedWriter(fileRate: rate)
    w.log = { print("    [writer] \($0)") }
    try! w.open(url: url)
    return (w, url)
}
func dur(_ u: URL) -> Double { SegmentedWriter.actualDuration(of: u) ?? 0 }

// MARK: T0 baseline (normal recording, no device change must not get worse)
print("T0 baseline 6 s, no device change")
do {
    let (w, url) = newWriter("t0"); let io = FakeIO(w); let t0 = Date(); io.start()
    sleep(6); let wl = wall(since: t0); io.stop(); w.close()
    report("baseline", file: dur(url), wall: wl)
    check(w.health.failures == 0, "no write failures")
}

// MARK: T1-T3 device switch gaps (writes paused, graph rebuilt, silence filled in controlled chunks)
for (name, gap) in [("T1 switch, 1.5 s rebuild", 1.5), ("T2 slow Bluetooth switch, 8 s rebuild", 8.0)] {
    print(name)
    let (w, url) = newWriter(name.prefix(2).lowercased()); let io = FakeIO(w); let t0 = Date(); io.start()
    sleep(2)
    io.stalled = true; w.beginGap(); usleep(UInt32(gap * 1e6)); io.stalled = false; w.endGap()
    sleep(2)
    let wl = wall(since: t0); io.stop(); w.close()
    report(name, file: dur(url), wall: wl)
    check(w.health.failures == 0 && !w.health.failed, "no write failures")
}

print("T3 five input switches in 14 s (0.6 s rebuild each)")
do {
    let (w, url) = newWriter("t3"); let io = FakeIO(w); let t0 = Date(); io.start()
    for _ in 0..<5 {
        sleep(2); io.stalled = true; w.beginGap(); usleep(600_000); io.stalled = false; w.endGap()
    }
    sleep(2)
    let wl = wall(since: t0); io.stop(); w.close()
    report("five switches", file: dur(url), wall: wl)
    check(!w.health.failed, "no write failures")
}

// MARK: T4 output-only change: capture keeps running, nothing may be lost or duplicated
print("T4 output change (capture keeps running, writer untouched), 6 s")
do {
    let (w, url) = newWriter("t4"); let io = FakeIO(w); let t0 = Date(); io.start()
    sleep(6); let wl = wall(since: t0); io.stop(); w.close()
    report("output change", file: dur(url), wall: wl)
}

// MARK: T5 a write fails mid-recording: rotate to a new segment, merge, no loss
print("T5 write failure at 3 s -> rotate -> 5 more seconds -> merge")
do {
    let (w, url1) = newWriter("t5a"); let io = FakeIO(w); let t0 = Date(); io.start()
    sleep(3)
    w.debugInjectFailure()                       // same state the real -66570 leaves behind
    var detected = false
    for _ in 0..<40 { usleep(50_000); if w.health.failed { detected = true; break } }
    check(detected, "failure is detected (health.failed) within 2 s")
    let url2 = dir.appendingPathComponent("t5b.m4a")
    try! w.rotate(to: url2)
    check(!w.health.failed, "rotation clears the failed state")
    sleep(5)
    let wl = wall(since: t0); io.stop(); w.close()
    let merged = dir.appendingPathComponent("t5-merged.m4a")
    do { try SegmentMerger.merge(w.segments, to: merged) } catch { check(false, "merge failed: \(error)") }
    check(w.segments.count == 2, "two segments")
    report("segments merged", file: dur(merged), wall: wl)
    print("    segment durations: \(dur(url1)) + \(dur(url2))")
}

// MARK: T6 big gap (30 s) is filled without overflowing the async writer
print("T6 30 s gap filled in paced chunks (the old code wrote this in one callback)")
do {
    let (w, url) = newWriter("t6"); let io = FakeIO(w); let t0 = Date(); io.start()
    sleep(2)
    io.stalled = true; w.beginGap(backdatedBy: 30); let f0 = Date(); w.endGap(); let fillTime = wall(since: f0)
    io.stalled = false
    sleep(2)
    let wl = wall(since: t0) + 30; io.stop(); w.close()
    check(!w.health.failed, "no write failure while filling 30 s")
    report("30 s gap", file: dur(url), wall: wl)
    print(String(format: "    filling 30 s took %.2fs", fillTime))
}

// MARK: T7 characterization of the original bug (documents WHY the writer paces and chunks)
print("T7 original behaviour: 30 s of silence pushed into ExtAudioFileWriteAsync at once")
do {
    let url = dir.appendingPathComponent("t7.m4a")
    var aac = AudioStreamBasicDescription(); aac.mFormatID = kAudioFormatMPEG4AAC; aac.mSampleRate = rate; aac.mChannelsPerFrame = 2
    var f: ExtAudioFileRef?
    ExtAudioFileCreateWithURL(url as CFURL, kAudioFileM4AType, &aac, nil, AudioFileFlags.eraseFile.rawValue, &f)
    var c = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
    ExtAudioFileSetProperty(f!, kExtAudioFileProperty_ClientDataFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &c)
    ExtAudioFileWriteAsync(f!, 0, nil)
    let z = UnsafeMutablePointer<Float>.allocate(capacity: 4096 * 2); z.initialize(repeating: 0, count: 4096 * 2)
    var first: OSStatus = 0; var later: OSStatus = 0
    var rem = 30 * 48000
    while rem > 0 { let n = min(rem, 4096); var l = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(n * 8), mData: UnsafeMutableRawPointer(z))); let s = ExtAudioFileWriteAsync(f!, UInt32(n), &l); if s != 0 && first == 0 { first = s }; rem -= n }
    for _ in 0..<50 { var l = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 480 * 8, mData: UnsafeMutableRawPointer(z))); let s = ExtAudioFileWriteAsync(f!, 480, &l); if s != 0 { later = s }; usleep(10_000) }
    ExtAudioFileDispose(f!)
    print("    first error \(first), still failing 0.5 s later: \(later), file \(dur(url))s of 30.5s requested")
    check(first == -66570 && later != 0, "unchunked burst overflows (-66570) and the writer stays broken")
}

try? FileManager.default.removeItem(at: dir)
print(failures == 0 ? "\nALL PASS" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
