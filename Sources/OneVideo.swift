import AppKit
import SwiftUI

@MainActor
final class Lifecycle: NSObject, NSApplicationDelegate {
    weak var editor: Editor?
    var pending: [URL] = []
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let editor, editor.exporting else { return .terminateNow }
        editor.afterExport = { sender.reply(toApplicationShouldTerminate: true) }
        editor.cancelExport()
        return .terminateLater
    }
    func applicationWillTerminate(_ notification: Notification) {
        try? FileManager.default.removeItem(at: LibraryFile.folder)
    }
    func application(_ application: NSApplication, open urls: [URL]) {
        if let editor { editor.add(urls) } else { pending += urls }
    }
    func connect(_ model: Editor) {
        editor = model
        if !pending.isEmpty {
            model.add(pending)
            pending = []
        }
    }
}

@main struct OneVideo: App {
    @NSApplicationDelegateAdaptor(Lifecycle.self) var lifecycle
    @StateObject private var model = Editor()
    var body: some Scene {
        Window("OneVideo", id: "editor") {
            Workspace(model: model)
                .onAppear { lifecycle.connect(model) }
                .onExitCommand {
                    if model.exporting {
                        model.cancelExport()
                    } else if model.loading {
                        model.cancelLoad()
                    } else {
                        model.preview.pause()
                    }
                }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1120, height: 805)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("加入檔案…") { model.choose() }.keyboardShortcut("o").disabled(model.busy)
                Button("加入背景音樂…") { model.chooseMusic() }.keyboardShortcut("m", modifiers: [.command, .shift]).disabled(
                    model.busy)
                Button("匯出影片…") { model.save() }.keyboardShortcut("e").disabled(model.busy || model.items.isEmpty)
            }
            CommandMenu("時間軸") {
                Button("上一項") { model.go(-1) }.keyboardShortcut(.leftArrow, modifiers: [.command])
                Button("下一項") { model.go(1) }.keyboardShortcut(.rightArrow, modifiers: [.command])
                Divider()
                Button("移除所選素材") { if let id = model.selected { model.remove(id) } }.keyboardShortcut(
                    .delete, modifiers: .command)
                Button("清空時間軸…") { model.showClear = true }.disabled(model.items.isEmpty || model.busy)
            }
        }
    }
}
