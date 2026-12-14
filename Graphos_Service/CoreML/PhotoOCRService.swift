//
//  PhotoOCRService.swift
//  Graphos
//
//  100% 오프라인 Vision OCR (한국어 + 영어)
//  영수증 상호명/메뉴, 기프티콘 브랜드, 문서·칠판 필기 검색 정확도를 끌어올림
//

import Foundation
import CoreGraphics
import Vision

struct PhotoOCRService {
    nonisolated func recognizeText(in cgImage: CGImage) async -> String {
        #if targetEnvironment(simulator)
        return ""
        #else
        await withTaskGroup(of: String.self) { group in
            group.addTask {
                await Self.performOCR(cgImage: cgImage)
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 3_500_000_000)
                return ""
            }
            defer { group.cancelAll() }
            return await group.next() ?? ""
        }
        #endif
    }

    private nonisolated static func performOCR(cgImage: CGImage) async -> String {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.recognitionLanguages = ["ko-KR", "en-US"]
                request.usesLanguageCorrection = true

                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                do {
                    try handler.perform([request])
                    // 신뢰도 0.50 미만 환각 텍스트(배경 무늬/회로/기타줄 오인식)와 1글자 잡음 제거
                    let lines = (request.results ?? [])
                        .compactMap { observation -> String? in
                            guard let best = observation.topCandidates(1).first,
                                  best.confidence >= 0.50 else {
                                return nil
                            }
                            let cleaned = best.string.trimmingCharacters(in: .whitespacesAndNewlines)
                            return cleaned.count >= 2 ? cleaned : nil
                        }
                    continuation.resume(returning: lines.joined(separator: " "))
                } catch {
                    continuation.resume(returning: "")
                }
            }
        }
    }
}
