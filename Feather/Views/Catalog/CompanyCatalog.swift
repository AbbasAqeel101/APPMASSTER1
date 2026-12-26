//
//  CompanyCatalog.swift
//  AppMaster
//
//  Helpers shared by the Apps / Games / Search tabs. Everything here reads
//  the company catalog source (see FeatherApp._addCompanySource), so what you
//  add, move or rename on the dashboard shows up without a new build.
//
//  - An app's `category` (set on the dashboard) is the chip it appears under.
//  - A category whose name contains "games" / "game" / "ألعاب" / "العاب" /
//    "لعبة" is shown in the Games tab; every other category is in Apps.
//

import SwiftUI
import CoreData
import AltSourceKit
import NimbleViews
import Nuke
import NukeUI

// MARK: - Entry
struct CatalogEntry: Identifiable {
	let sourceURL: URL?
	let repository: ASRepository
	let app: ASRepository.App

	var id: String { app.currentUniqueId }

	var category: String {
		(app.category ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
	}
}

// MARK: - Snapshot
/// Everything the tabs derive from the catalog, computed once and kept until the feed changes.
final class CatalogSnapshot {
	let key: String
	let all: [CatalogEntry]
	lazy var apps = CompanyCatalog.entries(of: .apps, from: all)
	lazy var games = CompanyCatalog.entries(of: .games, from: all)
	lazy var appCategories = CompanyCatalog.categories(of: .apps, all: all, tab: apps)
	lazy var gameCategories = CompanyCatalog.categories(of: .games, all: all, tab: games)
	lazy var recentApps = Self._recent(apps)
	lazy var recentGames = Self._recent(games)

	/// grouped once per catalog, so tapping a category chip does not walk every app again
	private lazy var _appsByCategory: [String: [CatalogEntry]] = Dictionary(grouping: apps, by: { $0.category })
	private lazy var _gamesByCategory: [String: [CatalogEntry]] = Dictionary(grouping: games, by: { $0.category })
	func entries(of kind: CompanyCatalog.Kind, category: String) -> [CatalogEntry] {
		(kind == .games ? _gamesByCategory : _appsByCategory)[category] ?? []
	}

	init(key: String, all: [CatalogEntry]) {
		self.key = key
		self.all = all
	}

	func entries(of kind: CompanyCatalog.Kind) -> [CatalogEntry] { kind == .games ? games : apps }
	func categories(of kind: CompanyCatalog.Kind) -> [String] { kind == .games ? gameCategories : appCategories }
	func recent(of kind: CompanyCatalog.Kind) -> [CatalogEntry] { kind == .games ? recentGames : recentApps }

	/// EVERY app of the tab, newest first: the date of an app is its latest update or the day
	/// it was added, whichever is newer. Apps without dates keep the catalog's own order.
	private static func _recent(_ entries: [CatalogEntry]) -> [CatalogEntry] {
		let dated = entries.enumerated()
			.compactMap { item -> (entry: CatalogEntry, date: Date, index: Int)? in
				let app = item.element.app
				guard let date = [app.realUpdateDate, app.addedAt?.date].compactMap({ $0 }).max() else { return nil }
				return (item.element, date, item.offset)
			}
			.sorted { $0.date != $1.date ? $0.date > $1.date : $0.index < $1.index }
		let used = Set(dated.map { $0.index })
		let others = entries.enumerated().filter { !used.contains($0.offset) }.map { $0.element }
		return dated.map { $0.entry } + others
	}
}

// MARK: - Catalog
enum CompanyCatalog {
	enum Kind {
		case apps
		case games
	}

	static func isGameCategory(_ name: String) -> Bool {
		let value = name.lowercased()
		let keywords: [String] = ["game", "ألعاب", "العاب", "لعبة", "لعبه"]
		for keyword in keywords {
			if value.contains(keyword) { return true }
		}
		return false
	}

	private static var _snapshot: CatalogSnapshot?

