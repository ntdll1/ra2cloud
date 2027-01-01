import UIKit

/// Native iPadOS Light Grouped Table map picker with integrated `UISearchController`
/// and asynchronous per-row embedded map thumbnail previews.
final class RA2MapPickerViewController: UITableViewController, UISearchResultsUpdating {
    private struct MapSection {
        let title: String
        let items: [RA2LobbyMapItem]
    }

    private static let mapCellReuseId = "RA2MapPickerPreviewCell"
    private static let emptyCellReuseId = "RA2MapPickerEmptyCell"

    private let allMaps: [RA2LobbyMapItem]
    private var selectedMapId: String
    private let adapter: RA2LobbyProtocolAdapter
    private let onSelectMap: (RA2LobbyMapItem) -> Void
    private let searchController = UISearchController(searchResultsController: nil)
    private var sections: [MapSection] = []
    private var failedPreviewKeys: Set<String> = []
    private var requestedPreviewKeys: Set<String> = []
    private var keyboardInsetObserver: RA2KeyboardTableInsetObserver?

    init(
        maps: [RA2LobbyMapItem],
        selectedMapId: String,
        adapter: RA2LobbyProtocolAdapter,
        onSelectMap: @escaping (RA2LobbyMapItem) -> Void
    ) {
        self.allMaps = maps
        self.selectedMapId = selectedMapId
        self.adapter = adapter
        self.onSelectMap = onSelectMap
        super.init(style: .grouped)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .light
        title = "Select Map"
        view.backgroundColor = .systemGroupedBackground

        tableView.register(RA2MapPickerTableCell.self, forCellReuseIdentifier: Self.mapCellReuseId)
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: Self.emptyCellReuseId)
        tableView.keyboardDismissMode = .onDrag
        tableView.rowHeight = 68
        tableView.estimatedRowHeight = 68
        keyboardInsetObserver = RA2KeyboardTableInsetObserver(tableView: tableView)

        searchController.searchResultsUpdater = self
        searchController.obscuresBackgroundDuringPresentation = false
        searchController.searchBar.placeholder = "Search maps by name, player count, or mode"
        navigationItem.searchController = searchController
        navigationItem.hidesSearchBarWhenScrolling = RA2LobbyResponsiveLayout.usesCompactPhoneLayout(for: self)
        definesPresentationContext = true

