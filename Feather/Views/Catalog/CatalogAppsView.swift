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
			VStack(spacing: 0) {
				// the download button and the bell live OUTSIDE the scroll view: they never move,
				// not even when the page is pulled down to refresh
				_fixedButtons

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
						if !recent.isEmpty {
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
				}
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
			}
			.background(AppTheme.background.ignoresSafeArea())
			// no gray bar: the page is plain black like the App Store
			.toolbar(.hidden, for: .navigationBar)
			.sheet(isPresented: $_isLibraryPresenting) {
				LibraryView()
			}
		}
		.task(id: Array(_sources)) {
			await viewModel.fetchSources(_sources)
		}
		.task {
			await TabBannersStore.shared.refresh()
		}
	}

	/// Download (Library) + bell, in dark brown circles with white icons, on the physical left.
	private var _fixedButtons: some View {
		HStack(spacing: 10) {
			// the Library of downloaded apps is reachable from both Apps and Games
			Button {
				_isLibraryPresenting = true
			} label: {
				BrownCircleIcon(systemName: "arrow.down.circle")
			}
			.buttonStyle(.plain)
			NotificationBellButton(circled: true)
			Spacer(minLength: 0)
		}
		// always on the physical left side, whatever the language direction is
		.environment(\.layoutDirection, .leftToRight)
		.padding(.horizontal, 16)
		.padding(.top, 4)
		.padding(.bottom, 2)
		.background(AppTheme.background)
		.zIndex(1)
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
			guard entry.app.isNewUpdate, let date = entry.app.updateDate else { return nil }
			return (entry, date)
		}
		let sorted = dated.sorted { Self._recentNewestFirst ? $0.1 > $1.1 : $0.1 < $1.1 }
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
