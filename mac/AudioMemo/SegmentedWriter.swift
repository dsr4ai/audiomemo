import AudioToolbox
import Foundation

/// 錄音檔寫入層：把 `ExtAudioFileWriteAsync` 包起來，讓「寫檔失敗」看得見、也救得回來。
///
/// 為什麼要有這一層（2026-11-26 事件）：
/// - `ExtAudioFileWriteAsync` 的緩衝區滿了會回 -66570（kExtAudioFileError_AsyncWriteBufferOverflow），
///   而且**之後每一次寫入都會失敗**，檔案停在出錯那一刻。舊程式不檢查回傳值，畫面照樣「錄音中」，
///   存下來的檔案卻只有 46 秒（錄了 69 分鐘）。
/// - 觸發點：換裝置後一次把空檔的靜音（最多 30 秒）連續塞進非同步寫入。
///   ⇒ 靜音只在非即時執行緒補、分段、並放慢速度（見 `fillGap`）。
/// - 仍然寫失敗時：關掉壞掉的檔（保留已寫好的部分）、開新段落接續（見 `rotate`），停止時再合併。
///
/// 執行緒模型：
/// - 即時執行緒（IOProc）只呼叫 `write`。
/// - 其餘（開檔、換段、補空檔、關檔）都在非即時執行緒，且一定先 `hold`（即時執行緒的 `write` 變成直接丟棄）
///   並等進行中的 `write` 結束，才動檔案。
final class SegmentedWriter: @unchecked Sendable {
    struct Failure: LocalizedError {
        let step: String
        let status: OSStatus
        var errorDescription: String? { "\(step) (OSStatus \(status))" }
    }

    /// 給外面看的快照。
    struct Health {
        var framesWritten: Int64
        var failed: Bool
        var failures: Int
        var lastStatus: OSStatus
        var segments: Int
    }

    private struct State {
        var paused = false
        var hold = false
        var inWrite = false
        var failed = false
        var failures = 0
        var lastStatus: OSStatus = noErr
        var framesWritten: Int64 = 0
        var injectFailure = false      // 測試用：下一次 write 當成失敗
    }

    private let lock = NSLock()
    private var state = State()
    private var file: ExtAudioFileRef?
    private let fileRate: Double
    private let caf: Bool
    private var zeros = UnsafeMutablePointer<Float>.allocate(capacity: 4096 * 2)
    private var gapStart: UInt64 = 0          // 開始 hold 的時間（非 0 ＝ 目前在補空檔流程中）
    private(set) var segments: [URL] = []
    var log: (String) -> Void = { _ in }

    /// 補靜音的上限（秒）與每塊之間的間隔。實測：不放慢速度，非同步寫入 1 秒的靜音就足以讓後面的寫入全部失敗。
    static let maxGapSeconds = 60.0
    static let gapChunkFrames = 4096
    static let gapPacingMicros: UInt32 = 4000

    init(fileRate: Double, caf: Bool = false) {
        self.fileRate = fileRate
        self.caf = caf
        zeros.initialize(repeating: 0, count: 4096 * 2)
    }

    deinit { zeros.deallocate() }

    // MARK: - 狀態

    var health: Health {
        lock.lock(); defer { lock.unlock() }
        return Health(framesWritten: state.framesWritten, failed: state.failed, failures: state.failures,
                      lastStatus: state.lastStatus, segments: segments.count)
    }

