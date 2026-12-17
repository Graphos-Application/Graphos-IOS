//
//  PhotoGridCell.swift
//  Graphos_UI
//
//  Created by Potatostore on 8/24/26.
//  P2 최적화: @EnvironmentObject(MainViewModel) 구독을 제거하고 순수 액션 클로저만 주입받아
//  백그라운드 인덱싱 진행률 갱신 중에도 그리드 셀 재평가(body recomputation) 0회 유지
//

import SwiftUI

struct PhotoGridCell: View {
    let photo: DisplayPhoto
    let size: CGFloat
    let onOpen: () -> Void
    let onEditTags: () -> Void
    let onDeleted: () -> Void

    private var cellSize: CGSize { CGSize(width: size, height: size) }

    var body: some View {
        PhotoThumbnailView(
            photo: photo.photo,
            targetSize: cellSize,
            onDeleted: onDeleted
        )
        .frame(width: size, height: size)
        .clipped()
        .contentShape(Rectangle())
        .onAppear { PhotoImageLoader.startCaching(for: photo.photo, targetSize: cellSize) }
        .onDisappear { PhotoImageLoader.stopCaching(for: photo.photo, targetSize: cellSize) }
        .onTapGesture {
            onOpen()
        }
        .contextMenu(menuItems: {
            Button {
                onOpen()
            } label: {
                SwiftUI.Label("사진 보기", systemImage: "arrow.up.left.and.arrow.down.right")
            }

            Button {
                onEditTags()
            } label: {
                SwiftUI.Label("태그 편집", systemImage: "tag")
            }
        })
    }
}
