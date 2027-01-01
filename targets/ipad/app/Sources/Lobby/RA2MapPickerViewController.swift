import UIKit

/// Native iPadOS Light Grouped Table map picker with integrated `UISearchController`.
/// Displays official multiplayer maps extracted from game `.mix` archives as well as custom
/// `.map` / `.yrm` files placed in `Documents/RA2/`.
final class RA2MapPickerViewController: UITableViewController, UISearchResultsUpdating {
    private struct MapSection {
        let title: String
        let items: [RA2LobbyMapItem]
    }

    private static let cellReuseId = "RA2MapPickerCell"

    private let allMaps: [RA2LobbyMapItem]
    private var selectedMapId: String
    private let onSelectMap: (RA2LobbyMapItem) -> Void
    private let searchController = UISearchController(searchResultsController: nil)
    private var sections: [MapSection] = []

    init(
        maps: [RA2LobbyMapItem],
        selectedMapId: String,
        onSelectMap: @escaping (RA2LobbyMapItem) -> Void
    ) {
        self.allMaps = maps
        self.selectedMapId = selectedMapId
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

        tableView.register(UITableViewCell.self, forCellReuseIdentifier: Self.cellReuseId)
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 52

        searchController.searchResultsUpdater = self
        searchController.obscuresBackgroundDuringPresentation = false
        searchController.searchBar.placeholder = "Search maps by name, player count, or mode"
        navigationItem.searchController = searchController
        navigationItem.hidesSearchBarWhenScrolling = false
        definesPresentationContext = true

        rebuildSections(query: "")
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
        let cell = tableView.dequeueReusableCell(withIdentifier: Self.cellReuseId, for: indexPath)
        let items = sections[indexPath.section].items

        var content = UIListContentConfiguration.subtitleCell()
        if items.isEmpty {
            content.text = "No matching maps found"
            content.textProperties.color = .secondaryLabel
            content.secondaryText = nil
            cell.contentConfiguration = content
            cell.accessoryType = .none
            cell.selectionStyle = .none
            return cell
        }

        let item = items[indexPath.row]
        content.text = item.label
        content.textProperties.color = .label
        content.secondaryText = item.subtitleText
        content.secondaryTextProperties.color = .secondaryLabel
        cell.contentConfiguration = content
        cell.selectionStyle = .default
        cell.accessoryType = (item.id.caseInsensitiveCompare(selectedMapId) == .orderedSame) ? .checkmark : .none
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
