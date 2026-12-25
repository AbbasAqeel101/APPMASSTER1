//
//  CatalogSearchLanding.swift
//  AppMaster
//
//  What the Search tab shows before anything is typed, like the App Store:
//  a few suggested apps and "Browse" tiles (most downloaded apps / games and
//  the categories added on the dashboard, e.g. football or movies).
//

import SwiftUI
import AltSourceKit
import NimbleViews

/// Small deterministic random generator (SplitMix64) used to rotate the search suggestions.
private struct _SeededGenerator: RandomNumberGenerator {
	private var _state: UInt64
	init(seed: UInt64) { _state = seed }
	mutating func next() -> UInt64 {
		_state &+= 0x9E3779B97F4A7C15
		var z = _state
		z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
		z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
		return z ^ (z >> 31)
	}
}

struct CatalogSearchLanding: View {
	let entries: [CatalogEntry]
	let catalog: CatalogSnapshot

	/// computed once per feed change (and every 3 days), not on every redraw
	private static var _cache: (key: String, suggestions: [CatalogEntry], tiles: [Any])?

	private var _content: (suggestions: [CatalogEntry], tiles: [_Tile]) {
		let key = catalog.key + "|\(Int(Date().timeIntervalSince1970 / (3 * 24 * 3600)))|\(Locale.current.identifier)|\(String.localized("Most Downloaded Apps"))"
		if let c = Self._cache, c.key == key, let tiles = c.tiles as? [_Tile] { return (c.suggestions, tiles) }
		let suggestions = _suggestions
		let tiles = _tiles
		if !entries.isEmpty { Self._cache = (key, suggestions, tiles) }
		return (suggestions, tiles)
	}

	private struct _Tile: Identifiable {
		let id: String
		let title: String
		let symbol: String
		let colors: [Color]
		let entries: () -> [CatalogEntry]
	}

	private static let _palette: [[Color]] = [
		[Color(red: 0.36, green: 0.62, blue: 0.98), Color(red: 0.20, green: 0.42, blue: 0.85)],
		[Color(red: 1.00, green: 0.62, blue: 0.30), Color(red: 0.92, green: 0.40, blue: 0.20)],
		[Color(red: 0.40, green: 0.80, blue: 0.50), Color(red: 0.20, green: 0.62, blue: 0.38)],
		[Color(red: 0.62, green: 0.50, blue: 0.98), Color(red: 0.42, green: 0.32, blue: 0.85)],
		[Color(red: 0.98, green: 0.45, blue: 0.62), Color(red: 0.85, green: 0.25, blue: 0.45)],
		[Color(red: 0.30, green: 0.78, blue: 0.82), Color(red: 0.15, green: 0.55, blue: 0.65)]
	]

	private func _byDownloads(_ list: [CatalogEntry]) -> [CatalogEntry] {
		list.enumerated()
			.sorted { lhs, rhs in
				let l = lhs.element.app.downloads ?? 0
				let r = rhs.element.app.downloads ?? 0
				return l != r ? l > r : lhs.offset < rhs.offset
			}
			.map(\.element)
	}

	/// AppMaster v58: the suggestions are no longer the same apps every time. Every 3 days a new
	/// random set of apps is picked (the same set all that time, so it does not jump while browsing).
	private var _suggestions: [CatalogEntry] {
		let pool = catalog.apps + catalog.games
		let candidates = (pool.isEmpty ? entries : pool).filter { $0.app.iconURL != nil }
		guard !candidates.isEmpty else { return Array(entries.prefix(5)) }

		let period = Int(Date().timeIntervalSince1970 / (3 * 24 * 3600))
		var generator = _SeededGenerator(seed: UInt64(truncatingIfNeeded: period) &* 0x9E3779B97F4A7C15 &+ 0xA5A5)
		// stable order first (feeds can arrive in a different order), then a seeded shuffle
		// the id is a built string: make it once per app, not at every comparison
		let ordered = candidates.map { (id: $0.id, entry: $0) }.sorted { $0.id < $1.id }.map(\.entry)
		return Array(ordered.shuffled(using: &generator).prefix(5))
	}

