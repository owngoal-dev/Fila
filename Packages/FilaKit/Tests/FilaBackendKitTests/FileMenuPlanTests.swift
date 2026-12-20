import FilaBackendKit
import Testing

@Suite("Unified file menu planning")
struct FileMenuPlanTests {
    private static func assertGlobalInvariants(_ plan: FileMenuPlan) {
        #expect(plan.maxSubmenuDepth <= 1)
        #expect(!plan.groups.contains { $0.actions.isEmpty })
        let actions = plan.allActions
        #expect(Set(actions).count == actions.count)
        let destructiveIndices = plan.groups.enumerated().compactMap { index, group in
            group.actions.contains(where: \.isDestructive) ? index : nil
        }
        if let first = destructiveIndices.first {
            #expect(destructiveIndices == [plan.groups.count - 1])
            #expect(plan.groups[first].actions.allSatisfy { $0.isDestructive })
        }
    }

    @Test
    func `All planned menus obey single-level submenu depth, uniqueness, and isolated trailing destructives`() {
        let plans: [FileMenuPlan] = [
            FileMenuPlanner.plan(
                subject: .item(.init(name: "notes.txt", isNavigable: false)),
                place: .browser,
            ),
            FileMenuPlanner.plan(
                subject: .item(.init(name: "Archive.zip", isNavigable: false, isArchive: true, canInstall: true)),
                place: .browser,
            ),
            FileMenuPlanner.plan(
                subject: .item(.init(name: "Documents", isNavigable: true, isSymbolicLink: true, canRun: true)),
                place: .search,
            ),
            FileMenuPlanner.plan(
                subject: .item(.init(name: "deleted.txt", isNavigable: false, isInTrash: true)),
                place: .browser,
            ),
            FileMenuPlanner.plan(subject: .selection(count: 3, isInTrash: false), place: .browser),
            FileMenuPlanner.plan(subject: .selection(count: 2, isInTrash: true), place: .browser),
            FileMenuPlanner.plan(
                subject: .browserPage(.init(isTrash: false, isCompact: false, hasRunningTasks: true, hasTrash: true)),
                place: .browser
            ),
            FileMenuPlanner.plan(
                subject: .browserPage(.init(isTrash: false, isCompact: false, hasRunningTasks: false, hasTrash: false)),
                place: .browser
            ),
            FileMenuPlanner.plan(
                subject: .browserPage(.init(isTrash: true, isCompact: true, hasRunningTasks: false)),
                place: .browser,
            ),
            FileMenuPlanner.plan(
                subject: .viewerPage(.init(name: "sample.caf", canRun: true, hasViewerExtras: true)),
                place: .viewer,
            ),
            FileMenuPlanner.plan(
                subject: .viewerPage(.init(name: "old.txt", isInTrash: true, hasViewerExtras: false)),
                place: .viewer,
            ),
            FileMenuPlanner.plan(subject: .favorite(name: "Docs", hasCustomName: true), place: .sidebar),
            FileMenuPlanner.plan(subject: .favorite(name: "etc", hasCustomName: false), place: .sidebar),
            FileMenuPlanner.plan(subject: .trashPlace(name: "Trash"), place: .sidebar),
        ]
        for plan in plans { Self.assertGlobalInvariants(plan) }
    }

    @Test
    func `Regular files and folders omit redundant Preview while archives keep it`() {
        let regular = FileMenuPlanner.plan(
            subject: .item(.init(name: "hello.txt", isNavigable: false)),
            place: .browser,
        )
        #expect(regular.outline == "«hello.txt» [select|properties] [copyMenu >|move|rename|compress] [openWith] [moveToTrash!]")

        let folder = FileMenuPlanner.plan(
            subject: .item(.init(name: "Documents", isNavigable: true)),
            place: .browser,
        )
        #expect(folder.outline == "«Documents» [openInNewTab] [select|properties] [copyMenu >|move|rename|compress] [openWith] [moveToTrash!]")

        let archive = FileMenuPlanner.plan(
            subject: .item(.init(name: "bundle.zip", isNavigable: false, isArchive: true)),
            place: .browser,
        )
        #expect(archive.outline == "«bundle.zip» [select|previewArchive|extract|properties] [copyMenu >|move|rename|compress] [openWith] [moveToTrash!]")
    }

    @Test
    func `Browser page menu puts creation first, avoids nested Go submenus, and puts Empty Trash last`() {
        let normal = FileMenuPlanner.plan(
            subject: .browserPage(.init(isTrash: false, isCompact: false, hasRunningTasks: true, hasTrash: true)),
            place: .browser
        )
        #expect(normal.outline == "[newMenu >] [select|favoriteToggle|openInNewTab] [layoutToggle|compactLayoutToggle|showsHiddenToggle|sortByMenu >] [goToPath|tasks|settings] [emptyTrash!]")

        let sandboxed = FileMenuPlanner.plan(
            subject: .browserPage(.init(isTrash: false, isCompact: false, hasRunningTasks: false, hasTrash: false)),
            place: .browser
        )
        #expect(sandboxed.outline == "[newMenu >] [select|favoriteToggle|openInNewTab] [layoutToggle|compactLayoutToggle|showsHiddenToggle|sortByMenu >] [goToPath|settings]")

        let trash = FileMenuPlanner.plan(
            subject: .browserPage(.init(isTrash: true, isCompact: true, hasRunningTasks: false)),
            place: .browser,
        )
        #expect(trash.outline == "[select|favoriteToggle|openInNewTab] [layoutToggle|compactLayoutToggle|showsHiddenToggle|sortByMenu >] [settings] [emptyTrash!]")
    }

    @Test
    func `Viewer menu flattens File Actions so Copy and Run stay one level deep and delete sits last`() {
        let viewer = FileMenuPlanner.plan(
            subject: .viewerPage(.init(name: "tool", canRun: true, hasViewerExtras: true)),
            place: .viewer,
        )
        #expect(viewer.outline == "[viewerExtras|openAsMenu >|properties] [copyMenu >|move|rename|compress] [openWith|runMenu >] [settings] [moveToTrash!]")
        #expect(viewer.maxSubmenuDepth == 1)
    }

    @Test
    func `Sidebar favorite menu includes title, Open in New Tab, conditional Reset Name, and trailing Remove`() {
        let custom = FileMenuPlanner.plan(subject: .favorite(name: "Work", hasCustomName: true), place: .sidebar)
        #expect(custom.outline == "«Work» [openInNewTab] [rename|resetFavoriteName] [removeFavorite!]")

        let plain = FileMenuPlanner.plan(subject: .favorite(name: "Documents", hasCustomName: false), place: .sidebar)
        #expect(plain.outline == "«Documents» [openInNewTab] [rename] [removeFavorite!]")

        let trash = FileMenuPlanner.plan(subject: .trashPlace(name: "Trash"), place: .sidebar)
        #expect(trash.outline == "«Trash» [openInNewTab] [emptyTrash!]")
    }
}
