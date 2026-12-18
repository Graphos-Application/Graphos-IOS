//
//  PhotoOCRService.swift
//  Graphos
//
//  100% 오프라인 2단계 스마트 Vision OCR (한국어 + 영어)
//  1단계: 언어 무관 VNDetectTextRectanglesRequest(~10~15ms)로 한글/영문/손글씨 텍스트 영역 존재 여부 고속 판별
//         (기존 VNRecognizeTextRequest(.fast)는 ko-KR 미지원으로 순수 한글 문서·간판이 탈락하던 P0 버그 해결)
//  2단계: 텍스트 영역이 감지된 사진만 .accurate(["ko-KR", "en-US"], minimumTextHeight=0.015) 정밀 추출
//  + 전용 OperationQueue(maxConcurrentOperationCount=2) + 진짜 조기 반환 타임아웃/취소 가드 + EXIF zero-copy orientation
//

import Foundation
import CoreGraphics
import ImageIO
import Vision

private final class OCRContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String, Never>?
    private var timer: DispatchSourceTimer?
    private var activeRequest: VNRequest?
    private var finished = false

    nonisolated init() {}

    nonisolated var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    nonisolated func arm(continuation: CheckedContinuation<String, Never>, timer: DispatchSourceTimer) {
        var shouldResumeImmediately = false
        lock.lock()
        if finished {
            shouldResumeImmediately = true
        } else {
            self.continuation = continuation
            self.timer = timer
        }
        lock.unlock()
        if shouldResumeImmediately {
            timer.cancel()
            continuation.resume(returning: "")
        }
    }

    nonisolated func setActiveRequest(_ req: VNRequest?) {
        var shouldCancelNow = false
        lock.lock()
        activeRequest = req
        if finished {
            shouldCancelNow = true
        }
        lock.unlock()
        if shouldCancelNow {
            req?.cancel()
        }
    }

    nonisolated func finish(returning value: String) {
        lock.lock()
        finished = true
        let cont = continuation
        continuation = nil
        let t = timer
        timer = nil
        let req = activeRequest
        activeRequest = nil
        lock.unlock()
        t?.cancel()
        if value.isEmpty {
            req?.cancel()
        }
        cont?.resume(returning: value)
    }

    nonisolated func cancel() {
        lock.lock()
        finished = true
        let cont = continuation
        continuation = nil
        let t = timer
        timer = nil
        let req = activeRequest
        activeRequest = nil
        lock.unlock()
        t?.cancel()
        req?.cancel()
        cont?.resume(returning: "")
    }
}

struct PhotoOCRService {
    // 스레드 폭주 및 발열 방지를 위해 Vision 동시 실행을 최대 2개로 제한
    private static let visionQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "kongju.graphos.vision.ocr"
        q.qualityOfService = .userInitiated
        q.maxConcurrentOperationCount = 2
        return q
    }()

    nonisolated func recognizeText(
        in cgImage: CGImage,
        orientation: CGImagePropertyOrientation = .up,
        isScreenshot: Bool = false,
        timeoutSeconds: Double = 3.5
    ) async -> String {
        #if targetEnvironment(simulator)
        return ""
        #else
        let gate = OCRContinuationGate()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                timer.schedule(deadline: .now() + timeoutSeconds)
                timer.setEventHandler {
                    gate.cancel()
                }
                gate.arm(continuation: continuation, timer: timer)
                timer.resume()

                Self.visionQueue.addOperation {
                    guard !gate.isFinished else { return }
                    autoreleasepool {
                        let result = Self.performTwoStageOCRSync(
                            cgImage: cgImage,
                            orientation: orientation,
                            isScreenshot: isScreenshot,
                            gate: gate
                        )
                        gate.finish(returning: result)
                    }
                }
            }
        } onCancel: {
            gate.cancel()
        }
        #endif
    }

    private nonisolated static func performTwoStageOCRSync(
        cgImage: CGImage,
        orientation: CGImagePropertyOrientation,
        isScreenshot: Bool,
        gate: OCRContinuationGate
    ) -> String {
        guard !gate.isFinished else { return "" }
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: orientation, options: [:])

        do {
            // Round-7 P0 Blind Spot #4 해결:
            // 스크린샷은 다크모드/작은 UI 글씨가 많아 1단계 기하 박스 탐지(VNDetectTextRectanglesRequest)를 생략하고
            // 곧바로 .accurate(minimumTextHeight=0.010) 정밀 OCR을 실행해 한글/영문 손실을 방지.
            if !isScreenshot {
                let detectReq = VNDetectTextRectanglesRequest()
                detectReq.reportCharacterBoxes = false
                gate.setActiveRequest(detectReq)
                try handler.perform([detectReq])
                guard !gate.isFinished, let boxes = detectReq.results, !boxes.isEmpty else {
                    gate.setActiveRequest(nil)
                    return ""
                }
            }

            // 2단계: 고정밀(.accurate) 한국어/영어 OCR 실행 (전역 confidence>=0.35 완화, 오탐은 IDF+불용어로 차단)
            let accReq = VNRecognizeTextRequest()
            accReq.recognitionLevel = .accurate
            accReq.recognitionLanguages = ["ko-KR", "en-US"]
            accReq.usesLanguageCorrection = true
            accReq.minimumTextHeight = isScreenshot ? 0.010 : 0.015
            gate.setActiveRequest(accReq)

            try handler.perform([accReq])
            gate.setActiveRequest(nil)
            guard !gate.isFinished else { return "" }

            let lines = (accReq.results ?? [])
                .compactMap { observation -> String? in
                    guard let best = observation.topCandidates(1).first,
                          best.confidence >= 0.35 else {
                        return nil
                    }
                    let cleaned = best.string.trimmingCharacters(in: .whitespacesAndNewlines)
                    return cleaned.count >= 2 ? cleaned : nil
                }
            return lines.joined(separator: " ")
        } catch {
            gate.setActiveRequest(nil)
            return ""
        }
    }
}
