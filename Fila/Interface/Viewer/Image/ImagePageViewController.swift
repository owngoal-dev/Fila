import FilaBackendUI
import FilaFormats
import FilaMedia
import FilaProtocol
import ImageIO
import SnapKit
import Then
import UIKit

final class ImagePageViewController: UIViewController {
    let index: Int
    let name: String
    private(set) var details: FileDetails?
    private(set) var metadata: [(String, String)] = []
    var onSettled: ((ImagePageViewController) -> Void)?

    private enum Source {
        case opened(DescriptorFile)
        case path(String)
    }

    private let source: Source
    private var loadTask: Task<Void, Never>?
    private let scrollView = UIScrollView()
    private let imageView = UIImageView()

    init(index: Int, details: FileDetails, file: DescriptorFile) {
        self.index = index
        self.details = details
        name = URL(fileURLWithPath: details.path).lastPathComponent
        source = .opened(file)
        super.init(nibName: nil, bundle: nil)
    }

    init(index: Int, path: String) {
        self.index = index
        name = URL(fileURLWithPath: path).lastPathComponent
        source = .path(path)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

    deinit { loadTask?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        scrollView.do {
            $0.delegate = self
            $0.minimumZoomScale = 1
            $0.maximumZoomScale = 12
            $0.showsHorizontalScrollIndicator = false
            $0.showsVerticalScrollIndicator = false
            $0.contentInsetAdjustmentBehavior = .never
        }
        imageView.do {
            $0.contentMode = .scaleAspectFit
            $0.frame = view.bounds
            $0.isUserInteractionEnabled = true
        }
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(toggleZoom(_:))).then {
            $0.numberOfTapsRequired = 2
        }
        imageView.addGestureRecognizer(doubleTap)
        scrollView.addSubview(imageView)
        view.addSubview(scrollView)
        scrollView.snp.makeConstraints { $0.edges.equalToSuperview() }
        load()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard imageView.bounds.size != scrollView.bounds.size else { return }
        scrollView.setZoomScale(scrollView.minimumZoomScale, animated: false)
        imageView.frame = CGRect(origin: .zero, size: scrollView.bounds.size)
        scrollView.contentSize = scrollView.bounds.size
    }

    func resetZoom() {
        scrollView.setZoomScale(scrollView.minimumZoomScale, animated: false)
    }

    private func load() {
        switch source {
        case let .opened(file):
            guard let details else { return }
            do { try show(Self.decode(file, details: details)) } catch { show(failure: error) }
        case let .path(path):
            loadTask = Task { [weak self] in
                var found: FileDetails?
                do {
                    let session = FileSession.shared
                    let details = try await session.perform(retryOnDisconnect: true) { try await $0.details(of: path) }
                    found = details
                    let file = try await session.perform(retryOnDisconnect: true) { try await DescriptorFile.open(path, link: $0) }
                    let worker = Task.detached(priority: .userInitiated) { try Self.decode(file, details: details) }
                    let decoded = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                    guard let self, !Task.isCancelled else { return }
                    self.details = details
                    show(decoded)
                } catch {
                    guard let self, !Task.isCancelled else { return }
                    details = found
                    show(failure: error)
                }
            }
        }
    }

    private nonisolated static func decode(_ file: DescriptorFile, details: FileDetails) throws -> (image: CGImage, metadata: [(String, String)]) {
        defer { file.close() }
        try Task.checkCancellation()
        let data = try file.readAll(limit: PreviewLimits.fileByteCount)
        try Task.checkCancellation()
        guard let raster = try ImagePreview.decode(data: data) else {
            throw ViewerFailure.unsupportedContent(
                String(localized: "This image format is not supported. Open it as Hex to see its contents."),
            )
        }
        return (raster, describe(data, details: details))
    }

    private func show(_ decoded: (image: CGImage, metadata: [(String, String)])) {
        imageView.image = UIImage(cgImage: decoded.image)
        imageView.isAccessibilityElement = true
        imageView.accessibilityLabel = name
        imageView.accessibilityTraits = .image
        metadata = decoded.metadata
        onSettled?(self)
    }

    private func show(failure: Error) {
        showCenteredFailure(failure)
        onSettled?(self)
    }

    @objc private func toggleZoom(_ gesture: UITapGestureRecognizer) {
        if scrollView.zoomScale > scrollView.minimumZoomScale {
            scrollView.setZoomScale(scrollView.minimumZoomScale, animated: true)
        } else {
            let point = gesture.location(in: imageView)
            let size = CGSize(width: scrollView.bounds.width / 4, height: scrollView.bounds.height / 4)
            scrollView.zoom(to: CGRect(origin: CGPoint(x: point.x - size.width / 2, y: point.y - size.height / 2), size: size), animated: true)
        }
    }

    private nonisolated static func describe(_ data: Data, details: FileDetails) -> [(String, String)] {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return [] }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let dimensions = (props[kCGImagePropertyPixelWidth] as? Int).flatMap { w in
            (props[kCGImagePropertyPixelHeight] as? Int).map { "\(w) × \($0)" }
        }
        let frameCount = CGImageSourceGetCount(source)
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let rows: [(String, String?)] = [
            (String(localized: "Dimensions"), dimensions),
            (String(localized: "Type"), CGImageSourceGetType(source).map { $0 as String }),
            (String(localized: "Bit Depth"), (props[kCGImagePropertyDepth] as? Int).map(String.init)),
            (String(localized: "Color Model"), props[kCGImagePropertyColorModel] as? String),
            (String(localized: "Color Profile"), props[kCGImagePropertyProfileName] as? String),
            (String(localized: "Frames"), frameCount > 1 ? String(frameCount) : nil),
            (String(localized: "File Size"), FilePresentation.byteLabel(details.node.size)),
            (String(localized: "Taken"), exif?[kCGImagePropertyExifDateTimeOriginal].map { "\($0)" }),
            (String(localized: "Lens"), exif?[kCGImagePropertyExifLensModel].map { "\($0)" }),
            (String(localized: "Aperture"), exif?[kCGImagePropertyExifFNumber].map { "\($0)" }),
            (String(localized: "Exposure"), exif?[kCGImagePropertyExifExposureTime].map { "\($0)" }),
            (String(localized: "Focal Length"), exif?[kCGImagePropertyExifFocalLength].map { "\($0)" }),
            (String(localized: "ISO"), (exif?[kCGImagePropertyExifISOSpeedRatings] as? [Any])?.first.map { "\($0)" }),
            (String(localized: "Camera Make"), tiff?[kCGImagePropertyTIFFMake].map { "\($0)" }),
            (String(localized: "Camera Model"), tiff?[kCGImagePropertyTIFFModel].map { "\($0)" }),
            (String(localized: "Location"), props[kCGImagePropertyGPSDictionary] != nil ? String(localized: "Present in this file") : nil),
        ]
        return rows.compactMap { label, value in value.map { (label, $0) } }
    }
}

extension ImagePageViewController: UIScrollViewDelegate {
    func viewForZooming(in _: UIScrollView) -> UIView? { imageView }
}
