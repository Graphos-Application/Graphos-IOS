//
//  PhotoToLabelService.swift
//  Graphos
//
//  Created by Potatostore on 7/8/26.
//

import Foundation
import Photos
import Vision
import UIKit

private final class ContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false

    func tryAcquire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !resumed else { return false }
        resumed = true
        return true
    }
}

enum PhotoError: Error{
    case cgImageConvertFailed
    case classificationTimedOut
    case imageLoadTimedOut
}

struct PhotoIndexPayload: Sendable {
    let embedding: [Float]
    let ocrText: String
    let legacyLabels: [String]
}

extension Photo{
    func loadCgImage(maxDimension: CGFloat? = nil) async throws -> CGImage{
        let asset = self.asset
        return try await withThrowingTaskGroup(of: CGImage.self) { group in
            group.addTask {
                try await Self.requestCgImage(for: asset, maxDimension: maxDimension)
            }

            group.addTask {
                try await Task.sleep(nanoseconds: 5_000_000_000)
                throw PhotoError.imageLoadTimedOut
            }

            defer { group.cancelAll() }
            guard let result = try await group.next() else {
                throw PhotoError.cgImageConvertFailed
            }
            return result
        }
    }

    private nonisolated static func requestCgImage(for asset: PHAsset, maxDimension: CGFloat?) async throws -> CGImage {
        let phImageManager = PHImageManager.default()
        let phImageOption = PHImageRequestOptions()

        phImageOption.deliveryMode = .highQualityFormat
        phImageOption.resizeMode = maxDimension == nil ? .none : .fast
        phImageOption.isSynchronous = false
        phImageOption.isNetworkAccessAllowed = false

        let targetSize: CGSize = if let maxDimension {
            CGSize(width: maxDimension, height: maxDimension)
        } else {
            PHImageManagerMaximumSize
        }

        return try await withCheckedThrowingContinuation { continuation in
            let gate = ContinuationGate()

            phImageManager.requestImage(
                for: asset,
                targetSize: targetSize,
                contentMode: .aspectFit,
                options: phImageOption
            ) { uiImage, info in
                // 저해상도 임시 썸네일은 건너뛰고 고화질 원본 프레임만 임베딩 추출
                if (info?[PHImageResultIsDegradedKey] as? Bool) == true {
                    return
                }
                if (info?[PHImageCancelledKey] as? Bool) == true {
                    if gate.tryAcquire() {
                        continuation.resume(throwing: PhotoError.cgImageConvertFailed)
                    }
                    return
                }
                if let error = info?[PHImageErrorKey] as? Error {
                    if gate.tryAcquire() {
                        continuation.resume(throwing: error)
                    }
                    return
                }

                if let uiImage {
                    if let upright = Self.normalizedUprightCGImage(from: uiImage) {
                        if gate.tryAcquire() {
                            continuation.resume(returning: upright)
                        }
                    } else if let cgImage = uiImage.cgImage {
                        if gate.tryAcquire() {
                            continuation.resume(returning: cgImage)
                        }
                    } else if gate.tryAcquire() {
                        continuation.resume(throwing: PhotoError.cgImageConvertFailed)
                    }
                } else if gate.tryAcquire() {
                    continuation.resume(throwing: PhotoError.cgImageConvertFailed)
                }
            }
        }
    }

    // 세로로 촬영된 iPhone 사진의 EXIF 회전 정보를 반영해 정방향 CGImage로 정규화
    private nonisolated static func normalizedUprightCGImage(from image: UIImage) -> CGImage? {
        if image.imageOrientation == .up, let cg = image.cgImage {
            return cg
        }
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: image.size, format: format)
        let rendered = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }
        return rendered.cgImage
    }
}

struct PhotoToLabelService {
    private let ocrService = PhotoOCRService()

    /// 통합 온디바이스 인덱싱 (단독 호출용):
    /// - Core ML SigLIP 2 모델이 번들에 있으면: 이미지 임베딩 추출 + Vision OCR 수행
    /// - 모델이 아직 없으면: Vision OCR + 기존 VNClassifyImageRequest(폴백) 수행
    func indexPhoto(photo: Photo, useCoreML: Bool, needsLegacyLabels: Bool) async -> PhotoIndexPayload? {
        #if targetEnvironment(simulator)
        return PhotoIndexPayload(
            embedding: [],
            ocrText: "",
            legacyLabels: needsLegacyLabels ? ["시뮬레이터 미리보기"] : []
        )
        #else
        // 896px는 1024px 대비 픽셀/RAM 25% 절감하면서 한글·영문 OCR과 384px ViT 정밀도를 100% 보존
        guard let cgImage = try? await photo.loadCgImage(maxDimension: 896) else {
            return nil
        }
        return await indexLoadedPhoto(cgImage: cgImage, useCoreML: useCoreML, needsLegacyLabels: needsLegacyLabels)
        #endif
    }

