import SwiftUI

@main
struct FipsVNCiOSApp: App {
    @StateObject private var macs = SavedMacs()
    @StateObject private var session = Session()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            MacsView()
                .environmentObject(macs)
                .environmentObject(session)
                .preferredColorScheme(.dark)
                .fullScreenCover(isPresented: Binding(get: { session.framebuffer != nil },
                                                      set: { if !$0 { session.disconnect() } })) {
                    RemoteScreen().environmentObject(session).preferredColorScheme(.dark)
                }
                // Phone lock sends the app to the background too.
                .onChange(of: scenePhase) { _, p in
                    if p == .background { session.setActive(false) }
                    if p == .active { session.setActive(true) }
                }
                .task { DemoSeed.applyIfAsked(macs: macs, session: session) }
        }
    }
}
