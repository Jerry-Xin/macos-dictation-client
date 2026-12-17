import DictationContracts
import Foundation

/// Inputs of the model-service choice (Mac design 4.2).
public struct RouteInputs: Sendable, Equatable {
    public var signedIn: Bool
    /// Any provider has a saved key ("configured" covers the selected and the other providers).
    public var hasAnyKey: Bool
    public var route: ServiceRoute
    public var chosenByUser: Bool

    public init(signedIn: Bool, hasAnyKey: Bool, route: ServiceRoute, chosenByUser: Bool) {
        self.signedIn = signedIn
        self.hasAnyKey = hasAnyKey
        self.route = route
        self.chosenByUser = chosenByUser
    }
}

public enum RouteEvent: Sendable, Equatable {
    case signedIn
    case signedOut
    /// `session_revoked` or `account_disabled`: handled like signing out.
    case sessionEnded
    /// A key was removed. `wasSelected` = it belonged to `settings.provider`; `remainingKeys` = any key left.
    case keyRemoved(wasSelected: Bool)
    case userChose(ServiceRoute)
}

public enum RouteNotice: String, Sendable, Equatable {
    /// "Signed in. You are still using your own key; switch to HeyType Cloud in Model Service."
    case stillUsingOwnKey
    /// "Switched to HeyType Cloud."
    case switchedToCloud
    /// Signed out while on the cloud and no key is configured.
    case notConfigured

    public func text(_ language: InterfaceLanguage) -> String {
        switch self {
        case .stillUsingOwnKey:
            language.text("已登录。你仍在使用自己的 Key，可在 模型服务 中切换到 HeyType 云端。",
                          "Signed in. You're still using your own key. Switch to HeyType Cloud in Model Service.")
        case .switchedToCloud:
            language.text("已改用 HeyType 云端。", "Switched to HeyType Cloud.")
        case .notConfigured:
            language.text("尚未配置模型服务。请保存 API Key 或重新登录 HeyType。",
                          "No model service is set up. Save an API key or sign in to HeyType again.")
        }
    }
}

public struct RouteDecision: Sendable, Equatable {
    public var route: ServiceRoute
    public var chosenByUser: Bool
    public var notice: RouteNotice?
}

public enum ServiceRouting {
    /// Pure rule table; every row of the design table has a unit test.
    public static func next(_ s: RouteInputs, _ event: RouteEvent) -> RouteDecision {
        switch event {
        case .signedIn:
            if s.chosenByUser { return RouteDecision(route: s.route, chosenByUser: true, notice: nil) }
            if s.hasAnyKey {
                return RouteDecision(route: .byok, chosenByUser: false, notice: .stillUsingOwnKey)
            }
            return RouteDecision(route: .cloud, chosenByUser: false, notice: nil)
        case .userChose(let route):
            return RouteDecision(route: route, chosenByUser: true, notice: nil)
        case .keyRemoved(let wasSelected):
            guard s.signedIn, s.route == .byok, wasSelected else {
                return RouteDecision(route: s.route, chosenByUser: s.chosenByUser, notice: nil)
            }
            return RouteDecision(route: .cloud, chosenByUser: s.chosenByUser, notice: .switchedToCloud)
        case .signedOut, .sessionEnded:
            guard s.route == .cloud else { return RouteDecision(route: s.route, chosenByUser: s.chosenByUser, notice: nil) }
            return RouteDecision(route: .byok, chosenByUser: s.chosenByUser, notice: s.hasAnyKey ? nil : .notConfigured)
        }
    }

    /// Applies a decision to the device settings.
    public static func apply(_ decision: RouteDecision, to settings: inout DictationSettings) {
        settings.serviceRoute = decision.route
        settings.routeChosenByUser = decision.chosenByUser
    }

    public static func inputs(_ settings: DictationSettings, signedIn: Bool, hasAnyKey: Bool) -> RouteInputs {
        RouteInputs(signedIn: signedIn, hasAnyKey: hasAnyKey, route: settings.serviceRoute,
                    chosenByUser: settings.routeChosenByUser)
    }
}

/// The credential and provider a request runs with.
public struct ResolvedService: Sendable {
    public let provider: any SpeechProvider
    /// The user's own key, or a HeyType access token.
    public let credential: String
    public let route: ServiceRoute

    public init(provider: any SpeechProvider, credential: String, route: ServiceRoute) {
        self.provider = provider
        self.credential = credential
        self.route = route
    }
}
