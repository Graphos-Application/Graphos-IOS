//
//  PhotoImageLoader.swift
//  Graphos_UI
//
//  Created by Potatostore on 9/2/26.
//
// PHImageManager 요청이 시뮬레이터에서 응답 없이 멈추는 경우가 있어(Vision과
// 같은 원인으로 추정), 타임아웃 이내에 못 받으면 nil을 반환해 화면이
// 무한정 로딩 상태로 남지 않도록 함

import Photos
import UIKit

enum PhotoImageLoader {

    // PHCachingImageManager는 요청마다 새로 만들지 않고 하나를 계속 재사용해야
    // 내부 썸네일 캐시가 유지됨 - 상세보기 갔다가 그리드로 돌아왔을 때 다시
    // 디코딩하지 않고 캐시에서 즉시 반환되게 하는 핵심 장치
    private static let cachingImageManager = PHCachingImageManager()
    @MainActor private static var cachedDisplayScale: CGFloat?

    @MainActor
    private static func displayScale() -> CGFloat {
        if let cached = cachedDisplayScale { return cached }
        let scale = UIScreen.main.scale
        cachedDisplayScale = scale
        return scale
    }

    /// startCaching/stopCaching과 requestImage가 동일한 옵션을 공유해야 PHCachingImageManager 캐시가 적중함 (P1-7 해결)
    private static func makeRequestOptions(highQuality: Bool) -> PHImageRequestOptions {
        let options = PHImageRequestOptions()
        options.deliveryMode = highQuality ? .highQualityFormat : .fastFormat
        options.resizeMode = highQuality ? .exact : .fast
        options.isNetworkAccessAllowed = false
        options.isSynchronous = false
        return options
    }

    // 사용자가 사진 앱에서 사진을 삭제하면 우리가 들고 있던 PHAsset은 메모리에
    // 남아있어도 라이브러리에서는 더 이상 조회되지 않음 - 이걸로 "진짜 삭제됨"과
    // "일시적 로딩 실패"를 구분함
    nonisolated static func exists(_ photo: Photo) -> Bool {
        PHAsset.fetchAssets(withLocalIdentifiers: [photo.id], options: nil).count > 0
    }

    // 그리드 셀이 화면에 나타나기 직전에 미리 호출해서 PHCachingImageManager가
    // 디코딩을 앞당겨 시작하게 함 - 실제 이미지를 받을 필요는 없고 캐시에 미리
    // 데워두는 용도라 targetSize/photo만 넘기면 됨
    @MainActor
    static func startCaching(for photo: Photo, targetSize: CGSize) {
        let scale = displayScale()
        let pixelSize = CGSize(width: targetSize.width * scale, height: targetSize.height * scale)
        cachingImageManager.startCachingImages(
            for: [photo.asset],
            targetSize: pixelSize,
            contentMode: .aspectFill,
            options: makeRequestOptions(highQuality: false)
        )
    }

    @MainActor
    static func stopCaching(for photo: Photo, targetSize: CGSize) {
        let scale = displayScale()
        let pixelSize = CGSize(width: targetSize.width * scale, height: targetSize.height * scale)
        cachingImageManager.stopCachingImages(
            for: [photo.asset],
            targetSize: pixelSize,
            contentMode: .aspectFill,
            options: makeRequestOptions(highQuality: false)
        )
    }

