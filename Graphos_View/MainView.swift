//
//  MainView.swift
//  Graphos_UI
//
//  Created by Potatostore on 7/3/26.
//

import SwiftUI
import SwiftData

struct MainView: View {
    @StateObject var mainViewModel: MainViewModel = MainViewModel()
    @Environment(\.scenePhase) private var scenePhase

    static let modelContainer: ModelContainer = {
        do {
            return try ModelContainer(for: Label.self, SearchLog.self, PhotoEmbedding.self)
        } catch {
            fatalError("데이터베이스를 열 수 없습니다: \(error)")
        }
    }()

    var body: some View {
        ZStack {
            switch mainViewModel.appStatus {
            case .loading:
                LoadingView()
                    .transition(.opacity)

            case .idle:
                IdleView()
                    .transition(.opacity)

            case .labelEditing:
                LabelEditingView()
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.28), value: mainViewModel.appStatus)
        .environmentObject(mainViewModel)
        .onChange(of: scenePhase) { _, newPhase in
            Task { @MainActor in
                await mainViewModel.handleScenePhaseChange(newPhase)
            }
        }
    }
}

#Preview {
    MainView().environmentObject(MainViewModel())
}