    /// 이미 프리페치(디코드 + EXIF 정방향 보정)된 CGImage에 대해 Core ML(ANE) + Vision OCR을 병렬 실행
    func indexLoadedPhoto(cgImage: CGImage, useCoreML: Bool, needsLegacyLabels: Bool) async -> PhotoIndexPayload {
        #if targetEnvironment(simulator)
        return PhotoIndexPayload(
            embedding: [],
            ocrText: "",
            legacyLabels: needsLegacyLabels ? ["시뮬레이터 미리보기"] : []
        )
        #else
        let ocrService = self.ocrService

        if useCoreML {
            async let embeddingTask: [Float] = Task.detached(priority: .userInitiated) {
                (try? GraphosCoreMLModelProvider.shared.encodeImage(cgImage)) ?? []
            }.value
            async let ocrTask: String = ocrService.recognizeText(in: cgImage)

            let (embedding, ocrText) = await (embeddingTask, ocrTask)
            return PhotoIndexPayload(
                embedding: embedding,
                ocrText: ocrText,
                legacyLabels: []
            )
        } else {
            async let ocrTask: String = ocrService.recognizeText(in: cgImage)
            async let labelsTask: [String] = {
                guard needsLegacyLabels else { return [] }
                return (try? await Self.classifyWithTimeout(cgImage: cgImage)) ?? []
            }()

            let (ocrText, legacyLabels) = await (ocrTask, labelsTask)
            return PhotoIndexPayload(
                embedding: [],
                ocrText: ocrText,
                legacyLabels: legacyLabels
            )
        }
        #endif
    }

    func convertPhotoToLabel(photo: Photo) async throws -> [String]{
        #if targetEnvironment(simulator)
        // 시뮬레이터의 Vision on-device 추론(Neural Engine 에뮬레이션)이 응답 없이
        // 멈추는 경우가 있어(espresso context 생성 실패), 타임아웃으로도 우회가 안 됨.
        // 시뮬레이터 빌드에서는 실제 추론 없이 플레이스홀더 라벨을 반환하고,
        // 실기기 빌드는 아래의 실제 Vision 파이프라인을 그대로 사용함.
        return ["시뮬레이터 미리보기"]
        #else
        let cgImage = try await photo.loadCgImage(maxDimension: 1024)
        return try await Self.classifyWithTimeout(cgImage: cgImage)
        #endif
    }

    private nonisolated static func classifyWithTimeout(cgImage: CGImage) async throws -> [String] {
        try await withThrowingTaskGroup(of: [String].self) { group in
            group.addTask {
                try await Self.classify(cgImage: cgImage)
            }

            group.addTask {
                try await Task.sleep(nanoseconds: 4_000_000_000)
                throw PhotoError.classificationTimedOut
            }

            defer { group.cancelAll() }
            return try await group.next() ?? []
        }
    }

    // Vision의 perform(_:)은 동기 블로킹 호출이라 Swift 동시성의 협력형 스레드풀에서
    // 직접 실행하면(Task.detached) 풀 전체가 굶주릴 수 있음 — 전용 GCD 스레드에서 실행해
    // 타임아웃 Task가 항상 정상적으로 경합할 수 있도록 함
    private nonisolated static func classify(cgImage: CGImage) async throws -> [String] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let classifyRequest = VNClassifyImageRequest()
                // VNClassifyImageRequest의 범용 taxonomy에는 "기프티콘"/쿠폰/상품권 같은
                // 개념이 아예 없어서, 사진에 찍힌 실제 사물(예: 초콜릿 사진이 그려진
                // 기프티콘)로만 분류되고 검색이 안 되는 문제가 있었음. 대신 이런 모바일
                // 쿠폰류는 거의 항상 교환용 바코드/QR이 박혀있다는 점을 이용해, 전용
                // 바코드 감지기로 "barcode" 라벨을 보조적으로 합성해 붙임(완벽한 매칭은
                // 아니고 휴리스틱)
                let barcodeRequest = VNDetectBarcodesRequest()
                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])

                do {
                    try handler.perform([classifyRequest, barcodeRequest])

                    // Vision의 VNClassifyImageRequest는 "document"/"text"처럼 넓은 범주가
                    // 0.5 언저리 신뢰도로 잘 튀는 경향이 있어, 실기기 테스트에서 거의 모든
                    // 사진에 "document"가 붙는 문제가 보고됨. 임계값을 0.6으로 올려 낮은
                    // 신뢰도의 잡음성 라벨을 우선 줄임 - 실기기에서 재검증 필요
                    var labels = (classifyRequest.results ?? [])
                        .filter { $0.confidence > 0.6 }
                        .prefix(10)
                        .map { $0.identifier }

                    if !(barcodeRequest.results ?? []).isEmpty, !labels.contains("barcode") {
                        labels.append("barcode")
                    }

                    continuation.resume(returning: labels)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
