//
//  HomeLayout.swift
//  AppMaster
//
//  The order and content of the Home sections come from the dashboard
//  (Banner management > Home layout, served by the `home-layout` function):
//   - slides   : a carousel of cards (image / GIF / video + app icon, name,
//                title, subtitle and a download button)
//   - marquee  : moving rows of app icons
//   - featured : the classic "Featured" carousel
//   - lists    : the category rows (Apps / Games)
//

import SwiftUI
import Combine
import AVFoundation
import ImageIO
import AltSourceKit
import NimbleViews
import Nuke
import NukeUI

// MARK: - Model
struct HomeLayoutApp: Codable, Hashable {
	var name: String?
	var icon: String?
	var bundle_id: String?
	var ipa_url: String?
}

struct HomeLayoutSlide: Codable, Hashable {
	var media_type: String?
	var media_url: String?
	var title: String?
	var subtitle: String?
	var app: HomeLayoutApp?
}

/// One card of a "bundle" section (App Store style): a picture / video, texts and several apps.
struct HomeLayoutCard: Codable, Hashable {
	var media_type: String?
	var media_url: String?
	var label: String?
	var title: String?
	var subtitle: String?
	var apps: [HomeLayoutApp]?
}

struct HomeLayoutBlock: Codable, Identifiable, Hashable {
	var id: String
	var kind: String
	var title: String?
	var slides: [HomeLayoutSlide]?
	var cards: [HomeLayoutCard]?
	var apps: [HomeLayoutApp]?
}

private struct HomeLayoutResponse: Codable {
	var blocks: [HomeLayoutBlock]
}

// MARK: - Store
@MainActor
final class HomeLayoutStore: ObservableObject {
	static let shared = HomeLayoutStore()

	/// nil = nothing known yet (the classic Home is shown)
	@Published private(set) var blocks: [HomeLayoutBlock]?

	private let _cacheKey = "appmaster.home.layout.cache"
	private let _url = URL(string: "https://seemtaruyoixqdfdqwfv.supabase.co/functions/v1/home-layout")!

	private init() {
		if let data = UserDefaults.standard.data(forKey: _cacheKey),
		   let response = try? JSONDecoder().decode(HomeLayoutResponse.self, from: data) {
			blocks = response.blocks
		}
	}

	func refresh() async {
		var request = URLRequest(url: _url)
		request.cachePolicy = .reloadIgnoringLocalCacheData
		request.timeoutInterval = 15
		guard let (data, response) = try? await URLSession.shared.data(for: request),
			  (response as? HTTPURLResponse)?.statusCode == 200,
			  let decoded = try? JSONDecoder().decode(HomeLayoutResponse.self, from: data) else { return }
		UserDefaults.standard.set(data, forKey: _cacheKey)
		blocks = decoded.blocks
	}
}

// MARK: - Matching a dashboard app with the catalog app
enum HomeLayoutMatcher {
	static func resolve(_ app: HomeLayoutApp?, in repo: ASRepository) -> ASRepository.App? {
		guard let app else { return nil }
		if let ipa = app.ipa_url, !ipa.isEmpty,
		   let found = repo.apps.first(where: { $0.downloadURL?.absoluteString == ipa }) {
			return found
		}
		if let bundle = app.bundle_id, !bundle.isEmpty {
			return repo.apps.first(where: { $0.id == bundle })
		}
		return nil
	}
}

/// Built once per section so every tile is matched with a dictionary lookup
/// instead of scanning the whole catalog each time.
struct HomeLayoutIndex {
	private var _byIPA: [String: ASRepository.App] = [:]
	private var _byBundle: [String: ASRepository.App] = [:]

	init(_ repo: ASRepository) {
		for app in repo.apps {
			if let ipa = app.downloadURL?.absoluteString, _byIPA[ipa] == nil { _byIPA[ipa] = app }
			if let id = app.id, _byBundle[id] == nil { _byBundle[id] = app }
		}
	}

	func resolve(_ app: HomeLayoutApp?) -> ASRepository.App? {
		guard let app else { return nil }
		if let ipa = app.ipa_url, !ipa.isEmpty, let found = _byIPA[ipa] { return found }
		if let bundle = app.bundle_id, !bundle.isEmpty { return _byBundle[bundle] }
		return nil
	}
}

// MARK: - Video (looping, fills its frame, with sound + a mute button like the App Store)

/// Global sound state of the store videos. The sound is ON by default; the mute button of any
/// video switches it for all of them and the choice is remembered. Only ONE playing video has
/// sound at a time (the one that started first), so two visible banners never talk together.
@MainActor
final class VideoSound: ObservableObject {
	static let shared = VideoSound()
	private static let _key = "AppMaster.videoMuted"

	@Published var isMuted: Bool {
		didSet {
			UserDefaults.standard.set(isMuted, forKey: Self._key)
			applyAll()
		}
	}

	private struct Weak { weak var view: LoopingPlayerView? }
	private var _playing: [Weak] = []

	private init() {
		isMuted = UserDefaults.standard.bool(forKey: Self._key)
	}

	fileprivate func started(_ view: LoopingPlayerView) {
		_playing.removeAll { $0.view == nil || $0.view === view }
		_playing.append(Weak(view: view))
		applyAll()
	}

	fileprivate func stopped(_ view: LoopingPlayerView) {
		_playing.removeAll { $0.view == nil || $0.view === view }
		applyAll()
	}

	private func applyAll() {
		_playing.removeAll { $0.view == nil }
		for (index, item) in _playing.enumerated() {
			item.view?.setMuted(isMuted || index != 0)
		}
	}
}