	/// The catalog is thousands of apps: it is built once per feed change, never on every redraw.
	static func snapshot(sources: [AltSource], viewModel: SourcesViewModel) -> CatalogSnapshot {
		let key = "\(viewModel.revision)|" + sources.map { $0.identifier ?? "" }.joined(separator: ",")
		if let cached = _snapshot, cached.key == key { return cached }
		let built = CatalogSnapshot(key: key, all: _build(sources: sources, viewModel: viewModel))
		_snapshot = built
		return built
	}

	static func entries(sources: [AltSource], viewModel: SourcesViewModel) -> [CatalogEntry] {
		snapshot(sources: sources, viewModel: viewModel).all
	}

	private static func _build(sources: [AltSource], viewModel: SourcesViewModel) -> [CatalogEntry] {
		var company: [AltSource] = []
		for source in sources {
			if source.identifier == AppMasterConfig.companySourceIdentifier {
				company.append(source)
			}
		}
		let selected: [AltSource] = company.isEmpty ? sources : company

		var result: [CatalogEntry] = []
		for source in selected {
			guard let repository = viewModel.sources[source] else { continue }
			for app in repository.apps {
				result.append(CatalogEntry(sourceURL: source.sourceURL, repository: repository, app: app))
			}
		}
		return result
	}

	static func entries(of kind: Kind, from all: [CatalogEntry]) -> [CatalogEntry] {
		all.filter { entry in
			let isGame: Bool
			if let section = entry.app.section?.lowercased(), !section.isEmpty {
				isGame = section == "games"
			} else {
				isGame = isGameCategory(entry.category)
			}
			return kind == .games ? isGame : !isGame
		}
	}

	/// The tab's own main category ("تطبيقات" / "العاب"): it is the same as the "All" chip, so no chip is shown for it.
	static func isMainCategory(_ name: String, kind: Kind) -> Bool {
		let value = name
			.lowercased()
			.replacingOccurrences(of: "أ", with: "ا")
			.trimmingCharacters(in: .whitespacesAndNewlines)
		let main: [String] = kind == .games ? ["العاب", "games"] : ["تطبيقات", "apps"]
		return main.contains(value)
	}

	/// Every category of the tab, in the dashboard's order, even when it has no apps yet.
	static func categories(of kind: Kind, all: [CatalogEntry], tab: [CatalogEntry]) -> [String] {
		var result: [String] = []
		var seen = Set<String>()
		func add(_ name: String) {
			let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
			if trimmed.isEmpty || seen.contains(trimmed) { return }
			if isMainCategory(trimmed, kind: kind) { return }
			seen.insert(trimmed)
			result.append(trimmed)
		}

		if let repository = all.first?.repository {
			let listed = kind == .games ? repository.gameCategories : repository.appCategories
			for name in listed ?? [] { add(name) }
		}
		// categories carried by the apps themselves (older feeds / other sources)
		for entry in tab { add(entry.category) }
		return result
	}
}

// MARK: - New update / new app
extension ASRepository.App {
	/// The company feed sends both dates; other sources only have the old one.
	var realUpdateDate: Date? {
		if let date = updatedAt?.date { return date }
		return addedAt == nil ? updateDate : nil
	}

	/// How long the "New update" / "New app" badges stay.
	private static func _isFresh(_ date: Date?) -> Bool {
		guard let date else { return false }
		return Date().timeIntervalSince(date) < 3 * 24 * 3600
	}

	/// Updated within the last 3 days (the date written when an app is first added is not an update).
	var isNewUpdate: Bool {
		guard let updated = realUpdateDate, Self._isFresh(updated) else { return false }
		if let added = addedAt?.date, updated.timeIntervalSince(added) < 60 { return false }
		return true
	}

	/// Added within the last 3 days and not updated since.
	var isNewApp: Bool { !isNewUpdate && Self._isFresh(addedAt?.date) }
}

/// Green "New update" / blue "New app" pill, shown beside the name for 3 days.
struct NewUpdateBadge: View {
	var isNewApp = false

