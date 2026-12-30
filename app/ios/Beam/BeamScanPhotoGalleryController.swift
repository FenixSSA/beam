// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import CoreImage
import ImageIO
import UniformTypeIdentifiers
import QuartzCore
import UIKit

final class BeamScanPhotoGalleryController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegate {
    private let photos: ScanGalleryPhotos
    private let count: Int
    private let onClose: (() -> Void)?
    private let renderer = PhotoRenderer()
    private let thumbnailQueue = OperationQueue()
    private let thumbnails = NSCache<NSNumber, Thumbnail>()
    private lazy var grid = UICollectionView(frame: .zero, collectionViewLayout: Self.gridLayout())
    private var isShowingGrid = false
    private var returnPosition: Int?

    init(reader: BeamScanStore.Reader, onClose: (() -> Void)? = nil) {
        self.onClose = onClose
        photos = ScanGalleryPhotos(reader: reader)
        count = photos.count
        super.init(nibName: nil, bundle: nil)
        thumbnailQueue.maxConcurrentOperationCount = 1
        thumbnailQueue.qualityOfService = .userInitiated
        thumbnails.totalCostLimit = 24 * 1024 * 1024
        thumbnails.countLimit = 128
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Use init(reader:)") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        navigationItem.title = photoGalleryText("Scan Photos")
        navigationItem.backButtonTitle = photoGalleryText("Thumbnails")
        let close = UIBarButtonItem(title: photoGalleryText("Close"), style: .plain,
                                    target: self, action: #selector(closeGallery))
        close.accessibilityIdentifier = "beam.viewer.photos.close"
        navigationItem.leftBarButtonItem = close

        grid.accessibilityIdentifier = "beam.viewer.photos.grid"
        grid.backgroundColor = .systemBackground
        grid.contentInsetAdjustmentBehavior = .never
        grid.alwaysBounceVertical = true
        grid.isPrefetchingEnabled = false
        grid.remembersLastFocusedIndexPath = true
        grid.dataSource = self
        grid.delegate = self
        grid.register(ThumbnailCell.self, forCellWithReuseIdentifier: ThumbnailCell.reuseIdentifier)
        grid.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(grid)
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: safe.topAnchor),
            grid.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            grid.bottomAnchor.constraint(equalTo: safe.bottomAnchor),
        ])
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        isShowingGrid = true
        if let returnPosition {
            view.layoutIfNeeded()
            let path = IndexPath(item: returnPosition, section: 0)
            if let item = grid.layoutAttributesForItem(at: path), !grid.bounds.contains(item.center) {
                grid.scrollToItem(at: path, at: .centeredVertically, animated: false)
            }
        }
        for case let cell as ThumbnailCell in grid.visibleCells {
            if let path = grid.indexPath(for: cell) { loadThumbnail(for: cell, at: path.item) }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isShowingGrid = false
        for case let cell as ThumbnailCell in grid.visibleCells { cell.cancelRequest() }
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        thumbnails.removeAllObjects()
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: ThumbnailCell.reuseIdentifier,
                                                       for: indexPath) as! ThumbnailCell
        cell.position = indexPath.item
        cell.accessibilityIdentifier = "beam.viewer.photos.thumbnail.\(indexPath.item + 1)"
        let detail = photos.isDetail(indexPath.item)
        cell.setDetail(detail)
        cell.accessibilityLabel = detail ? photoGalleryText("Detail Photo") : photoPositionText(indexPath.item, count: count)
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell,
                        forItemAt indexPath: IndexPath) {
        guard let cell = cell as? ThumbnailCell else { return }
        loadThumbnail(for: cell, at: indexPath.item)
    }

    func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell,
                        forItemAt indexPath: IndexPath) {
        guard let cell = cell as? ThumbnailCell, cell.position == indexPath.item else { return }
        cell.cancelRequest()
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        let cell = collectionView.cellForItem(at: indexPath) as? ThumbnailCell
        let thumbnail = cell?.position == indexPath.item ? cell?.thumbnail : nil
        let detail = BeamScanPhotoController(photos: photos, at: indexPath.item, initialThumbnail: thumbnail) {
            [weak self] position in
            self?.returnPosition = position
        }
        navigationController?.pushViewController(detail, animated: true)
    }

    @objc private func closeGallery() { dismiss(animated: true, completion: onClose) }

    private static func gridLayout() -> UICollectionViewLayout {
        UICollectionViewCompositionalLayout { _, environment in
            let margin: CGFloat = 10
            let gap: CGFloat = 5
            let width = max(32, environment.container.effectiveContentSize.width - 2 * margin)
            let columns = max(3, Int(width / 112))
            let side = (width - CGFloat(columns - 1) * gap) / CGFloat(columns)
            let itemSize = NSCollectionLayoutSize(widthDimension: .absolute(side), heightDimension: .absolute(side))
            let rowSize = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .absolute(side))
            let row = NSCollectionLayoutGroup.horizontal(layoutSize: rowSize, subitems: (0..<columns).map { _ in
                NSCollectionLayoutItem(layoutSize: itemSize)
            })
            row.interItemSpacing = .fixed(gap)
            let section = NSCollectionLayoutSection(group: row)
            section.interGroupSpacing = gap
            section.contentInsets = NSDirectionalEdgeInsets(top: margin, leading: margin, bottom: margin, trailing: margin)
            return section
        }
    }

    private func loadThumbnail(for cell: ThumbnailCell, at index: Int) {
        guard isShowingGrid, cell.request == nil, !cell.hasResult else { return }
        let key = NSNumber(value: index)
        if let cached = thumbnails.object(forKey: key) {
            cell.display(cached.image)
            return
        }
        let progress = Progress(totalUnitCount: 1)
        let operation = BlockOperation { [weak self, weak cell, photos, renderer] in
            guard !progress.isCancelled else { return }
            let image = autoreleasepool {
                try? renderer.preview(photos: photos, index: index, maximumDimension: 512, request: progress)
            }
            guard !progress.isCancelled else { return }
            DispatchQueue.main.async {
                guard let self, let cell, cell.position == index,
                      cell.request?.progress === progress, !progress.isCancelled else { return }
                cell.request = nil
                let cost = image.map { $0.bytesPerRow * $0.height } ?? 1
                self.thumbnails.setObject(Thumbnail(image: image), forKey: key, cost: cost)
                cell.display(image)
            }
        }
        cell.request = (progress, operation)
        thumbnailQueue.addOperation(operation)
    }

    private final class Thumbnail {
        let image: CGImage?

        init(image: CGImage?) { self.image = image }
    }

    private final class ThumbnailCell: UICollectionViewCell {
        static let reuseIdentifier = "ScanPhotoThumbnail"

        private let imageView = UIImageView()
        private let placeholder = UIImageView()
        private let detailIcon = UIImageView(image: UIImage(systemName: "camera.fill"))
        var position: Int?
        var request: (progress: Progress, operation: Operation)?
        private(set) var hasResult = false
        var thumbnail: UIImage? { imageView.image }

        override init(frame: CGRect) {
            super.init(frame: frame)
            isAccessibilityElement = true
            accessibilityTraits = .button
            contentView.backgroundColor = .secondarySystemBackground
            contentView.layer.cornerRadius = 8
            contentView.layer.cornerCurve = .continuous
            contentView.clipsToBounds = true
            imageView.contentMode = .scaleAspectFill
            placeholder.tintColor = .tertiaryLabel
            detailIcon.tintColor = .white
            detailIcon.backgroundColor = UIColor.black.withAlphaComponent(0.7)
            detailIcon.layer.cornerRadius = 5
            detailIcon.contentMode = .center
            for child in [imageView, placeholder, detailIcon] {
                child.translatesAutoresizingMaskIntoConstraints = false
                contentView.addSubview(child)
            }
            NSLayoutConstraint.activate([
                imageView.topAnchor.constraint(equalTo: contentView.topAnchor),
                imageView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
                imageView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
                imageView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
                placeholder.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
                placeholder.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
                detailIcon.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 5),
                detailIcon.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -5),
                detailIcon.widthAnchor.constraint(equalToConstant: 28),
                detailIcon.heightAnchor.constraint(equalToConstant: 24),
            ])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("Use init(frame:)") }

        override var isHighlighted: Bool {
            didSet { contentView.alpha = isHighlighted ? 0.72 : 1 }
        }

        override func prepareForReuse() {
            super.prepareForReuse()
            cancelRequest()
            position = nil
            hasResult = false
            accessibilityValue = nil
            imageView.image = nil
            placeholder.image = nil
        }

        func setDetail(_ detail: Bool) {
            detailIcon.isHidden = !detail
        }

        func cancelRequest() {
            request?.progress.cancel()
            request?.operation.cancel()
            request = nil
        }

        func display(_ image: CGImage?) {
            hasResult = true
            imageView.image = image.map { UIImage(cgImage: $0) }
            placeholder.image = image == nil ? UIImage(systemName: "exclamationmark.triangle") : nil
            accessibilityValue = image == nil ? photoGalleryText("Could Not Read Photo") : nil
        }
    }
}