fileprivate final class LoopingPlayerView: UIView {
	private let _playerLayer = AVPlayerLayer()
	/// the same video (same player, decoded once) filling the whole card, behind the texts
	private let _backdropLayer = AVPlayerLayer()
	/// set on wide video cards: the sharp video takes this height at the top
	var topHeight: CGFloat? { didSet { setNeedsLayout() } }
	private var _player: AVQueuePlayer?
	private var _looper: AVPlayerLooper?
	private var _url: URL?
	/// what SwiftUI asks for (the card is the active one / is on screen)
	private var _wantsPlay = false
	/// what is really happening: wanted AND the app is in front AND the banner is really
	/// in front of the person's eyes (not scrolled away, not on another tab, not under a sheet)
	private var _isPlayingNow = false
	private var _appActive = UIApplication.shared.applicationState == .active
	private var _timer: Timer?
	private var _bag = Set<AnyCancellable>()

	func configure(url: URL) {
		// the video has sound: play it through the playback session (works with the silent
		// switch on) and let other apps' audio continue
		try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])

		let player = AVQueuePlayer()
		player.isMuted = true // the registry unmutes the one that should talk
		player.preventsDisplaySleepDuringVideoPlayback = false
		_looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(asset: BannerWarmup.videoAsset(for: url)))
		_playerLayer.player = player
		if topHeight != nil {
			_backdropLayer.videoGravity = .resizeAspectFill
			_backdropLayer.player = player
			layer.addSublayer(_backdropLayer)
		}
		layer.addSublayer(_playerLayer)
		clipsToBounds = true
		// fills the card; a wide video already has a card of its own shape
		_playerLayer.videoGravity = .resizeAspectFill
		_player = player
		_url = url

		// leaving the app: the sound stops AT ONCE (not after iOS suspends the app);
		// coming back: it resumes only if the banner is still in front
		let center = NotificationCenter.default
		center.publisher(for: UIApplication.willResignActiveNotification)
			.sink { [weak self] _ in self?._appActive = false; self?.evaluate() }
			.store(in: &_bag)
		center.publisher(for: UIApplication.didEnterBackgroundNotification)
			.sink { [weak self] _ in self?._appActive = false; self?.evaluate() }
			.store(in: &_bag)
		center.publisher(for: UIApplication.didBecomeActiveNotification)
			.sink { [weak self] _ in self?._appActive = true; self?.reattachAndEvaluate() }
			.store(in: &_bag)
		center.publisher(for: UIApplication.willEnterForegroundNotification)
			.sink { [weak self] _ in self?.reattachAndEvaluate() }
			.store(in: &_bag)
		center.publisher(for: AVAudioSession.interruptionNotification)
			.sink { [weak self] note in
				if let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
				   AVAudioSession.InterruptionType(rawValue: raw) == .ended {
					self?.reattachAndEvaluate()
				}
			}
			.store(in: &_bag)

		// scrolling, switching tabs, opening the profile / a sheet: checked several times a second
		let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in self?.evaluate() }
		RunLoop.main.add(timer, forMode: .common)
		_timer = timer
	}

	override func layoutSubviews() {
		super.layoutSubviews()
		CATransaction.begin()
		CATransaction.setDisableActions(true)
		_backdropLayer.frame = bounds
		_playerLayer.frame = CGRect(x: 0, y: 0, width: bounds.width, height: topHeight ?? bounds.height)
		CATransaction.commit()
	}

	func teardown() {
		_timer?.invalidate()
		_timer = nil
		_wantsPlay = false
		apply(false)
	}

	override func didMoveToWindow() {
		super.didMoveToWindow()
		evaluate()
	}

	private func reattachAndEvaluate() {
		// iOS detaches the picture after a background trip: re-attach it
		if let player = _player {
			_playerLayer.player = nil
			_playerLayer.player = player
			if topHeight != nil {
				_backdropLayer.player = nil
				_backdropLayer.player = player
			}
		}
		evaluate()
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.evaluate() }
	}

	/// Is this banner really in front of the person right now?
	private var _isReallyVisible: Bool {
		guard let window, window.windowScene?.activationState != .background else { return false }
		// hidden / transparent (another tab, a faded page)
		var node: UIView? = self
		while let view = node {
			if view.isHidden || view.alpha < 0.05 { return false }
			node = view.superview
		}
		// covered by a sheet (profile, library, notifications...) that is not the one holding us
		if let root = window.rootViewController {
			var top = root
			while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
			if top !== root, !isDescendant(of: top.view) { return false }
		}
		// scrolled away: at least half of the banner must be inside the free area of the screen
		// (between the pinned top bar and the tab bar)
		let frame = convert(bounds, to: window)
		guard frame.width > 1, frame.height > 1 else { return false }
		let free = window.bounds.inset(by: UIEdgeInsets(top: window.safeAreaInsets.top + 50, left: 0, bottom: 90, right: 0))
		let shown = frame.intersection(free)
		guard !shown.isNull else { return false }
		return shown.width * shown.height >= frame.width * frame.height * 0.5
	}

	private func evaluate() {
		if let url = _url, let size = _player?.currentItem?.presentationSize, size.width > 1 {
			Task { @MainActor in VideoShapes.shared.report(url, size: size) }
		}
		apply(_wantsPlay && _appActive && _isReallyVisible)
	}

	private func apply(_ playing: Bool) {
		guard let player = _player else { return }
		if playing == _isPlayingNow {
			// already as wanted: just make sure iOS did not leave it paused
			if playing, player.rate == 0 { player.play() }
			return
		}
		_isPlayingNow = playing
		if playing {
			try? AVAudioSession.sharedInstance().setActive(true)
			player.play()
			Task { @MainActor in VideoSound.shared.started(self) }
		} else {
			player.pause()
			player.isMuted = true // silent at once, whatever happens next
			Task { @MainActor in VideoSound.shared.stopped(self) }
		}
	}

	func setPlaying(_ playing: Bool) {
		_wantsPlay = playing
		evaluate()
	}

	func setMuted(_ muted: Bool) {
		_player?.isMuted = muted || !_isPlayingNow
	}
}

private struct LoopingVideoView: UIViewRepresentable {
	let url: URL
	let isPlaying: Bool
	var topHeight: CGFloat? = nil

	func makeUIView(context: Context) -> UIView {
		let view = LoopingPlayerView()
		view.backgroundColor = .clear
		view.topHeight = topHeight
		view.configure(url: url)
		view.setPlaying(isPlaying)
		return view
	}

	func updateUIView(_ uiView: UIView, context: Context) {
		(uiView as? LoopingPlayerView)?.topHeight = topHeight
		(uiView as? LoopingPlayerView)?.setPlaying(isPlaying)
	}

	static func dismantleUIView(_ uiView: UIView, coordinator: ()) {
		(uiView as? LoopingPlayerView)?.teardown()
	}
}

/// Speaker button over a video card (App Store style). Shown only when the video has sound.
struct VideoMuteButton: View {
	let url: URL
	@ObservedObject private var _sound = VideoSound.shared

	var body: some View {
		Button {
			_sound.isMuted.toggle()
		} label: {
			Image(systemName: _sound.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
				.font(.system(size: 15, weight: .semibold))
				.foregroundStyle(.white)
				.frame(width: 36, height: 36)
				.background(Circle().fill(Color.black.opacity(0.55)))
				.background(Circle().fill(.ultraThinMaterial))
				.contentShape(Circle())
		}
		.buttonStyle(.plain)
		.environment(\.colorScheme, .dark)
	}
}

// MARK: - GIF
private enum GIFLoader {
	/// AppMaster v58: a GIF is downloaded + decoded ONCE (at launch, by BannerWarmup) and then shown
	/// instantly every time the tab is opened.
	private static let _cache = NSCache<NSURL, UIImage>()

