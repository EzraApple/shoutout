import Foundation

enum MiniTrialConfiguration {
    /// A trial bundle names itself through CFBundleDisplayName (for example "ShoutOut Trial New Model").
    static var appName: String {
        guard isEnabled else { return "ShoutOut" }
        if let displayName = (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !displayName.isEmpty {
            return displayName
        }
        return "ShoutOut Mini Trial"
    }

    static var isEnabled: Bool {
        Bundle.main.object(forInfoDictionaryKey: "ShoutOutMiniTrial") as? Bool == true
    }
}
