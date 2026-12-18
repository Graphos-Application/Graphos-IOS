//
//  PhotoDetailPageView.swift
//  Graphos_UI
//
//  Created by Potatostore on 9/2/26.
//  Round-5 최적화: 인접 ±1장만 풀해상도 로드 + onDisappear/범위 이탈 시 UIImage 즉시 해제로 스와이프 Jetsam OOM 차단
//

import SwiftUI
import UIKit

struct PhotoDetailPageView: View {
    let photo: Photo
    var isNearby: Bool = true
    @Binding var isZoomedIn: Bool
    var resetZoomToken: Int = 0
    var onSingleTap: () -> Void = {}

    @State private var image: UIImage?
    @State private var loadFailed = false

    // PhotoImageLoader가 픽셀 변환을 알아서 하므로 여기서는 포인트 크기만 전달
    private var targetSize: CGSize {
        UIScreen.main.bounds.size
    }

    private var loadTaskKey: String {
        "\(photo.id)_\(isNearby)"
    }

    var body: some View {
        ZStack {
            if let image {
                ZoomableImageView(
                    image: image,
                    isZoomedIn: $isZoomedIn,
                    resetZoomToken: resetZoomToken,
                    onSingleTap: onSingleTap
                )
            } else if loadFailed {
                VStack(spacing: 8) {
                    Image(systemName: "photo")
                        .font(.system(size: 36))
                        .foregroundColor(.secondary)
                    Text("사진을 불러올 수 없습니다")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .onTapGesture(perform: onSingleTap)
            } else {
                ProgressView()
                    .tint(.secondary)
            }
        }
        .onDisappear {
            image = nil
        }
        .task(id: loadTaskKey) {
            guard isNearby else {
                image = nil
                return
            }

            if image == nil {
                loadFailed = false
                // 1단계: 캐시된 빠른 썸네일을 먼저 띄워 빈 화면 깜빡임 최소화
                if let preview = await PhotoImageLoader.loadImage(
                    for: photo,
                    targetSize: CGSize(width: 240, height: 240),
                    highQuality: false
                ), !Task.isCancelled {
                    image = preview
                }
            }

            // 2단계: 화면 해상도에 맞춘 고화질 이미지로 매끄럽게 교체
            if let full = await PhotoImageLoader.loadImage(
                for: photo,
                targetSize: targetSize,
                highQuality: true
            ), !Task.isCancelled {
                image = full
            } else if image == nil, !Task.isCancelled {
                loadFailed = true
            }
        }
    }
}
