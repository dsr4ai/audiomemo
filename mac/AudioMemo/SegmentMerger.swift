import AudioToolbox
import Foundation

/// 把錄音中途換段（寫檔出錯後自動接續）產生的多個 m4a 接成一個檔：逐段解碼、同步重新編成同樣的 AAC 256 kbps。
/// （AVAssetExportSession 的 passthrough 對這些 AAC 檔會失敗，實測 -11838；重新編碼從 256 kbps 到 256 kbps，音質差異可忽略。）
/// 失敗時呼叫端要保留各段，不能丟。
enum SegmentMerger {
    struct Failure: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    /// 在背景執行緒呼叫。所有段落取樣率必須相同（同一次錄音的檔案取樣率固定）。
    static func merge(_ parts: [URL], to dest: URL) throws {
        guard parts.count > 1 else { throw Failure(reason: "nothing to merge") }
        guard let rate = rate(of: parts[0]) else { throw Failure(reason: "cannot read first segment") }
        try? FileManager.default.removeItem(at: dest)
        let out = try SegmentedWriter.createFile(url: dest, fileRate: rate, caf: false)
        var outOK = true
        defer { if ExtAudioFileDispose(out) != noErr { outOK = false } }

        let capacity = 16384
        let buf = UnsafeMutablePointer<Float>.allocate(capacity: capacity * 2)
        defer { buf.deallocate() }
        var total: Int64 = 0
        for url in parts {
            var f: ExtAudioFileRef?
            guard ExtAudioFileOpenURL(url as CFURL, &f) == noErr, let f else { continue }   // 讀不出來的段落跳過
            defer { ExtAudioFileDispose(f) }
            var client = SegmentedWriter.pcm(rate)
            guard ExtAudioFileSetProperty(f, kExtAudioFileProperty_ClientDataFormat,
                                          UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &client) == noErr else { continue }
            while true {
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: 2, mDataByteSize: UInt32(capacity * 8), mData: UnsafeMutableRawPointer(buf)))
                var n = UInt32(capacity)
                guard ExtAudioFileRead(f, &n, &list) == noErr, n > 0 else { break }
                list.mBuffers.mDataByteSize = n * 8
                let st = ExtAudioFileWrite(out, n, &list)
                guard st == noErr else { throw Failure(reason: "write failed \(st)") }
                total += Int64(n)
            }
        }
        guard total > 0 else { throw Failure(reason: "no audio in segments") }
        _ = outOK
    }

    private static func rate(of url: URL) -> Double? {
        var f: ExtAudioFileRef?
        guard ExtAudioFileOpenURL(url as CFURL, &f) == noErr, let f else { return nil }
        defer { ExtAudioFileDispose(f) }
        var fmt = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard ExtAudioFileGetProperty(f, kExtAudioFileProperty_FileDataFormat, &size, &fmt) == noErr, fmt.mSampleRate > 0 else { return nil }
        return fmt.mSampleRate
    }
}
