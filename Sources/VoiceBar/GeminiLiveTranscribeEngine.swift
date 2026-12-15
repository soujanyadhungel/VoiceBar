import AVFoundation
import Foundation
import VoiceBarCore

/// Streams 16kHz 16-bit mono PCM audio from the MacBook mic over WebSockets to
/// Google's `gemini-3.5-transcribe-live` model, typing words live at the cursor as you speak,
/// while simultaneously retaining the PCM buffer so `gemini-3.5-transcribe` can rescue any drop.
@MainActor
final class GeminiLiveTranscribeEngine {
    private let audioEngine = AVAudioEngine()
    private let secureSession = SecurityGuard.makeHardenedURLSession()
    private var webSocketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?

    private var transcriptBuffer = GeminiLiveTranscriptBuffer(smartMode: true)
    private var sessionToken = UUID()
    private var setupCompleted = false
    private var pendingAudioStreamEnd = false
    private var preSetupPCMBuffer: [Data] = []
    private var fullRecordedPCM = Data()
    private var pendingPCMChunk = Data()
    private var streamLiveOverWS = true
    private var wsFailedMessage: String?
    private var receivedAnyLiveText = false
    private var finalArrivalContinuation: CheckedContinuation<Void, Never>?

    /// Called with (fullDisplayText, isSmartFinalReplace)
    var onTranscriptUpdate: ((String, Bool) -> Void)?
    var onAudioLevel: ((Float) -> Void)?
    /// Optional diagnostic hook used only by `--self-test` (never enabled in normal use)
    var onRawServerJSON: ((String) -> Void)?

    private(set) var isRunning = false
    private(set) var didCompleteSetup = false
    var hasRetainedDataInRAM: Bool {
        !fullRecordedPCM.isEmpty || !pendingPCMChunk.isEmpty || !preSetupPCMBuffer.isEmpty || !transcriptBuffer.displayText.isEmpty
    }