	private var _tiles: [_Tile] {
		var tiles: [_Tile] = []
		let apps = catalog.apps
		let games = catalog.games
		tiles.append(_Tile(id: "top-apps", title: .localized("Most Downloaded Apps"), symbol: "star.fill",
			colors: Self._palette[0], entries: { _byDownloads(apps) }))
		tiles.append(_Tile(id: "top-games", title: .localized("Most Downloaded Games"), symbol: "gamecontroller.fill",
			colors: Self._palette[1], entries: { _byDownloads(games) }))

		// categories added on the dashboard (football, movies ...)
		var index = 2
		for kind in [CompanyCatalog.Kind.apps, CompanyCatalog.Kind.games] {
			let tab = kind == .apps ? apps : games
			for name in catalog.categories(of: kind) {
				tiles.append(_Tile(id: "cat-\(name)", title: name, symbol: "square.grid.2x2.fill",
					colors: Self._palette[index % Self._palette.count], entries: { _byDownloads(tab.filter { $0.category == name }) }))
				index += 1
			}
		}
		return tiles
	}

	/// Computes the landing page ahead of time, so opening Search has nothing left to do.
	func prepare() { _ = _content }

	var body: some View {
		ScrollView {
			if entries.isEmpty {
				ProgressView().padding(.top, 80)
			} else {
				VStack(alignment: .leading, spacing: 24) {
					_suggestionsSection()
					_browseSection()
				}
				.padding(.vertical, 12)
			}
		}
	}

	@ViewBuilder
	private func _suggestionsSection() -> some View {
		VStack(alignment: .leading, spacing: 8) {
			Text(.localized("Suggestions"))
				.font(AppFont.title2.bold())
				.padding(.horizontal)
			VStack(spacing: 0) {
				ForEach(_content.suggestions) { entry in
					CatalogRowView(entry: entry)
						.padding(.horizontal)
						.padding(.vertical, 6)
					Divider().padding(.leading, 76)
				}
			}
		}
	}

	@ViewBuilder
	private func _browseSection() -> some View {
		VStack(alignment: .leading, spacing: 12) {
			Text(.localized("Browse"))
				.font(AppFont.title2.bold())
				.padding(.horizontal)
			LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
				ForEach(_content.tiles) { tile in
					NavigationLink {
						CatalogEntriesListView(title: tile.title, load: tile.entries)
					} label: {
						_tileView(tile)
					}
					.buttonStyle(.plain)
				}
			}
			.padding(.horizontal)
		}
	}

	@ViewBuilder
	private func _tileView(_ tile: _Tile) -> some View {
		ZStack(alignment: .bottomLeading) {
			LinearGradient(colors: tile.colors, startPoint: .topLeading, endPoint: .bottomTrailing)
			Image(systemName: tile.symbol)
				.font(.system(size: 44))
				.foregroundStyle(.white.opacity(0.35))
				.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
				.padding(12)
			Text(verbatim: tile.title)
				.font(AppFont.headline.bold())
				.foregroundStyle(.white)
				.multilineTextAlignment(.leading)
				.lineLimit(3)
				.padding(12)
		}
		.frame(height: 120)
		.clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
	}
}

// MARK: - A tile's apps
// AppMaster v58: a plain scroll list (not a List), so the row has no ">" disclosure arrow,
// exactly like the other app lists of the store.
struct CatalogEntriesListView: View {
	let title: String
	let load: () -> [CatalogEntry]
	/// sorted only when the tile is really opened
	@State private var entries: [CatalogEntry] = []
	@State private var _loaded = false
	@State private var _limit = 60

	var body: some View {
		ScrollView {
			LazyVStack(spacing: 0) {
				ForEach(entries.prefix(_limit)) { entry in
					CatalogRowView(entry: entry)
						.padding(.horizontal)
						.padding(.vertical, 6)
					Divider().padding(.leading, 76)
				}
				if entries.count > _limit {
					Color.clear
						.frame(height: 1)
						.onAppear { _limit += 60 }
				}
			}
			.padding(.vertical, 6)
		}
		.navigationTitle(title)
		.onAppear {
			if !_loaded { entries = load(); _loaded = true }
		}
		.navigationBarTitleDisplayMode(.inline)
		.overlay {
			if _loaded && entries.isEmpty {
				Text(.localized("No apps in this category"))
					.foregroundStyle(.secondary)
			}
		}
	}
}
