import Foundation

/// Stable action identifiers shared across Fila's file, viewer, sidebar, and page menus.
public enum FileMenuActionID: String, CaseIterable, Hashable, Sendable {
    /// Creation (top of page menus)
    case newMenu
    // Navigation & opening
    case openInNewTab
    case revealInFolder
    case showOriginal
    case previewArchive
    // Inspection & selection
    case select
    case favoriteToggle
    case viewerExtras
    case openAsMenu
    case properties
    // View & navigation tools
    case layoutToggle
    case compactLayoutToggle
    case showsHiddenToggle
    case sortByMenu
    case goToPath
    // Editing & organization
    case copyMenu
    case copySelection
    case move
    case rename
    case compress
    case extract
    case putBack
    case resetFavoriteName
    // Sharing & execution
    case openWith
    case runMenu
    case install
    // Global tools
    case tasks
    case settings
    // Destructive (always isolated in the final group)
    case moveToTrash
    case deletePermanently
    case emptyTrash
    case removeFavorite

    public var isDestructive: Bool {
        switch self {
        case .moveToTrash, .deletePermanently, .emptyTrash, .removeFavorite:
            true
        default:
            false
        }
    }

    /// Number of submenu levels inside this action (0 = plain action, 1 = single-level submenu).
    public var submenuDepth: Int {
        switch self {
        case .newMenu, .sortByMenu, .openAsMenu, .copyMenu, .runMenu:
            1
        default:
            0
        }
    }

    public var outlineToken: String {
        let base = rawValue
        let submenu = submenuDepth > 0 ? " >" : ""
        let destructive = isDestructive ? "!" : ""
        return base + submenu + destructive
    }
}

public enum FileMenuPlace: Hashable, Sendable {
    case browser
    case search
    case viewer
    case sidebar
}

public enum FileMenuSubject: Hashable, Sendable {
    case item(Item)
    case selection(count: Int, isInTrash: Bool)
    case browserPage(BrowserPage)
    case viewerPage(ViewerPage)
    case favorite(name: String, hasCustomName: Bool)
    case trashPlace(name: String)

    public struct Item: Hashable, Sendable {
        public var name: String
        public var isNavigable: Bool
        public var isSymbolicLink: Bool
        public var isArchive: Bool
        public var isShareable: Bool
        public var canRun: Bool
        public var canInstall: Bool
        public var isInTrash: Bool
        public var allowsSelect: Bool
        public var offersExtraction: Bool
        public var usesTrash: Bool

        public init(
            name: String,
            isNavigable: Bool,
            isSymbolicLink: Bool = false,
            isArchive: Bool = false,
            isShareable: Bool = true,
            canRun: Bool = false,
            canInstall: Bool = false,
            isInTrash: Bool = false,
            allowsSelect: Bool = true,
            offersExtraction: Bool = true,
            usesTrash: Bool = true,
        ) {
            self.name = name
            self.isNavigable = isNavigable
            self.isSymbolicLink = isSymbolicLink
            self.isArchive = isArchive
            self.isShareable = isShareable
            self.canRun = canRun
            self.canInstall = canInstall
            self.isInTrash = isInTrash
            self.allowsSelect = allowsSelect
            self.offersExtraction = offersExtraction
            self.usesTrash = usesTrash
        }
    }

    public struct BrowserPage: Hashable, Sendable {
        public var isTrash: Bool
        public var isCompact: Bool
        public var hasRunningTasks: Bool
        public var hasTrash: Bool

        public init(isTrash: Bool, isCompact: Bool, hasRunningTasks: Bool, hasTrash: Bool = true) {
            self.isTrash = isTrash
            self.isCompact = isCompact
            self.hasRunningTasks = hasRunningTasks
            self.hasTrash = hasTrash
        }
    }

    public struct ViewerPage: Hashable, Sendable {
        public var name: String
        public var isArchive: Bool
        public var isArchiveViewer: Bool
        public var isShareable: Bool
        public var canRun: Bool
        public var canInstall: Bool
        public var isInTrash: Bool
        public var hasViewerExtras: Bool
        public var usesTrash: Bool