    static func loadImage(for photo: Photo, targetSize: CGSize, highQuality: Bool = false) async -> UIImage? {
        let scale = await MainActor.run { displayScale() }
        let pixelSize = CGSize(width: targetSize.width * scale, height: targetSize.height * scale)

        return await withTaskGroup(of: UIImage?.self) { group in
            group.addTask {
                await load(photo: photo, pixelSize: pixelSize, highQuality: highQuality)
            }

            group.addTask {
                try? await Task.sleep(nanoseconds: highQuality ? 8_000_000_000 : 4_000_000_000)
                return nil
            }

            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
    }

    private static func load(photo: Photo, pixelSize: CGSize, highQuality: Bool) async -> UIImage? {
        #if targetEnvironment(simulator)
        return await loadViaResourceManager(photo: photo, targetSize: pixelSize)
        #else
        return await loadViaImageManager(photo: photo, targetSize: pixelSize, highQuality: highQuality)
        #endif
    }

    private final class ImageContinuationGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<UIImage?, Never>?
        private var requestID: PHImageRequestID?
        private var resourceRequestID: PHAssetResourceDataRequestID?
        private var cancelled = false

        nonisolated init() {}

        nonisolated func arm(_ continuation: CheckedContinuation<UIImage?, Never>) {
            var shouldResumeNil = false
            lock.lock()
            if cancelled {
                shouldResumeNil = true
            } else {
                self.continuation = continuation
            }
            lock.unlock()
            if shouldResumeNil {
                continuation.resume(returning: nil)
            }
        }

        nonisolated func setImageRequestID(_ id: PHImageRequestID) {
            var cancelNow = false
            lock.lock()
            requestID = id
            if cancelled || continuation == nil { cancelNow = true }
            lock.unlock()
            if cancelNow {
                PhotoImageLoader.cachingImageManager.cancelImageRequest(id)
            }
        }

        nonisolated func setResourceRequestID(_ id: PHAssetResourceDataRequestID) {
            var cancelNow = false
            lock.lock()
            resourceRequestID = id
            if cancelled || continuation == nil { cancelNow = true }
            lock.unlock()
            if cancelNow {
                PHAssetResourceManager.default().cancelDataRequest(id)
            }
        }

        nonisolated func resume(returning image: UIImage?) {
            lock.lock()
            let cont = continuation
            continuation = nil
            lock.unlock()
            cont?.resume(returning: image)
        }

        nonisolated func cancel() {
            lock.lock()
            cancelled = true
            let cont = continuation
            continuation = nil
            let imgId = requestID
            requestID = nil
            let resId = resourceRequestID
            resourceRequestID = nil
            lock.unlock()
            if let imgId {
                PhotoImageLoader.cachingImageManager.cancelImageRequest(imgId)
            }
            if let resId {
                PHAssetResourceManager.default().cancelDataRequest(resId)
            }
            cont?.resume(returning: nil)
        }
    }

    private static func loadViaImageManager(photo: Photo, targetSize: CGSize, highQuality: Bool) async -> UIImage? {
        let options = makeRequestOptions(highQuality: highQuality)
        let gate = ImageContinuationGate()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<UIImage?, Never>) in
                gate.arm(continuation)
                let requestID = cachingImageManager.requestImage(
                    for: photo.asset,
                    targetSize: targetSize,
                    contentMode: .aspectFill,
                    options: options
                ) { image, info in
                    // .highQualityFormat에서도 degraded 콜백이 선행될 수 있어 최종 콜백만 resume
                    if highQuality, (info?[PHImageResultIsDegradedKey] as? Bool) == true {
                        return
                    }
                    gate.resume(returning: image)
                }
                gate.setImageRequestID(requestID)
            }
        } onCancel: {
            gate.cancel()
        }
    }

    private static func loadViaResourceManager(photo: Photo, targetSize: CGSize) async -> UIImage? {
        let resources = PHAssetResource.assetResources(for: photo.asset)
        guard let resource = resources.first(where: { $0.type == .photo }) ?? resources.first else {
            return nil
        }

        final class DataBuffer: @unchecked Sendable {
            private let lock = NSLock()
            private var storage = Data()
            nonisolated init() {}
            nonisolated func append(_ chunk: Data) {
                lock.lock()
                storage.append(chunk)
                lock.unlock()
            }
            nonisolated func snapshot() -> Data {
                lock.lock()
                defer { lock.unlock() }
                return storage
            }
        }

        let buffer = DataBuffer()
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = false

        let gate = ImageContinuationGate()

        let fullImage: UIImage? = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<UIImage?, Never>) in
                gate.arm(continuation)
                let requestID = PHAssetResourceManager.default().requestData(
                    for: resource,
                    options: options,
                    dataReceivedHandler: { chunk in buffer.append(chunk) },
                    completionHandler: { error in
                        if error != nil {
                            gate.resume(returning: nil)
                            return
                        }
                        gate.resume(returning: UIImage(data: buffer.snapshot()))
                    }
                )
                gate.setResourceRequestID(requestID)
            }
        } onCancel: {
            gate.cancel()
        }

        guard let fullImage else { return nil }
        guard !Task.isCancelled else { return nil }
        return await fullImage.byPreparingThumbnail(ofSize: targetSize) ?? fullImage
    }
}
