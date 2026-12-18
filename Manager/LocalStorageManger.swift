//
//  LocalStorageManger.swift
//  Graphos
//
//  Created by Potatostore on 7/8/26.
//  Round-5 최적화: 미사용 ModelContext 제거 + PHAsset 전체 스캔/중복 제거를 백그라운드 Task.detached로 분리
//  + String 키 힙 할당 대신 값 타입 PhotoSignature 사용
//

import Photos
import Foundation

private struct PhotoSignature: Hashable, Sendable {
    let timestamp: TimeInterval
    let width: Int
    let height: Int
}

struct LocalStorageManger: Sendable {
    @MainActor
    func loadAllPhotos() async -> [Photo] {
        let dedupedAssets: [PHAsset] = await Task.detached(priority: .userInitiated) {
            let fetchOptions = PHFetchOptions()
            fetchOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
            let allPhotosFetchResult: PHFetchResult<PHAsset> = PHAsset.fetchAssets(with: .image, options: fetchOptions)

            let total = allPhotosFetchResult.count
            var assets: [PHAsset] = []
            assets.reserveCapacity(total)
            var seenSignatures = Set<PhotoSignature>(minimumCapacity: total)

            for index in 0..<total {
                let asset = allPhotosFetchResult[index]

                // iCloud 동기화 이력이 있는 실기기 라이브러리에는 같은 사진이 서로 다른
                // localIdentifier로 중복 저장돼 있는 경우가 실제로 있음(사진 앱 "중복 항목").
                // 연사(Burst) 사진은 같은 촬영 시각/해상도를 공유하는 게 정상이라 예외로 둠
                if asset.burstIdentifier == nil, let creationDate = asset.creationDate {
                    let signature = PhotoSignature(
                        timestamp: creationDate.timeIntervalSince1970,
                        width: asset.pixelWidth,
                        height: asset.pixelHeight
                    )
                    guard seenSignatures.insert(signature).inserted else { continue }
                }

                assets.append(asset)
            }

            return assets
        }.value

        var allPhotos: [Photo] = []
        allPhotos.reserveCapacity(dedupedAssets.count)
        for asset in dedupedAssets {
            allPhotos.append(Photo(id: asset.localIdentifier, asset: asset))
        }
        return allPhotos
    }
}
