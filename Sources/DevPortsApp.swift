import SwiftUI

@main
struct DevPortsApp: App {
    @StateObject private var monitor = Monitor()

    var body: some Scene {
        MenuBarExtra {
            ContentView()
                .environmentObject(monitor)
        } label: {
            HStack(spacing: 2) {
                Image(systemName: monitor.menuIcon)
                Text(verbatim: monitor.menuCount)
            }
        }
        .menuBarExtraStyle(.window)
    }
}
