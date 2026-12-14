import SwiftUI
import Photos
import UIKit

enum LoadingStatus {
    case loadingPictures
    case labeling
    case permissionDenied
}

struct LoadingView: View {
    @EnvironmentObject var mainViewModel: MainViewModel
    @Environment(\.scenePhase) private var scenePhase

    @State var loadingStatus: LoadingStatus = .loadingPictures
    @State private var labeledCount: Int = 0
    @State private var totalToLabel: Int = 0
    @State private var skipRequested = false
    @State private var isProcessing = false
    @State private var appleIntelligenceStatus: AppleIntelligenceStatus = .available
    @State private var showAppleIntelligenceAlert = false

    private let permissionManager: PermissionManager = PermissionManager()
    private let appStorageManager: AppStorageManager = AppStorageManager()
    private let photoIndexStorageManager: PhotoIndexStorageManager = PhotoIndexStorageManager()
    private let localStorageManger: LocalStorageManger = LocalStorageManger()
    private let photoToLabelService: PhotoToLabelService = PhotoToLabelService()
    private let appleIntelligenceManager: AppleIntelligenceManager = AppleIntelligenceManager()

    private var isCoreMLActive: Bool {
        GraphosCoreMLModelProvider.shared.isAvailable
    }

    private var labelingProgress: Double {
        guard totalToLabel > 0 else { return 0 }
        return min(max(Double(labeledCount) / Double(totalToLabel), 0), 1)
    }

    var body: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()

            VStack(spacing: 24) {
                Spacer()

                switch loadingStatus {
                case .loadingPictures:
                    statusBadge(systemName: "photo.stack.fill")

                    VStack(spacing: 8) {
                        Text("Graphos")
                            .font(.title2.bold())
                            .foregroundColor(.primary)
                        Text("사진 보관함을 불러오는 중...")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }

                    ProgressView()
                        .controlSize(.regular)
                        .padding(.top, 4)

                case .labeling:
                    statusBadge(systemName: "sparkles.rectangle.stack.fill")

                    VStack(spacing: 8) {
                        Text(isCoreMLActive ? "온디바이스 AI 인덱싱 중" : "사진을 분석하는 중")
                            .font(.title3.bold())
                            .foregroundColor(.primary)

                        Text(isCoreMLActive
                             ? "네트워크 없이 기기 안에서 사진 특징과 텍스트를 추출하고 있어요"
                             : "온디바이스에서 안전하게 사진을 분류하고 있어요")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }

                    if totalToLabel > 0 {
                        VStack(spacing: 10) {
                            ProgressView(value: labelingProgress)
                                .progressViewStyle(.linear)
                                .tint(.accentColor)
                                .frame(maxWidth: 240)

                            HStack(spacing: 6) {
                                Text("\(labeledCount.formatted()) / \(totalToLabel.formatted())장")
                                Text("·")
                                Text("\(Int(labelingProgress * 100))%")
                            }
                            .font(.caption.weight(.medium))
                            .monospacedDigit()
                            .foregroundColor(.secondary)
                        }
                        .padding(.top, 2)

                        Button {
                            skipRequested = true
                        } label: {
                            Text("지금 건너뛰기")
                                .font(.subheadline.weight(.medium))
                                .foregroundColor(.primary)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 9)
                                .background(Color(.secondarySystemBackground), in: Capsule())
                        }
                        .padding(.top, 6)
                    } else {
                        ProgressView()
                            .controlSize(.regular)
                    }

                case .permissionDenied:
                    statusBadge(systemName: "photo.on.rectangle.angled", tint: .orange)

                    VStack(spacing: 8) {
                        Text("사진 접근 권한이 필요해요")
                            .font(.title3.bold())
                            .foregroundColor(.primary)

                        Text("사진 보관함을 불러오고 검색하려면\n설정에서 사진 접근을 허용해 주세요.")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .lineSpacing(3)
                    }

                    VStack(spacing: 10) {
                        Button {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            Text("설정으로 이동")
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(.white)
                                .frame(maxWidth: 220)
                                .padding(.vertical, 12)
                                .background(Color.accentColor, in: Capsule())
                        }

                        Button("다시 확인") {
                            Task {
                                await checkPermissionAndStart()
                            }
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.secondary)
                        .padding(.top, 2)
                    }
                    .padding(.top, 4)
                }

