import AVFoundation

/// 錄音期間由本 App 持續輸出「靜音」。
/// ⚠ 實測：系統完全沒有任何 App 在出聲時，process tap 不會啟動（coreaudiod：「Starting tap after waiting for writers」），
/// 整個聚合裝置（連麥克風）的 IOProc 都不會被呼叫 → 先講話、後開會議的錄音會整段不見。
/// 自己送一路全零的聲音讓輸出裝置一直在跑，tap 就能立刻開始。全零＝聽不到、也不影響其他 App。
///
/// 輸出裝置換了（插拔耳機、藍牙連上）時 AVAudioEngine 會被系統停掉並發出 AVAudioEngineConfigurationChange，
/// 沒人重啟的話靜音就斷了、tap 又會回到「等 writer」。所以：監聽這個通知自動重建；
/// 另外 `ensureRunning()` 讓錄音的看門狗定期檢查（通知沒到或重建失敗時的保險）。
/// 只在主執行緒呼叫 start／stop／ensureRunning。
final class SilenceKeeper {
    private var engine: AVAudioEngine?
    private var observer: NSObjectProtocol?
    private var wanted = false
    private var lastRestart = Date.distantPast
    /// 重建次數（測試與除錯紀錄用）
    private(set) var restarts = 0

    var isRunning: Bool { engine?.isRunning ?? false }

    func start() {
        wanted = true
        guard engine == nil else { return }
        build()
    }

    func stop() {
        wanted = false
        teardown()
    }

    /// 該在跑卻沒在跑就重建（最多每秒一次）。回傳是否有重建。
    @discardableResult
    func ensureRunning() -> Bool {
        guard wanted, !isRunning, Date().timeIntervalSince(lastRestart) >= 1 else { return false }
        restart(reason: "not running")
        return true
    }

    private func restart(reason: String) {
        guard wanted else { return }
        lastRestart = Date()
        restarts += 1
        DebugLog.write("silence keeper restart (\(reason)) #\(restarts)")
        teardown()
        build()
    }

    private func teardown() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine?.stop()
        engine = nil
    }

    private func build() {
        let e = AVAudioEngine()
        let format = e.outputNode.inputFormat(forBus: 0)
        let src = AVAudioSourceNode(format: format) { isSilence, _, frameCount, abl in
            let list = UnsafeMutableAudioBufferListPointer(abl)
            for b in list { memset(b.mData, 0, Int(b.mDataByteSize)) }
            isSilence.pointee = false   // 照樣送出，讓裝置維持運轉
            return noErr
        }
        e.attach(src)
        e.connect(src, to: e.mainMixerNode, format: format)
        // 輸出裝置換了：引擎已被系統停掉，格式也可能變了 → 整個重建
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: e, queue: .main) { [weak self] _ in
            self?.restart(reason: "configuration change")
        }
        do {
            try e.start()
            engine = e
        } catch {
            DebugLog.write("silence keeper failed: \(error.localizedDescription)")
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            engine = e          // 留著讓 ensureRunning 之後再試
        }
    }
}
