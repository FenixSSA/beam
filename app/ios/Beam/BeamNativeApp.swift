// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import UIKit

enum BeamAppearance: String, CaseIterable, Identifiable {
    case system, light, dark

    static let preferenceKey = "BeamAppearance"
    var id: Self { self }

    var interfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .system: return .unspecified
        case .light: return .light
        case .dark: return .dark
        }
    }

    var title: String {
        switch self {
        case .system: return NSLocalizedString("System Appearance", value: "System", comment: "")
        case .light: return NSLocalizedString("Light Appearance", value: "Light", comment: "")
        case .dark: return NSLocalizedString("Dark Appearance", value: "Dark", comment: "")
        }
    }
}

@main
final class BeamNativeApp: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        UserDefaults.standard.register(defaults: [
            "HDMode": false, "MinDepth": 0.0, "MaxDepth": 0.0, "DepthConfidence": 1,
            "MeasuringUnits": 0, "MeasuringTextSize": 0.0
        ])
        return true
    }

    func application(_ application: UIApplication,
                     configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Beam Workspace", sessionRole: session.role)
        configuration.delegateClass = BeamWorkspaceScene.self
        return configuration
    }
}

final class BeamWorkspaceScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private static var didShowLaunchScreen = false
    private lazy var homePresentation = BeamHomePresentation(showsIntro: !Self.didShowLaunchScreen)

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        let appearance = UserDefaults.standard.string(forKey: BeamAppearance.preferenceKey)
            .flatMap(BeamAppearance.init(rawValue:)) ?? .system
        window.overrideUserInterfaceStyle = appearance.interfaceStyle
        window.rootViewController = BeamNativeWorkspaceController(homePresentation: homePresentation)
        Self.didShowLaunchScreen = true
        self.window = window
        window.makeKeyAndVisible()
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        if homePresentation.intro == .visible {
            #if DEBUG || BEAM_DIAGNOSTICS
            BeamScanTelemetry.shared?.mark("launch_screen_visible")
            #endif
            DispatchQueue.main.async { [weak self] in self?.homePresentation.revealHome() }
        }
        UIApplication.shared.isIdleTimerDisabled = true
        #if DEBUG || BEAM_DIAGNOSTICS
        BeamScanTelemetry.shared?.mark("scene_active", ["idle_timer_disabled": UIApplication.shared.isIdleTimerDisabled])
        #endif
    }

    func sceneWillResignActive(_ scene: UIScene) {
        UIApplication.shared.isIdleTimerDisabled = false
        #if DEBUG || BEAM_DIAGNOSTICS
        BeamScanTelemetry.shared?.mark("scene_inactive", ["idle_timer_disabled": UIApplication.shared.isIdleTimerDisabled])
        #endif
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        homePresentation.dismissIntro()
    }
}
