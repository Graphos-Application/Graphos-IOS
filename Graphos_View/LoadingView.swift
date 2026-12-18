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
    @State private var isProcessing = false
    @State private var appleIntelligenceStatus: AppleIntelligenceStatus = .available
    @State private var showAppleIntelligenceAlert = false

    private let permissionManager: PermissionManager = PermissionManager()
    private let appleIntelligenceManager: AppleIntelligenceManager = AppleIntelligenceManager()

    private var isCoreMLActive: Bool {
        GraphosCoreMLModelProvider.shared.isAvailable
    }

    var body: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()

            VStack(spacing: 22) {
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
                             ? "네트워크 없이 기기 안에서 최신 사진부터 특징과 텍스트를 분석하고 있어요"
                             : "온디바이스에서 안전하게 사진을 분류하고 있어요")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }

                    if mainViewModel.totalPhotoCount > 0 {
                        VStack(spacing: 10) {
                            ProgressView(value: mainViewModel.indexingProgress)
                                .progressViewStyle(.linear)
                                .tint(.accentColor)
                                .frame(maxWidth: 260)

                            HStack(spacing: 6) {
                                Text("\(mainViewModel.indexedPhotoCount.formatted()) / \(mainViewModel.totalPhotoCount.formatted())장")
                                Text("·")
                                Text("\(Int(mainViewModel.indexingProgress * 100))%")
                            }
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                            .foregroundColor(.secondary)
                        }
                        .padding(.top, 2)
                    } else {
                        ProgressView()
                            .controlSize(.regular)
                    }

                    // 사전 안내 카드: 인덱싱 완료된 사진만 검색된다는 점과 백그라운드 유지 안내
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: "info.circle.fill")
                                .font(.subheadline)
                                .foregroundColor(.accentColor)
                            Text("검색 이용 안내")
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(.primary)
                        }

                        VStack(alignment: .leading, spacing: 5) {
                            SwiftUI.Label("AI 인덱싱이 완료된 사진만 검색 결과에 표시됩니다.", systemImage: "magnifyingglass")
                            SwiftUI.Label("최신 사진부터 분석되며, 최초 1회 완료 후엔 새 사진만 추가됩니다.", systemImage: "clock.arrow.circlepath")
                            SwiftUI.Label("지금 넘어가거나 앱을 백그라운드로 내려도 인덱싱은 계속 유지됩니다.", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .font(.caption)
                        .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: 320, alignment: .leading)
                    .padding(14)
                    .background(
                        Color(.secondarySystemBackground),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )
                    .padding(.top, 4)

                    Button {
                        // 인덱싱을 중단하지 않고 백그라운드로 유지한 채 즉시 보관함으로 진입
                        mainViewModel.appStatus = .idle
                    } label: {
                        Text("백그라운드에서 계속하고 바로 보기")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.primary)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 11)
                            .background(Color(.secondarySystemBackground), in: Capsule())
                    }
                    .padding(.top, 4)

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
            .padding(.horizontal, 28)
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
        .onChange(of: mainViewModel.isIndexingComplete) { _, completed in
            if completed, loadingStatus == .labeling {
                mainViewModel.appStatus = .idle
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
        let needsIndexing = await mainViewModel.prepareLibraryAndStartIndexing()
        // Round-5 수정: 소량 사진 인덱싱이 직전에 먼저 끝난 경우 .labeling 100% 정지 레이스 방지
        if needsIndexing && !mainViewModel.isIndexingComplete {
            loadingStatus = .labeling
        } else {
            mainViewModel.appStatus = .idle
        }
    }
}