	var body: some View {
		Text(.localized(isNewApp ? "New App" : "New Update"))
			.font(AppFont.caption2.weight(.bold))
			.foregroundStyle(isNewApp ? Color.blue : Color.green)
			.lineLimit(1)
			.fixedSize()
			.padding(.horizontal, 7)
			.padding(.vertical, 2)
			.background((isNewApp ? Color.blue : Color.green).opacity(0.18))
			.clipShape(Capsule())
	}
}

// MARK: - Row
struct CatalogRowView: View {
	let entry: CatalogEntry
	/// inside a List: hides the ">" the system adds to a link
	var inList = false

	var body: some View {
		if inList {
			ZStack {
				NavigationLink { _detail } label: { EmptyView() }.opacity(0)
				_label
			}
		} else {
			NavigationLink { _detail } label: { _label }
		}
	}

	private var _detail: some View {
		SourceAppsDetailView(sourceURL: entry.sourceURL, source: entry.repository, app: entry.app)
	}

	private var _label: some View {
			HStack(spacing: 12) {
				_icon
				VStack(alignment: .leading, spacing: 3) {
					Text(entry.app.currentName)
						.font(AppFont.headline)
						.foregroundStyle(Color(uiColor: .label))
						.lineLimit(1)
					HStack(spacing: 6) {
						if entry.app.isNewUpdate { NewUpdateBadge() }
						if entry.app.isNewApp { NewUpdateBadge(isNewApp: true) }
						Text(_subtitle)
							.font(AppFont.subheadline)
							.foregroundStyle(Color(uiColor: .secondaryLabel))
							.lineLimit(1)
					}
				}
				.frame(maxWidth: .infinity, alignment: .leading)
				DownloadButtonView(
					sourceURL: entry.sourceURL,
					source: entry.repository,
					app: entry.app,
					compact: true,
					large: true
				)
			}
	}

	@ViewBuilder
	private var _icon: some View {
		if let url = entry.app.iconURL {
			LazyImage(request: ImageRequest(url: url, processors: [.resize(width: 58)])) { state in
				if let image = state.image {
					image.appIconStyle(size: 58)
				} else {
					Image("App_Unknown").appIconStyle(size: 58)
				}
			}
		} else {
			Image("App_Unknown").appIconStyle(size: 58)
		}
	}

	/// A short line of the app's own description, with the version beside it.
	private var _subtitle: String {
		// only the start of the text fits on one line
		let raw = String((entry.app.localizedDescription ?? entry.app.description ?? entry.app.currentDescription ?? "").prefix(160))
		let description = raw
			.components(separatedBy: .newlines)
			.joined(separator: " ")
			.trimmingCharacters(in: .whitespacesAndNewlines)
		var text = ""
		if let version = entry.app.currentVersion, !version.isEmpty {
			text = isolatedLTR(version)
		}
		if !description.isEmpty {
			text += (text.isEmpty ? "" : "  ") + description
		}
		return text
	}
}

// MARK: - Category chips
struct CatalogChipsBar: View {
	let categories: [CategoryChip]
	@Binding var selection: String?

	var body: some View {
		ScrollView(.horizontal, showsIndicators: false) {
			HStack(spacing: 10) {
				_chip(title: .localized("All"), isSelected: selection == nil) {
					selection = nil
				}

				ForEach(categories) { chip in
					_chip(title: chip.title, isSelected: selection == chip.key) {
						selection = chip.key
					}
				}
			}
			.padding(.horizontal, 16)
			.padding(.vertical, 4)
		}
		.frame(height: 48)
	}

	@ViewBuilder
	private func _chip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
		Text(verbatim: title)
			.font(AppFont.subheadline.weight(.semibold))
			.lineLimit(1)
			.foregroundStyle(isSelected ? Color.white : Color(uiColor: .label))
			.padding(.horizontal, 16)
			.padding(.vertical, 9)
			.background(
				Capsule().fill(isSelected ? Color.accentColor : AppTheme.pill)
			)
			.contentShape(Capsule())
			.onTapGesture(perform: action)
			.accessibilityAddTraits(.isButton)
	}
}