        public init(
            name: String,
            isArchive: Bool = false,
            isArchiveViewer: Bool = false,
            isShareable: Bool = true,
            canRun: Bool = false,
            canInstall: Bool = false,
            isInTrash: Bool = false,
            hasViewerExtras: Bool = false,
            usesTrash: Bool = true,
        ) {
            self.name = name
            self.isArchive = isArchive
            self.isArchiveViewer = isArchiveViewer
            self.isShareable = isShareable
            self.canRun = canRun
            self.canInstall = canInstall
            self.isInTrash = isInTrash
            self.hasViewerExtras = hasViewerExtras
            self.usesTrash = usesTrash
        }
    }
}

public struct FileMenuGroup: Equatable, Hashable, Sendable {
    public var actions: [FileMenuActionID]

    public init(_ actions: [FileMenuActionID]) {
        self.actions = actions
    }
}

public struct FileMenuPlan: Equatable, Hashable, Sendable {
    public var title: String?
    public var groups: [FileMenuGroup]

    public init(title: String? = nil, groups: [FileMenuGroup]) {
        self.title = title
        self.groups = groups.filter { !$0.actions.isEmpty }
    }

    public var allActions: [FileMenuActionID] {
        groups.flatMap(\.actions)
    }

    public var maxSubmenuDepth: Int {
        allActions.map(\.submenuDepth).max() ?? 0
    }

    public var outline: String {
        let prefix = title.map { "«\($0)» " } ?? ""
        let body = groups.map { "[" + $0.actions.map(\.outlineToken).joined(separator: "|") + "]" }.joined(separator: " ")
        return prefix + body
    }
}

public enum FileMenuPlanner {
    public static func plan(subject: FileMenuSubject, place: FileMenuPlace) -> FileMenuPlan {
        switch subject {
        case let .item(item):
            planItem(item, place: place)
        case let .selection(count, isInTrash):
            planSelection(count: count, isInTrash: isInTrash)
        case let .browserPage(page):
            planBrowserPage(page)
        case let .viewerPage(viewer):
            planViewerPage(viewer)
        case let .favorite(name, hasCustomName):
            planFavorite(name: name, hasCustomName: hasCustomName)
        case let .trashPlace(name):
            FileMenuPlan(title: name, groups: [
                FileMenuGroup([.openInNewTab]),
                FileMenuGroup([.emptyTrash]),
            ])
        }
    }

    private static func planItem(_ item: FileMenuSubject.Item, place: FileMenuPlace) -> FileMenuPlan {
        if item.isInTrash {
            var primary: [FileMenuActionID] = []
            if place == .search { primary.append(.revealInFolder) }
            primary.append(.putBack)
            primary.append(.properties)
            return FileMenuPlan(
                title: item.name,
                groups: [
                    FileMenuGroup(primary),
                    FileMenuGroup([.deletePermanently]),
                ],
            )
        }

        var navigation: [FileMenuActionID] = []
        if place == .search { navigation.append(.revealInFolder) }
        if item.isNavigable { navigation.append(.openInNewTab) }
        if item.isSymbolicLink { navigation.append(.showOriginal) }

        var inspection: [FileMenuActionID] = []
        if place == .browser, item.allowsSelect { inspection.append(.select) }
        // Tapping an archive extracts it directly, so Preview stays available to inspect its contents without extracting.
        if item.isArchive, !item.isNavigable {
            inspection.append(.previewArchive)
            if item.offersExtraction { inspection.append(.extract) }
        }
        inspection.append(.properties)

        let editing: [FileMenuActionID] = [.copyMenu, .move, .rename, .compress]

        var opening: [FileMenuActionID] = []
        if item.isShareable { opening.append(.openWith) }
        if item.canRun { opening.append(.runMenu) }
        if item.canInstall { opening.append(.install) }

        let delete: FileMenuActionID = item.usesTrash ? .moveToTrash : .deletePermanently

        return FileMenuPlan(
            title: item.name,
            groups: [
                FileMenuGroup(navigation),
                FileMenuGroup(inspection),
                FileMenuGroup(editing),
                FileMenuGroup(opening),
                FileMenuGroup([delete]),
            ],
        )
    }

