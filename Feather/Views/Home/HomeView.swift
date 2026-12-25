//
//  HomeView.swift
//  AppMaster
//
//  App Store-style Home tab. Reads the company catalog source (added
//  automatically on first launch, see FeatherApp._addCompanySource) and
//  renders:
//   - a "Featured" section built from the source's `featuredApps` list
//   - one horizontally-scrolling row per distinct `app.category` value
//
//  Both `featuredApps` and `category` are already part of the AltStore
//  JSON format (see AltSourceKit/ASRepository.swift) and are populated by
//  whatever the dashboard's app-catalog-feed function outputs — so
//  "featuring" an app or naming a list is just setting those fields when
//  the app is added/edited on the dashboard, no extra iOS work needed.
//

import SwiftUI
import CoreData
import AltSourceKit
import NimbleViews
import NukeUI

// MARK: - Toolbar item without the system glass capsule
/// On iOS 26 every toolbar item is drawn inside a big round "glass" button, which
/// left our avatar/logo floating in the middle of an empty circle. This wrapper
/// removes that background (iOS 26+) so the image itself is the circle and fills
/// it edge to edge. On older iOS versions it is just a regular ToolbarItem.
struct AvatarToolbarItem<Content: View>: ToolbarContent {
	private let _placement: ToolbarItemPlacement
	private let _content: Content

	init(placement: ToolbarItemPlacement, @ViewBuilder content: () -> Content) {
		self._placement = placement
		self._content = content()
	}

	var body: some ToolbarContent {
		if #available(iOS 26.0, *) {
			ToolbarItem(placement: _placement) { _content }
				.sharedBackgroundVisibility(.hidden)
		} else {
			ToolbarItem(placement: _placement) { _content }
		}
	}
}

/// Removes the soft dark edge iOS 26 draws under the status bar when content scrolls beneath it.
struct NoTopScrollEdgeEffect: ViewModifier {
	func body(content: Content) -> some View {
		if #available(iOS 26.0, *) {
			content.scrollEdgeEffectHidden(true, for: .top)
		} else {
			content
		}
	}
}

/// How many app pages are open on top of the tabs (the pinned bars hide while one is open).
final class PushedDetailTracker: ObservableObject {
	static let shared = PushedDetailTracker()
	@Published var count = 0
}

/// Height of the pinned header band. The page itself starts BELOW it (real layout, see
/// `pinnedHeaderSpace`), so nothing of the page can ever pass behind or over the buttons.
let kPinnedBarHeight: CGFloat = 50

/// How far the page has been scrolled up (0 at rest, never negative: pulling the page DOWN
/// does not count, so the header stays exactly where it is).
final class TopBlurState: ObservableObject {
	@Published var offset: CGFloat = 0
	var baseline: CGFloat?
}

private struct _TopOffsetKey: PreferenceKey {
	static var defaultValue: CGFloat? = nil
	static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) { value = nextValue() ?? value }
}

extension View {
	/// Put on the ScrollView: reports the scroll distance into `state`.
	func tracksTopOffset(_ state: TopBlurState) -> some View {
		self
			.coordinateSpace(name: "amTopScroll")
			.onPreferenceChange(_TopOffsetKey.self) { value in
				guard let value else { return }
				if state.baseline == nil { state.baseline = value }
				let v = max(0, (state.baseline ?? value) - value)
				if abs(state.offset - v) > 0.5 { state.offset = v }
			}
	}

	/// Put on the content INSIDE the ScrollView (its top edge is what is measured).
	func topOffsetProbe() -> some View {
		background(
			GeometryReader { proxy in
				Color.clear.preference(key: _TopOffsetKey.self,
									   value: proxy.frame(in: .named("amTopScroll")).minY)
			}
		)
	}

	/// A header that behaves like the App Store's "Today": it never moves down when the page is
	/// pulled down, and when the page is scrolled it leaves upwards together with it.
	func scrollAwayTopBar<Bar: View>(state: TopBlurState, @ViewBuilder _ bar: () -> Bar) -> some View {
		modifier(ScrollAwayTopBarModifier(state: state, bar: bar()))
	}
}

private struct _FollowsScroll<Content: View>: View {
	@ObservedObject var state: TopBlurState
	let content: Content
	var body: some View { content.offset(y: -state.offset) }
}

struct ScrollAwayTopBarModifier<Bar: View>: ViewModifier {
	@ObservedObject private var _tracker = PushedDetailTracker.shared
	let state: TopBlurState
	let bar: Bar

	func body(content: Content) -> some View {
		ZStack(alignment: .top) {
			content
			_FollowsScroll(state: state, content:
				bar
					.frame(height: kPinnedBarHeight)
					.opacity(_tracker.count > 0 ? 0 : 1)
					.allowsHitTesting(_tracker.count == 0)
			)
		}
	}
}

/// A bar drawn OUTSIDE the navigation stack and its scroll view: it cannot move with the
/// page, not while scrolling and not while pulling down to refresh.
struct PinnedTopBarModifier<Bar: View>: ViewModifier {
	@ObservedObject private var _tracker = PushedDetailTracker.shared
	let bar: Bar

	func body(content: Content) -> some View {
		ZStack(alignment: .top) {
			content
			bar
				.frame(height: kPinnedBarHeight)
				.opacity(_tracker.count > 0 ? 0 : 1)
				.allowsHitTesting(_tracker.count == 0)
		}
	}
}