                Spacer()
            }
            .padding(.horizontal, 32)
        }
        .task {
            await checkPermissionAndStart()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active, loadingStatus == .permissionDenied {
                Task {
                    await checkPermissionAndStart()
                }
            }
        }
        .alert("Apple Intelligence 안내", isPresented: $showAppleIntelligenceAlert) {
            if appleIntelligenceStatus == .notEnabled {
                Button("설정으로 이동") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                Button("나중에", role: .cancel) {}
            } else {
                Button("확인", role: .cancel) {}
            }
        } message: {
            Text(appleIntelligenceStatus.unavailableMessage)
        }
    }

    private func statusBadge(systemName: String, tint: Color = .accentColor) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(tint.opacity(0.12))
                .frame(width: 76, height: 76)

            Image(systemName: systemName)
                .font(.system(size: 32, weight: .semibold))
                .foregroundStyle(tint)
        }
    }

    @MainActor
    private func checkPermissionAndStart() async {
        guard !isProcessing else { return }
        isProcessing = true
        defer { isProcessing = false }

        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)

        if status == .authorized || status == .limited {
            checkAppleIntelligence()
            await startPhotoProcessingFlow()
        } else if status == .notDetermined {
            let granted = await permissionManager.requestPhotoPermission()
            if granted {
                checkAppleIntelligence()
                await startPhotoProcessingFlow()
            } else {
                loadingStatus = .permissionDenied
            }
        } else {
            loadingStatus = .permissionDenied
        }
    }

    // 커스텀 Core ML SigLIP 2 모델이 탑재된 경우 Apple Intelligence 없이도
    // 모든 기기(iOS 17+/A14+)에서 100% 오프라인 검색이 가능하므로 안내 팝업을 띄우지 않음.
    // 모델 파일이 아직 없을 때만 기존 Apple Intelligence 상태를 확인함.
    private func checkAppleIntelligence() {
        guard !isCoreMLActive else { return }
        appleIntelligenceStatus = appleIntelligenceManager.checkAvailability()
        if appleIntelligenceStatus != .available {
            showAppleIntelligenceAlert = true
        }
    }

    @MainActor
    private func startPhotoProcessingFlow() async {
        loadingStatus = .loadingPictures

        guard let fetchedPhotos = await fetchPhotosFromLocalStorage() else {
            mainViewModel.displayPhotos = []
            mainViewModel.indexedRecords = [:]
            mainViewModel.appStatus = .idle
            return
        }

        let activeIds = fetchedPhotos.map { $0.id }
        await appStorageManager.deleteOrphanedLabels(activatePhotoIds: activeIds)
        await photoIndexStorageManager.deleteOrphanedRecords(activePhotoIds: activeIds)

        let result = await fetchAndIndexDisplayPhotos(photos: fetchedPhotos)
        GraphosCoreMLModelProvider.shared.unloadImageModel()
        mainViewModel.displayPhotos = result.photos
        mainViewModel.indexedRecords = result.records
        mainViewModel.appStatus = .idle
    }

    private func fetchPhotosFromLocalStorage() async -> [Photo]? {
        return await localStorageManger.loadAllPhotos()
    }

    private var maxConcurrentIndexing: Int {
        if isCoreMLActive {
            return GraphosCoreMLModelProvider.shared.imageSize >= 384 ? 1 : 2
        }
        return 6
    }

    @MainActor
    private func fetchAndIndexDisplayPhotos(
        photos: [Photo]
    ) async -> (photos: [DisplayPhoto], records: [String: IndexedPhotoRecord]) {
        let existingLabelsById = Dictionary(
            uniqueKeysWithValues: await appStorageManager.loadAllLabels().map { ($0.id, $0) }
        )
        var recordsById = Dictionary(
            uniqueKeysWithValues: await photoIndexStorageManager.loadAllRecords().map { ($0.id, $0) }
        )

        var displayPhotos: [DisplayPhoto] = []
        displayPhotos.reserveCapacity(photos.count)

        for photo in photos {
            let label = existingLabelsById[photo.id] ?? Label(id: photo.id)
            displayPhotos.append(DisplayPhoto(photo: photo, label: label))
        }

        let coreMLActive = isCoreMLActive
        let currentSignature = coreMLActive
            ? GraphosCoreMLModelProvider.shared.modelSignature
            : "ocr_only_v1"

        // 인덱싱이 필요한 사진 선별:
        // - Core ML 활성 시: 임베딩 레코드가 없거나 모델 버전/차원이 바뀐 사진
        // - 폴백 모드 시: 라벨 레코드가 없거나 OCR 레코드가 없는 사진
        let targetsToIndex: [DisplayPhoto] = displayPhotos.filter { item in
            let existingRecord = recordsById[item.id]
            if coreMLActive {
                guard let existingRecord else { return true }
                return existingRecord.modelSignature != currentSignature || existingRecord.vector.isEmpty
            } else {
                return existingLabelsById[item.id] == nil || existingRecord == nil
            }
        }

        let labelService = photoToLabelService
        let labelStorage = appStorageManager
        let indexStorage = photoIndexStorageManager

        labeledCount = 0
        totalToLabel = targetsToIndex.count

        guard !targetsToIndex.isEmpty else {
            return (displayPhotos, recordsById)
        }

        loadingStatus = .labeling

        await withTaskGroup(of: (id: String, payload: PhotoIndexPayload, needsLegacySave: Bool)?.self) { group in
            var pending = targetsToIndex[...]
            var inFlight = 0

            func startNext() {
                guard !skipRequested, let target = pending.popFirst() else { return }
                let needsLegacy = !coreMLActive && existingLabelsById[target.id] == nil
                inFlight += 1
                group.addTask {
                    guard let payload = await labelService.indexPhoto(
                        photo: target.photo,
                        useCoreML: coreMLActive,
                        needsLegacyLabels: needsLegacy
                    ) else {
                        return nil
                    }
                    return (target.id, payload, needsLegacy)
                }
            }

            for _ in 0..<maxConcurrentIndexing { startNext() }

            while inFlight > 0, let result = await group.next() {
                inFlight -= 1
                labeledCount += 1

                if let result {
                    if result.needsLegacySave,
                       let index = displayPhotos.firstIndex(where: { $0.id == result.id }) {
                        displayPhotos[index].label.labels = result.payload.legacyLabels
                        await labelStorage.saveLabel(label: displayPhotos[index].label)
                    }

                    let record = IndexedPhotoRecord(
                        id: result.id,
                        modelSignature: currentSignature,
                        vector: result.payload.embedding,
                        ocrText: result.payload.ocrText
                    )
                    recordsById[result.id] = record
                    await indexStorage.upsertRecord(
                        id: record.id,
                        modelSignature: record.modelSignature,
                        vector: record.vector,
                        ocrText: record.ocrText
                    )
                }

                if skipRequested {
                    group.cancelAll()
                    break
                }

                startNext()
            }
        }

        return (displayPhotos, recordsById)
    }
}
