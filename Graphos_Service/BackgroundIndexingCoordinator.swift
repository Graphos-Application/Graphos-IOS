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
    private static let bgDirtyDefaultsKey = "graphos.bgIndexedDirty"

    private var hasRegistered = false
    private var bgTaskId: UIBackgroundTaskIdentifier = .invalid
    private var isProcessingTaskRunning = false

    private init() {}

    /// BGProcessingTask가 새 레코드를 DB에 기록했음을 표시 (앱 포그라운드 복귀 시 불필요한 전체 DB 재로딩 방지)
    func markBackgroundDirty() {
        UserDefaults.standard.set(true, forKey: Self.bgDirtyDefaultsKey)
    }

    /// 포그라운드 복귀 시 백그라운드 변경분 유무를 확인하고 플래그 초기화
    func consumeBackgroundDirtyFlag() -> Bool {
        let dirty = UserDefaults.standard.bool(forKey: Self.bgDirtyDefaultsKey)
        if dirty {
            UserDefaults.standard.set(false, forKey: Self.bgDirtyDefaultsKey)
        }
        return dirty
    }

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
    /// 제3자 감사 반영(P1-6):
    /// - 10장 배치 DB 저장(upsertRecordsBatch)으로 I/O 10배 절감
    /// - 정상 진행 후 잔여분을 재예약할 때도 success: true 보고 (iOS DAS 백그라운드 스로틀링 방지)
    private func handleProcessingTask(_ task: BGProcessingTask) async {
        guard !isProcessingTaskRunning else {
            task.setTaskCompleted(success: true)
            return
        }
        isProcessingTaskRunning = true
        defer { isProcessingTaskRunning = false }

        let localStorage = LocalStorageManger()
        let indexStorage = PhotoIndexStorageManager()
        let appStorage = AppStorageManager()
        let photoService = PhotoToLabelService()
        let dbFlushBatchSize = 10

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

            var pendingWrites: [IndexedPhotoRecord] = []
            pendingWrites.reserveCapacity(dbFlushBatchSize)
            var remaining = pending.count
            var indexedThisRun = 0

            @MainActor
            func flushWrites() async {
                guard !pendingWrites.isEmpty else { return }
                let toWrite = pendingWrites
                pendingWrites.removeAll(keepingCapacity: true)
                await indexStorage.upsertRecordsBatch(toWrite)
                self.markBackgroundDirty()
            }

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
                    pendingWrites.append(
                        IndexedPhotoRecord(
                            id: photo.id,
                            modelSignature: currentSignature,
                            vector: payload.embedding,
                            ocrText: payload.ocrText
                        )
                    )
                    remaining -= 1
                    indexedThisRun += 1

                    if pendingWrites.count >= dbFlushBatchSize {
                        await flushWrites()
                    }
                }
            }

            await flushWrites()
            GraphosCoreMLModelProvider.shared.unloadImageModel()
            if remaining > 0 {
                self.scheduleProcessingTaskIfNeeded(remainingCount: remaining)
            }
            // 전부 완료했거나 이번 실행에서 정상적으로 진척을 만든 경우 iOS DAS 페널티 방지를 위해 true 반환
            return remaining == 0 || indexedThisRun > 0
        }

        task.expirationHandler = {
            workTask.cancel()
        }

        let succeeded = await workTask.value
        task.setTaskCompleted(success: succeeded)
    }
}
