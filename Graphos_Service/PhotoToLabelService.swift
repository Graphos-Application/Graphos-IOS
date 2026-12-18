//
//  PhotoToLabelService.swift
//  Graphos
//
//  Created by Potatostore on 7/8/26.
//  제3자 감사 반영 최적화:
//  - P0-3 해결: PHImageRequestID 취소 + withTaskCancellationHandler + DispatchSourceTimer 진짜 조기 타임아웃
//  - P1-1 해결: UIGraphicsImageRenderer(20~97MB RAM 스파이크) 제거 -> (CGImage, CGImagePropertyOrientation) Zero-Copy 전달
//

import Foundation
import Photos
import Vision
import UIKit
import ImageIO

private final class ContinuationGate<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var requestID: PHImageRequestID?
    private var activeVNRequest: VNRequest?
    private var timer: DispatchSourceTimer?
    private var cancelledBeforeArm = false

    nonisolated init() {}

    nonisolated func arm(continuation: CheckedContinuation<T, Error>, timer: DispatchSourceTimer) {
        var shouldResumeCancelled = false
        lock.lock()
        if cancelledBeforeArm {
            shouldResumeCancelled = true
        } else {
            self.continuation = continuation
            self.timer = timer
        }
        lock.unlock()
        if shouldResumeCancelled {
            timer.cancel()
            continuation.resume(throwing: CancellationError())
        }
    }

    nonisolated func setRequestID(_ id: PHImageRequestID) {
        var shouldCancelNow = false
        lock.lock()
        requestID = id
        if cancelledBeforeArm || continuation == nil {
            shouldCancelNow = true
        }
        lock.unlock()
        if shouldCancelNow {
            PHImageManager.default().cancelImageRequest(id)
        }
    }

    nonisolated func setVNRequest(_ req: VNRequest?) {
        var shouldCancelNow = false
        lock.lock()
        activeVNRequest = req
        if cancelledBeforeArm || continuation == nil {
            shouldCancelNow = true
        }
        lock.unlock()
        if shouldCancelNow {
            req?.cancel()
        }
    }

    nonisolated func resume(returning value: T) {
        lock.lock()
        let cont = continuation
        continuation = nil
        let t = timer
        timer = nil
        activeVNRequest = nil
        lock.unlock()
        t?.cancel()
        cont?.resume(returning: value)
    }

    nonisolated func resume(throwing error: Error) {
        lock.lock()
        let cont = continuation
        continuation = nil
        let t = timer
        timer = nil
        let phId = requestID
        requestID = nil
        let vnReq = activeVNRequest
        activeVNRequest = nil
        lock.unlock()
        t?.cancel()
        if let phId {
            PHImageManager.default().cancelImageRequest(phId)
        }
        vnReq?.cancel()
        cont?.resume(throwing: error)
    }

    nonisolated func cancel() {
        lock.lock()
        cancelledBeforeArm = true
        let cont = continuation
        continuation = nil
        let t = timer
        timer = nil
        let phId = requestID
        requestID = nil
        let vnReq = activeVNRequest
        activeVNRequest = nil
        lock.unlock()
        t?.cancel()
        if let phId {
            PHImageManager.default().cancelImageRequest(phId)
        }
        vnReq?.cancel()
        cont?.resume(throwing: CancellationError())
    }
}

enum PhotoError: Error {
    case cgImageConvertFailed
    case classificationTimedOut
    case imageLoadTimedOut
}

struct LoadedPhotoFrame: @unchecked Sendable {
    let cgImage: CGImage
    let orientation: CGImagePropertyOrientation
}

struct PhotoIndexPayload: Sendable {
    let embedding: [Float]
    let ocrText: String
    let legacyLabels: [String]
}

extension UIImage.Orientation {
    nonisolated var cgImagePropertyOrientation: CGImagePropertyOrientation {
        switch self {
        case .up: return .up
        case .down: return .down
        case .left: return .left
        case .right: return .right
        case .upMirrored: return .upMirrored
        case .downMirrored: return .downMirrored
        case .leftMirrored: return .leftMirrored
        case .rightMirrored: return .rightMirrored
        @unknown default: return .up
        }
    }
}

