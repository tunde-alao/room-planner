import SwiftUI

@main
struct RoomPlannerApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

/// Simple three-step flow: Home → Review → Studio.
struct ContentView: View {
    enum Screen {
        case home
        case review
        case studio
    }

    @State private var screen: Screen = .home
    @State private var input: DesignInput?
    @State private var studio = DesignStudio()

    var body: some View {
        Group {
            switch screen {
            case .home:
                HomeView { newInput in
                    input = newInput
                    screen = .review
                }
            case .review:
                if let binding = Binding($input) {
                    ReviewView(input: binding,
                               onUpload: {
                                   studio.start(binding.wrappedValue)
                                   screen = .studio
                               },
                               onBack: { reset() })
                }
            case .studio:
                StudioView(studio: studio, onStartOver: { reset() })
            }
        }
        .animation(.default, value: screen)
        #if DEBUG
        .onAppear {
            if ProcessInfo.processInfo.arguments.contains("-demo") {
                studio.loadDemo()
                screen = .studio
            }
        }
        #endif
    }

    private func reset() {
        studio.cancel()
        input = nil
        screen = .home
    }
}