extension View {
	func pinnedTopBar<Bar: View>(@ViewBuilder _ bar: () -> Bar) -> some View {
		modifier(PinnedTopBarModifier(bar: bar()))
	}

	/// Puts the page BELOW the pinned header band: the scroll view's own edge is the cut line,
	/// so banners disappear exactly there and never reach the title / buttons.
	func belowPinnedHeader() -> some View {
		VStack(spacing: 0) {
			Color.clear.frame(height: kPinnedBarHeight)
			self
		}
		.background(AppTheme.background.ignoresSafeArea())
	}
}

/// Diameter of the round Home toolbar buttons (company logo + profile photo).
let kHomeToolbarAvatarSize: CGFloat = 38

// MARK: - Company icon button (Home toolbar, where the bell used to be)
struct CompanyIconButton: View {
	@State private var _isPresenting = false

	var body: some View {
		Button {
			_isPresenting = true
		} label: {
			Image("AppMasterGlyph")
				.renderingMode(.original)
				.appIconStyle(size: kHomeToolbarAvatarSize, isCircle: true)
		}
		.buttonStyle(.plain)
		.sheet(isPresented: $_isPresenting) {
			NBNavigationView(.localized("About")) {
				AboutView()
					.toolbar {
						ToolbarItem(placement: .topBarTrailing) {
							Button(.localized("Done")) { _isPresenting = false }
						}
					}
			}
		}
	}
}

// MARK: - View
struct HomeView: View {
	static let companySourceIdentifier = AppMasterConfig.companySourceIdentifier

	@StateObject private var viewModel = SourcesViewModel.shared
	@ObservedObject private var _layoutStore = HomeLayoutStore.shared
	@State private var _isProfilePresenting = false
	// @State (not @StateObject): the scroll offset must NOT re-run the whole Home on every frame
	@State private var _topBlur = TopBlurState()

	@FetchRequest(
		entity: AltSource.entity(),
		sortDescriptors: [NSSortDescriptor(keyPath: \AltSource.name, ascending: true)],
		animation: .snappy
	) private var _sources: FetchedResults<AltSource>

	private var _companySource: AltSource? {
		_sources.first(where: { $0.identifier == Self.companySourceIdentifier })
	}

	private var _companyRepo: ASRepository? {
		guard let source = _companySource else { return nil }
		return viewModel.sources[source]
	}

	// MARK: Body
	var body: some View {
		NBNavigationView("") {
			ScrollView {
				VStack(alignment: .leading, spacing: 28) {
					// the Home is empty until sections are added from the dashboard
					if let repo = _companyRepo {
						ForEach(_blocks) { block in
							_blockView(block, repo: repo)
						}
					}
				}
				// room for the pinned header (the page starts right under it)
				.padding(.top, 62)
				.padding(.bottom, 12)
				.topOffsetProbe()
			}
			.tracksTopOffset(_topBlur)
			.background(AppTheme.background.ignoresSafeArea())
			// no navigation bar and no dark "curtain" under the status bar: the title and the profile
			// button are drawn by the overlay below and never move while the page scrolls
			.toolbar(.hidden, for: .navigationBar)
			.modifier(NoTopScrollEdgeEffect())
			// pushed, not a sheet: the tab bar stays visible in Profile and Settings
			.navigationDestination(isPresented: $_isProfilePresenting) {
				ProfileView()
			}
		}
		.scrollAwayTopBar(state: _topBlur) {
			HStack(alignment: .center) {
				Text(.localized("Today"))
					.font(.system(size: 30, weight: .bold))
					.foregroundStyle(.white)
					.shadow(color: .black.opacity(0.55), radius: 6, x: 0, y: 1)
					.lineLimit(1)
					.fixedSize(horizontal: true, vertical: false)
				Spacer(minLength: 0)
				Button {
					_isProfilePresenting = true
				} label: {
					ProfileToolbarIcon()
				}
				.buttonStyle(.plain)
			}
			.frame(maxWidth: .infinity)
			.padding(.horizontal, 16)
			.padding(.top, 4)
			.opacity(_isProfilePresenting ? 0 : 1)
			.allowsHitTesting(!_isProfilePresenting)
		}
		.task(id: Array(_sources)) {
			await viewModel.fetchSources(_sources)
		}
		.task {
			await _layoutStore.refresh()
		}
		.refreshable {
			await _layoutStore.refresh()
			await viewModel.fetchSources(_sources, refresh: true)
		}
	}

	/// Sections come only from the dashboard; nothing is shown until they are added.
	private var _blocks: [HomeLayoutBlock] {
		_layoutStore.blocks ?? []
	}

	@ViewBuilder
	private func _blockView(_ block: HomeLayoutBlock, repo: ASRepository) -> some View {
		switch block.kind {
		case "slides":
			HomeSlidesSection(block: block, repo: repo, sourceURL: _companySource?.sourceURL)
		case "bundles":
			HomeBundlesSection(block: block, repo: repo, sourceURL: _companySource?.sourceURL)
		case "marquee":
			HomeMarqueeSection(block: block, repo: repo, sourceURL: _companySource?.sourceURL)
		case "featured":
			HomeFeaturedSection(block: block, repo: repo, sourceURL: _companySource?.sourceURL)
		case "apps":
			HomeAppsRowSection(block: block, repo: repo, sourceURL: _companySource?.sourceURL)
		case "lists":
			HomeListsSection(block: block, repo: repo, sourceURL: _companySource?.sourceURL)
		default:
			EmptyView()
		}
	}
}
