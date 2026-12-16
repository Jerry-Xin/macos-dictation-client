/// Only run these actions on an explicit user gesture. Checking trust during
/// a refresh must never prompt the user or navigate to System Settings.
public enum PermissionStep: Equatable, Sendable {
    case allowed, request, openSettings, requestAndOpenSettings

    public static func accessibility(trusted: Bool, requested: Bool) -> Self {
        if trusted { return .allowed }
        // A prior request does not imply HeyType is still listed in Accessibility.
        return requested ? .requestAndOpenSettings : .request
    }

    public static func microphone(authorized: Bool, undetermined: Bool) -> Self {
        if authorized { return .allowed }
        return undetermined ? .request : .openSettings
    }

    @MainActor public func perform(request: () -> Void, openSettings: () -> Void) {
        switch self {
        case .allowed: break
        case .request: request()
        case .openSettings: openSettings()
        case .requestAndOpenSettings:
            request()
            openSettings()
        }
    }
}