private final class BeamScanPhotoController: UIViewController, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    private let photos: ScanGalleryPhotos
    private let count: Int
    private let renderer = PhotoRenderer()
    private let queue = DispatchQueue(label: "org.beam.scan-photos", qos: .userInitiated)
    private let positionDidChange: (Int) -> Void
    private let zoomScroll = UIScrollView()
    private let photo = UIImageView()
    private let positionLabel = UILabel()
    private let status = UILabel()
    private let loading = UIActivityIndicatorView(style: .medium)
    private let previousButton = UIButton(type: .system)
    private let nextButton = UIButton(type: .system)
    private lazy var shareItem = UIBarButtonItem(image: UIImage(systemName: "square.and.arrow.up"), style: .plain,
                                                target: self, action: #selector(sharePhoto))
    private var position: Int
    private var initialThumbnail: UIImage?
    private var displayedPosition: Int?
    private var request: Progress?
    private var viewportSize: CGSize = .zero

    private var isZoomed: Bool { zoomScroll.zoomScale > zoomScroll.minimumZoomScale + 0.01 }

    init(photos: ScanGalleryPhotos, at position: Int, initialThumbnail: UIImage?, positionDidChange: @escaping (Int) -> Void) {
        self.photos = photos
        count = photos.count
        self.position = position
        self.initialThumbnail = initialThumbnail
        self.positionDidChange = positionDidChange
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Use init(photos:at:initialThumbnail:positionDidChange:)") }

    deinit { request?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        navigationItem.title = photoGalleryText("Scan Photo")
        shareItem.accessibilityLabel = photoGalleryText("Share Photo")
        shareItem.accessibilityIdentifier = "beam.viewer.photos.share"
        navigationItem.rightBarButtonItem = shareItem

        let stage = UIView()
        stage.backgroundColor = .black
        stage.clipsToBounds = true
        stage.accessibilityIdentifier = "beam.viewer.photos.stage"
        let forward = UISwipeGestureRecognizer(target: self, action: #selector(showNext))
        forward.direction = .left
        forward.delegate = self
        stage.addGestureRecognizer(forward)
        let backward = UISwipeGestureRecognizer(target: self, action: #selector(showPrevious))
        backward.direction = .right
        backward.delegate = self
        stage.addGestureRecognizer(backward)
        zoomScroll.delegate = self
        zoomScroll.maximumZoomScale = 4
        zoomScroll.bouncesZoom = false
        zoomScroll.contentInsetAdjustmentBehavior = .never
        zoomScroll.showsHorizontalScrollIndicator = false
        zoomScroll.showsVerticalScrollIndicator = false
        zoomScroll.panGestureRecognizer.isEnabled = false
        zoomScroll.addSubview(photo)
        photo.contentMode = .scaleAspectFit
        photo.image = initialThumbnail
        if initialThumbnail != nil { displayedPosition = position }
        initialThumbnail = nil
        photo.accessibilityLabel = photoGalleryText("Scan Photo")
        photo.accessibilityIdentifier = "beam.viewer.photos.image"
        status.text = photoGalleryText("Could Not Read Photo")
        status.font = .preferredFont(forTextStyle: .body)
        status.adjustsFontForContentSizeCategory = true
        status.textColor = .white
        status.textAlignment = .center
        status.numberOfLines = 0
        status.accessibilityIdentifier = "beam.viewer.photos.status"
        loading.color = .white

        configure(previousButton, symbol: "chevron.left", title: "Previous Photo", action: #selector(showPrevious))
        configure(nextButton, symbol: "chevron.right", title: "Next Photo", action: #selector(showNext))
        positionLabel.font = .preferredFont(forTextStyle: .subheadline)
        positionLabel.adjustsFontForContentSizeCategory = true
        positionLabel.textAlignment = .center
        positionLabel.numberOfLines = 0
        positionLabel.accessibilityIdentifier = "beam.viewer.photos.position"
        let controls = UIStackView(arrangedSubviews: [previousButton, positionLabel, nextButton])
        controls.alignment = .center
        controls.spacing = 12
        let controlsHeight = controls.heightAnchor.constraint(equalToConstant: 44)
        controlsHeight.priority = .defaultHigh
        for child in [stage, controls] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        for child in [zoomScroll, status, loading] {
            child.translatesAutoresizingMaskIntoConstraints = false
            stage.addSubview(child)
        }
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            stage.topAnchor.constraint(equalTo: safe.topAnchor),
            stage.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stage.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stage.bottomAnchor.constraint(equalTo: controls.topAnchor),
            zoomScroll.topAnchor.constraint(equalTo: stage.topAnchor),
            zoomScroll.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            zoomScroll.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            zoomScroll.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
            status.centerXAnchor.constraint(equalTo: stage.centerXAnchor),
            status.centerYAnchor.constraint(equalTo: stage.centerYAnchor),
            status.widthAnchor.constraint(lessThanOrEqualTo: safe.widthAnchor, constant: -32),
            loading.centerXAnchor.constraint(equalTo: stage.centerXAnchor),
            loading.centerYAnchor.constraint(equalTo: stage.centerYAnchor),
            controls.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            controls.bottomAnchor.constraint(equalTo: safe.bottomAnchor),
            controls.widthAnchor.constraint(lessThanOrEqualTo: safe.widthAnchor, constant: -24),
            controlsHeight,
        ])
        showPhoto(at: position)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard viewportSize != zoomScroll.bounds.size else { return }
        viewportSize = zoomScroll.bounds.size
        fitPhoto()
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        photo.image == nil ? nil : photo
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        !isZoomed
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerPhoto()
        scrollView.panGestureRecognizer.isEnabled = isZoomed
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        photo.accessibilityValue = isZoomed ? Double(scale).formatted(.percent.precision(.fractionLength(0))) : nil
    }

    private func fitPhoto() {
        guard viewportSize.width > 0, viewportSize.height > 0 else { return }
        zoomScroll.setZoomScale(zoomScroll.minimumZoomScale, animated: false)
        zoomScroll.panGestureRecognizer.isEnabled = false
        photo.accessibilityValue = nil
        let imageSize = photo.image?.size ?? viewportSize
        let scale = min(viewportSize.width / imageSize.width, viewportSize.height / imageSize.height)
        photo.frame = CGRect(x: 0, y: 0, width: imageSize.width * scale, height: imageSize.height * scale)
        zoomScroll.contentSize = photo.bounds.size
        centerPhoto()
        zoomScroll.contentOffset = CGPoint(x: -zoomScroll.contentInset.left, y: -zoomScroll.contentInset.top)
    }

    private func centerPhoto() {
        let horizontal = max(0, (viewportSize.width - zoomScroll.contentSize.width) / 2)
        let vertical = max(0, (viewportSize.height - zoomScroll.contentSize.height) / 2)
        zoomScroll.contentInset = UIEdgeInsets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
    }

    private func configure(_ button: UIButton, symbol: String, title: String, action: Selector) {
        button.setImage(UIImage(systemName: symbol), for: .normal)
        button.accessibilityLabel = photoGalleryText(title)
        button.addTarget(self, action: action, for: .touchUpInside)
        button.widthAnchor.constraint(equalToConstant: 44).isActive = true
        button.heightAnchor.constraint(equalToConstant: 44).isActive = true
    }

    @objc private func showPrevious() { showPhoto(at: position - 1) }

    @objc private func showNext() { showPhoto(at: position + 1) }

    private func showPhoto(at index: Int) {
        guard (0..<count).contains(index) else { return }
        request?.cancel()
        let request = Progress(totalUnitCount: 1)
        self.request = request
        if index != position && isZoomed { fitPhoto() }
        position = index
        navigationItem.title = photoGalleryText(photos.isDetail(index) ? "Detail Photo" : "Scan Photo")
        positionDidChange(index)
        positionLabel.text = photoPositionText(index, count: count)
        previousButton.isEnabled = index > 0
        nextButton.isEnabled = index + 1 < count
        photo.isAccessibilityElement = displayedPosition == index
        shareItem.isEnabled = false
        status.isHidden = true
        if photo.image == nil {
            loading.startAnimating()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                guard let self, self.request === request, !request.isCancelled else { return }
                self.loading.startAnimating()
            }
        }

        queue.async { [weak self, photos, renderer] in
            guard !request.isCancelled else { return }
            let image = autoreleasepool {
                try? renderer.preview(photos: photos, index: index, maximumDimension: 2560, request: request)
            }
            guard !request.isCancelled else { return }
            let display = DispatchWorkItem {
                guard let self, self.position == index, self.request === request, !request.isCancelled else { return }
                self.request = nil
                self.displayPhoto(image, at: index)
            }
            #if targetEnvironment(simulator)
            if index == 0, ProcessInfo.processInfo.environment["BEAM_UI_TEST_DELAY_FIRST_PHOTO"] == "1" {
                // Let the UI test navigate while the first preview is still pending on the main queue.
                DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: display)
                return
            }
            #endif
            DispatchQueue.main.async(execute: display)
        }
    }

    private func displayPhoto(_ image: CGImage?, at index: Int) {
        loading.stopAnimating()
        if image != nil, let displayedPosition, displayedPosition != index, !UIAccessibility.isReduceMotionEnabled {
            let transition = CATransition()
            transition.type = .push
            transition.subtype = index > displayedPosition ? .fromRight : .fromLeft
            transition.duration = 0.22
            transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            // Replacing the active transition keeps rapid swipes from accumulating image layers.
            photo.layer.add(transition, forKey: "photoSlide")
        } else {
            photo.layer.removeAnimation(forKey: "photoSlide")
        }
        let shouldFit = displayedPosition != index || image == nil
        displayedPosition = image == nil ? nil : index
        photo.image = image.map { UIImage(cgImage: $0) }
        // Keep the zoom and offset when replacing the selected thumbnail with the larger image.
        if shouldFit { fitPhoto() }
        photo.isAccessibilityElement = image != nil
        shareItem.isEnabled = image != nil
        status.isHidden = image != nil
    }

    @objc private func sharePhoto() {
        guard displayedPosition == position, photo.image != nil, shareItem.isEnabled,
              presentedViewController == nil else { return }
        let request = Progress(totalUnitCount: 1)
        self.request = request
        let index = position
        let filename = String(format: photoGalleryText("Scan Photo %ld.png"), index + 1)
        shareItem.isEnabled = false
        queue.async { [weak self, photos, renderer] in
            guard !request.isCancelled else { return }
            let result = autoreleasepool {
                Result { try renderer.export(photos: photos, index: index, filename: filename, request: request) }
            }
            DispatchQueue.main.async {
                guard let self, self.position == index, self.displayedPosition == index,
                      self.request === request, !request.isCancelled,
                      self.viewIfLoaded?.window != nil, self.navigationController?.topViewController === self else {
                    if case .success(let urls) = result, let first = urls.first { PhotoRenderer.removeExport(first) }
                    return
                }
                self.request = nil
                self.shareItem.isEnabled = true
                switch result {
                case .success(let urls):
                    let activity = UIActivityViewController(activityItems: urls, applicationActivities: nil)
                    activity.popoverPresentationController?.barButtonItem = self.shareItem
                    activity.completionWithItemsHandler = { _, _, _, _ in
                        if let first = urls.first { PhotoRenderer.removeExport(first) }
                    }
                    self.present(activity, animated: true)
                case .failure:
                    let alert = UIAlertController(title: photoGalleryText("Could Not Share Photo"),
                                                  message: nil, preferredStyle: .alert)
                    alert.addAction(UIAlertAction(title: photoGalleryText("Close"), style: .cancel))
                    self.present(alert, animated: true)
                }
            }
        }
    }
}

private func photoGalleryText(_ key: String) -> String {
    NSLocalizedString(key, tableName: "ScanLibrary", comment: "")
}

private func photoPositionText(_ index: Int, count: Int) -> String {
    String(format: photoGalleryText("Photo %ld of %ld"), locale: .current, index + 1, count)
}

private final class PhotoRenderer {
    private lazy var context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    func preview(photos: ScanGalleryPhotos, index: Int, maximumDimension: CGFloat, request: Progress) throws -> CGImage? {
        let image = try photos.orientedImage(at: index, request: request)
        guard !request.isCancelled else { throw CancellationError() }
        let scale = min(1, maximumDimension / max(image.extent.width, image.extent.height))
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale), highQualityDownsample: true)
        return context.createCGImage(scaled, from: scaled.extent, format: .RGBA8, colorSpace: colorSpace, deferred: false)
    }

    func export(photos: ScanGalleryPhotos, index: Int, filename: String, request: Progress) throws -> [URL] {
        guard !request.isCancelled else { throw CancellationError() }
        if photos.isDetail(index) {
            return try BeamDetailPhotoExport.write(attachment: photos.details[index]) { !request.isCancelled }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            let image = try photos.orientedImage(at: index, request: request)
            let url = directory.appendingPathComponent(filename)
            try context.writePNGRepresentation(of: image, to: url, format: .RGBA8, colorSpace: colorSpace)
            guard !request.isCancelled else { throw CancellationError() }
            return [url]
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    static func removeExport(_ file: URL) {
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
    }
}


private struct ScanGalleryPhotos {
    let reader: BeamScanStore.Reader
    let details: [URL]

    init(reader: BeamScanStore.Reader) {
        self.reader = reader
        details = BeamScanStore.DetailPhoto.files(in: reader.url)
    }

    var count: Int { details.count + reader.originalSummary.frameCount }

    func isDetail(_ index: Int) -> Bool { details.indices.contains(index) }

    func orientedImage(at index: Int, request: Progress) throws -> CIImage {
        guard !request.isCancelled else { throw CancellationError() }
        let image: CIImage
        let pose: [Float]
        if isDetail(index) {
            let detail = try BeamScanStore.DetailPhoto.read(details[index])
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(detail.heic as CFData, options),
                  CGImageSourceGetType(source) as String? == UTType.heic.identifier,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int,
                  (1...8192).contains(width), (1...8192).contains(height) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            image = CIImage(cgImageSource: source, index: 0, options: [.applyOrientationProperty: false])
            pose = detail.cameraToWorld
        } else {
            let frame = try reader.readPhotoFrame(at: index - details.count)
            image = try frame.cameraImage()
            pose = frame.metadata.cameraToWorld
        }
        guard !request.isCancelled else { throw CancellationError() }
        return image.oriented(BeamScanPhotoOrientation.image(for: pose))
    }
}

enum BeamScanPhotoOrientation {
    static func image(for pose: [Float]) -> CGImagePropertyOrientation {
        // Use world up in the sensor image. When looking vertically, preserve sensor orientation.
        let right = pose[1], up = pose[5]
        if max(abs(right), abs(up)) < 0.2 { return .up }
        if abs(right) > abs(up) { return right > 0 ? .left : .right }
        return up >= 0 ? .up : .down
    }

    static func uiImage(for pose: [Float]) -> UIImage.Orientation {
        switch image(for: pose) {
        case .left: return .left
        case .right: return .right
        case .down: return .down
        default: return .up
        }
    }
}
