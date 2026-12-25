//
//  CatalogSearchView.swift
//  AppMaster
//
//  The search tab (the separate search button on the trailing edge of the
//  tab bar): searches every app and game of the company catalog.
//  The searchable text is normalized once in the background and the query is
//  matched after a short pause, so typing stays smooth.
//

import SwiftUI
import CoreData
import AltSourceKit
import NimbleViews

struct CatalogSearchView: View {
	@StateObject fileprivate var viewModel = SourcesViewModel.shared
	@State private var _searchText = ""
	@State fileprivate var _limit = 60
	@State fileprivate var _items: [CatalogSearchItem] = []
	@State fileprivate var _results: [CatalogEntry] = []

	@FetchRequest(
		entity: AltSource.entity(),
		sortDescriptors: [NSSortDescriptor(keyPath: \AltSource.name, ascending: true)],
		animation: .snappy
	) private var _sources: FetchedResults<AltSource>

	private struct _SearchKey: Hashable {
		let text: String
		let count: Int
	}

	private var _isSearching: Bool {
		!_searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
	}

	// MARK: Body
	var body: some View {
		NavigationStack {
			Group {
				if _isSearching {
					_resultsList()
				} else {
					let catalog = CompanyCatalog.snapshot(sources: Array(_sources), viewModel: viewModel)
					CatalogSearchLanding(entries: catalog.all, catalog: catalog)
				}
			}
			.navigationTitle(.localized("Search"))
			.searchable(text: $_searchText, prompt: Text(.localized("Apps and games")))
		}
		.task(id: Array(_sources)) {
			await viewModel.fetchSources(_sources)
		}
		.task(id: viewModel.revision) {
			let catalog = CompanyCatalog.snapshot(sources: Array(_sources), viewModel: viewModel)
			_items = await CatalogSearchCache.items(for: catalog)
		}
		.task(id: _SearchKey(text: _searchText, count: _items.count)) {
			if !_searchText.isEmpty {
				try? await Task.sleep(nanoseconds: 250_000_000)
				if Task.isCancelled { return }
			}
			let query = _searchText
			let items = _items
			// a newer letter cancels the older search instead of letting them pile up
			let work = Task.detached(priority: .userInitiated) {
				CatalogSearchIndex.search(query, in: items)
			}
			let found = await withTaskCancellationHandler {
				await work.value
			} onCancel: {
				work.cancel()
			}
			if Task.isCancelled { return }
			_results = found
			_limit = 60
		}
	}
}

// MARK: - Results
extension CatalogSearchView {
	@ViewBuilder
	fileprivate func _resultsList() -> some View {
		ScrollView {
			LazyVStack(spacing: 0) {
				ForEach(_results.prefix(_limit)) { entry in
					CatalogRowView(entry: entry)
						.padding(.horizontal)
						.padding(.vertical, 6)
					Divider().padding(.leading, 76)
				}
				if _results.count > _limit {
					Color.clear
						.frame(height: 1)
						.onAppear { _limit += 60 }
				}
			}
		}
		.scrollDismissesKeyboard(.interactively)
		.overlay {
			if _results.isEmpty {
				if viewModel.sources.isEmpty || _items.isEmpty {
					ProgressView()
				} else {
					Text(.localized("No Results"))
						.foregroundStyle(.secondary)
				}
			}
		}
	}
}

// MARK: - Prepared index
/// The index is built once per feed change and kept: it used to be rebuilt on every visit.
@MainActor
enum CatalogSearchCache {
	private static var _key = ""
	private static var _task: Task<[CatalogSearchItem], Never>?

	static func items(for catalog: CatalogSnapshot) async -> [CatalogSearchItem] {
		if catalog.key != _key || _task == nil {
			_key = catalog.key
			let entries = catalog.all
			_task = Task.detached(priority: .utility) { CatalogSearchIndex.build(from: entries) }
		}
		return await _task?.value ?? []
	}
}