        rebuildSections(query: "")
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        navigationItem.hidesSearchBarWhenScrolling = RA2LobbyResponsiveLayout.usesCompactPhoneLayout(for: self)
    }

    func updateSearchResults(for searchController: UISearchController) {
        let query = searchController.searchBar.text ?? ""
        rebuildSections(query: query)
        tableView.reloadData()
    }

    private func rebuildSections(query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered: [RA2LobbyMapItem]
        if trimmed.isEmpty {
            filtered = allMaps
        } else {
            filtered = allMaps.filter { item in
                item.label.lowercased().contains(trimmed)
                    || item.id.lowercased().contains(trimmed)
                    || item.gameMode.lowercased().contains(trimmed)
                    || item.playerRangeText.lowercased().contains(trimmed)
                    || (item.sourceArchive?.lowercased().contains(trimmed) ?? false)
            }
        }

        if !trimmed.isEmpty {
            sections = [
                MapSection(title: "Matching Maps (\(filtered.count))", items: filtered)
            ]
            return
        }

        let customItems = filtered.filter { $0.filePath != nil }
        let yrOfficialItems = filtered.filter { $0.filePath == nil && !$0.isClassicRA2 }
        let ra2ClassicItems = filtered.filter { $0.filePath == nil && $0.isClassicRA2 }

        var built: [MapSection] = []
        if !customItems.isEmpty {
            built.append(MapSection(title: "Custom Maps (\(customItems.count))", items: customItems))
        }
        if !yrOfficialItems.isEmpty {
            built.append(MapSection(title: "Yuri's Revenge Official Maps (\(yrOfficialItems.count))", items: yrOfficialItems))
        }
        if !ra2ClassicItems.isEmpty {
            built.append(MapSection(title: "Classic Red Alert 2 Maps (\(ra2ClassicItems.count))", items: ra2ClassicItems))
        }
        if built.isEmpty {
            built.append(MapSection(title: "Available Maps", items: filtered))
        }
        sections = built
    }

    private func previewCacheKey(for item: RA2LobbyMapItem) -> String {
        if let path = item.filePath, !path.isEmpty {
            return "file|\(path)"
        }
        return "map|\(item.id.lowercased())"
    }

    private func requestThumbnailIfNeeded(for item: RA2LobbyMapItem, cacheKey: String) {
        guard !requestedPreviewKeys.contains(cacheKey) else { return }
        requestedPreviewKeys.insert(cacheKey)

        let targetMapId = item.id
        adapter.loadMapPreview(mapName: targetMapId, allowRemoteFallback: false) { [weak self] decoded in
            guard let self = self else { return }
            guard let preview = decoded else {
                self.requestedPreviewKeys.remove(cacheKey)
                self.failedPreviewKeys.insert(cacheKey)
                self.applyThumbnailToVisibleCells(
                    forMapKey: cacheKey,
                    image: RA2MapPreviewImageRenderer.unavailablePickerThumbnail()
                )
                return
            }

            RA2MapPreviewImageRenderer.renderPickerThumbnailAsync(
                forMapKey: cacheKey,
                preview: preview
            ) { [weak self] rendered in
                guard let self = self else { return }
                self.requestedPreviewKeys.remove(cacheKey)
                self.applyThumbnailToVisibleCells(forMapKey: cacheKey, image: rendered)
            }
        }
    }

    private func applyThumbnailToVisibleCells(forMapKey cacheKey: String, image: UIImage) {
        guard isViewLoaded else { return }
        for visible in tableView.visibleCells {
            if let pickerCell = visible as? RA2MapPickerTableCell,
               pickerCell.representedCacheKey == cacheKey
            {
                pickerCell.setThumbnail(image)
            }
        }
    }

    // MARK: - UITableViewDataSource & UITableViewDelegate

    override func numberOfSections(in tableView: UITableView) -> Int {
        sections.count
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        sections[section].title
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        max(1, sections[section].items.count)
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let items = sections[indexPath.section].items
        if items.isEmpty {
            let emptyCell = tableView.dequeueReusableCell(withIdentifier: Self.emptyCellReuseId, for: indexPath)
            var content = UIListContentConfiguration.cell()
            content.text = "No matching maps found"
            content.textProperties.color = .secondaryLabel
            emptyCell.contentConfiguration = content
            emptyCell.accessoryType = .none
            emptyCell.selectionStyle = .none
            return emptyCell
        }

        let cell = tableView.dequeueReusableCell(
            withIdentifier: Self.mapCellReuseId,
            for: indexPath
        ) as! RA2MapPickerTableCell
        let item = items[indexPath.row]
        let cacheKey = previewCacheKey(for: item)
        let isSelected = (item.id.caseInsensitiveCompare(selectedMapId) == .orderedSame)

        let initialThumb: UIImage
        if let hit = RA2MapPreviewImageRenderer.cachedPickerThumbnail(forMapKey: cacheKey) {
            initialThumb = hit
        } else if failedPreviewKeys.contains(cacheKey) {
            initialThumb = RA2MapPreviewImageRenderer.unavailablePickerThumbnail()
        } else {
            initialThumb = RA2MapPreviewImageRenderer.loadingPickerThumbnail()
            requestThumbnailIfNeeded(for: item, cacheKey: cacheKey)
        }

        cell.configure(
            item: item,
            cacheKey: cacheKey,
            thumbnail: initialThumb,
            isSelected: isSelected
        )
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let items = sections[indexPath.section].items
        guard indexPath.row < items.count else { return }
        let chosen = items[indexPath.row]
        selectedMapId = chosen.id
        onSelectMap(chosen)
        if searchController.isActive {
            searchController.dismiss(animated: false) { [weak self] in
                self?.navigationController?.popViewController(animated: true)
            }
        } else {
            navigationController?.popViewController(animated: true)
        }
    }
}

