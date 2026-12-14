//
//  BackgroundIndexingCoordinator.swift
//  Graphos
//
//  앱이 백그라운드로 전환되거나 유휴 상태일 때도 AI 인덱싱을 안전하게 유지/재개하는 코디네이터
//  1) UIApplication.beginBackgroundTask: 홈 화면 전환 직후 수십 초~수 분간 인덱싱 연장
//  2) BGProcessingTask (kongju.Graphos-UI.indexing): 앱이 중단된 뒤에도 iOS가 백그라운드에서 이어서 완료
//

import Foundation
import UIKit
import BackgroundTasks

@MainActor
final class BackgroundIndexingCoordinator {
    static let shared = BackgroundIndexingCoordinator()
    static let processingTaskIdentifier = "kongju.Graphos-UI.indexing"

    private var hasRegistered = false
    private var bgTaskId: UIBackgroundTaskIdentifier = .invalid

    private init() {}

    /// 앱 실행 시 1회 호출: iOS BGTaskScheduler에 백그라운드 인덱싱 핸들러 등록
    func registerBackgroundTasks() {
        guard !hasRegistered else { return }
        hasRegistered = true

        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.processingTaskIdentifier,
            using: nil
        ) { task in
            guard let processingTask = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                await self.handleProcessingTask(processingTask)
            }
        }
    }

    /// 앱이 백그라운드로 내려갈 때 진행 중인 인앱 인덱싱이 즉시 멈추지 않도록 연장 시간 요청
    func beginForegroundContinuationTask(onExpire: @escaping @MainActor () -> Void) {
        guard bgTaskId == .invalid else { return }
        bgTaskId = UIApplication.shared.beginBackgroundTask(withName: "GraphosAIIndexing") { [weak self] in
            Task { @MainActor in
                onExpire()
                self?.endForegroundContinuationTask()
            }
        }
    }

    func endForegroundContinuationTask() {
        guard bgTaskId != .invalid else { return }
        let idToEnd = bgTaskId
        bgTaskId = .invalid
        UIApplication.shared.endBackgroundTask(idToEnd)
    }

    /// 남은 미인덱싱 사진이 있으면 iOS BGProcessingTask 예약 (유휴/충전 시 자동 실행)
    func scheduleProcessingTaskIfNeeded(remainingCount: Int) {
        guard remainingCount > 0 else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.processingTaskIdentifier)
            return
        }

        let request = BGProcessingTaskRequest(identifier: Self.processingTaskIdentifier)
        request.requiresNetworkConnectivity = false
        request.requiresExternalPower = false
        request.earliestBeginDate = Date(timeIntervalSinceNow: 60)

        try? BGTaskScheduler.shared.submit(request)
    }

    /// iOS가 백그라운드에서 앱을 깨웠을 때 미완료 사진을 최신순으로 이어서 인덱싱
    private func handleProcessingTask(_ task: BGProcessingTask) async {
        let localStorage = LocalStorageManger()
        let indexStorage = PhotoIndexStorageManager()
        let appStorage = AppStorageManager()
        let photoService = PhotoToLabelService()

        let workTask = Task { @MainActor () -> Bool in
            let photos = await localStorage.loadAllPhotos()
            guard !photos.isEmpty else { return true }

            let coreMLActive = GraphosCoreMLModelProvider.shared.isAvailable
            let currentSignature = coreMLActive
                ? GraphosCoreMLModelProvider.shared.modelSignature
                : "ocr_only_v1"

            let existingRecords = Dictionary(
                uniqueKeysWithValues: await indexStorage.loadAllRecords().map { ($0.id, $0) }
            )
            let existingLabels = Dictionary(
                uniqueKeysWithValues: await appStorage.loadAllLabels().map { ($0.id, $0) }
            )

            // 최신 사진부터 우선 인덱싱
            let pending = photos.reversed().filter { photo in
                let rec = existingRecords[photo.id]
                if coreMLActive {
                    guard let rec else { return true }
                    return rec.modelSignature != currentSignature || rec.vector.isEmpty
                } else {
                    return existingLabels[photo.id] == nil || rec == nil
                }
            }

            var remaining = pending.count
            for photo in pending {
                if Task.isCancelled { break }
                let needsLegacy = !coreMLActive && existingLabels[photo.id] == nil
                if let payload = await photoService.indexPhoto(
                    photo: photo,
                    useCoreML: coreMLActive,
                    needsLegacyLabels: needsLegacy
                ) {
                    if needsLegacy {
                        let label = existingLabels[photo.id] ?? Label(id: photo.id)
                        label.labels = payload.legacyLabels
                        await appStorage.saveLabel(label: label)
                    }
                    await indexStorage.upsertRecord(
                        id: photo.id,
                        modelSignature: currentSignature,
                        vector: payload.embedding,
                        ocrText: payload.ocrText
                    )
                    remaining -= 1
                }
            }

            GraphosCoreMLModelProvider.shared.unloadImageModel()
            if remaining > 0 {
                self.scheduleProcessingTaskIfNeeded(remainingCount: remaining)
            }
            return remaining == 0
        }

        task.expirationHandler = {
            workTask.cancel()
            GraphosCoreMLModelProvider.shared.unloadImageModel()
        }

        let finished = await workTask.value
        task.setTaskCompleted(success: finished)
    }
}
