import AVFoundation
import Speech

/// 맥 안에서 한국어를 알아듣는다. 소리는 밖으로 나가지 않는다.
@MainActor
final class Ears {
    var onPartial: (String) -> Void = { _ in }
    /// 말이 잠깐 멎은 때. 명령이 확정되기 전에 화면을 미리 준비하게 한다.
    var onPause: () -> Void = {}
    /// 한 마디와, 앞 마디가 끝난 뒤 이 마디가 시작되기까지 쉰 시간(초).
    var onUtterance: (String, TimeInterval?) -> Void = { _, _ in }
    /// 앱이 말하는 동안 자기 목소리를 듣지 않도록 막는다.
    var muted = false { didSet { feeder?.muted = muted } }
    private(set) var listening = false
    /// start() 가 마이크와 받아쓰기를 여는 중이다. 모델을 내려받으면 오래 걸릴 수 있다.
    private var starting = false
    /// 상태 바의 파형.
    let wave = Wave()

    var wantsEchoCancelling = true
    private(set) var cancelsEcho = false

    private let engine = AVAudioEngine()
    private var analyzer: SpeechAnalyzer?
    private var feeder: Feeder?
    private var reader: Task<Void, Never>?
    private var pause: Task<Void, Never>?
    private var meter: Task<Void, Never>?
    private var settled = ""
    private var tentative = ""
    private var lastChange = Date.distantPast

    /// 사람 목소리가 마지막으로 들린 때.
    var lastVoice: Date { feeder?.lastVoice ?? .distantPast }
    /// 방금 넘긴 말의 소리(16kHz). 누구 목소리인지 가리는 데 쓴다.
    private(set) var lastClip: [Float] = []
    /// 방금까지 들어온 소리(16kHz). 말이 끝나기 전에 누구 목소리인지 미리 가리는 데 쓴다.
    func recent(_ seconds: Double) -> [Float] { feeder?.clip(from: Date().addingTimeInterval(-seconds), to: Date()) ?? [] }

