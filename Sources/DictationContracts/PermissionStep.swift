/// One explicit action per gesture. An asynchronous prompt cannot tell us
/// whether the user chose to visit System Settings.
public enum PermissionStep: Equatable, Sendable {
    case allowed, request, openSettings

    public static func accessibility(trusted: Bool, requested: Bool) -> Self {
        if trusted { return .allowed }
        return requested ? .openSettings : .request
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
        }
    }
}
