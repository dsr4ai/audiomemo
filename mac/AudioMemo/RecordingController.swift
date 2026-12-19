import AVFoundation
import AppKit
import Combine
import Foundation

/// 錄音狀態（給 UI 與選單列共用）。
@MainActor
final class RecordingController: ObservableObject {
    /// starting＝裝置啟動中（音訊還沒進來），計時不走、不顯示錄音紅；saving＝停止後收尾寫檔。
    enum Phase: Equatable { case idle, starting, recording, paused, saving }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var micLevel: Float = 0
    @Published private(set) var sysLevel: Float = 0
    @Published private(set) var micMuted = false
    @Published private(set) var sysMuted = false
    @Published var errorMessage: String? {
        didSet { if let e = errorMessage, e != oldValue { AppModel.shared.notices.post(.message(e)) } }
    }
    /// 錄音中寫入的暫存檔（隱藏檔，列表看不到）。
    @Published private(set) var currentURL: URL?
    /// 每次停止錄音後遞增，讓檔案列表重新整理。
    @Published private(set) var finishedCount = 0
    /// 最近一次存好的檔案。
    private(set) var lastSavedURL: URL?

    private let engine = CaptureEngine()
    private let silence = SilenceKeeper()
    private var timer: Timer?
    private var startDate = Date()
    private var startingSince = Date()
    private var retried = false
    /// engine.start() 已經回來（成功）；在那之前不能 stop／判定逾時。
    private var engineStarted = false
    private var stopRequested = false

    // 看門狗與校驗用的狀態
    private var recoveryBusy = false
    private var wdLastCheck = Date.distantPast
    private var wdCallbacks = 0
    private var wdCallbacksAt = Date()
    private var lastGraphRebuild = Date.distantPast
    private var lastRotateAttempt = Date.distantPast
    private var rotateFailures = 0
    /// 牆上時間（扣掉暫停）：停止時跟檔案實際長度比對。從第一次有聲音進來開始算。
    private var wallStart: Date?
    private var pausedTotal: TimeInterval = 0
    private var pausedSince: Date?
    /// 「整段無聲」偵測：錄音開始後兩軌的最大 RMS（寫進檔案的值，線性 0…1）
    private var peakRMS: Float = 0
    private var silentWarned = false
    private var lastLevelLog = Date.distantPast
    /// 錄了這麼久（不含暫停），兩軌都低於 -70 dBFS → 提醒使用者（可能沒權限、選到靜音的虛擬麥克風）
    static let silentCheckSeconds: TimeInterval = 30
    static let silentThreshold: Float = 0.0003
    /// 收音中斷重建的最短間隔與判定「收音停了」的秒數
    static let captureStallSeconds: TimeInterval = 5
    static let rebuildInterval: TimeInterval = 10

    /// 錄音中麥克風換了（MicrophoneManager 通知）：不斷錄，背景重建裝置，中間補靜音。
    /// 換失敗會重試（先同一支再退回系統預設輸入），不再默默放棄；重試期間看門狗不插手。
    func microphoneChanged(to device: InputDevice, notice: Notice?) {
        guard phase != .idle, phase != .saving, engineStarted else { return }
        recoveryBusy = true
        let engine = self.engine
        DispatchQueue.global(qos: .userInitiated).async {
            var attempts = [device.uid, device.uid, device.uid]
            if let sys = AudioHAL.systemDefaultInput()?.uid, sys != device.uid { attempts.append(sys) }
            var ok = false
            for (i, uid) in attempts.enumerated() {
                do {
                    try engine.switchMicrophone(to: uid, force: i > 0)
                    ok = true
                    break
                } catch {
                    DebugLog.write("switch mic failed (attempt \(i + 1)/\(attempts.count)): \(error.localizedDescription)")
                    if i < attempts.count - 1 { Thread.sleep(forTimeInterval: Double(min(1 << i, 4))) }
                }
            }
            DispatchQueue.main.async {
                self.recoveryBusy = false
                if ok {
                    AppModel.shared.notices.post(notice ?? .switchedDevice(device: device.name))
                } else {
                    // 看門狗會每 10 秒再試一次重建收音
                    AppModel.shared.notices.post(.message(String(format: L("error.switchFailed"), device.name)))
                }
            }
        }
    }