    func start() async throws {
        // 켜는 중에 또 불리면 둘 다 탭을 달려다 두 번째가 Objective-C 예외를 낸다(nullptr == Tap()).
        // 그 예외가 난 직후 MainActor.assumeIsolated 를 부르는 곳에서 앱이 죽었다.
        guard !listening, !starting else { return }
        starting = true
        defer { starting = false }
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            throw Failure("마이크 권한이 꺼져 있습니다. 시스템 설정의 마이크 목록에서 Lipsync 를 켜 주세요.", fix: .mic)
        }
        let input = engine.inputNode
        cancelsEcho = enableEchoCancelling(input, on: wantsEchoCancelling)
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw Failure("쓸 수 있는 마이크가 없습니다.") }
        let feeder = try await open()
        // 이 블록은 오디오 스레드에서 불린다.
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { @Sendable buffer, _ in feeder.feed(buffer) }
        engine.prepare()
        do { try engine.start() } catch {
            input.removeTap(onBus: 0)
            await close()
            throw error
        }
        listening = true
    }

    /// 이 맥의 스피커로 나가는 소리를 마이크 입력에서 뺀다. 지원하지 않는 장치면 그냥 듣는다.
    private func enableEchoCancelling(_ input: AVAudioInputNode, on: Bool) -> Bool {
        do {
            try input.setVoiceProcessingEnabled(on)
            guard on else { return false }
            // 자동 증폭은 지우고 남은 배경 소리까지 키워 헛것을 듣게 한다.
            input.isVoiceProcessingAGCEnabled = false
            // 듣는 동안 음악이나 영상 소리가 줄어들지 않게 한다.
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
            return true
        } catch {
            NSLog("스피커 소리 제거를 켜지 못함: \(error.localizedDescription)")
            return false
        }
    }

    func stop() async {
        guard listening else { return }
        listening = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        await close()
    }

    /// 그동안 들어온 소리의 평균 크기(점검용).
    func measure(seconds: Double) async -> Double {
        feeder?.resetAverage()
        try? await Task.sleep(for: .seconds(seconds))
        return 20 * log10(max(feeder?.average ?? 0, 0.00001))
    }

    /// 파일의 소리를 마이크처럼 실제 속도로 흘려 넣는다(점검용).
    func play(file: URL) async throws {
        let feeder = try await open()
        let audio = try AVAudioFile(forReading: file)
        let chunk = AVAudioFrameCount(audio.processingFormat.sampleRate / 20)
        let silence = 40
        while audio.framePosition < audio.length {
            guard let b = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: chunk) else { break }
            try audio.read(into: b, frameCount: chunk)
            feeder.feed(b)
            try await Task.sleep(for: .milliseconds(50))
        }
        for _ in 0..<silence {
            guard let b = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: chunk) else { break }
            b.frameLength = chunk
            feeder.feed(b)
            try await Task.sleep(for: .milliseconds(50))
        }
        await close()
    }

    /// 한국어 받아쓰기를 바로 쓸 수 있는지. 내려받지는 않고 상태만 본다.
    static func speechReady() async -> (ok: Bool, detail: String) {
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "ko_KR")) else {
            return (false, "이 맥은 한국어 음성 인식을 지원하지 않습니다.")
        }
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [])
        switch await AssetInventory.status(forModules: [transcriber]) {
        case .installed: return (true, "준비됨")
        case .downloading: return (false, "내려받는 중입니다.")
        case .supported: return (false, "아직 받지 않았습니다. 듣기를 처음 켤 때 내려받습니다.")
        default: return (false, "이 맥은 한국어 음성 인식을 지원하지 않습니다.")
        }
    }

    private func open() async throws -> Feeder {
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "ko_KR")) else {
            throw Failure("이 맥은 한국어 음성 인식을 지원하지 않습니다.")
        }
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                            reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
        if let install = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await install.downloadAndInstall()
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw Failure("음성 인식용 오디오 형식이 없습니다.")
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        // 짧은 낱말은 잘못 듣기 쉬워 자주 나오는 말을 미리 알려 준다.
        let context = AnalysisContext()
        context.contextualStrings[.general] = Self.hints
        try await analyzer.setContext(context)
        let (stream, sink) = AsyncStream.makeStream(of: AnalyzerInput.self)
        let feeder = Feeder(format: format, sink: sink)
        feeder.muted = muted
        reader = Task { [weak self] in
            do {
                for try await r in transcriber.results { self?.heard(String(r.text.characters), final: r.isFinal) }
            } catch is CancellationError {
            } catch { NSLog("음성 인식 오류: \(error.localizedDescription)") }
        }
        try await analyzer.start(inputSequence: stream)
        self.analyzer = analyzer
        self.feeder = feeder
        watchSilence(feeder)
        meter = Task { [wave] in
            while !Task.isCancelled {
                let (peak, voiced) = feeder.takePeak()
                wave.push(peak, voiced: voiced)
                try? await Task.sleep(for: .milliseconds(45))
            }
        }
        return feeder
    }

    private func close() async {
        feeder?.finish()
        feeder = nil
        pause?.cancel()
        meter?.cancel()
        wave.clear()
        await analyzer?.cancelAndFinishNow()
        analyzer = nil
        reader?.cancel()
        reader = nil
        settled = ""
        tentative = ""
    }

    private func heard(_ text: String, final: Bool) {
        if muted { settled = ""; tentative = ""; return }
        if final {
            settled += text
            tentative = ""
        } else {
            guard text != tentative else { return }
            tentative = text
        }
        lastChange = Date()
        let whole = current
        if !whole.isEmpty { onPartial(whole) }
    }

    /// 조작할 때 자주 쓰는 말과 이 맥에 있는 앱 이름.
    private static let hints: [String] = {
        let words = ["새 탭", "탭 닫아 줘", "크롬", "유튜브", "메일", "새 창", "새 문서", "새 폴더", "뒤로 가", "새로고침", "곱하기", "나누기",
                     "더하기", "빼기", "계산해 줘", "검색해 줘", "스크롤", "승인", "카카오톡", "슬랙", "다운로드", "바탕화면", "캡처", "붙여넣기"]
        let apps = ["/Applications", "/System/Applications"].flatMap { f in
            ((try? FileManager.default.contentsOfDirectory(atPath: f)) ?? []).filter { $0.hasSuffix(".app") }
                .map { FileManager.default.displayName(atPath: f + "/" + $0).replacingOccurrences(of: ".app", with: "") }
        }
        return words + apps.prefix(70)
    }()

    /// 말이 아닌 소리와 추임새는 명령으로 넘기지 않는다.
    private static func isFiller(_ s: String) -> Bool {
        let t = s.filter { $0.isLetter || $0.isNumber }
        return t.isEmpty || t.allSatisfy { "어음아흠으".contains($0) }
    }

    /// 끝맺지 않은 말 뒤에 기다리는 시간(초).
    private static let longWait = 2.0

    private var current: String { (settled + tentative).trimmingCharacters(in: .whitespacesAndNewlines) }

    /// 소리가 잠시 멎으면 한 마디로 묶는다. 인식 결과는 뭉쳐서 늦게 오므로 결과의 간격이 아니라 소리 크기로 판단한다.
    private func watchSilence(_ feeder: Feeder) {
        pause = Task { [weak self] in
            var handled = Date.distantPast, paused = Date.distantPast, asked = Date.distantPast
            // 이 마디의 소리가 시작된 때와 앞 마디의 소리가 끝난 때.
            var began: Date?, ended: Date?
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(40))
                let voice = feeder.lastVoice
                guard let self, !Task.isCancelled else { return }
                let gap = Date().timeIntervalSince(voice)
                if voice > handled, began == nil { began = voice }
                // 말이 되지 않은 소리였으면 시작으로 치지 않는다.
                if gap > 1, self.current.isEmpty { began = nil }
                if gap > 0.12, voice > paused, !self.current.isEmpty {
                    paused = voice
                    self.onPause()
                }
                // 인식 결과는 소리보다 늦게 온다. 멎자마자 한 번 확정을 재촉해야 말이 끝났는지 일찍 알 수 있다.
                // 숫자는 재촉하면 빠지거나 틀리게 확정되는 일이 있어 그대로 기다린다.
                if gap > 0.25, voice > asked, voice > handled, !self.current.isEmpty, !Phrases.hasNumber(self.current) {
                    asked = voice
                    try? await self.analyzer?.finalize(through: nil)
                }
                // 다 끝난 말이면 빨리, 하다 만 말이면 조금 더 기다린다.
                let early = voice > handled && gap > 0.3 && Phrases.soundsComplete(self.current)
                // 끝맺지 않은 말이면 숨을 고르는 중일 수 있으니 더 오래 기다린다.
                let need = Phrases.soundsUnfinished(self.current) ? Self.longWait : 0.7
                let silent = early || (voice > handled && gap > need)
                // 배경 소리가 끊이지 않아도, 알아들은 말이 더 늘지 않으면 끝난 것으로 본다.
                let stalled = !silent && !self.current.isEmpty && Date().timeIntervalSince(self.lastChange) > need + 0.9
                guard silent || stalled else { continue }
                if !early { handled = voice }
                try? await self.analyzer?.finalize(through: nil)
                // 확정 결과가 도착할 시간을 준다.
                for _ in 0..<12 where !self.tentative.isEmpty || self.settled.isEmpty {
                    try? await Task.sleep(for: .milliseconds(25))
                }
                // 그사이 말을 이어 갔으면 다음 침묵에서 함께 보낸다.
                if silent, feeder.lastVoice > voice { continue }
                let text = self.current
                // 확정하고 보니 말이 덜 끝났으면 보통 침묵 시간까지 기다린다.
                if early, !Phrases.soundsComplete(text) { continue }
                // 확정하고 보니 끝맺지 않은 말이면 마저 기다린다.
                if silent, !early, need < Self.longWait, Phrases.soundsUnfinished(text) {
                    handled = .distantPast
                    continue
                }
                handled = voice
                self.settled = ""
                self.tentative = ""
                let rest = ended.flatMap { e in began.map { max(0, $0.timeIntervalSince(e)) } }
                self.lastClip = feeder.clip(from: (began ?? voice.addingTimeInterval(-4)).addingTimeInterval(-0.2), to: voice.addingTimeInterval(0.15))
                began = nil
                if !Task.isCancelled, !Self.isFiller(text) {
                    ended = voice
                    self.onUtterance(text, rest)
                }
            }
        }
    }
}

