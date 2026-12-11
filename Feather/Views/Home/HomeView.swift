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

/// A bar drawn OUTSIDE the navigation stack and its scroll view: it cannot move with the
/// page, not while scrolling and not while pulling down to refresh.
struct PinnedTopBarModifier<Bar: View>: ViewModifier {
	@ObservedObject private var _tracker = PushedDetailTracker.shared
	let bar: Bar

	func body(content: Content) -> some View {
		ZStack(alignment: .top) {
			content
			// like the App Store's bar: the page passes behind the buttons BLURRED
			// (no black block, no dark fade), the blur fades out smoothly downwards
			_TopBlurStrip()
				.opacity(_tracker.count > 0 ? 0 : 1)
				.allowsHitTesting(false)
			bar
				.opacity(_tracker.count > 0 ? 0 : 1)
				.allowsHitTesting(_tracker.count == 0)
		}
	}
}

/// A blur (the system material) over the status bar + the pinned bar, strongest at the very top
/// and fading to nothing just below the buttons.
private struct _TopBlurStrip: View {
	private var _topInset: CGFloat {
		UIApplication.shared.connectedScenes
			.compactMap { ($0 as? UIWindowScene)?.keyWindow?.safeAreaInsets.top }
			.first ?? 54
	}

	var body: some View {
		let solid = _topInset + 44
		let fade: CGFloat = 26
		Rectangle()
			.fill(.ultraThinMaterial)
			.environment(\.colorScheme, .dark)
			.frame(height: solid + fade)
			.mask(
				VStack(spacing: 0) {
					Color.black.frame(height: solid)
					LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
						.frame(height: fade)
				}
			)
			.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
			.ignoresSafeArea()
	}
}

extension View {
	func pinnedTopBar<Bar: View>(@ViewBuilder _ bar: () -> Bar) -> some View {
		modifier(PinnedTopBarModifier(bar: bar()))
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
			}
			.background(AppTheme.background.ignoresSafeArea())
			// no navigation bar and no dark "curtain" under the status bar: the title and the profile
			// button are drawn by the overlay below and never move while the page scrolls
			.toolbar(.hidden, for: .navigationBar)
			.modifier(NoTopScrollEdgeEffect())
			.sheet(isPresented: $_isProfilePresenting) {
				ProfileView()
			}
		}
		.pinnedTopBar {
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