extension Photo {
    /// EXIF 회전 복사본 없이 (CGImage, CGImagePropertyOrientation) Zero-Copy 반환 + 진짜 5초 조기 타임아웃/취소
    func loadPhotoFrame(maxDimension: CGFloat? = 896, timeoutSeconds: Double = 5.0) async throws -> LoadedPhotoFrame {
        let asset = self.asset
        let gate = ContinuationGate<LoadedPhotoFrame>()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                timer.schedule(deadline: .now() + timeoutSeconds)
                timer.setEventHandler {
                    gate.resume(throwing: PhotoError.imageLoadTimedOut)
                }
                gate.arm(continuation: continuation, timer: timer)
                timer.resume()

                let options = PHImageRequestOptions()
                options.deliveryMode = .highQualityFormat
                options.resizeMode = maxDimension == nil ? .none : .exact
                options.isSynchronous = false
                options.isNetworkAccessAllowed = false

                let targetSize: CGSize = if let maxDimension {
                    CGSize(width: maxDimension, height: maxDimension)
                } else {
                    PHImageManagerMaximumSize
                }

                let reqID = PHImageManager.default().requestImage(
                    for: asset,
                    targetSize: targetSize,
                    contentMode: .aspectFit,
                    options: options
                ) { uiImage, info in
                    if (info?[PHImageResultIsDegradedKey] as? Bool) == true {
                        return
                    }
                    if (info?[PHImageCancelledKey] as? Bool) == true {
                        gate.resume(throwing: CancellationError())
                        return
                    }
                    if let error = info?[PHImageErrorKey] as? Error {
                        gate.resume(throwing: error)
                        return
                    }
                    if let uiImage, let cg = uiImage.cgImage {
                        let frame = LoadedPhotoFrame(
                            cgImage: cg,
                            orientation: uiImage.imageOrientation.cgImagePropertyOrientation
                        )
                        gate.resume(returning: frame)
                    } else {
                        gate.resume(throwing: PhotoError.cgImageConvertFailed)
                    }
                }
                gate.setRequestID(reqID)
            }
        } onCancel: {
            gate.cancel()
        }
    }

    func loadCgImage(maxDimension: CGFloat? = nil) async throws -> CGImage {
        let frame = try await loadPhotoFrame(maxDimension: maxDimension)
        return frame.cgImage
    }
}

struct PhotoToLabelService {
    private let ocrService = PhotoOCRService()

    func indexPhoto(photo: Photo, useCoreML: Bool, needsLegacyLabels: Bool) async -> PhotoIndexPayload? {
        #if targetEnvironment(simulator)
        return PhotoIndexPayload(
            embedding: [],
            ocrText: "",
            legacyLabels: needsLegacyLabels ? ["시뮬레이터 미리보기"] : []
        )
        #else
        let isScreenshot = photo.asset.mediaSubtypes.contains(.photoScreenshot)
        let maxDim: CGFloat = isScreenshot ? 1280 : 896
        guard let frame = try? await photo.loadPhotoFrame(maxDimension: maxDim) else {
            return nil
        }
        return await indexLoadedFrame(
            frame: frame,
            useCoreML: useCoreML,
            needsLegacyLabels: needsLegacyLabels,
            isScreenshot: isScreenshot
        )
        #endif
    }

    /// 이미 프리페치된 Zero-Copy 프레임에 대해 Core ML(ANE) + Vision OCR 병렬 실행
    func indexLoadedFrame(
        frame: LoadedPhotoFrame,
        useCoreML: Bool,
        needsLegacyLabels: Bool,
        isScreenshot: Bool = false
    ) async -> PhotoIndexPayload {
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
                (try? GraphosCoreMLModelProvider.shared.encodeImage(frame.cgImage, orientation: frame.orientation)) ?? []
            }.value
            async let ocrTask: String = ocrService.recognizeText(
                in: frame.cgImage,
                orientation: frame.orientation,
                isScreenshot: isScreenshot
            )

            let (embedding, ocrText) = await (embeddingTask, ocrTask)
            return PhotoIndexPayload(embedding: embedding, ocrText: ocrText, legacyLabels: [])
        } else {
            async let ocrTask: String = ocrService.recognizeText(
                in: frame.cgImage,
                orientation: frame.orientation,
                isScreenshot: isScreenshot
            )
            async let labelsTask: [String] = {
                guard needsLegacyLabels else { return [] }
                return (try? await Self.classifyWithTimeout(frame: frame)) ?? []
            }()

            let (ocrText, legacyLabels) = await (ocrTask, labelsTask)
            return PhotoIndexPayload(embedding: [], ocrText: ocrText, legacyLabels: legacyLabels)
        }
        #endif
    }

    func convertPhotoToLabel(photo: Photo) async throws -> [String] {
        #if targetEnvironment(simulator)
        return ["시뮬레이터 미리보기"]
        #else
        let frame = try await photo.loadPhotoFrame(maxDimension: 896)
        return try await Self.classifyWithTimeout(frame: frame)
        #endif
    }

    private nonisolated static func classifyWithTimeout(frame: LoadedPhotoFrame, timeoutSeconds: Double = 4.0) async throws -> [String] {
        let gate = ContinuationGate<[String]>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                timer.schedule(deadline: .now() + timeoutSeconds)
                timer.setEventHandler {
                    gate.resume(throwing: PhotoError.classificationTimedOut)
                }
                gate.arm(continuation: continuation, timer: timer)
                timer.resume()

                DispatchQueue.global(qos: .userInitiated).async {
                    autoreleasepool {
                        let classifyRequest = VNClassifyImageRequest()
                        gate.setVNRequest(classifyRequest)
                        let handler = VNImageRequestHandler(cgImage: frame.cgImage, orientation: frame.orientation, options: [:])
                        do {
                            try handler.perform([classifyRequest])
                            gate.setVNRequest(nil)
                            let observations = classifyRequest.results ?? []
                            let labels = observations
                                .filter { $0.confidence >= 0.45 }
                                .prefix(12)
                                .map { $0.identifier.replacingOccurrences(of: "_", with: " ") }
                            gate.resume(returning: Array(labels))
                        } catch {
                            gate.setVNRequest(nil)
                            gate.resume(throwing: error)
                        }
                    }
                }
            }
        } onCancel: {
            gate.cancel()
        }
    }
}
