import SwiftUI
import UIKit

/// 方向控制（v1.3.4）：宽高双 regular（iPhone Duo 内屏 / iPad）放行
/// 全部方向；其余（普通 iPhone、Duo 外屏）继续锁竖屏，体验不变。
/// Info.plist 已声明横屏方向，最终以这里按 size class 返回的掩码为准。
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?)
        -> UIInterfaceOrientationMask {
        let traits = window?.traitCollection
        if traits?.horizontalSizeClass == .regular
            && traits?.verticalSizeClass == .regular {
            return .all
        }
        return .portrait
    }
}

@main
struct GetipaApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    init() {
        BackgroundRefresh.register()
    }

    var body: some Scene {
        WindowGroup {
            // 启动更新检查与自更新弹窗在 ContentView 的 task 中执行（每次启动一次）。
            ContentView()
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background {
                BackgroundRefresh.schedule()
            }
            if phase == .active {
                Task { await ShortcutCenterStore.shared.check() }
            }
        }
    }
}
