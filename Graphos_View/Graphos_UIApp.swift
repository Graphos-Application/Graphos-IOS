//
//  Graphos_UIApp.swift
//  Graphos_UI
//
//  Created by Potatostore on 7/4/26.
//

import SwiftUI

@main
struct Graphos_UIApp: App {
    init() {
        BackgroundIndexingCoordinator.shared.registerBackgroundTasks()
    }

    var body: some Scene {
        WindowGroup {
            MainView()
        }
    }
}