	static func cached(_ url: URL) -> UIImage? { _cache.object(forKey: url as NSURL) }

	static func load(_ url: URL) async -> UIImage? {
		if let hit = cached(url) { return hit }
		guard let (data, _) = try? await URLSession.shared.data(from: url) else { return nil }
		let image = await Task.detached(priority: .userInitiated) { decode(data) }.value
		if let image { _cache.setObject(image, forKey: url as NSURL) }
		return image
	}

	private static func decode(_ data: Data) -> UIImage? {
		guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
		let count = CGImageSourceGetCount(source)
		guard count > 0 else { return nil }
		if count == 1 { return UIImage(data: data) }

		let step = max(1, count / 40)
		let options: [CFString: Any] = [
			kCGImageSourceCreateThumbnailFromImageAlways: true,
			kCGImageSourceCreateThumbnailWithTransform: true,
			kCGImageSourceThumbnailMaxPixelSize: 480
		]
		var frames: [UIImage] = []
		var total: Double = 0
		var index = 0
		while index < count {
			if let cg = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) {
				frames.append(UIImage(cgImage: cg))
			}
			var delay = 0.1
			if let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
			   let gif = props[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
				let unclamped = gif[kCGImagePropertyGIFUnclampedDelayTime] as? Double
				let clamped = gif[kCGImagePropertyGIFDelayTime] as? Double
				delay = unclamped ?? clamped ?? 0.1
				if delay < 0.02 { delay = 0.1 }
			}
			total += delay * Double(step)
			index += step
		}
		guard !frames.isEmpty else { return nil }
		return UIImage.animatedImage(with: frames, duration: total)
	}
}

private struct AnimatedImageView: UIViewRepresentable {
	let image: UIImage?

	func makeUIView(context: Context) -> UIImageView {
		let view = UIImageView()
		view.contentMode = .scaleAspectFill
		view.clipsToBounds = true
		view.setContentHuggingPriority(.defaultLow, for: .horizontal)
		view.setContentHuggingPriority(.defaultLow, for: .vertical)
		view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
		return view
	}

	func updateUIView(_ uiView: UIImageView, context: Context) {
		if uiView.image !== image {
			uiView.image = image
			if image != nil { uiView.startAnimating() }
		}
	}
}

private struct GIFView: View {
	let url: URL
	@State private var _image: UIImage?

	init(url: URL) {
		self.url = url
		self.__image = State(initialValue: GIFLoader.cached(url))
	}

	var body: some View {
		AnimatedImageView(image: _image)
			.task(id: url) {
				if _image == nil { _image = await GIFLoader.load(url) }
			}
	}
}

// MARK: - Whole videos
/// Width / height of every banner video, reported by the player itself (works for HLS too).
@MainActor
final class VideoShapes: ObservableObject {
	static let shared = VideoShapes()
	private static let _key = "AppMaster.videoShapes2"

	@Published private(set) var ratios: [String: Double]

	private init() {
		ratios = UserDefaults.standard.dictionary(forKey: Self._key) as? [String: Double] ?? [:]
	}

	func report(_ url: URL, size: CGSize) {
		guard size.width > 1, size.height > 1 else { return }
		let ratio = Double(size.width / size.height)
		// HLS changes quality while playing: ignore tiny differences
		if let old = ratios[url.absoluteString], abs(old - ratio) < 0.02 { return }
		ratios[url.absoluteString] = ratio
		UserDefaults.standard.set(ratios, forKey: Self._key)
	}

	/// A tall (portrait) video is shown like a picture: the normal card size, filled (edges may be cut).
	func isTall(_ url: URL) -> Bool { (ratios[url.absoluteString] ?? (4.0 / 3.0)) < 0.95 }

	/// Height that shows the whole video at this width (very tall ones are limited, never cut).
	func height(_ url: URL, width: CGFloat) -> CGFloat {
		let ratio = CGFloat(ratios[url.absoluteString] ?? (4.0 / 3.0))
		return floor(width / max(ratio, 0.8))
	}
}

// MARK: - Slides
struct HomeSlidesSection: View {
	let block: HomeLayoutBlock
	let repo: ASRepository
	let sourceURL: URL?

	@State private var _page = 0
	@ObservedObject private var _shapes = VideoShapes.shared

	/// image slides keep 500; video slides are exactly the video plus their texts
	private var _height: CGFloat {
		let width = UIScreen.main.bounds.width - 32
		return _slides.map { slide -> CGFloat in
			guard slide.media_type == "video", let raw = slide.media_url, let url = URL(string: raw) else { return 500 }
			func height(_ text: String?, _ style: UIFont.TextStyle) -> CGFloat {
				guard let text, !text.isEmpty else { return 0 }
				let font = UIFont.preferredFont(forTextStyle: style)
				let box = (text as NSString).boundingRect(with: CGSize(width: width - 36, height: 600), options: .usesLineFragmentOrigin, attributes: [.font: font], context: nil)
				return ceil(box.height) + 9
			}
			if _shapes.isTall(url) { return 500 }
			let app: CGFloat = slide.app == nil ? 0 : 44
			return _shapes.height(url, width: width) + app + height(slide.title, .title2) + height(slide.subtitle, .subheadline) + 32
		}.max() ?? 500
	}

	private var _slides: [HomeLayoutSlide] { block.slides ?? [] }

	var body: some View {
		let index = HomeLayoutIndex(repo)
		VStack(alignment: .leading, spacing: 12) {
			if let title = block.title, !title.isEmpty {
				Text(title)
					.font(AppFont.title2.bold())
					.padding(.horizontal)
			}

			TabView(selection: $_page) {
				ForEach(Array(_slides.enumerated()), id: \.offset) { pageIndex, slide in
					_pageView(slide: slide, isActive: pageIndex == _page, index: index)
						.tag(pageIndex)
				}
			}
			.tabViewStyle(.page(indexDisplayMode: .never))
			.frame(height: _height + 10)

			if _slides.count > 1 {
				HStack(spacing: 6) {
					ForEach(0..<_slides.count, id: \.self) { dot in
						Circle()
							.fill(dot == _page ? Color.primary : Color.secondary.opacity(0.4))
							.frame(width: 6, height: 6)
					}
				}
				.frame(maxWidth: .infinity)
			}
		}
	}

