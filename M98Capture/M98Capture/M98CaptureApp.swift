import SwiftUI

@main
struct M98CaptureApp: App {
    @StateObject private var glasses = GlassesController()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(glasses)
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var glasses: GlassesController

    var body: some View {
        TabView {
            ContentView()
                .tabItem {
                    Label("Очки", systemImage: "eyeglasses")
                }
            ChatView()
                .tabItem {
                    Label("Чат", systemImage: "bubble.left.and.bubble.right")
                }
        }
    }
}
