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
    private let localStorageManger: LocalStorageManger = LocalStorageManger()
    private let photoToLabelService: PhotoToLabelService = PhotoToLabelService()
    private let appleIntelligenceManager: AppleIntelligenceManager = AppleIntelligenceManager()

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
                        Text("사진을 분석하는 중")
                            .font(.title3.bold())
                            .foregroundColor(.primary)

                        Text("온디바이스에서 안전하게 사진을 분류하고 있어요")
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

    // 사진 권한 요청은 iOS가 알아서 시스템 팝업을 띄워주지만, Apple Intelligence는
    // 앱 단위 권한이 아니라 기기 전체 설정이라 그런 팝업이 없음 - 그래서 직접 확인하고
    // 직접 안내함. 사진 권한 다이얼로그와 겹치지 않도록 그게 끝난 뒤에 확인함
    private func checkAppleIntelligence() {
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
            mainViewModel.appStatus = .idle
            return
        }
        
        loadingStatus = .labeling
        
        let activeIds = fetchedPhotos.map { $0.id }
        await appStorageManager.deleteOrphanedLabels(activatePhotoIds: activeIds)
        
        mainViewModel.displayPhotos = await fetchDisplayPhotos(photos: fetchedPhotos)
        mainViewModel.appStatus = .idle
    }
    
    private func fetchPhotosFromLocalStorage() async -> [Photo]? {
        return await localStorageManger.loadAllPhotos()
    }
    
    
    private let maxConcurrentLabeling = 6

    @MainActor
    private func fetchDisplayPhotos(photos: [Photo]) async -> [DisplayPhoto]{
        let existingLabelsById = Dictionary(
            uniqueKeysWithValues: await appStorageManager.loadAllLabels().map { ($0.id, $0) }
        )

        var displayPhotos: [DisplayPhoto] = []

        for photo in photos{
            let label = existingLabelsById[photo.id] ?? Label(id: photo.id)
            displayPhotos.append(DisplayPhoto(photo: photo, label: label))
        }

        // Vision이 사물을 하나도 못 찾아 labels가 빈 배열로 저장된 경우와, 아직
        // 한 번도 분석하지 않은 경우를 label.labels.isEmpty만으로는 구분할 수 없어서
        // 전자가 매 실행마다 다시 분석 대상으로 잡히는 문제가 있었음 - 저장된 Label
        // 레코드 존재 여부로 판단해야 "분석했지만 결과 없음"과 "미분석"이 구분됨
        let unlabeledPhotos = displayPhotos.filter { existingLabelsById[$0.id] == nil }
        let labelService = photoToLabelService
        let storageManager = appStorageManager

        labeledCount = 0
        totalToLabel = unlabeledPhotos.count

        await withTaskGroup(of: (id: String, labels: [String])?.self) { group in
            var pending = unlabeledPhotos[...]
            var inFlight = 0

            func startNext() {
                guard !skipRequested, let target = pending.popFirst() else { return }
                inFlight += 1
                group.addTask {
                    guard let labels = try? await labelService.convertPhotoToLabel(photo: target.photo) else {
                        return nil
                    }
                    return (target.id, labels)
                }
            }

            for _ in 0..<maxConcurrentLabeling { startNext() }

            while inFlight > 0, let result = await group.next() {
                inFlight -= 1
                labeledCount += 1

                if let result, let index = displayPhotos.firstIndex(where: { $0.id == result.id }) {
                    displayPhotos[index].label.labels = result.labels
                    await storageManager.saveLabel(label: displayPhotos[index].label)
                }

                if skipRequested {
                    group.cancelAll()
                    break
                }

                startNext()
            }
        }

        return displayPhotos
    }
}