	@ViewBuilder
	private func _pageView(slide: HomeLayoutSlide, isActive: Bool, index: HomeLayoutIndex) -> some View {
		let resolved = index.resolve(slide.app)
		if let resolved {
			// the card opens the app page; the Get button inside it has its own tap
			NavigationLink {
				SourceAppsDetailView(sourceURL: sourceURL, source: repo, app: resolved)
			} label: {
				HomeSlideCard(
					slide: slide,
					isActive: isActive,
					getButton: AnyView(DownloadButtonView(sourceURL: sourceURL, source: repo, app: resolved))
				)
			}
			.buttonStyle(.plain)
			.overlay(alignment: .topTrailing) { _muteButton(slide) }
			.padding(.horizontal)
		} else {
			HomeSlideCard(slide: slide, isActive: isActive)
				.overlay(alignment: .topTrailing) { _muteButton(slide) }
				.padding(.horizontal)
		}
	}
}

extension HomeSlidesSection {
	@ViewBuilder
	fileprivate func _muteButton(_ slide: HomeLayoutSlide) -> some View {
		if slide.media_type == "video", let raw = slide.media_url, let url = URL(string: raw) {
			VideoMuteButton(url: url).padding(12)
		}
	}
}

/// Portrait pictures fill the card; wide ones are shown whole over a soft copy of themselves.
private struct HomeFitImage: View {
	let url: URL

	var body: some View {
		LazyImage(url: url) { state in
			if let image = state.image {
				let size = state.imageContainer?.image.size ?? .zero
				if size.height > 0 && size.width / size.height > 0.8 {
					ZStack {
						image.resizable().scaledToFill().opacity(0.35).blur(radius: 24)
						image.resizable().scaledToFit()
					}
				} else {
					image.resizable().scaledToFill()
				}
			} else {
				Color.black
			}
		}
	}
}

private struct HomeSlideCard: View {
	let slide: HomeLayoutSlide
	let isActive: Bool
	/// The "Get" button; it lives on the line of the small app icon + name, so the title and the
	/// description keep their full width.
	var getButton: AnyView? = nil
	@ObservedObject private var _shapes = VideoShapes.shared

	private var _isVideo: Bool { slide.media_type == "video" }

	private var _isWideVideo: Bool {
		guard _isVideo, let url = _mediaURL else { return false }
		return !_shapes.isTall(url)
	}

	private var _mediaURL: URL? {
		guard let raw = slide.media_url else { return nil }
		return URL(string: raw)
	}

	var body: some View {
		Group {
			if _isVideo, let url = _mediaURL, !_shapes.isTall(url) {
				let videoHeight = _shapes.height(url, width: UIScreen.main.bounds.width - 32)
				VStack(spacing: 0) {
					Color.clear.frame(height: videoHeight)
					_texts
				}
				.background { LoopingVideoView(url: url, isPlaying: isActive, topHeight: videoHeight) }
			} else {
				Color.black
					.overlay { _media }
					.overlay(alignment: .bottom) { _texts }
					.frame(height: 500)
			}
		}
		.clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
	}

	@ViewBuilder
	private var _media: some View {
		GeometryReader { proxy in
			Group {
				if let url = _mediaURL {
					switch slide.media_type {
					case "video":
						LoopingVideoView(url: url, isPlaying: isActive)
					case "gif":
						GIFView(url: url)
					default:
						HomeFitImage(url: url)
					}
				}
			}
			.frame(width: proxy.size.width, height: proxy.size.height)
			.clipped()
		}
	}

	/// soft graduated haze behind the text
	private var _fog: some View {
		ZStack {
			Rectangle()
				.fill(.ultraThinMaterial)
				.mask(
					LinearGradient(colors: [.clear, .black, .black], startPoint: .top, endPoint: .bottom)
				)
			LinearGradient(
				colors: [.clear, Color.black.opacity(0.45), Color.black.opacity(0.85)],
				startPoint: .top,
				endPoint: .bottom
			)
		}
		.environment(\.colorScheme, .dark)
		.allowsHitTesting(false)
	}

	private var _texts: some View {
		VStack(alignment: .leading, spacing: 7) {
			if let app = slide.app {
				HStack(spacing: 8) {
					if let raw = app.icon, let url = URL(string: raw) {
						LazyImage(url: url) { state in
							if let image = state.image {
								image.appIconStyle(size: 26)
							} else {
								Image("App_Unknown").appIconStyle(size: 26)
							}
						}
					}
					Text(app.name ?? "")
						.font(AppFont.footnote.weight(.semibold))
						.foregroundStyle(.white.opacity(0.8))
						.lineLimit(1)
						.allowsHitTesting(false)
					Spacer(minLength: 8)
					if let getButton { getButton }
				}
			}
			if let title = slide.title, !title.isEmpty {
				Text(title)
					.font(AppFont.title2.bold())
					.foregroundStyle(.white)
					.fixedSize(horizontal: false, vertical: true)
					.multilineTextAlignment(.leading)
			}
			if let subtitle = slide.subtitle, !subtitle.isEmpty {
				// the whole description (it used to be cut after two lines)
				Text(subtitle)
					.font(AppFont.subheadline)
					.foregroundStyle(.white.opacity(0.75))
					.fixedSize(horizontal: false, vertical: true)
					.multilineTextAlignment(.leading)
			}
		}
		.frame(maxWidth: .infinity, alignment: .leading)
		.padding(.leading, 18)
		.padding(.trailing, 18)
		.padding(.bottom, 18)
		.padding(.top, _isWideVideo ? 14 : 110)
		// on wide videos the haze starts a little above the texts, over the edge of the video
		.background(alignment: .bottom) { _fog.padding(.top, _isWideVideo ? -48 : 0) }
	}
}

// MARK: - Moving app icons
private struct MarqueeRow<Tile: View>: View {
	let items: [HomeLayoutApp]
	let reverse: Bool
	let tile: (HomeLayoutApp) -> Tile

	private let _size: CGFloat = 78
	private let _gap: CGFloat = 16
	private let _speed: Double = 26

	private var _unit: [HomeLayoutApp] {
		guard !items.isEmpty else { return [] }
		var out: [HomeLayoutApp] = []
		while out.count < 8 { out.append(contentsOf: items) }
		return out
	}

