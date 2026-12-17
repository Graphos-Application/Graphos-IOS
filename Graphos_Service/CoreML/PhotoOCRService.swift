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
    private var resumed = false
    private var activeRequest: VNRequest?

    nonisolated init() {}

    nonisolated func setActiveRequest(_ req: VNRequest?) {
        lock.lock()
        activeRequest = req
        lock.unlock()
    }

    nonisolated func cancelActiveRequest() {
        lock.lock()
        let req = activeRequest
        lock.unlock()
        req?.cancel()
    }

    nonisolated func tryAcquire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !resumed else { return false }
        resumed = true
        return true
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
                    gate.cancelActiveRequest()
                    if gate.tryAcquire() {
                        continuation.resume(returning: "")
                    }
                    timer.cancel()
                }
                timer.resume()

                Self.visionQueue.addOperation {
                    autoreleasepool {
                        defer { timer.cancel() }
                        let result = Self.performTwoStageOCRSync(cgImage: cgImage, orientation: orientation, gate: gate)
                        if gate.tryAcquire() {
                            continuation.resume(returning: result)
                        }
                    }
                }
            }
        } onCancel: {
            gate.cancelActiveRequest()
        }
        #endif
    }

    private nonisolated static func performTwoStageOCRSync(
        cgImage: CGImage,
        orientation: CGImagePropertyOrientation,
        gate: OCRContinuationGate
    ) -> String {
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: orientation, options: [:])

        // 1단계: 언어 무관 기하학적 텍스트 박스 탐지 (~10~15ms, 순수 한글/손글씨/간판 모두 탐지)
        let detectReq = VNDetectTextRectanglesRequest()
        detectReq.reportCharacterBoxes = false
        gate.setActiveRequest(detectReq)

        do {
            try handler.perform([detectReq])
            guard let boxes = detectReq.results, !boxes.isEmpty else {
                gate.setActiveRequest(nil)
                return ""
            }

            // 2단계: 텍스트 영역이 있는 사진만 고정밀(.accurate) 한국어/영어 OCR 실행
            let accReq = VNRecognizeTextRequest()
            accReq.recognitionLevel = .accurate
            accReq.recognitionLanguages = ["ko-KR", "en-US"]
            accReq.usesLanguageCorrection = true
            accReq.minimumTextHeight = 0.015
            gate.setActiveRequest(accReq)

            try handler.perform([accReq])
            gate.setActiveRequest(nil)

            let lines = (accReq.results ?? [])
                .compactMap { observation -> String? in
                    guard let best = observation.topCandidates(1).first,
                          best.confidence >= 0.50 else {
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