    func start(
        apiKey: String,
        modelId: String = GeminiLiveProtocol.defaultLiveModelId,
        vocabulary: [String],
        smartMode: Bool,
        liveWebSocket: Bool
    ) throws {
        stopImmediately()

        let token = UUID()
        sessionToken = token
        transcriptBuffer = GeminiLiveTranscriptBuffer(smartMode: smartMode)
        setupCompleted = false
        didCompleteSetup = false
        pendingAudioStreamEnd = false
        preSetupPCMBuffer.removeAll()
        fullRecordedPCM.removeAll(keepingCapacity: true)
        pendingPCMChunk.removeAll(keepingCapacity: true)
        wsFailedMessage = nil
        receivedAnyLiveText = false
        streamLiveOverWS = liveWebSocket

        audioEngine.reset()
        let inputNode = audioEngine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0 else {
            throw NSError(
                domain: "VoiceBar.Audio",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "No active microphone input found."]
            )
        }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: true
        ), let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw NSError(
                domain: "VoiceBar.Audio",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Could not initialize 16kHz PCM audio converter."]
            )
        }

        if liveWebSocket {
            openWebSocket(apiKey: apiKey, modelId: modelId, vocabulary: vocabulary, smartMode: smartMode, token: token)
        }

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 2048, format: inputFormat) { [weak self] buffer, _ in
            let level = Self.computeRMS(buffer: buffer)
            let pcmBytes = Self.convertToPCM16(buffer: buffer, converter: converter, targetFormat: targetFormat)
            Task { @MainActor in
                guard let self, self.isRunning, self.sessionToken == token else { return }
                self.onAudioLevel?(level)
                if let pcmBytes, !pcmBytes.isEmpty {
                    self.handlePCMBytes(pcmBytes)
                }
            }
        }

        audioEngine.prepare()
        try audioEngine.start()
        isRunning = true

        VoiceLogger.log("GeminiLiveTranscribeEngine started (model=\(modelId), liveWS=\(liveWebSocket), smart=\(smartMode), sampleRate=\(Int(inputFormat.sampleRate)))")
    }

    /// Starts the exact production WebSocket + PCM buffering pipeline without opening the physical mic,
    /// allowing automated end-to-end tests to stream real synthesized 16kHz PCM16 speech through it.
    func startSimulated(
        apiKey: String,
        modelId: String = GeminiLiveProtocol.defaultLiveModelId,
        vocabulary: [String],
        smartMode: Bool,
        liveWebSocket: Bool
    ) {
        stopImmediately()

        let token = UUID()
        sessionToken = token
        transcriptBuffer = GeminiLiveTranscriptBuffer(smartMode: smartMode)
        setupCompleted = false
        didCompleteSetup = false
        pendingAudioStreamEnd = false
        preSetupPCMBuffer.removeAll()
        fullRecordedPCM.removeAll(keepingCapacity: true)
        pendingPCMChunk.removeAll(keepingCapacity: true)
        wsFailedMessage = nil
        receivedAnyLiveText = false
        streamLiveOverWS = liveWebSocket
        isRunning = true

        if liveWebSocket {
            openWebSocket(apiKey: apiKey, modelId: modelId, vocabulary: vocabulary, smartMode: smartMode, token: token)
        }
    }

    func feedSimulatedPCM(_ pcm16Data: Data) {
        guard isRunning, !pcm16Data.isEmpty else { return }
        handlePCMBytes(pcm16Data)
    }

    struct FinishResult {
        let liveText: String
        let receivedLive: Bool
        let recordedPCM: Data
        let wsError: String?
    }

    func finish() async -> FinishResult {
        let myToken = sessionToken
        guard isRunning else {
            return FinishResult(
                liveText: transcriptBuffer.displayText,
                receivedLive: receivedAnyLiveText,
                recordedPCM: fullRecordedPCM,
                wsError: wsFailedMessage
            )
        }

        isRunning = false
        stopAudioOnly()

        if streamLiveOverWS && !pendingPCMChunk.isEmpty {
            let tail = pendingPCMChunk
            pendingPCMChunk.removeAll()
            if setupCompleted {
                sendAudioChunk(tail)
            } else if preSetupPCMBuffer.count < 60 {
                preSetupPCMBuffer.append(tail)
            }
        }

        if streamLiveOverWS && wsFailedMessage == nil, let ws = webSocketTask {
            if setupCompleted {
                try? await ws.send(.string(GeminiLiveProtocol.buildAudioStreamEndJSON()))
            } else {
                pendingAudioStreamEnd = true
            }

            // Wait for the authoritative final `inputTranscription` — resumes immediately once received!
            // If everything was already finalized with no pending interim text, only wait briefly for trailing audio.
            let waitSeconds: TimeInterval = (receivedAnyLiveText && transcriptBuffer.currentInterim.isEmpty) ? 0.45 : 1.2
            await withTaskCancellationHandler {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    guard self.sessionToken == myToken, self.wsFailedMessage == nil, !Task.isCancelled else {
                        cont.resume()
                        return
                    }
                    self.finalArrivalContinuation = cont
                    DispatchQueue.main.asyncAfter(deadline: .now() + waitSeconds) { [weak self] in
                        guard let self, self.sessionToken == myToken else { return }
                        self.resumeFinalWaiter()
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.resumeFinalWaiter()
                }
            }
        }

        guard self.sessionToken == myToken else {
            return FinishResult(liveText: "", receivedLive: false, recordedPCM: Data(), wsError: nil)
        }

        let result = FinishResult(
            liveText: transcriptBuffer.displayText,
            receivedLive: receivedAnyLiveText,
            recordedPCM: fullRecordedPCM,
            wsError: wsFailedMessage
        )
        transcriptBuffer = GeminiLiveTranscriptBuffer(smartMode: transcriptBuffer.smartMode)
        purgeAudioBuffers()
        closeWebSocketOnly()
        return result
    }

    func stopImmediately() {
        isRunning = false
        sessionToken = UUID()
        resumeFinalWaiter()
        stopAudioOnly()
        transcriptBuffer = GeminiLiveTranscriptBuffer(smartMode: transcriptBuffer.smartMode)
        purgeAudioBuffers()
        closeWebSocketOnly()
        onAudioLevel?(0)
    }

    /// Explicitly overwrites and frees raw voice PCM buffers in RAM so audio never lingers in memory.
    private func purgeAudioBuffers() {
        if !fullRecordedPCM.isEmpty {
            fullRecordedPCM.resetBytes(in: 0..<fullRecordedPCM.count)
            fullRecordedPCM.removeAll(keepingCapacity: false)
        }
        if !pendingPCMChunk.isEmpty {
            pendingPCMChunk.resetBytes(in: 0..<pendingPCMChunk.count)
            pendingPCMChunk.removeAll(keepingCapacity: false)
        }
        for i in preSetupPCMBuffer.indices {
            if !preSetupPCMBuffer[i].isEmpty {
                preSetupPCMBuffer[i].resetBytes(in: 0..<preSetupPCMBuffer[i].count)
            }
        }
        preSetupPCMBuffer.removeAll(keepingCapacity: false)
    }

    private func resumeFinalWaiter() {
        if let cont = finalArrivalContinuation {
            finalArrivalContinuation = nil
            cont.resume()
        }
    }

    private func stopAudioOnly() {
        if audioEngine.isRunning {
            audioEngine.inputNode.removeTap(onBus: 0)
            audioEngine.stop()
        }
        onAudioLevel?(0)
    }

    private func closeWebSocketOnly() {
        receiveTask?.cancel()
        receiveTask = nil
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
    }

    private func openWebSocket(apiKey: String, modelId: String, vocabulary: [String], smartMode: Bool, token: UUID) {
        guard let url = URL(string: GeminiLiveProtocol.webSocketURLString),
              SecurityGuard.isAllowedGeminiURL(url) else {
            wsFailedMessage = "Blocked disallowed WebSocket URL"
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue(apiKey.trimmingCharacters(in: .whitespacesAndNewlines), forHTTPHeaderField: "x-goog-api-key")

        let ws = secureSession.webSocketTask(with: req)
        webSocketTask = ws
        ws.resume()

        receiveTask = Task { [weak self] in
            guard let self else { return }
            do {
                let setupJSON = try GeminiLiveProtocol.buildSetupJSON(modelId: modelId, vocabulary: vocabulary, smartMode: smartMode)
                try await ws.send(.string(setupJSON))
            } catch {
                await MainActor.run {
                    if self.sessionToken == token {
                        self.wsFailedMessage = "WebSocket setup send failed: \(error.localizedDescription)"
                        VoiceLogger.log("GeminiLiveWS setup send failed: \(error.localizedDescription)")
                        self.resumeFinalWaiter()
                    }
                }
                return
            }

            while !Task.isCancelled {
                do {
                    let message = try await ws.receive()
                    let payloadData: Data
                    switch message {
                    case .data(let d): payloadData = d
                    case .string(let s): payloadData = Data(s.utf8)
                    @unknown default: continue
                    }

                    await MainActor.run {
                        guard self.sessionToken == token else { return }
                        self.handleServerData(payloadData)
                    }
                } catch {
                    await MainActor.run {
                        guard self.sessionToken == token else { return }
                        if self.isRunning || self.finalArrivalContinuation != nil {
                            let reason = (ws.closeReason.flatMap { String(data: $0, encoding: .utf8) }) ?? error.localizedDescription
                            self.wsFailedMessage = reason
                            VoiceLogger.log("GeminiLiveWS closed (code=\(ws.closeCode.rawValue)): \(reason)")
                            self.resumeFinalWaiter()
                        }
                    }
                    break
                }
            }
        }
    }

    private func handleServerData(_ data: Data) {
        if let hook = onRawServerJSON, let str = String(data: data, encoding: .utf8) {
            hook(str)
        }
        let event = GeminiLiveProtocol.parseServerMessage(data)
        switch event {
        case .setupComplete:
            setupCompleted = true
            didCompleteSetup = true
            VoiceLogger.log("GeminiLiveWS setupComplete — flushing \(preSetupPCMBuffer.count) buffered chunks")
            let buffered = preSetupPCMBuffer
            preSetupPCMBuffer.removeAll()
            for chunk in buffered {
                sendAudioChunk(chunk)
            }
            if pendingAudioStreamEnd, let ws = webSocketTask {
                pendingAudioStreamEnd = false
                ws.send(.string(GeminiLiveProtocol.buildAudioStreamEndJSON())) { _ in }
            }

        case .interimTranscript(let text):
            receivedAnyLiveText = true
            let full = transcriptBuffer.applyInterim(text)
            onTranscriptUpdate?(full, false)

        case .finalTranscript(let text):
            receivedAnyLiveText = true
            let full = transcriptBuffer.applyFinal(text)
            VoiceLogger.log("GeminiLiveWS finalTranscript (\(full.count) chars)")
            onTranscriptUpdate?(full, transcriptBuffer.smartMode)
            // If we already stopped talking and were waiting for the final turn, finish immediately!
            if !isRunning {
                resumeFinalWaiter()
            }

        case .error(let msg):
            wsFailedMessage = msg
            VoiceLogger.log("GeminiLiveWS server error: \(msg)")
            resumeFinalWaiter()

        case .ignored:
            break
        }
    }

    private func handlePCMBytes(_ bytes: Data) {
        fullRecordedPCM.append(bytes)
        guard streamLiveOverWS else { return }

        pendingPCMChunk.append(bytes)
        // ~100ms chunks (16,000 samples/s * 2 bytes * 0.1s = 3,200 bytes)
        let targetChunkBytes = 3200
        while pendingPCMChunk.count >= targetChunkBytes {
            let chunk = Data(pendingPCMChunk.prefix(targetChunkBytes))
            pendingPCMChunk.removeFirst(targetChunkBytes)
            if setupCompleted {
                sendAudioChunk(chunk)
            } else if preSetupPCMBuffer.count < 60 {
                preSetupPCMBuffer.append(chunk)
            }
        }
    }

    private func sendAudioChunk(_ pcmData: Data) {
        guard let ws = webSocketTask,
              let json = try? GeminiLiveProtocol.buildAudioChunkJSON(pcm16Data: pcmData) else { return }
        ws.send(.string(json)) { _ in }
    }

    private nonisolated static func convertToPCM16(
        buffer: AVAudioPCMBuffer,
        converter: AVAudioConverter,
        targetFormat: AVAudioFormat
    ) -> Data? {
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let outFrames = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 16
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outFrames) else {
            return nil
        }

        var error: NSError?
        var consumed = false
        converter.convert(to: outBuffer, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }

        guard error == nil, outBuffer.frameLength > 0, let int16Ptr = outBuffer.int16ChannelData?[0] else {
            return nil
        }
        return Data(bytes: int16Ptr, count: Int(outBuffer.frameLength) * MemoryLayout<Int16>.size)
    }

    private nonisolated static func computeRMS(buffer: AVAudioPCMBuffer) -> Float {
        guard let channelData = buffer.floatChannelData?[0] else { return 0 }
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<frameLength {
            let s = channelData[i]
            sum += s * s
        }
        let rms = sqrt(sum / Float(frameLength))
        return max(0, min(1, (rms - 0.004) / 0.12))
    }
}