	var body: some View {
		let unit = _unit
		let period = CGFloat(unit.count) * (_size + _gap)
		let strip = HStack(spacing: _gap) {
			ForEach(0..<(unit.count * 2), id: \.self) { position in
				tile(unit[position % unit.count])
					.frame(width: _size, height: _size)
			}
		}
		.fixedSize()
		// the strip lives in an overlay so its (very wide) content never widens the Home page;
		// its position comes from the clock, so it never stops, restarts or jumps
		Color.clear
			.frame(height: _size)
			.overlay(alignment: .leading) {
				TimelineView(.animation) { context in
					let t = context.date.timeIntervalSinceReferenceDate * _speed
					let shift = CGFloat(t.truncatingRemainder(dividingBy: Double(max(period, 1))))
					strip.offset(x: reverse ? -period + shift : -shift)
				}
			}
			.clipped()
	}
}

struct HomeMarqueeSection: View {
	let block: HomeLayoutBlock
	let repo: ASRepository
	let sourceURL: URL?

	private var _apps: [HomeLayoutApp] { block.apps ?? [] }

	private var _rows: [[HomeLayoutApp]] {
		if _apps.count > 4 {
			var first: [HomeLayoutApp] = []
			var second: [HomeLayoutApp] = []
			for (index, app) in _apps.enumerated() {
				if index % 2 == 0 { first.append(app) } else { second.append(app) }
			}
			return [first, second]
		}
		return [_apps]
	}

	var body: some View {
		let lookup = HomeLayoutIndex(repo)
		VStack(alignment: .leading, spacing: 12) {
			if let title = block.title, !title.isEmpty {
				Text(title)
					.font(AppFont.title2.bold())
					.padding(.horizontal)
			}
			VStack(spacing: 20) {
				ForEach(Array(_rows.enumerated()), id: \.offset) { index, row in
					MarqueeRow(items: row, reverse: index % 2 == 1) { app in
						_tile(app, lookup: lookup)
					}
				}
			}
			.environment(\.layoutDirection, .leftToRight)
			.padding(.vertical, 28)
			.background(AppTheme.row)
			.clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
			.padding(.horizontal)
		}
	}

	@ViewBuilder
	private func _tile(_ app: HomeLayoutApp, lookup: HomeLayoutIndex) -> some View {
		let icon = Group {
			if let raw = app.icon, let url = URL(string: raw) {
				LazyImage(url: url) { state in
					if let image = state.image {
						image.appIconStyle(size: 78)
					} else {
						Image("App_Unknown").appIconStyle(size: 78)
					}
				}
			} else {
				Image("App_Unknown").appIconStyle(size: 78)
			}
		}
		if let resolved = lookup.resolve(app) {
			NavigationLink {
				SourceAppsDetailView(sourceURL: sourceURL, source: repo, app: resolved)
			} label: {
				icon
			}
			.buttonStyle(.plain)
		} else {
			icon
		}
	}
}

// MARK: - Featured apps (chosen from the dashboard)
struct HomeFeaturedSection: View {
	let block: HomeLayoutBlock
	let repo: ASRepository
	let sourceURL: URL?

	private var _items: [ASRepository.App] {
		let index = HomeLayoutIndex(repo)
		return (block.apps ?? []).compactMap { index.resolve($0) }
	}

	var body: some View {
		let items = _items
		if !items.isEmpty {
			VStack(alignment: .leading, spacing: 12) {
				if let title = block.title, !title.isEmpty {
					Text(title)
						.font(AppFont.title2.bold())
						.padding(.horizontal)
				}
				TabView {
					ForEach(items, id: \.currentUniqueId) { app in
						NavigationLink {
							SourceAppsDetailView(sourceURL: sourceURL, source: repo, app: app)
						} label: {
							_card(app)
						}
						.buttonStyle(.plain)
					}
				}
				.tabViewStyle(.page(indexDisplayMode: items.count > 1 ? .automatic : .never))
				.frame(height: 220)
			}
		}
	}

	@ViewBuilder
	private func _card(_ app: ASRepository.App) -> some View {
		ZStack(alignment: .bottomLeading) {
			RoundedRectangle(cornerRadius: 22, style: .continuous)
				.fill(app.tintColor ?? Color.accentColor)
				.opacity(0.85)
			HStack(spacing: 16) {
				if let iconURL = app.iconURL {
					LazyImage(url: iconURL) { state in
						if let image = state.image {
							image.appIconStyle(size: 72)
						}
					}
				}
				VStack(alignment: .leading, spacing: 4) {
					Text(app.currentName)
						.font(AppFont.title3.bold())
						.foregroundStyle(.white)
					if let subtitle = app.currentDescription {
						Text(subtitle)
							.font(AppFont.subheadline)
							.foregroundStyle(.white.opacity(0.9))
							.lineLimit(2)
					}
				}
				Spacer()
			}
			.padding(20)
		}
		.padding(.horizontal)
	}
}

// MARK: - Row of apps (chosen from the dashboard)
struct HomeAppsRowSection: View {
	let block: HomeLayoutBlock
	let repo: ASRepository
	let sourceURL: URL?

	private var _apps: [ASRepository.App] {
		let index = HomeLayoutIndex(repo)
		return (block.apps ?? []).compactMap { index.resolve($0) }
	}

	var body: some View {
		let apps = _apps
		if !apps.isEmpty {
			VStack(alignment: .leading, spacing: 12) {
				if let title = block.title, !title.isEmpty {
					Text(title)
						.font(AppFont.title3.bold())
						.padding(.horizontal)
				}
				ScrollView(.horizontal, showsIndicators: false) {
					LazyHStack(spacing: 16) {
						ForEach(apps, id: \.currentUniqueId) { app in
							NavigationLink {
								SourceAppsDetailView(sourceURL: sourceURL, source: repo, app: app)
							} label: {
								_tile(app)
							}
							.buttonStyle(.plain)
						}
					}
					.padding(.horizontal)
				}
			}
		}
	}

	@ViewBuilder
	private func _tile(_ app: ASRepository.App) -> some View {
		VStack(alignment: .leading, spacing: 8) {
			if let iconURL = app.iconURL {
				LazyImage(url: iconURL) { state in
					if let image = state.image {
						image.appIconStyle(size: 90)
					} else {
						Image("App_Unknown").appIconStyle(size: 90)
					}
				}
			} else {
				Image("App_Unknown").appIconStyle(size: 90)
			}
			Text(app.currentName)
				.font(AppFont.footnote.weight(.medium))
				.lineLimit(1)
				.frame(width: 90, alignment: .leading)
		}
	}
}

/// One card per page, snapped with the same 16 pt margin on both sides (iOS 17+; older systems
/// scroll freely, the card width and gap are the same).
private struct ListsPagingLayout: ViewModifier {
	func body(content: Content) -> some View {
		if #available(iOS 17.0, *) {
			content.scrollTargetLayout()
		} else {
			content.padding(.horizontal, 16)
		}
	}
}

