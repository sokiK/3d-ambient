//  AmbientApp.swift
//  メニューバー常駐アプリ。Chrome の音を仮想スピーカーで空間化して AirPods で鳴らす。
//  メニューバー：状態の確認と開始/停止など。細かい設定は「設定」ウィンドウ（SettingsView.swift）。

import SwiftUI
import Combine
import AppKit

@main
struct AmbientApp: App {
    @StateObject private var controller = SpatialController()

    init() {
        // 同じユーザーで 3D Ambient がすでに動いていたら、知らせて終了する（二重起動の防止）
        SingleInstance.exitIfAlreadyRunning()
    }

    var body: some Scene {
        MenuBarExtra {
            MenuPanel(controller: controller)
        } label: {
            controller.state.menuBarImage
        }
        .menuBarExtraStyle(.menu)   // macOS 標準のメニュー（カーソルを当てるとハイライトされる）

        Window("3D Ambient 設定", id: "settings") {
            SettingsView(controller: controller)
        }
        .defaultSize(width: 760, height: 560)
        .windowResizability(.contentMinSize)
    }
}

/// 二重起動の防止
/// 2 つ同時に動くと、どちらも Chrome の元の音をミュートして別々に鳴らそうとするため、音が出なくなる。
/// NSRunningApplication は自分のユーザーのアプリしか返さないので、ほかのユーザーの起動分は対象外
/// （ほかのユーザーの Chrome は ChromeAudioTap 側で対象から外している）。
enum SingleInstance {
    static func exitIfAlreadyRunning() {
        // テスト実行中（アプリがテストの土台として起動されたとき）は何もしない
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              let bundleID = Bundle.main.bundleIdentifier else { return }
        let me = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != me && !$0.isTerminated }
        guard !others.isEmpty else { return }

        NSApplication.shared.activate()   // メニューバーアプリなので、アラートを前面に出す
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "3D Ambient はすでに起動しています"
        alert.informativeText = "メニューバーの 3D Ambient のアイコンから操作してください。"
        alert.addButton(withTitle: "OK")
        alert.runModal()
        exit(0)
    }
}

/// アプリの情報（「このアプリについて」に表示）
enum AppInfo {
    static let name = "3D Ambient"
    static let summary = "3D AmbientはMacのChromeブラウザでAirPodsの空間オーディオ再生（ステレオを空間化）を使えるようにするアプリです。"
    static let githubURL = "https://github.com/sokiK/3d-ambient"
    static let guideURL = "https://portal-21.jp/go/3da-note"      // アプリの使い方＆カスタマイズ方法
    static let feedbackURL = "https://portal-21.jp/go/3da-x"      // フィードバック（開発者の X アカウント）
    static let license = "MIT License"

    /// バージョン表記（Xcode の Version と Build から自動で作る。例：0.1.0 (1)）
    static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "—"
        let build = info?["CFBundleVersion"] as? String ?? "—"
        return "\(short) (\(build))"
    }

    /// 標準の「このアプリについて」パネルを開く（バージョンは Xcode の Version / Build が自動で入る）
    static func showAboutPanel() {
        let credits = NSMutableAttributedString()
        let small = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        let center = NSMutableParagraphStyle()
        center.alignment = .center
        let base: [NSAttributedString.Key: Any] = [
            .font: small, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: center
        ]

        credits.append(NSAttributedString(string: summary + "\n\n", attributes: base))
        if let url = URL(string: githubURL) {
            var link = base
            link[.link] = url
            credits.append(NSAttributedString(string: githubURL, attributes: link))
            credits.append(NSAttributedString(string: "\n", attributes: base))
        }
        credits.append(NSAttributedString(string: license, attributes: base))
        
        NSApplication.shared.activate()
        NSApplication.shared.orderFrontStandardAboutPanel(options: [
            .applicationName: name,
            .credits: credits
        ])
    }
}

/// メニューバーのメニュー（設定項目は置かない）
/// 標準メニュー形式なので、文字だけの行は灰色の「表示専用」の行になる
struct MenuPanel: View {
    @ObservedObject var controller: SpatialController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(controller.status)

        Divider()

        Button(controller.isRunning ? "停止" : "開始") {
            controller.toggle()
        }
        .keyboardShortcut("s")

        Divider()

        Button("設定を開く…") {
            openWindow(id: "settings")
            NSApplication.shared.activate()   // メニューバーアプリなのでウィンドウを前面に出す
        }
        .keyboardShortcut(",")


        Divider()

        Button("\(AppInfo.name) を終了") {
            controller.stop()
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q")
    }
}
