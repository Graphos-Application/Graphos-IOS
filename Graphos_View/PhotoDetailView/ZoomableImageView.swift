//
//  ZoomableImageView.swift
//  Graphos_UI
//
//  Created by Potatostore on 9/2/26.
//
//  UIScrollView 기반 핀치 줌 / 팬 / 더블탭 줌 / 싱글탭 크롬 토글
//  아이폰 기본 사진 앱과 동일한 제스처 동작

import SwiftUI
import UIKit

struct ZoomableImageView: UIViewRepresentable {
    let image: UIImage
    @Binding var isZoomedIn: Bool
    var resetZoomToken: Int = 0
    var onSingleTap: () -> Void = {}

    func makeUIView(context: Context) -> UIScrollView {
        let scrollView = UIScrollView()
        scrollView.delegate = context.coordinator
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 4
        scrollView.bouncesZoom = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.backgroundColor = .clear
        scrollView.contentInsetAdjustmentBehavior = .never

        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled = true
        imageView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(imageView)
        context.coordinator.imageView = imageView
        context.coordinator.lastResetToken = resetZoomToken

        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            imageView.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
            imageView.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),
        ])

        let doubleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleDoubleTap(_:))
        )
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleSingleTap)
        )
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(singleTap)

        return scrollView
    }

    func updateUIView(_ scrollView: UIScrollView, context: Context) {
        context.coordinator.isZoomedIn = $isZoomedIn
        context.coordinator.onSingleTap = onSingleTap
        if context.coordinator.imageView?.image !== image {
            context.coordinator.imageView?.image = image
        }
        if context.coordinator.lastResetToken != resetZoomToken {
            context.coordinator.lastResetToken = resetZoomToken
            if scrollView.zoomScale != scrollView.minimumZoomScale {
                context.coordinator.isResettingZoom = true
                scrollView.setZoomScale(scrollView.minimumZoomScale, animated: false)
                context.coordinator.isResettingZoom = false
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(isZoomedIn: $isZoomedIn, onSingleTap: onSingleTap)
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var imageView: UIImageView?
        var isZoomedIn: Binding<Bool>
        var onSingleTap: () -> Void
        var lastResetToken: Int = 0
        var isResettingZoom = false

        init(isZoomedIn: Binding<Bool>, onSingleTap: @escaping () -> Void) {
            self.isZoomedIn = isZoomedIn
            self.onSingleTap = onSingleTap
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            imageView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            // Round-5 수정: updateUIView의 프로그래밍 리셋 중 동기 @Binding 변이("Modifying state during view update") 차단
            guard !isResettingZoom else { return }
            let zoomedIn = scrollView.zoomScale > scrollView.minimumZoomScale + 0.01
            if isZoomedIn.wrappedValue != zoomedIn {
                isZoomedIn.wrappedValue = zoomedIn
            }
        }

        @objc func handleSingleTap() {
            onSingleTap()
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let scrollView = gesture.view as? UIScrollView else { return }

            if scrollView.zoomScale > scrollView.minimumZoomScale + 0.01 {
                scrollView.setZoomScale(scrollView.minimumZoomScale, animated: true)
            } else {
                let point = gesture.location(in: imageView)
                let targetScale: CGFloat = 2.5
                let width = scrollView.bounds.width / targetScale
                let height = scrollView.bounds.height / targetScale
                let rect = CGRect(x: point.x - width / 2, y: point.y - height / 2, width: width, height: height)
                scrollView.zoom(to: rect, animated: true)
            }
        }
    }
}