private struct ListsPagingBehavior: ViewModifier {
	func body(content: Content) -> some View {
		if #available(iOS 17.0, *) {
			content
				.contentMargins(.horizontal, 16, for: .scrollContent)
				.scrollTargetBehavior(.viewAligned)
		} else {
			content
		}
	}
}

// MARK: - Lists (App Store style cards: dark card, apps with a short line and an Install pill)
struct HomeListsSection: View {
	let block: HomeLayoutBlock
	let repo: ASRepository
	let sourceURL: URL?

	private var _apps: [ASRepository.App] {
		let index = HomeLayoutIndex(repo)
		return (block.apps ?? []).compactMap { index.resolve($0) }
	}

	var body: some View {
		let apps = _apps
		if !apps.isEmpty {
			let columns: [[ASRepository.App]] = stride(from: 0, to: apps.count, by: 4).map { start in
				Array(apps[start..<min(start + 4, apps.count)])
			}
			// exactly as wide as the moving-icons card (screen width minus the 16 pt side margins)
			let cardWidth = UIScreen.main.bounds.width - 32
			ScrollView(.horizontal, showsIndicators: false) {
				// the gap is wider than the side margin, so the next card never peeks in at the edge
				LazyHStack(alignment: .top, spacing: 36) {
					ForEach(Array(columns.enumerated()), id: \.offset) { _, column in
						_card(column, width: cardWidth)
					}
				}
				.modifier(ListsPagingLayout())
			}
			.modifier(ListsPagingBehavior())
		}
	}

	@ViewBuilder
	private func _card(_ column: [ASRepository.App], width: CGFloat) -> some View {
		VStack(alignment: .leading, spacing: 16) {
			if let title = block.title, !title.isEmpty {
				Text(title)
					.font(AppFont.title3.bold())
					.lineLimit(2)
			}
			ForEach(column, id: \.currentUniqueId) { app in
				HStack(spacing: 12) {
					NavigationLink {
						SourceAppsDetailView(sourceURL: sourceURL, source: repo, app: app)
					} label: {
						HStack(spacing: 12) {
							_icon(app)
							VStack(alignment: .leading, spacing: 3) {
								Text(app.currentName)
									.font(AppFont.subheadline.weight(.semibold))
									.lineLimit(1)
								HStack(spacing: 6) {
									if app.isNewUpdate { NewUpdateBadge() }
									if app.isNewApp { NewUpdateBadge(isNewApp: true) }
									if let line = app.currentDescription, !line.isEmpty {
										Text(line)
											.font(AppFont.footnote)
											.foregroundStyle(.secondary)
											.lineLimit(1)
									}
								}
							}
							Spacer(minLength: 0)
						}
					}
					.buttonStyle(.plain)

					DownloadButtonView(sourceURL: sourceURL, source: repo, app: app, compact: true, large: true)
				}
			}
		}
		.padding(18)
		.frame(width: width, alignment: .leading)
		.background(AppTheme.row)
		.clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
	}

	@ViewBuilder
	private func _icon(_ app: ASRepository.App) -> some View {
		if let iconURL = app.iconURL {
			LazyImage(url: iconURL) { state in
				if let image = state.image {
					image.appIconStyle(size: 64)
				} else {
					Image("App_Unknown").appIconStyle(size: 64)
				}
			}
		} else {
			Image("App_Unknown").appIconStyle(size: 64)
		}
	}
}

// MARK: - Bundles ("حزمة التطبيقات"): App Store style cards with several apps
struct HomeBundlesSection: View {
	let block: HomeLayoutBlock
	let repo: ASRepository
	let sourceURL: URL?

	private var _cards: [HomeLayoutCard] { block.cards ?? [] }

	var body: some View {
		let index = HomeLayoutIndex(repo)
		VStack(alignment: .leading, spacing: 16) {
			if let title = block.title, !title.isEmpty {
				Text(title)
					.font(AppFont.title2.bold())
					.padding(.horizontal)
			}

			ForEach(Array(_cards.enumerated()), id: \.offset) { _, card in
				HomeBundleCard(card: card, index: index, repo: repo, sourceURL: sourceURL)
					.padding(.horizontal)
			}
		}
	}
}

private struct HomeBundleCard: View {
	let card: HomeLayoutCard
	let index: HomeLayoutIndex
	let repo: ASRepository
	let sourceURL: URL?

	@State private var _visible = false
	@ObservedObject private var _shapes = VideoShapes.shared

	private let _cardWidth: CGFloat = UIScreen.main.bounds.width - 32
	/// five icons fit in one row (like the App Store)
	private var _iconSize: CGFloat { floor((_cardWidth - 2 * 16 - 4 * 10) / 5) }

	private var _mediaURL: URL? {
		guard let raw = card.media_url else { return nil }
		return URL(string: raw)
	}

	var body: some View {
		Group {
			if card.media_type == "video", let url = _mediaURL, !_shapes.isTall(url) {
				VStack(spacing: 0) {
					LoopingVideoView(url: url, isPlaying: _visible)
						.frame(height: _shapes.height(url, width: _cardWidth))
					_texts
					_appsStrip
				}
			} else {
				Color.black
					.overlay { _media }
					.overlay(alignment: .bottom) { _bottom }
					.frame(height: 420)
			}
		}
		.clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
			.overlay(alignment: .topTrailing) {
				if card.media_type == "video", let url = _mediaURL {
					VideoMuteButton(url: url).padding(12)
				}
			}
			.onAppear { _visible = true }
			.onDisappear { _visible = false }
	}

	@ViewBuilder
	private var _media: some View {
		GeometryReader { proxy in
			Group {
				if let url = _mediaURL {
					switch card.media_type {
					case "video":
						LoopingVideoView(url: url, isPlaying: _visible)
					case "gif":
						GIFView(url: url)
					default:
						HomeFitImage(url: url)
					}
				}
			}
			.frame(width: proxy.size.width, height: proxy.size.height)
			.clipped()
		}
	}

	/// the texts sit right above the apps strip, on a soft dark haze
	private var _bottom: some View {
		VStack(alignment: .leading, spacing: 0) {
			_texts
			_appsStrip
		}
		.background(alignment: .bottom) {
			LinearGradient(
				colors: [.clear, Color.black.opacity(0.55), Color.black.opacity(0.8)],
				startPoint: .top,
				endPoint: .bottom
			)
			.allowsHitTesting(false)
		}
	}

