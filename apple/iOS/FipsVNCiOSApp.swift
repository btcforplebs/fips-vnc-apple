import SwiftUI

@main
struct FipsVNCiOSApp: App {
    @StateObject private var macs = SavedMacs()
    @StateObject private var session = Session()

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
                .task { DemoSeed.applyIfAsked(macs: macs, session: session) }
        }
    }
}