    private static func planSelection(count: Int, isInTrash: Bool) -> FileMenuPlan {
        guard count > 0 else { return FileMenuPlan(groups: []) }
        if isInTrash {
            return FileMenuPlan(
                title: "\(count)",
                groups: [
                    FileMenuGroup([.putBack]),
                    FileMenuGroup([.deletePermanently]),
                ],
            )
        }
        return FileMenuPlan(
            title: "\(count)",
            groups: [
                FileMenuGroup([.copySelection, .move, .compress]),
                FileMenuGroup([.moveToTrash]),
            ],
        )
    }

    private static func planBrowserPage(_ page: FileMenuSubject.BrowserPage) -> FileMenuPlan {
        var creation: [FileMenuActionID] = []
        if !page.isTrash { creation.append(.newMenu) }

        let folderActions: [FileMenuActionID] = [.select, .favoriteToggle, .openInNewTab]
        let display: [FileMenuActionID] = [.layoutToggle, .compactLayoutToggle, .showsHiddenToggle, .sortByMenu]

        var tools: [FileMenuActionID] = []
        if !page.isCompact { tools.append(.goToPath) }
        if page.hasRunningTasks { tools.append(.tasks) }
        tools.append(.settings)

        let destructive: [FileMenuActionID] = (page.isTrash || page.hasTrash) ? [.emptyTrash] : []

        return FileMenuPlan(groups: [
            FileMenuGroup(creation),
            FileMenuGroup(folderActions),
            FileMenuGroup(display),
            FileMenuGroup(tools),
            FileMenuGroup(destructive),
        ])
    }

    private static func planViewerPage(_ viewer: FileMenuSubject.ViewerPage) -> FileMenuPlan {
        if viewer.isInTrash {
            var inspection: [FileMenuActionID] = []
            if viewer.hasViewerExtras { inspection.append(.viewerExtras) }
            inspection.append(.openAsMenu)
            inspection.append(.properties)
            return FileMenuPlan(groups: [
                FileMenuGroup(inspection),
                FileMenuGroup([.putBack]),
                FileMenuGroup([.settings]),
                FileMenuGroup([.deletePermanently]),
            ])
        }

        var inspection: [FileMenuActionID] = []
        if viewer.hasViewerExtras { inspection.append(.viewerExtras) }
        inspection.append(.openAsMenu)
        if viewer.isArchive, !viewer.isArchiveViewer { inspection.append(.extract) }
        inspection.append(.properties)

        let editing: [FileMenuActionID] = [.copyMenu, .move, .rename, .compress]

        var opening: [FileMenuActionID] = []
        if viewer.isShareable { opening.append(.openWith) }
        if viewer.canRun { opening.append(.runMenu) }
        if viewer.canInstall { opening.append(.install) }

        let delete: FileMenuActionID = viewer.usesTrash ? .moveToTrash : .deletePermanently

        return FileMenuPlan(groups: [
            FileMenuGroup(inspection),
            FileMenuGroup(editing),
            FileMenuGroup(opening),
            FileMenuGroup([.settings]),
            FileMenuGroup([delete]),
        ])
    }

    private static func planFavorite(name: String, hasCustomName: Bool) -> FileMenuPlan {
        var editing: [FileMenuActionID] = [.rename]
        if hasCustomName { editing.append(.resetFavoriteName) }
        return FileMenuPlan(
            title: name,
            groups: [
                FileMenuGroup([.openInNewTab]),
                FileMenuGroup(editing),
                FileMenuGroup([.removeFavorite]),
            ],
        )
    }
}