    var framesWritten: Int64 { health.framesWritten }
    var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return file != nil }

    func setPaused(_ p: Bool) { lock.lock(); state.paused = p; lock.unlock() }

    /// 測試用：讓下一次即時寫入失敗，模擬 -66570。
    func debugInjectFailure() { lock.lock(); state.injectFailure = true; lock.unlock() }

    // MARK: - 開檔

    /// 開新檔（第一段或換段）。只能在 hold 中（或還沒開始寫入前）呼叫。
    func open(url: URL) throws {
        let f = try Self.createFile(url: url, fileRate: fileRate, caf: caf, log: log)
        // 先在非即時執行緒初始化非同步寫入的緩衝
        let st = ExtAudioFileWriteAsync(f, 0, nil)
        guard st == noErr else { ExtAudioFileDispose(f); throw Failure(step: "ExtAudioFileWriteAsync(prime)", status: st) }
        lock.lock()
        file = f
        segments.append(url)
        state.failed = false
        state.lastStatus = noErr
        lock.unlock()
    }

    /// 建立 AAC（256 kbps）或 CAF 檔，client 格式＝雙聲道 float32（合併各段時也用這個）。
    static func createFile(url: URL, fileRate: Double, caf: Bool, log: (String) -> Void = { _ in }) throws -> ExtAudioFileRef {
        var aac = AudioStreamBasicDescription()
        aac.mFormatID = kAudioFormatMPEG4AAC
        // AAC 最高 48 kHz；裝置是 88.2／96 kHz 時由 ExtAudioFile 自動轉成 48 kHz
        let standard: [Double] = [8000, 11025, 12000, 16000, 22050, 24000, 32000, 44100, 48000]
        aac.mSampleRate = standard.contains(fileRate) ? fileRate : (fileRate > 48000 ? 48000 : 44100)
        aac.mChannelsPerFrame = 2
        var lpcm = pcm(fileRate)
        var f: ExtAudioFileRef?
        var st = caf
            ? ExtAudioFileCreateWithURL(url as CFURL, kAudioFileCAFType, &lpcm, nil, AudioFileFlags.eraseFile.rawValue, &f)
            : ExtAudioFileCreateWithURL(url as CFURL, kAudioFileM4AType, &aac, nil, AudioFileFlags.eraseFile.rawValue, &f)
        guard st == noErr, let f else { throw Failure(step: "ExtAudioFileCreateWithURL", status: st) }

        var client = pcm(fileRate)
        st = ExtAudioFileSetProperty(f, kExtAudioFileProperty_ClientDataFormat,
                                     UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &client)
        guard st == noErr else { ExtAudioFileDispose(f); throw Failure(step: "ClientDataFormat", status: st) }

        // AAC 256 kbps（透明品質，約每分鐘 1.9 MB）：設定編碼器位元率後要清掉 ConverterConfig 讓設定生效
        var conv: AudioConverterRef?
        var convSize = UInt32(MemoryLayout<AudioConverterRef?>.size)
        if !caf, ExtAudioFileGetProperty(f, kExtAudioFileProperty_AudioConverter, &convSize, &conv) == noErr, let conv {
            var bitrate: UInt32 = 256_000
            let bst = AudioConverterSetProperty(conv, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &bitrate)
            var nilConfig: Unmanaged<CFPropertyList>? = nil
            ExtAudioFileSetProperty(f, kExtAudioFileProperty_ConverterConfig, UInt32(MemoryLayout<Unmanaged<CFPropertyList>?>.size), &nilConfig)
            if bst != noErr { log("set AAC bitrate failed \(bst)") }
        }
        return f
    }

    static func pcm(_ rate: Double) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
    }

    // MARK: - 即時執行緒

    /// 即時執行緒呼叫：寫一塊（交錯雙聲道 float）。hold、暫停、已失敗時直接略過。
    func write(_ data: UnsafeMutablePointer<Float>, frames: Int) {
        guard frames > 0 else { return }
        lock.lock()
        let f = file
        let go = f != nil && !state.paused && !state.hold && !state.failed
        var inject = false
        if go { state.inWrite = true; inject = state.injectFailure; state.injectFailure = false }
        lock.unlock()
        guard go, let f else { return }

        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
            mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: UnsafeMutableRawPointer(data)))
        let st: OSStatus = inject ? -66570 : ExtAudioFileWriteAsync(f, UInt32(frames), &list)

        lock.lock()
        state.inWrite = false
        if st == noErr {
            state.framesWritten += Int64(frames)
        } else {
            state.failed = true
            state.failures += 1
            state.lastStatus = st
        }
        lock.unlock()
    }

    // MARK: - 非即時執行緒：補空檔、換段、收尾

    /// 暫停即時寫入並等進行中的那一塊寫完。之後可以安全動檔案。
    /// 同時記下開始時間，`endGap` 會把這段時間用靜音補回去（時間軸才對得上）。
    func beginGap(backdatedBy seconds: Double = 0) {      // backdatedBy：測試用，假裝空檔已經開始 N 秒
        lock.lock()
        if gapStart == 0 { gapStart = DispatchTime.now().uptimeNanoseconds &- UInt64(seconds * 1e9) }
        state.hold = true
        lock.unlock()
        waitForIdle()
    }

    private func waitForIdle() {
        for _ in 0..<2000 {                  // 最多等 2 秒（正常不到 1 毫秒）
            lock.lock(); let busy = state.inWrite; lock.unlock()
            if !busy { return }
            usleep(1000)
        }
        log("writer: waitForIdle timed out")
    }

    /// 把 `beginGap` 以來經過的時間用靜音補上，再放行即時寫入。補的過程中新進來的聲音被丟棄（那段本來就在補）。
    /// 分塊、放慢速度寫，絕不一次塞太多；寫失敗就停手並標成失敗。
    func endGap() {
        let since = gapStart
        var written: Int64 = 0
        let maxFrames = Int64(Self.maxGapSeconds * fileRate)
        while since != 0 {
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds &- since) / 1e9
            let target = min(Int64(elapsed * fileRate), maxFrames)
            let remaining = target - written
            lock.lock(); let paused = state.paused, failed = state.failed, f = file; lock.unlock()
            if paused || failed || f == nil || remaining < 512 { break }      // 暫停中的空檔不補
            let n = Int(min(remaining, Int64(Self.gapChunkFrames)))
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: 2, mDataByteSize: UInt32(n * 8), mData: UnsafeMutableRawPointer(zeros)))
            let st = ExtAudioFileWriteAsync(f!, UInt32(n), &list)
            lock.lock()
            if st == noErr { state.framesWritten += Int64(n) } else { state.failed = true; state.failures += 1; state.lastStatus = st }
            lock.unlock()
            if st != noErr { log("writer: gap fill failed \(st)"); break }
            written += Int64(n)
            usleep(Self.gapPacingMicros)
        }
        lock.lock()
        gapStart = 0
        state.hold = false
        lock.unlock()
        if written > 0 { log("writer: filled gap \(String(format: "%.2f", Double(written) / fileRate))s of silence") }
    }

    /// 目前這一段寫壞了：關掉它（保留已寫好的部分）、開新段落接續。中間經過的時間補靜音。
    func rotate(to url: URL) throws {
        beginGap()
        defer { endGap() }
        lock.lock(); let old = file; file = nil; lock.unlock()
        if let old {
            let st = ExtAudioFileDispose(old)
            log("writer: closed broken segment (dispose=\(st))")
        }
        try open(url: url)
    }

    /// 停止並把檔案收尾（寫出 moov）。回傳實際寫進檔案的影格數。
    @discardableResult
    func close() -> Int64 {
        beginGap()
        gapStart = 0                          // 收尾不補空檔
        lock.lock(); let f = file; file = nil; let n = state.framesWritten; lock.unlock()
        if let f {
            let st = ExtAudioFileDispose(f)   // 會把非同步寫入的尾巴寫完、補好 moov
            if st != noErr { log("writer: dispose failed \(st)") }
        }
        lock.lock(); state.hold = false; lock.unlock()
        return n
    }

    /// 新錄音：清掉計數與段落清單（只在沒有檔案開著時）。
    func reset() {
        lock.lock()
        state = State()
        segments = []
        gapStart = 0
        lock.unlock()
    }

    // MARK: - 事後查驗

    /// 檔案實際可播放的長度（秒）。讀不出來回 nil。
    static func actualDuration(of url: URL) -> Double? {
        var f: ExtAudioFileRef?
        guard ExtAudioFileOpenURL(url as CFURL, &f) == noErr, let f else { return nil }
        defer { ExtAudioFileDispose(f) }
        var frames: Int64 = 0
        var size = UInt32(MemoryLayout<Int64>.size)
        guard ExtAudioFileGetProperty(f, kExtAudioFileProperty_FileLengthFrames, &size, &frames) == noErr else { return nil }
        var fmt = AudioStreamBasicDescription()
        var fsize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard ExtAudioFileGetProperty(f, kExtAudioFileProperty_FileDataFormat, &fsize, &fmt) == noErr, fmt.mSampleRate > 0 else { return nil }
        return Double(frames) / fmt.mSampleRate
    }
}
