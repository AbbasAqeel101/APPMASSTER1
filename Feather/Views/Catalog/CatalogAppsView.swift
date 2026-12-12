//
//  CatalogAppsView.swift
//  AppMaster
//
//  The "Apps" and "Games" tabs: category chips on top (managed from the
//  dashboard), the company apps below, the bell button on the leading side
//  and (Apps tab) the download button that opens the Library of downloaded
//  apps, where apps are signed, installed and imported.
//

import SwiftUI
import CoreData
import AltSourceKit
import NimbleViews

struct CatalogAppsView: View {
	let kind: CompanyCatalog.Kind

	@StateObject private var viewModel = SourcesViewModel.shared
	@ObservedObject private var _prefs = UserCategoryPrefs.shared
	@ObservedObject private var _banners = TabBannersStore.shared
	@State private var _selectedCategory: String?
	@State private var _isLibraryPresenting = false
	@State private var _limit = 60
	// @State (not @StateObject): the scroll offset must NOT re-run this whole page on every frame;
	// only the pinned bar observes it
	@State private var _topBlur = TopBlurState()

	@FetchRequest(
		entity: AltSource.entity(),
		sortDescriptors: [NSSortDescriptor(keyPath: \AltSource.name, ascending: true)],
		animation: .snappy
	) private var _sources: FetchedResults<AltSource>

	private var _title: String {
		kind == .games ? .localized("Games") : .localized("Apps")
	}

	private var _allEntries: [CatalogEntry] {
		CompanyCatalog.entries(sources: Array(_sources), viewModel: viewModel)
	}

	private func _visible(from entries: [CatalogEntry], selected: String?) -> [CatalogEntry] {
		guard let selected else { return entries }
		if selected.hasPrefix("user:") {
			let keys = Set(_prefs.appKeys(of: selected))
			return entries.filter { keys.contains(CatalogKey.of($0.app)) }
		}
		return entries.filter { $0.category == selected }
	}

	/// A chip the person just hid/removed must not stay selected.
	private func _validSelection(_ categories: [CategoryChip]) -> String? {
		guard let selected = _selectedCategory else { return nil }
		return categories.contains(where: { $0.key == selected }) ? selected : nil
	}

	// MARK: Body
	var body: some View {
		let all = _allEntries
		let entries = CompanyCatalog.entries(of: kind, from: all)
		let baseCategories = CompanyCatalog.categories(of: kind, all: all, tab: entries)
		let categories = _prefs.chips(for: kind, base: baseCategories)
		let selected = _validSelection(categories)
		let visible = _visible(from: entries, selected: selected)

		NBNavigationView(_title, displayMode: .inline) {
				ScrollView {
					LazyVStack(alignment: .leading, spacing: 0) {
						// big title like the App Store; it scrolls away with the page
						Text(_title)
							.font(.system(size: 34, weight: .bold))
							.lineLimit(1)
							.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
							.padding(.horizontal, 16)

						// the category chips (the ones added from the dashboard), above the banners
						CatalogChipsBar(categories: categories, selection: $_selectedCategory)
							.padding(.top, 2)

						// App Store style banners (only on the "All" chip)
						let banners = _banners.banners(for: kind)
						if selected == nil, !banners.isEmpty, let repository = all.first?.repository {
							TabBannersSection(banners: banners, repo: repository, sourceURL: all.first?.sourceURL)
								.padding(.top, 4)
								.padding(.bottom, 10)
						}

						// "Recently updated": the apps whose update was approved from the platform,
						// in the order they were updated (All chip only)
						let recent = selected == nil ? _recentlyUpdated(visible) : []
						if selected == nil {
							Text(.localized("Recently Updated"))
								.font(.system(size: 22, weight: .bold))
								.frame(maxWidth: .infinity, alignment: .leading)
								.padding(.horizontal, 16)
								.padding(.top, 6)
								.padding(.bottom, 4)
							_rows(recent)
							Color.clear.frame(height: 10)
						}

						// inside a category the apps start a little lower, away from the chips
						if selected != nil {
							Color.clear.frame(height: 14)
						}

						// the apps shown under "Recently updated" are not repeated below
						let recentIDs = Set(recent.map(\.id))
						_rows(Array(visible.filter { !recentIDs.contains($0.id) }.prefix(_limit)))

						if visible.count > _limit {
							Color.clear
								.frame(height: 1)
								.onAppear { _limit += 60 }
						}
					}
					.padding(.bottom, 24)
					.topOffsetProbe()
				}
				.tracksTopOffset(_topBlur)
				.onChange(of: _selectedCategory) { _ in _limit = 60 }
				.overlay {
					if visible.isEmpty {
						_placeholder()
					}
				}
				.refreshable {
					await viewModel.fetchSources(_sources, refresh: true)
					await TabBannersStore.shared.refresh()
				}
				// the page starts under the buttons bar (drawn outside, see pinnedTopBar below)
				// the page starts under the buttons (they scroll away with it, see scrollAwayTopBar)
				.safeAreaInset(edge: .top, spacing: 0) {
					Color.clear.frame(height: 52)
				}
			.background(AppTheme.background.ignoresSafeArea())
			// no gray bar: the page is plain black like the App Store
			.toolbar(.hidden, for: .navigationBar)
			.sheet(isPresented: $_isLibraryPresenting) {
				LibraryView()
			}
		}
		// the download button and the bell are drawn OUTSIDE the navigation stack and the scroll
		// view: they stay exactly where they are, while scrolling and while pulling to refresh
		.scrollAwayTopBar(state: _topBlur) { _fixedButtons }
		.task(id: Array(_sources)) {
			await viewModel.fetchSources(_sources)
		}
		.task {
			await TabBannersStore.shared.refresh()
		}
	}