	private var _texts: some View {
		VStack(alignment: .leading, spacing: 4) {
			if let label = card.label, !label.isEmpty {
				Text(label)
					.font(AppFont.subheadline.weight(.semibold))
					.foregroundStyle(.white.opacity(0.78))
			}
			if let title = card.title, !title.isEmpty {
				Text(title)
					.font(.system(size: 28, weight: .bold))
					.foregroundStyle(.white)
					.fixedSize(horizontal: false, vertical: true)
			}
			if let subtitle = card.subtitle, !subtitle.isEmpty {
				Text(subtitle)
					.font(AppFont.subheadline)
					.foregroundStyle(.white.opacity(0.85))
					.fixedSize(horizontal: false, vertical: true)
			}
		}
		.multilineTextAlignment(.leading)
		.frame(maxWidth: .infinity, alignment: .leading)
		.padding(.horizontal, 20)
		.padding(.top, card.media_type == "video" ? 14 : 70)
		.padding(.bottom, 12)
		.allowsHitTesting(false)
	}

	/// the apps of the bundle on a frosted strip at the bottom (tap one to open it)
	private var _appsStrip: some View {
		let apps = Array((card.apps ?? []).enumerated())
		return ScrollView(.horizontal, showsIndicators: false) {
			HStack(spacing: 10) {
				ForEach(apps, id: \.offset) { _, app in
					_appIcon(app)
				}
			}
			.padding(.horizontal, 16)
			.frame(minWidth: _cardWidth, alignment: .center)
		}
		.frame(height: _iconSize + 28)
		.background(.ultraThinMaterial)
		.environment(\.colorScheme, .dark)
	}

	@ViewBuilder
	private func _appIcon(_ app: HomeLayoutApp) -> some View {
		let size = _iconSize
		let icon = Group {
			if let raw = app.icon, let url = URL(string: raw) {
				LazyImage(url: url) { state in
					if let image = state.image {
						image.appIconStyle(size: size)
					} else {
						Image("App_Unknown").appIconStyle(size: size)
					}
				}
			} else {
				Image("App_Unknown").appIconStyle(size: size)
			}
		}
		if let resolved = index.resolve(app) {
			NavigationLink {
				SourceAppsDetailView(sourceURL: sourceURL, source: repo, app: resolved)
			} label: {
				icon
			}
			.buttonStyle(.plain)
		} else {
			icon
		}
	}
}

// MARK: - Banners of the Apps / Games tabs (App Store style)
// Texts on top, the picture, then the app with its "Get" button. Managed from the dashboard
// (Banners > Interface > "Apps banners" / "Games banners", served by `home-layout?tab=`).
struct TabBanner: Codable, Hashable {
	var media_type: String?
	var media_url: String?
	var label: String?
	var title: String?
	var subtitle: String?
	var app: HomeLayoutApp?
}

private struct TabBannersResponse: Codable {
	var banners: [TabBanner]
}

/// Loads the media of the Apps / Games tab banners in the background right when the store starts
/// (and whenever the dashboard banners change), so the banners are already there when the tab opens.
enum BannerWarmup {
	private static var _videoAssets: [URL: AVURLAsset] = [:]
	private static var _warmed = Set<URL>()
	private static let _prefetcher = ImagePrefetcher(destination: .diskCache)

	static func videoAsset(for url: URL) -> AVURLAsset {
		if let hit = _videoAssets[url] { return hit }
		let asset = AVURLAsset(url: url)
		_videoAssets[url] = asset
		return asset
	}

	@MainActor
	static func warm(_ banners: [TabBanner]) {
		for banner in banners {
			guard
				let raw = banner.media_url, !raw.isEmpty,
				let url = URL(string: raw) ?? URL(string: raw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""),
				_warmed.insert(url).inserted
			else { continue }

			switch banner.media_type {
			case "video":
				// connect + read the header now; the player then starts from the warmed asset
				let asset = videoAsset(for: url)
				asset.loadValuesAsynchronously(forKeys: ["playable", "duration", "tracks"]) {}
			case "gif":
				Task.detached(priority: .utility) { _ = await GIFLoader.load(url) }
			default:
				_prefetcher.startPrefetching(with: [url])
			}
			// also the icon of the app the banner opens
			if let icon = banner.app?.icon, let iconURL = URL(string: icon) {
				_prefetcher.startPrefetching(with: [iconURL])
			}
		}
	}
}

@MainActor
final class TabBannersStore: ObservableObject {
	static let shared = TabBannersStore()

	@Published private(set) var apps: [TabBanner] = []
	@Published private(set) var games: [TabBanner] = []

	private init() {
		apps = Self._cached("apps")
		games = Self._cached("games")
		// cached banners: start loading their pictures / videos at once (before the tab is opened)
		BannerWarmup.warm(apps)
		BannerWarmup.warm(games)
	}

	func banners(for kind: CompanyCatalog.Kind) -> [TabBanner] {
		kind == .games ? games : apps
	}

	/// Apps and Games banners are fetched at the same time (not one after the other) and their media
	/// is warmed up as soon as it arrives.
	func refresh() async {
		async let freshApps = Self._load("apps")
		async let freshGames = Self._load("games")
		let (newApps, newGames) = await (freshApps, freshGames)
		if let newApps { apps = newApps; BannerWarmup.warm(newApps) }
		if let newGames { games = newGames; BannerWarmup.warm(newGames) }
	}

	private static func _key(_ tab: String) -> String { "appmaster.tabbanners.\(tab)" }

	private static func _cached(_ tab: String) -> [TabBanner] {
		guard let data = UserDefaults.standard.data(forKey: _key(tab)),
			  let decoded = try? JSONDecoder().decode(TabBannersResponse.self, from: data) else { return [] }
		return decoded.banners
	}

	private static func _load(_ tab: String) async -> [TabBanner]? {
		guard let url = URL(string: "https://seemtaruyoixqdfdqwfv.supabase.co/functions/v1/home-layout?tab=\(tab)") else { return nil }
		var request = URLRequest(url: url)
		request.cachePolicy = .reloadIgnoringLocalCacheData
		request.timeoutInterval = 15
		guard let (data, response) = try? await URLSession.shared.data(for: request),
			  (response as? HTTPURLResponse)?.statusCode == 200,
			  let decoded = try? JSONDecoder().decode(TabBannersResponse.self, from: data) else { return nil }
		UserDefaults.standard.set(data, forKey: _key(tab))
		return decoded.banners
	}
}

