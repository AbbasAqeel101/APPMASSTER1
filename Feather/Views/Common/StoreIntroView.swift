//
//  StoreIntroView.swift
//  AppMaster
//
//  Plays the animated intro (see StoreIntroHTML) full screen on a white background and calls
//  `onFinish` when it ends (about 8 seconds) or when the person taps it after the first moments.
//

import SwiftUI
import WebKit

struct StoreIntroView: UIViewRepresentable {
	let onFinish: () -> Void

	func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

	func makeUIView(context: Context) -> WKWebView {
		let config = WKWebViewConfiguration()
		config.userContentController.add(context.coordinator, name: "intro")
		let web = WKWebView(frame: .zero, configuration: config)
		web.isOpaque = false
		web.backgroundColor = .white
		web.scrollView.backgroundColor = .white
		web.scrollView.isScrollEnabled = false
		web.scrollView.bounces = false
		web.scrollView.contentInsetAdjustmentBehavior = .never
		web.loadHTMLString(StoreIntroHTML.html, baseURL: nil)
		context.coordinator.armFailsafe()
		return web
	}

	func updateUIView(_ uiView: WKWebView, context: Context) {}

	static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
		uiView.configuration.userContentController.removeScriptMessageHandler(forName: "intro")
	}

	final class Coordinator: NSObject, WKScriptMessageHandler {
		private let _onFinish: () -> Void
		private var _finished = false

		init(onFinish: @escaping () -> Void) {
			_onFinish = onFinish
		}

		func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
			finish()
		}

		/// if the page never reports (should not happen) the store must not stay stuck on the intro
		func armFailsafe() {
			DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in self?.finish() }
		}

		private func finish() {
			guard !_finished else { return }
			_finished = true
			_onFinish()
		}
	}
}