/// 마이크 소리를 인식기가 받는 형식으로 바꿔 넘긴다.
private final class Feeder: @unchecked Sendable {
    private let format: AVAudioFormat
    private let sink: AsyncStream<AnalyzerInput>.Continuation
    private var converter: AVAudioConverter?
    private let lock = NSLock()
    /// 최근 소리를 목소리 구분용 형식으로 들고 있는다.
    private static let voiceFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    private var voiceConverter: AVAudioConverter?
    private var recent: [Float] = []
    private var recentEnd = Date.distantPast

    private func remember(_ buffer: AVAudioPCMBuffer) {
        if voiceConverter?.inputFormat != buffer.format {
            voiceConverter = AVAudioConverter(from: buffer.format, to: Self.voiceFormat)
            voiceConverter?.primeMethod = .none
        }
        let room = AVAudioFrameCount(Double(buffer.frameLength) * 16000 / buffer.format.sampleRate) + 32
        guard let voiceConverter, let out = AVAudioPCMBuffer(pcmFormat: Self.voiceFormat, frameCapacity: room) else { return }
        var given = false
        var error: NSError?
        voiceConverter.convert(to: out, error: &error) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, out.frameLength > 0, let data = out.floatChannelData else { return }
        lock.withLock {
            recent.append(contentsOf: UnsafeBufferPointer(start: data[0], count: Int(out.frameLength)))
            if recent.count > 16000 * 30 { recent.removeFirst(recent.count - 16000 * 24) }
            recentEnd = Date()
        }
    }