private final class RA2MapPickerTableCell: UITableViewCell {
    private let thumbnailImageView = UIImageView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private(set) var representedCacheKey: String = ""

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)

        thumbnailImageView.translatesAutoresizingMaskIntoConstraints = false
        thumbnailImageView.contentMode = .scaleAspectFit
        thumbnailImageView.clipsToBounds = true

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 16, weight: .medium)
        titleLabel.textColor = .label
        titleLabel.numberOfLines = 1
        titleLabel.lineBreakMode = .byTruncatingTail

        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.font = .systemFont(ofSize: 13, weight: .regular)
        subtitleLabel.textColor = .secondaryLabel
        subtitleLabel.numberOfLines = 1
        subtitleLabel.lineBreakMode = .byTruncatingMiddle

        let textStack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.axis = .vertical
        textStack.spacing = 3
        textStack.alignment = .fill
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        contentView.addSubview(thumbnailImageView)
        contentView.addSubview(textStack)

        let guide = contentView.layoutMarginsGuide
        let thumbSize = RA2MapPreviewImageRenderer.pickerThumbnailSize

        NSLayoutConstraint.activate([
            thumbnailImageView.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            thumbnailImageView.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            thumbnailImageView.widthAnchor.constraint(equalToConstant: thumbSize.width),
            thumbnailImageView.heightAnchor.constraint(equalToConstant: thumbSize.height),

            textStack.leadingAnchor.constraint(equalTo: thumbnailImageView.trailingAnchor, constant: 14),
            textStack.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            textStack.centerYAnchor.constraint(equalTo: contentView.centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    func configure(
        item: RA2LobbyMapItem,
        cacheKey: String,
        thumbnail: UIImage,
        isSelected: Bool
    ) {
        representedCacheKey = cacheKey
        thumbnailImageView.image = thumbnail
        titleLabel.text = item.label
        subtitleLabel.text = item.subtitleText
        accessoryType = isSelected ? .checkmark : .none
        selectionStyle = .default
    }

    func setThumbnail(_ image: UIImage) {
        thumbnailImageView.image = image
    }

    #if targetEnvironment(simulator)
    var e2eHasDecodedThumbnail: Bool {
        guard let img = thumbnailImageView.image else { return false }
        return img !== RA2MapPreviewImageRenderer.loadingPickerThumbnail()
            && img !== RA2MapPreviewImageRenderer.unavailablePickerThumbnail()
    }

    var e2eThumbnailBoundsSize: CGSize { thumbnailImageView.bounds.size }
    var e2eTitleText: String { titleLabel.text ?? "" }
    var e2eSubtitleText: String { subtitleLabel.text ?? "" }
    #endif
}

#if targetEnvironment(simulator)
extension RA2MapPickerViewController {
    func e2eStateSnapshot() -> [String: Any] {
        if isViewLoaded {
            tableView.layoutIfNeeded()
        }
        var visibleRows: [[String: Any]] = []
        for indexPath in (tableView.indexPathsForVisibleRows ?? []) {
            if let cell = tableView.cellForRow(at: indexPath) as? RA2MapPickerTableCell {
                visibleRows.append([
                    "section": indexPath.section,
                    "row": indexPath.row,
                    "cache_key": cell.representedCacheKey,
                    "title": cell.e2eTitleText,
                    "subtitle": cell.e2eSubtitleText,
                    "cell_height": Double(cell.bounds.height),
                    "thumb_width": Double(cell.e2eThumbnailBoundsSize.width),
                    "thumb_height": Double(cell.e2eThumbnailBoundsSize.height),
                    "thumbnail_ready": cell.e2eHasDecodedThumbnail
                ])
            }
        }
        return [
            "row_height": Double(tableView.rowHeight),
            "section_count": sections.count,
            "total_maps": allMaps.count,
            "selected_map_id": selectedMapId,
            "visible_rows": visibleRows
        ]
    }

    func e2eScrollToMap(mapId: String) -> Bool {
        guard let indexPath = findMapIndexPath(mapId: mapId) else { return false }
        tableView.scrollToRow(at: indexPath, at: .middle, animated: false)
        tableView.layoutIfNeeded()
        return true
    }

    func e2eSelectMapViaUI(mapId: String) -> Bool {
        guard let indexPath = findMapIndexPath(mapId: mapId) else { return false }
        tableView.scrollToRow(at: indexPath, at: .middle, animated: false)
        tableView.layoutIfNeeded()
        tableView.selectRow(at: indexPath, animated: false, scrollPosition: .none)
        self.tableView(self.tableView, didSelectRowAt: indexPath)
        return true
    }

    private func findMapIndexPath(mapId: String) -> IndexPath? {
        let trimmed = mapId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        for (sIdx, section) in sections.enumerated() {
            if let rIdx = section.items.firstIndex(where: {
                $0.id.caseInsensitiveCompare(trimmed) == .orderedSame
            }) {
                return IndexPath(row: rIdx, section: sIdx)
            }
        }
        for (sIdx, section) in sections.enumerated() {
            if let rIdx = section.items.firstIndex(where: {
                $0.label.caseInsensitiveCompare(trimmed) == .orderedSame
            }) {
                return IndexPath(row: rIdx, section: sIdx)
            }
        }
        return nil
    }
}
#endif