	/// Download (Library) + bell, both white, inside one grey translucent pill, on the physical left.
	private var _fixedButtons: some View {
		HStack(spacing: 0) {
			HStack(spacing: 4) {
				// the Library of downloaded apps is reachable from both Apps and Games
				Button {
					_isLibraryPresenting = true
				} label: {
					BrownCircleIcon(systemName: "arrow.down.circle")
				}
				.buttonStyle(.plain)
				NotificationBellButton(circled: true)
			}
			.padding(.horizontal, 6)
			// dark grey / near black, like the Library's own buttons pill
			.background(Capsule().fill(Color(white: 0.11)))
			.overlay(Capsule().strokeBorder(Color.white.opacity(0.07), lineWidth: 1))
			Spacer(minLength: 0)
		}
		// always on the physical left side, whatever the language direction is
		.environment(\.layoutDirection, .leftToRight)
		.padding(.horizontal, 16)
		.padding(.top, 2)
		.padding(.bottom, 2)
		.frame(maxWidth: .infinity)
	}

	@ViewBuilder
	private func _rows(_ entries: [CatalogEntry]) -> some View {
		ForEach(entries) { entry in
			VStack(spacing: 0) {
				CatalogRowView(entry: entry)
					.buttonStyle(.plain)
					.padding(.horizontal, 16)
					.padding(.vertical, 10)
				Divider()
					.padding(.leading, 86)
			}
		}
	}

	/// Apps updated in the last 7 days. They are listed in the order they were updated
	/// (the first updated app first, the last updated one at the end).
	private static let _recentNewestFirst = false

	private func _recentlyUpdated(_ entries: [CatalogEntry]) -> [CatalogEntry] {
		let dated: [(CatalogEntry, Date)] = entries.compactMap { entry in
			guard let date = entry.app.updateDate else { return nil }
			return (entry, date)
		}
		let recent = dated.filter { $0.0.app.isNewUpdate }
		// nothing in the last 7 days: the last updated app stays in the section
		if recent.isEmpty {
			if let latest = dated.max(by: { $0.1 < $1.1 }) { return [latest.0] }
			return []
		}
		let sorted = recent.sorted { Self._recentNewestFirst ? $0.1 > $1.1 : $0.1 < $1.1 }
		return Array(sorted.prefix(20).map { $0.0 })
	}

	@ViewBuilder
	private func _placeholder() -> some View {
		if viewModel.sources.isEmpty {
			ProgressView()
		} else {
			VStack(spacing: 8) {
				Image(systemName: "square.grid.2x2")
					.font(.system(size: 40))
					.foregroundStyle(.secondary)
				Text(.localized(_selectedCategory == nil ? "No apps yet" : "No apps in this category"))
					.font(AppFont.headline)
			}
		}
	}
}