/// Soft graduated haze ("gouache") behind the texts that sit on top of a picture.
private struct BannerFog: View {
	var body: some View {
		ZStack {
			Rectangle()
				.fill(.ultraThinMaterial)
				.mask(
					LinearGradient(colors: [.clear, .black, .black], startPoint: .top, endPoint: .bottom)
				)
			LinearGradient(
				colors: [.clear, Color.black.opacity(0.45), Color.black.opacity(0.85)],
				startPoint: .top,
				endPoint: .bottom
			)
		}
		.environment(\.colorScheme, .dark)
		.allowsHitTesting(false)
	}
}

/// A picture that always fills its frame (the App Store crops, it does not letterbox).
private struct BannerFillImage: View {
	let url: URL

	var body: some View {
		LazyImage(url: url) { state in
			if let image = state.image {
				image.resizable().scaledToFill()
			} else {
				Color.black
			}
		}
	}
}

struct TabBannersSection: View {
	let banners: [TabBanner]
	let repo: ASRepository
	let sourceURL: URL?

	@State private var _page = 0
	private static let _cardHeight: CGFloat = 300

	/// pictures and videos share one size (no gaps between the chips, banner and list)
	private var _height: CGFloat { Self._cardHeight }
	/// room for the small label + a one-line title (it was 84: too much empty space above the card)
	private static let _textsHeight: CGFloat = 56

	private var _hasTexts: Bool {
		banners.contains { !($0.label ?? "").isEmpty || !($0.title ?? "").isEmpty }
	}

	var body: some View {
		let index = HomeLayoutIndex(repo)
		VStack(spacing: 10) {
			TabView(selection: $_page) {
				ForEach(Array(banners.enumerated()), id: \.offset) { position, banner in
					TabBannerCard(
						banner: banner,
						resolved: index.resolve(banner.app),
						repo: repo,
						sourceURL: sourceURL,
						isActive: position == _page,
						reserveTexts: _hasTexts,
						cardHeight: Self._cardHeight
					)
					.tag(position)
				}
			}
			.tabViewStyle(.page(indexDisplayMode: .never))
			.frame(height: _height + (_hasTexts ? Self._textsHeight + 8 : 0))

			if banners.count > 1 {
				HStack(spacing: 6) {
					ForEach(0..<banners.count, id: \.self) { dot in
						Circle()
							.fill(dot == _page ? Color.primary : Color.secondary.opacity(0.4))
							.frame(width: 6, height: 6)
					}
				}
			}
		}
	}

	fileprivate static var textsHeight: CGFloat { _textsHeight }
}

/// One banner, App Store style: the small label and the title above, then ONE card with the
/// picture; the app (icon, name, the small title written on the dashboard, Get button) is INSIDE
/// the card on a soft haze, exactly like the Home banners.
private struct TabBannerCard: View {
	let banner: TabBanner
	let resolved: ASRepository.App?
	let repo: ASRepository
	let sourceURL: URL?
	let isActive: Bool
	let reserveTexts: Bool
	let cardHeight: CGFloat

	private var _mediaURL: URL? {
		guard let raw = banner.media_url else { return nil }
		return URL(string: raw)
	}

	var body: some View {
		VStack(alignment: .leading, spacing: 8) {
			if reserveTexts {
				_texts
					.frame(height: TabBannersSection.textsHeight, alignment: .bottomLeading)
			}
			_card
		}
		.padding(.horizontal)
	}

	private var _texts: some View {
		VStack(alignment: .leading, spacing: 2) {
			if let label = banner.label, !label.isEmpty {
				Text(label)
					.font(AppFont.caption.weight(.bold))
					.foregroundStyle(Color.accentColor)
					.lineLimit(1)
			}
			if let title = banner.title, !title.isEmpty {
				Text(title)
					.font(.system(size: 24, weight: .bold))
					.lineLimit(1)
					.minimumScaleFactor(0.7)
			}
		}
		.multilineTextAlignment(.leading)
		.frame(maxWidth: .infinity, alignment: .leading)
	}

	@ViewBuilder
	private var _art: some View {
		Color.black
			.overlay {
				GeometryReader { proxy in
					Group {
						if let url = _mediaURL {
							switch banner.media_type {
							case "video": LoopingVideoView(url: url, isPlaying: isActive)
							case "gif": GIFView(url: url)
							default: BannerFillImage(url: url)
							}
						}
					}
					.frame(width: proxy.size.width, height: proxy.size.height)
					.clipped()
				}
			}
			.overlay(alignment: .bottom) {
				if resolved != nil {
					BannerFog().frame(height: 130)
				}
			}
			.frame(height: cardHeight)
	}

	private var _card: some View {
		ZStack(alignment: .bottom) {
			if let resolved {
				NavigationLink {
					SourceAppsDetailView(sourceURL: sourceURL, source: repo, app: resolved)
				} label: {
					_art
						.frame(maxHeight: .infinity, alignment: .top)
				}
				.buttonStyle(.plain)

				_appRow(resolved)
			} else {
				_art
			}
		}
		.frame(height: cardHeight)
		.clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
		.overlay(alignment: .topTrailing) {
			if banner.media_type == "video", let url = _mediaURL {
				VideoMuteButton(url: url).padding(12)
			}
		}
	}

	/// App icon + name + the small title typed on the dashboard (nothing is added automatically),
	/// and the Get button at the end. Only the Get button takes taps: the rest lets them through
	/// to the card below, which opens the app page.
	private func _appRow(_ app: ASRepository.App) -> some View {
		HStack(spacing: 12) {
			HStack(spacing: 12) {
				_icon(app)
				VStack(alignment: .leading, spacing: 2) {
					Text(app.currentName)
						.font(AppFont.subheadline.weight(.semibold))
						.foregroundStyle(.white)
						.lineLimit(1)
					if let line = banner.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines), !line.isEmpty {
						Text(line)
							.font(AppFont.footnote)
							.foregroundStyle(.white.opacity(0.7))
							.lineLimit(2)
							.multilineTextAlignment(.leading)
					}
				}
			}
			.allowsHitTesting(false)

			Spacer(minLength: 8)

			DownloadButtonView(sourceURL: sourceURL, source: repo, app: app, compact: true, large: true)
		}
		.padding(.horizontal, 14)
		.padding(.bottom, 14)
	}

	@ViewBuilder
	private func _icon(_ app: ASRepository.App) -> some View {
		if let iconURL = app.iconURL {
			LazyImage(url: iconURL) { state in
				if let image = state.image {
					image.appIconStyle(size: 52)
				} else {
					Image("App_Unknown").appIconStyle(size: 52)
				}
			}
		} else {
			Image("App_Unknown").appIconStyle(size: 52)
		}
	}
}
