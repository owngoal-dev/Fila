import FilaBackendUI
import FilaProtocol
import SnapKit
import UIKit

final class ImageViewerViewController: TabContentViewController {
    private let gallery: ImageGallery?
    private lazy var pages = UIPageViewController(
        transitionStyle: .scroll,
        navigationOrientation: .horizontal,
        options: [.interPageSpacing: FilaUI.Spacing.large],
    )
    private var current: ImagePageViewController
    private var made: [Int: ImagePageViewController] = [:]

    init(details: FileDetails, file: DescriptorFile, gallery: ImageGallery?) {
        self.gallery = gallery
        current = ImagePageViewController(index: gallery?.index ?? 0, details: details, file: file)
        made[current.index] = current
        super.init(nibName: nil, bundle: nil)
        title = current.name
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        // Host a lone image directly so an empty pager does not steal the navigation back-swipe.
        if gallery != nil {
            pages.dataSource = self
            pages.delegate = self
            embedViewerChild(pages, safeAreaVertical: true)
            current.loadViewIfNeeded()
            pages.setViewControllers([current], direction: .forward, animated: false)
        } else {
            embedViewerChild(current, safeAreaVertical: true)
            current.loadViewIfNeeded()
        }

        viewerContainer?.childMenuElements = [UIAction(
            title: String(localized: "Image Info"),
            image: UIImage(systemName: "info.circle"),
        ) { [weak self] _ in
            guard let self else { return }
            let controller = KeyValueListViewController(title: String(localized: "Image Info"), rows: current.metadata)
            presentAsSheet(UINavigationController(rootViewController: controller))
        }]
        viewerContainer?.refreshBarItems()
    }

    private func page(at index: Int) -> ImagePageViewController? {
        guard let gallery, gallery.names.indices.contains(index) else { return nil }
        if let page = made[index] { return page }
        let page = ImagePageViewController(index: index, path: gallery.path(at: index))
        page.onSettled = { [weak self] page in
            guard let self, page === current else { return }
            follow(page)
        }
        made[index] = page
        return page
    }

    private func follow(_ page: ImagePageViewController) {
        current = page
        made = made.filter { abs($0.key - page.index) <= 1 }
        title = page.name
        viewerContainer?.follow(page.details, galleryIndex: page.index)
    }
}

extension ImageViewerViewController: UIPageViewControllerDataSource, UIPageViewControllerDelegate {
    func pageViewController(_: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? {
        (viewController as? ImagePageViewController).flatMap { page(at: $0.index - 1) }
    }

    func pageViewController(_: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? {
        (viewController as? ImagePageViewController).flatMap { page(at: $0.index + 1) }
    }

    func pageViewController(
        _: UIPageViewController,
        didFinishAnimating _: Bool,
        previousViewControllers: [UIViewController],
        transitionCompleted completed: Bool,
    ) {
        guard completed, let page = pages.viewControllers?.first as? ImagePageViewController, page !== current else { return }
        previousViewControllers.forEach { ($0 as? ImagePageViewController)?.resetZoom() }
        follow(page)
    }
}