    /// 그 사이에 들어온 소리.
    func clip(from: Date, to: Date) -> [Float] {
        lock.withLock {
            let end = recent.count - Int(max(0, recentEnd.timeIntervalSince(to)) * 16000)
            let start = max(0, recent.count - Int(max(0, recentEnd.timeIntervalSince(from)) * 16000))
            return start < end ? Array(recent[start..<min(end, recent.count)]) : []
        }
    }
    private var _muted = false
    private var _lastVoice = Date.distantPast
    private var floor: Float = 0.002
    private var peak: Float = 0
    private var voiced = false
    private var total: Double = 0
    private var blocks: Double = 0
    var average: Double { lock.withLock { blocks > 0 ? (total / blocks).squareRoot() : 0 } }
    func resetAverage() { lock.withLock { total = 0; blocks = 0 } }

    /// 지난번 이후 가장 컸던 소리와, 목소리로 판단했는지.
    func takePeak() -> (Float, Bool) {
        lock.withLock {
            defer { peak = 0; voiced = false }
            return _muted ? (0, false) : (peak, voiced)
        }
    }
    /// 사람 목소리로 볼 만한 소리가 마지막으로 들린 때.
    var lastVoice: Date { lock.withLock { _lastVoice } }
    var muted: Bool {
        get { lock.withLock { _muted } }
        set { lock.withLock { _muted = newValue } }
    }

    init(format: AVAudioFormat, sink: AsyncStream<AnalyzerInput>.Continuation) {
        self.format = format
        self.sink = sink
    }

    func feed(_ incoming: AVAudioPCMBuffer) {
        guard !muted, let buffer = firstChannel(incoming) else { return }
        measure(buffer)
        remember(buffer)
        if converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: format)
            converter?.primeMethod = .none
        }
        let room = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate) + 32
        guard let converter, let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: room) else { return }
        var given = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return buffer
        }
        if error == nil, out.frameLength > 0 { sink.yield(AnalyzerInput(buffer: out)) }
    }

    /// 소리 제거를 켜면 채널이 여러 개로 오는데 처리된 목소리는 첫 채널에 있다.
    private func firstChannel(_ b: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard b.format.channelCount > 1, let from = b.floatChannelData else { return b }
        guard let mono = AVAudioFormat(standardFormatWithSampleRate: b.format.sampleRate, channels: 1),
              let out = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: b.frameLength), let to = out.floatChannelData else { return nil }
        out.frameLength = b.frameLength
        for i in 0..<Int(b.frameLength) { to[0][i] = from[0][i * b.stride] }
        return out
    }

    /// 주변 소음 크기를 따라가며 그보다 뚜렷이 큰 소리만 목소리로 본다.
    private func measure(_ buffer: AVAudioPCMBuffer) {
        guard let data = buffer.floatChannelData, buffer.frameLength > 0 else { return }
        var sum: Float = 0
        for i in 0..<Int(buffer.frameLength) { sum += data[0][i * buffer.stride] * data[0][i * buffer.stride] }
        let level = (sum / Float(buffer.frameLength)).squareRoot()
        floor = level < floor ? level * 0.5 + floor * 0.5 : min(floor * 1.01, 0.02)
        floor = max(floor, 0.0005)
        let isVoice = level > max(floor * 3, 0.004)
        lock.withLock {
            peak = max(peak, level)
            total += Double(level * level)
            blocks += 1
            if isVoice {
                voiced = true
                _lastVoice = Date()
            }
        }
    }

    func finish() { sink.finish() }
}

/// 답을 한국어로 읽는다.
@MainActor
final class Speaker: NSObject, AVSpeechSynthesizerDelegate {
    var onChange: (Bool) -> Void = { _ in }
    private let synth = AVSpeechSynthesizer()
    private var pending = 0
    var speaking: Bool { pending > 0 }

    override init() {
        super.init()
        synth.delegate = self
    }

    func say(_ text: String) {
        let u = AVSpeechUtterance(string: text)
        u.voice = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == "ko-KR" }
            .max { ($0.quality.rawValue, $0.name == "Yuna" ? 1 : 0) < ($1.quality.rawValue, $1.name == "Yuna" ? 1 : 0) }
        u.rate = 0.54
        pending += 1
        onChange(true)
        synth.speak(u)
    }

    func stop() { synth.stopSpeaking(at: .immediate) }

    private func ended() {
        pending = max(0, pending - 1)
        guard pending == 0 else { return }
        Task {
            // 스피커의 남은 울림이 마이크로 들어가지 않게 조금 기다린다.
            try? await Task.sleep(for: .milliseconds(250))
            if pending == 0 { onChange(false) }
        }
    }

    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) { Task { @MainActor in ended() } }
    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) { Task { @MainActor in ended() } }
}
