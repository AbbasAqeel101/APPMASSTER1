//
//  VPNGuard.swift
//  AppMaster
//
//  Blocks the whole store while a VPN / proxy is active (these are what link
//  sniffers use). A full-screen window above everything (sheets included) shows
//  the warning (an alert-style card: icon + warning sign, big title, small text) and
//  disappears when the VPN / proxy is turned off.
//

import SwiftUI
import UIKit
import CFNetwork
import NimbleViews
import NimbleExtensions

@MainActor
final class VPNGuard {
	static let shared = VPNGuard()

	private var _window: UIWindow?
	private var _timer: Timer?

	private init() {}

	func start() {
		guard _timer == nil else { return }
		_check()
		_timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
			Task { @MainActor in self?._check() }
		}
		NotificationCenter.default.addObserver(
			forName: UIApplication.didBecomeActiveNotification,
			object: nil,
			queue: .main
		) { [weak self] _ in
			Task { @MainActor in self?._check() }
		}
	}

	private func _check() {
		if Self.isActive() {
			_show()
		} else {
			_hide()
		}
	}

	private func _show() {
		guard _window == nil else { return }
		guard let scene = UIApplication.shared.connectedScenes
			.compactMap({ $0 as? UIWindowScene })
			.first else { return }

		let window = UIWindow(windowScene: scene)
		window.windowLevel = .alert + 1
		let controller = UIHostingController(rootView: VPNBlockView())
		controller.view.backgroundColor = .clear
		window.backgroundColor = .clear
		window.rootViewController = controller
		window.makeKeyAndVisible()
		_window = window
	}

	private func _hide() {
		guard let window = _window else { return }
		window.isHidden = true
		_window = nil
	}

	/// True while a VPN tunnel or a proxy is in use.
	nonisolated static func isActive() -> Bool {
		// 1) tunnel interfaces that carry an IPv4 address (system utun interfaces have none)
		var list: UnsafeMutablePointer<ifaddrs>?
		if getifaddrs(&list) == 0 {
			defer { freeifaddrs(list) }
			var pointer = list
			while let item = pointer {
				let name = String(cString: item.pointee.ifa_name)
				let isTunnel = ["utun", "ppp", "ipsec", "tap", "tun"].contains { name.hasPrefix($0) }
				if isTunnel,
				   item.pointee.ifa_flags & UInt32(IFF_UP) != 0,
				   let address = item.pointee.ifa_addr,
				   address.pointee.sa_family == UInt8(AF_INET) {
					return true
				}
				pointer = item.pointee.ifa_next
			}
		}

		guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else {
			return false
		}

		// 2) VPN interfaces listed by the system network settings
		if let scoped = settings["__SCOPED__"] as? [String: Any] {
			for key in scoped.keys {
				let value = key.lowercased()
				if value.contains("tap") || value.contains("tun") || value.contains("ppp") || value.contains("ipsec") {
					return true
				}
			}
		}

		// 3) a proxy (manual or automatic)
		for key in ["HTTPEnable", "HTTPSEnable", "SOCKSEnable", "ProxyAutoConfigEnable"] {
			if (settings[key] as? NSNumber)?.boolValue == true { return true }
		}
		return false
	}
}

struct VPNBlockView: View {
	private var _isArabic: Bool {
		(Bundle.main.preferredLocalizations.first ?? "en").hasPrefix("ar")
	}

	private var _title: String { _isArabic ? "تحذير" : "Warning" }

	private var _message: String {
		_isArabic
			? "يبدو ان هناك VPN يعمل اثناء تصفحك مما يؤثر على وظائف التطبيق ، الرجاء إيقافه وإعادة فتح المتجر"
			: "A VPN seems to be running while you browse, which affects how the app works. Please turn it off and reopen the store."
	}

	var body: some View {
		ZStack {
			// dims and blurs the store behind (still blocks every touch, the window is above everything)
			Color.black.opacity(0.55).ignoresSafeArea()

			VStack(spacing: 14) {
				Text(verbatim: _title)
					.font(.system(size: 24, weight: .bold))
					.foregroundStyle(.white)

				Text(verbatim: _message)
					.font(.system(size: 14))
					.foregroundStyle(.white.opacity(0.7))
					.multilineTextAlignment(.center)
					.lineSpacing(3)
					.fixedSize(horizontal: false, vertical: true)
			}
			.padding(.horizontal, 26)
			.padding(.vertical, 26)
			.frame(maxWidth: 320)
			.background(
				RoundedRectangle(cornerRadius: 28, style: .continuous)
					.fill(Color(white: 0.11))
					.overlay(
						RoundedRectangle(cornerRadius: 28, style: .continuous)
							.strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
					)
			)
			.shadow(color: .black.opacity(0.5), radius: 30, y: 10)
			.padding(.horizontal, 30)
		}
		.environment(\.layoutDirection, _isArabic ? .rightToLeft : .leftToRight)
		.preferredColorScheme(.dark)
	}
}


/// Rounded octagon used for the stop sign of the VPN warning.
struct VPNStopOctagon: InsettableShape {
	var inset: CGFloat = 0

	func inset(by amount: CGFloat) -> some InsettableShape {
		var copy = self
		copy.inset += amount
		return copy
	}

	func path(in rect: CGRect) -> Path {
		let r = rect.insetBy(dx: inset, dy: inset)
		let c = min(r.width, r.height) * 0.29
		let points = [
			CGPoint(x: r.minX + c, y: r.minY), CGPoint(x: r.maxX - c, y: r.minY),
			CGPoint(x: r.maxX, y: r.minY + c), CGPoint(x: r.maxX, y: r.maxY - c),
			CGPoint(x: r.maxX - c, y: r.maxY), CGPoint(x: r.minX + c, y: r.maxY),
			CGPoint(x: r.minX, y: r.maxY - c), CGPoint(x: r.minX, y: r.minY + c),
		]
		var path = Path()
		let radius: CGFloat = 7
		for i in 0..<points.count {
			let prev = points[(i + points.count - 1) % points.count]
			let cur = points[i]
			let next = points[(i + 1) % points.count]
			func towards(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
				let dx = b.x - a.x, dy = b.y - a.y
				let len = max(hypot(dx, dy), 0.001)
				return CGPoint(x: a.x + dx / len * radius, y: a.y + dy / len * radius)
			}
			let start = towards(cur, prev)
			let end = towards(cur, next)
			if i == 0 { path.move(to: start) } else { path.addLine(to: start) }
			path.addQuadCurve(to: end, control: cur)
		}
		path.closeSubpath()
		return path
	}
}

// MARK: - Traffic capture
/// A normal VPN is allowed. Capture tools (they set a system proxy to read the requests) are not:
/// downloads and catalog requests stop while one is running.
enum TrafficGuard {
	static var isCapturing: Bool {
		guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else { return false }
		func hasProxy(_ dictionary: [String: Any]) -> Bool {
			["HTTPEnable", "HTTPSEnable", "SOCKSEnable", "ProxyAutoConfigEnable"]
				.contains { (dictionary[$0] as? NSNumber)?.boolValue == true }
		}
		if hasProxy(settings) { return true }
		let scoped = settings["__SCOPED__"] as? [String: Any] ?? [:]
		return scoped.values.contains { ($0 as? [String: Any]).map(hasProxy) ?? false }
	}

	/// True (and the person is told) when a download must not start.
	@MainActor
	static func blocksDownload() -> Bool {
		guard isCapturing else { return false }
		UIAlertController.showAlertWithOk(title: "حدث خطأ ما", message: "")
		return true
	}
}