    /// 短於這個長度就不存檔（快速按開始又停止）。
    static let minimumSeconds: TimeInterval = 1.0
    /// 啟動後這麼久還沒有音訊進來 → 視為卡住，自動重試一次。
    static let startTimeout: TimeInterval = 8

    var isActive: Bool { phase != .idle }

    func toggle() { isActive ? stop() : start() }

    func start() {
        guard phase == .idle else { return }
        errorMessage = nil
        retried = false
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            beginCapture()
        case .notDetermined:
            phase = .starting
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                Task { @MainActor in
                    self.phase = .idle
                    if granted { self.beginCapture() } else { self.errorMessage = L("error.micDenied") }
                }
            }
        default:
            errorMessage = L("error.micDenied")
        }
    }

    private func beginCapture() {
        guard phase == .idle || phase == .starting else { return }
        AppModel.shared.player.stop()   // 錄音前先停掉 App 內播放（不然播放的聲音會被錄進去）
        let tempURL: URL
        do { tempURL = try FileStore.newTempURL() } catch {
            errorMessage = String(format: L("error.startFailed"), error.localizedDescription)
            phase = .idle
            return
        }
        let mics = AppModel.shared.mics
        mics.refresh(reason: "start")
        let uid = mics.active?.uid
        phase = .starting
        micMuted = false; sysMuted = false          // 每次新錄音都回到兩軌全開
        engine.setMuted(mic: false, system: false)
        engineStarted = false
        stopRequested = false
        recoveryBusy = false
        rotateFailures = 0
        wallStart = nil; pausedTotal = 0; pausedSince = nil
        peakRMS = 0; silentWarned = false; lastLevelLog = .distantPast
        wdCallbacks = 0; wdCallbacksAt = Date(); lastGraphRebuild = .distantPast; lastRotateAttempt = .distantPast
        startingSince = Date()
        startDate = Date()
        currentURL = tempURL
        elapsed = 0
        startTimer()
        // 在背景執行：第一次跳「系統錄音」權限視窗時，啟動會卡到使用者按下為止，不能卡住畫面
        if !UserDefaults.standard.bool(forKey: "noSilenceKeeper") { silence.start() }
        let engine = self.engine
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try engine.start(micUID: uid, outputURL: tempURL) }
            DispatchQueue.main.async {
                switch result {
                case .success:
                    DebugLog.write("start \(tempURL.lastPathComponent)")
                    self.engineStarted = true
                    self.updateEchoCancellation(force: true)
                    self.startingSince = Date()
                    if self.stopRequested { self.stopNow() }
                case .failure(let error):
                    DebugLog.write("start failed: \(error.localizedDescription)")
                    self.finishFailedStart(tempURL)
                    self.errorMessage = String(format: L("error.startFailed"), error.localizedDescription)
                }
            }
        }
    }

    private func finishFailedStart(_ url: URL) {
        timer?.invalidate(); timer = nil
        silence.stop()
        try? FileManager.default.removeItem(at: url)
        phase = .idle
        currentURL = nil
    }

    /// 只給自我截圖用：讓畫面顯示某個狀態（例如一閃即過的「儲存中」）。
    func debugShowPhase(_ p: Phase) { phase = p }

    func toggleMicMute() { micMuted.toggle(); engine.setMuted(mic: micMuted, system: sysMuted) }
    func toggleSysMute() { sysMuted.toggle(); engine.setMuted(mic: micMuted, system: sysMuted) }

    func pauseResume() {
        switch phase {
        case .recording: engine.setPaused(true); phase = .paused; pausedSince = Date()
        case .paused:
            engine.setPaused(false); phase = .recording
            if let p = pausedSince { pausedTotal += Date().timeIntervalSince(p); pausedSince = nil }
        case .idle, .starting, .saving: break
        }
    }

    /// 停止：先切到「儲存中」，在背景把檔案收尾（寫出 moov）、必要時合併各段，再改名。
    func stop() {
        guard phase != .idle, phase != .saving, currentURL != nil else { return }
        guard engineStarted else { stopRequested = true; return }   // 還在啟動（可能卡在權限視窗），啟動完成後再停
        phase = .saving
        timer?.invalidate(); timer = nil
        micLevel = 0; sysLevel = 0
        let wall = wallSeconds()
        let engine = self.engine
        DispatchQueue.global(qos: .userInitiated).async {
            let frames = engine.stop()
            let files = Self.mergeSegments(engine.segments)
            DispatchQueue.main.async { self.finalize(frames: frames, files: files, wall: wall) }
        }
    }

    /// 同步停止（結束 App、自動測試用）。
    func stopNow() {
        guard phase != .idle, phase != .saving, currentURL != nil, engineStarted else { return }
        timer?.invalidate(); timer = nil
        let wall = wallSeconds()
        let frames = engine.stop()
        finalize(frames: frames, files: Self.mergeSegments(engine.segments), wall: wall)
    }

    /// 寫檔中途出錯換過段時，把各段接成一個檔；接不起來就全部留著（分開存），絕不丟資料。
    /// 回傳要存的檔案（第一個是主檔）。
    nonisolated static func mergeSegments(_ segments: [URL]) -> [URL] {
        guard segments.count > 1 else { return segments }
        // 壞掉卻完全沒音訊的段落（例如剛開就失敗）不用留
        let usable = segments.filter { (SegmentedWriter.actualDuration(of: $0) ?? 0) > 0 }
        for s in segments where !usable.contains(s) { try? FileManager.default.removeItem(at: s) }
        guard usable.count > 1 else { return usable }
        let merged = segments[0].deletingLastPathComponent().appendingPathComponent(".merged-\(UUID().uuidString).m4a")
        do {
            try SegmentMerger.merge(usable, to: merged)
            for s in usable { try? FileManager.default.removeItem(at: s) }
            DebugLog.write("merged \(usable.count) segments")
            return [merged]
        } catch {
            DebugLog.write("merge failed: \(error.localizedDescription); keeping \(usable.count) separate files")
            return usable
        }
    }

    private func wallSeconds() -> TimeInterval {
        guard let start = wallStart else { return 0 }
        let paused = pausedTotal + (pausedSince.map { Date().timeIntervalSince($0) } ?? 0)
        return max(0, Date().timeIntervalSince(start) - paused)
    }

    private func finalize(frames: Int64, files: [URL], wall: TimeInterval) {
        guard currentURL != nil else { return }
        silence.stop()
        let seconds = Double(frames) / engine.fileRate
        echoActive = false
        DebugLog.write("stop \(files.first?.lastPathComponent ?? "?") seconds=\(seconds) wall=\(String(format: "%.1f", wall)) files=\(files.count)")
        phase = .idle
        currentURL = nil
        micLevel = 0; sysLevel = 0
        elapsed = 0
        if seconds < Self.minimumSeconds || files.isEmpty {
            // 太短（或還沒開始收音就停了）：不存檔，避免留下 0 秒或壞檔
            for f in files { try? FileManager.default.removeItem(at: f) }
            AppModel.shared.notices.post(.tooShort)
        } else {
            do {
                var dest = try FileStore.newRecordingURL(date: startDate)
                if UserDefaults.standard.bool(forKey: "rawCapture") { dest = dest.deletingPathExtension().appendingPathExtension("caf") }
                var saved: [URL] = []
                for (i, f) in files.enumerated() {
                    var d = dest
                    if i > 0 {
                        let base = dest.deletingPathExtension().lastPathComponent
                        d = dest.deletingLastPathComponent().appendingPathComponent("\(base) (part \(i + 1))").appendingPathExtension(dest.pathExtension)
                    }
                    try FileManager.default.moveItem(at: f, to: d)
                    saved.append(d)
                }
                lastSavedURL = dest
                DebugLog.write("saved \(dest.lastPathComponent)")
                if saved.count > 1 { AppModel.shared.notices.post(.message(L("notice.segmentsKept"))) }
                verifySaved(saved, wall: wall)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
        finishedCount += 1
    }

    /// 存檔後比對：檔案實際長度要接近錄音的牆上時間；差太多就明講（以前是默默存一個很短的檔）。
    private func verifySaved(_ files: [URL], wall: TimeInterval) {
        let actual = files.reduce(0.0) { $0 + (SegmentedWriter.actualDuration(of: $1) ?? 0) }
        DebugLog.write(String(format: "verify: file=%.1fs wall=%.1fs ratio=%.3f", actual, wall, wall > 0 ? actual / wall : 0))
        guard wall >= 10, Self.isShort(actual: actual, wall: wall) else { return }
        AppModel.shared.notices.post(.message(String(format: L("notice.shortFile"),
                                                      FileStore.durationText(actual), FileStore.durationText(wall))))
    }

    /// 檔案比牆上時間短太多（超過 5% 且超過 3 秒）。
    nonisolated static func isShort(actual: Double, wall: Double) -> Bool {
        wall - actual > max(3, wall * 0.05)
    }

    private func startTimer() {
        timer?.invalidate()
        let t = Timer(timeInterval: 1.0 / 20, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// 回音消除：依設定與目前輸出裝置決定開關；錄音中輸出換了就跟著切（不斷錄）。約每秒檢查一次。
    @Published private(set) var echoActive = false
    private var echoBusy = false
    private var lastEchoCheck = Date.distantPast

    private func updateEchoCancellation(force: Bool = false) {
        guard engineStarted, phase != .idle, phase != .saving, !echoBusy else { return }
        guard force || Date().timeIntervalSince(lastEchoCheck) > 1 else { return }
        lastEchoCheck = Date()
        let out = EchoPolicy.currentOutput()
        let want = EchoPolicy.shouldEnable(output: out)
        guard want != engine.echoCancellationOn else { return }
        echoBusy = true
        let engine = self.engine
        let wasOn = echoActive
        let useVPIO = UserDefaults.standard.bool(forKey: "useVPIO")   // 隱藏除錯選項：改用 Apple VPIO（會壓低其他 App）
        DispatchQueue.global(qos: .userInitiated).async {
            if useVPIO { engine.setEchoCancellation(want) } else { engine.setAEC(want) }
            let now = engine.echoCancellationOn
            DispatchQueue.main.async {
                self.echoBusy = false
                self.echoActive = now
                DebugLog.write("echo policy=\(EchoPolicy.current.rawValue) output=\(out.name) transport=\(String(format: "%08x", out.transport)) loudspeaker=\(EchoPolicy.isLoudspeaker(out)) -> \(now)")
                if !force && now != wasOn {
                    AppModel.shared.notices.post(.message(now ? L("notice.echoOn") : L("notice.echoOff")))
                }
            }
        }
    }

    // MARK: - 看門狗（寫檔失敗、收音停住、輸出換了靜音斷掉）

    /// 約每 0.5 秒檢查一次：
    /// 1) 寫檔層回報失敗（之後的寫入都會失敗）→ 立刻關掉壞檔、開新段落接續。
    /// 2) 收音回呼停了 ≥5 秒 → 重建 tap＋聚合裝置（最多每 10 秒一次），空檔補靜音。
    /// 3) SilenceKeeper 被系統停掉 → 重啟。
    private func watchdog() {
        guard phase == .recording || phase == .paused, engineStarted else { wdCallbacksAt = Date(); return }
        let now = Date()
        guard now.timeIntervalSince(wdLastCheck) >= 0.5 else { return }
        wdLastCheck = now
        silence.ensureRunning()
        guard !recoveryBusy else { wdCallbacksAt = now; return }

        if let h = engine.writerHealth, (h.failed || engine.needsFile), now.timeIntervalSince(lastRotateAttempt) >= 2 {
            lastRotateAttempt = now
            guard let url = try? FileStore.newTempURL() else { return }
            recoveryBusy = true
            let engine = self.engine
            DispatchQueue.global(qos: .userInitiated).async {
                let ok: Bool
                do { try engine.rotateFile(to: url); ok = true } catch {
                    DebugLog.write("rotate failed: \(error.localizedDescription)"); ok = false
                }
                DispatchQueue.main.async {
                    self.recoveryBusy = false
                    if ok {
                        self.rotateFailures = 0
                        AppModel.shared.notices.post(.message(L("notice.writeRecovered")))
                    } else {
                        self.rotateFailures += 1
                        if self.rotateFailures == 3 { AppModel.shared.notices.post(.message(L("error.writeFailed"))) }
                    }
                }
            }
            return
        }

        let cb = engine.callbackCount
        if cb != wdCallbacks { wdCallbacks = cb; wdCallbacksAt = now; return }
        if now.timeIntervalSince(wdCallbacksAt) >= Self.captureStallSeconds,
           now.timeIntervalSince(lastGraphRebuild) >= Self.rebuildInterval {
            lastGraphRebuild = now
            guard let uid = AppModel.shared.mics.active?.uid ?? engine.currentMicUID else { return }
            DebugLog.write("watchdog: no audio callbacks for \(Int(now.timeIntervalSince(wdCallbacksAt)))s, rebuilding capture on \(uid)")
            recoveryBusy = true
            let engine = self.engine
            DispatchQueue.global(qos: .userInitiated).async {
                let ok = (try? engine.switchMicrophone(to: uid, force: true)) != nil
                DispatchQueue.main.async {
                    self.recoveryBusy = false
                    self.wdCallbacksAt = Date()
                    if ok { AppModel.shared.notices.post(.message(L("notice.captureRecovered"))) }
                }
            }
        }
    }

    private func tick() {
        updateEchoCancellation()
        watchdog()
        if phase == .starting {
            if engine.hasAudio {
                phase = .recording
                wallStart = Date()
                DebugLog.write("audio flowing after \(Date().timeIntervalSince(startingSince))s")
            } else if engineStarted, Date().timeIntervalSince(startingSince) > Self.startTimeout {
                // 少數情況聚合裝置建好了卻一直沒有音訊進來：收掉重來一次
                DebugLog.write("no audio after \(Self.startTimeout)s, retried=\(retried)")
                let temp = currentURL
                engine.stop()
                if let temp { finishFailedStart(temp) }
                if !retried {
                    retried = true
                    beginCapture()
                } else {
                    errorMessage = L("error.noAudio")
                }
                return
            }
        }
        elapsed = engine.elapsed + DemoMode.elapsedOffset
        // 顯示的是實際寫進檔案的 RMS（自動平衡、靜音之後），dBFS 對數刻度 -60～0
        let l = engine.takeLevels()
        if phase == .recording { checkSilence(mic: l.mic, sys: l.sys) }
        if let d = DemoMode.levels(at: elapsed) {           // 示範截圖：只改畫面上的電平，不影響錄進檔案的聲音
            micLevel = Self.smooth(micLevel, d.mic); sysLevel = Self.smooth(sysLevel, d.sys); return
        }
        micLevel = Self.smooth(micLevel, Self.meter(l.mic))
        sysLevel = Self.smooth(sysLevel, Self.meter(l.sys))
    }

    /// 整段無聲偵測＋每 10 秒把兩軌音量與麥克風增益寫進 debug.log（事後查「麥克風偏小」要靠這個）。
    private func checkSilence(mic: Float, sys: Float) {
        peakRMS = max(peakRMS, mic, sys)
        let now = Date()
        if now.timeIntervalSince(lastLevelLog) >= 10 {
            lastLevelLog = now
            DebugLog.write(String(format: "levels wall=%.0fs mic=%.1fdB sys=%.1fdB micGain=%.1fx peak=%.1fdB device=%@", wallSeconds(),
                                  20 * log10(max(mic, 1e-6)), 20 * log10(max(sys, 1e-6)), engine.micGain,
                                  20 * log10(max(peakRMS, 1e-6)), engine.currentMicUID ?? "?"))
        }
        if !silentWarned, !micMuted, !sysMuted, wallSeconds() >= Self.silentCheckSeconds, peakRMS < Self.silentThreshold {
            silentWarned = true
            DebugLog.write("silent: no sound on either track after \(Int(wallSeconds()))s")
            AppModel.shared.notices.post(.message(L("notice.allSilent")))
        }
    }

    /// 上升快（約 50 ms）、下降慢（約 300 ms），條不會亂跳。
    private static func smooth(_ old: Float, _ new: Float) -> Float {
        new > old ? old + (new - old) * 0.6 : old + (new - old) * 0.15
    }

    /// RMS → 0…1：-60 dBFS 以下＝空、0 dBFS＝滿。講話（約 -17 dBFS）約在 70%，安靜底噪在 20% 以下。
    static func meter(_ rms: Float) -> Float {
        guard rms > 0 else { return 0 }
        let db = 20 * log10(rms)
        return max(0, min(1, (db + 60) / 60))
    }

    static func format(_ t: TimeInterval) -> String {
        let s = Int(t.rounded(.down))
        return String(format: "%02d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
    }

    // MARK: - 自動測試

    /// 測試用：`open AudioMemo.app --args -autotestSeconds 10`，等到真的開始收音後錄 N 秒，停止並結束 App；
    /// 存好的檔案路徑寫到 ~/Library/Logs/AudioMemo/autotest.txt。
    /// `-autotestMicSound <檔案>`：開始收音 1 秒後由 App 自己播放這個檔案——App 自己的聲音不進系統聲道，
    /// 只會經由喇叭→麥克風被錄到，用來單獨驗證麥克風那一軌。
    func runAutotestIfRequested() {
        let seconds = UserDefaults.standard.double(forKey: "autotestSeconds")
        guard seconds > 0 else { return }
        let resultURL = DebugLog.url.deletingLastPathComponent().appendingPathComponent(
            UserDefaults.standard.string(forKey: "debugLogFile") == nil ? "autotest.txt" : "autotest-result.txt")
        try? FileManager.default.removeItem(at: resultURL)
        DebugLog.write("autotest: mic auth=\(AVCaptureDevice.authorizationStatus(for: .audio).rawValue) (3=authorized 2=denied 0=notDetermined)")
        let micSound = UserDefaults.standard.string(forKey: "autotestMicSound")
        var player: AVAudioPlayer?
        start()
        var waited = 0.0
        func finish() {
            let saved = lastSavedURL
            stopNow()
            let path = (lastSavedURL != saved ? lastSavedURL?.path : nil) ?? "ERROR: \(errorMessage ?? "too short or not recording")"
            DebugLog.write("autotest: done \(path)")
            try? (path + "\n").write(to: resultURL, atomically: true, encoding: .utf8)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
        }
        func waitThenRecord() {
            if phase == .recording {
                DebugLog.write("autotest: recording started after \(waited)s")
                if let micSound {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                        player = try? AVAudioPlayer(contentsOf: URL(fileURLWithPath: micSound))
                        player?.play()
                        DebugLog.write("autotest: app-played mic sound \(player != nil)")
                    }
                }
                // -autotestSwitchEvery N：每 N 秒把收音輪流換到下一支輸入裝置（模擬錄音中切換藍牙耳機／拔插麥克風）。
                // 結束時 debug.log 的 "verify:" 那行會寫出檔案長度與牆上時間的比例（目標 ≥ 0.95）。
                let switchEvery = UserDefaults.standard.double(forKey: "autotestSwitchEvery")
                if switchEvery > 0 {
                    let engine = self.engine
                    var k = 0
                    Timer.scheduledTimer(withTimeInterval: switchEvery, repeats: true) { t in
                        guard self.phase == .recording else { t.invalidate(); return }
                        let devs = AudioHAL.inputDevices()
                        guard devs.count > 1 else { DebugLog.write("autotest: only one input device, cannot switch"); return }
                        k += 1
                        let uid = devs[k % devs.count].uid
                        DebugLog.write("autotest: switching input -> \(uid)")
                        DispatchQueue.global(qos: .userInitiated).async { try? engine.switchMicrophone(to: uid, force: true) }
                    }
                }
                // -autotestInjectWriteFailure N：錄音開始 N 秒後讓寫檔失敗一次（模擬 -66570），驗證自動換段與合併。
                let injectAt = UserDefaults.standard.double(forKey: "autotestInjectWriteFailure")
                if injectAt > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + injectAt) { self.engine.debugInjectWriteFailure() }
                }
                // -autotestMute "mic:16-21,sys:21-26"：錄音開始後第幾秒到第幾秒把哪一軌靜音
                for item in (UserDefaults.standard.string(forKey: "autotestMute") ?? "").split(separator: ",") {
                    let parts = item.split(separator: ":"); guard parts.count == 2 else { continue }
                    let range = parts[1].split(separator: "-").compactMap { Double($0) }; guard range.count == 2 else { continue }
                    let isMic = parts[0] == "mic"
                    DispatchQueue.main.asyncAfter(deadline: .now() + range[0]) { isMic ? self.toggleMicMute() : self.toggleSysMute() }
                    DispatchQueue.main.asyncAfter(deadline: .now() + range[1]) { isMic ? self.toggleMicMute() : self.toggleSysMute() }
                }
                // 每 0.5 秒記一次畫面上的音量條數值（0…1），讓測試腳本核對刻度
                let t0 = Date()
                let meterTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
                    Task { @MainActor in
                        DebugLog.write(String(format: "meter t=%.1f mic=%.2f sys=%.2f micMuted=%d sysMuted=%d",
                                              Date().timeIntervalSince(t0), self.micLevel, self.sysLevel,
                                              self.micMuted ? 1 : 0, self.sysMuted ? 1 : 0))
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { _ = player; meterTimer.invalidate(); finish() }
            } else if waited > 120 || (phase == .idle && errorMessage != nil) {
                finish()
            } else {
                waited += 0.25
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { waitThenRecord() }
            }
        }
        waitThenRecord()
    }
}
