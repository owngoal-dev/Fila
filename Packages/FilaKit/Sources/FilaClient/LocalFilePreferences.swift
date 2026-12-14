import FilaBackendKit
import Foundation

/// Persisted raw values — keep stable when adding presets.
public enum LocalPreset: Int, CaseIterable, Codable, Sendable {
    case root = 0, bootstrap = 1, applications = 2, mobile = 3
    case pictures = 4, music = 5, inbox = 6, trash = 7
}

public struct LocalFilePreferences: Codable, Equatable, Sendable {
    public var files: FileBackendPreferences
    public var presetOrder: [LocalPreset]
    public var hiddenPresets: Set<LocalPreset>
    public var favoritesInstallRoot: String?

    public init(
        files: FileBackendPreferences = FileBackendPreferences(),
        presetOrder: [LocalPreset] = [],
        hiddenPresets: Set<LocalPreset> = [],
        favoritesInstallRoot: String? = nil,
    ) {
        self.files = files
        self.presetOrder = presetOrder
        self.hiddenPresets = hiddenPresets
        self.favoritesInstallRoot = favoritesInstallRoot
    }

    public var orderedPresets: [LocalPreset] {
        var seen = Set<LocalPreset>()
        return (presetOrder + LocalPreset.allCases).filter { seen.insert($0).inserted }
    }
}
