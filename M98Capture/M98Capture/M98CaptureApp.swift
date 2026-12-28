import SwiftUI

@main
struct M98CaptureApp: App {
    @StateObject private var glasses = GlassesController()
    @StateObject private var chat = ChatModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(glasses)
                .environmentObject(chat)
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var glasses: GlassesController
    @EnvironmentObject private var chat: ChatModel
    @State private var selectedTab = 0

    var body: some View {
        TabView(selection: $selectedTab) {
            ContentView(onOpenChat: { selectedTab = 1 })
                .tabItem {
                    Label("Очки", systemImage: "eyeglasses")
                }
                .tag(0)
            ChatView()
                .tabItem {
                    Label("Чат", systemImage: "bubble.left.and.bubble.right")
                }
                .tag(1)
        }
    }
}
