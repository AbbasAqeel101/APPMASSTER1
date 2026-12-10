//
//  DownloadHeaderView.swift
//  Feather
//
//  Created by samara on 16.05.2025.
//

import SwiftUI
import Combine
import NimbleExtensions
import NimbleViews

/// True while the Library sheet is on screen (the import card then lives inside it).
final class LibraryPresence: ObservableObject {
	static let shared = LibraryPresence()
	@Published var isOpen = false
}

/// Floating card at the top of the window for imports/downloads started from the Library.
/// While the Library sheet is open the same card is shown inside the sheet instead (the window
/// is behind the sheet, which is why the old bar looked hidden "at the back").
struct DownloadHeaderView: View {
	@ObservedObject var downloadManager: DownloadManager
	@ObservedObject private var _presence = LibraryPresence.shared

	var body: some View {
		if !_presence.isOpen {
			ImportProgressCard(downloadManager: downloadManager)
				.padding(.horizontal, 16)
				.padding(.top, 6)
		}
	}
}

/// The import / download card: a progress ring with the percentage, the app name, the stage,
/// the size, a shimmering bar and a cancel button. Tap it to show or hide the details.
struct ImportProgressCard: View {
	@ObservedObject var downloadManager: DownloadManager

	var body: some View {
		let items = downloadManager.manualDownloads
		ZStack {
			if let first = items.first {
				ImportProgressItem(download: first, queued: items.count - 1) {
					downloadManager.cancelDownload(first)
				}
				.id(first.id)
				.transition(.move(edge: .top).combined(with: .opacity).combined(with: .scale(scale: 0.96)))
			}
		}
		.animation(.spring(response: 0.45, dampingFraction: 0.82), value: items.map(\.id))
	}
}

struct ImportProgressItem: View {
	let download: Download
	let queued: Int
	let onCancel: () -> Void

	@State private var _progress: Double = 0
	@State private var _unpack: Double = 0
	@State private var _bytes: Int64 = 0
	@State private var _total: Int64 = 0
	@State private var _expanded = false
	@State private var _pulse = false

	private var _overall: Double {
		let value = download.onlyArchiving ? _unpack : (0.3 * _unpack) + (0.7 * _progress)
		return min(max(value, 0), 1)
	}

	private var _isDone: Bool { _overall >= 0.995 }

	private var _stage: String {
		if _isDone { return .localized("Import Complete") }
		if download.onlyArchiving { return .localized("Importing App") }
		return _progress < 0.999 ? .localized("Downloading App") : .localized("Preparing Files")
	}

	private var _stageIcon: String {
		if _isDone { return "checkmark.seal.fill" }
		if download.onlyArchiving { return "square.and.arrow.down.fill" }
		return _progress < 0.999 ? "arrow.down.circle.fill" : "shippingbox.fill"
	}

	var body: some View {
		VStack(spacing: 12) {
			HStack(spacing: 14) {
				_ring

				VStack(alignment: .leading, spacing: 4) {
					Text(download.displayName)
						.font(.system(size: 16, weight: .bold))
						.foregroundStyle(.white)
						.lineLimit(1)

					HStack(spacing: 6) {
						Image(systemName: _stageIcon)
							.font(.system(size: 12, weight: .semibold))
							.opacity(_isDone ? 1 : (_pulse ? 1 : 0.45))
						Text(_stage)
							.font(.system(size: 13, weight: .medium))
					}
					.foregroundStyle(_isDone ? Color.green : Color.white.opacity(0.7))
				}
				.frame(maxWidth: .infinity, alignment: .leading)

				if !_isDone {
					Button {
						UIImpactFeedbackGenerator(style: .medium).impactOccurred()
						onCancel()
					} label: {
						Image(systemName: "xmark")
							.font(.system(size: 12, weight: .bold))
							.foregroundStyle(.white.opacity(0.85))
							.frame(width: 30, height: 30)
							.background(Circle().fill(Color.white.opacity(0.12)))
					}
					.buttonStyle(.plain)
				}
			}

			_bar

			if _expanded {
				HStack {
					if _total > 0 {
						Text(verbatim: "\(_bytes.formattedByteCount) / \(_total.formattedByteCount)")
					}
					Spacer()
					if queued > 0 {
						Text(verbatim: "+\(queued)")
					}
				}
				.font(.system(size: 12, weight: .medium).monospacedDigit())
				.foregroundStyle(.white.opacity(0.6))
				.transition(.opacity.combined(with: .move(edge: .top)))
			}
		}
		.padding(14)
		.background(
			RoundedRectangle(cornerRadius: 24, style: .continuous)
				.fill(Color(red: 0.11, green: 0.11, blue: 0.13))
		)
		.overlay(
			RoundedRectangle(cornerRadius: 24, style: .continuous)
				.strokeBorder(Color.white.opacity(0.09), lineWidth: 1)
		)
		.shadow(color: .black.opacity(0.45), radius: 18, x: 0, y: 8)
		.environment(\.colorScheme, .dark)
		.contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
		.onTapGesture {
			withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { _expanded.toggle() }
		}
		.animation(.easeOut(duration: 0.25), value: _overall)
		.onAppear {
			withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { _pulse = true }
		}
		.onChange(of: _isDone) { done in
			if done { UINotificationFeedbackGenerator().notificationOccurred(.success) }
		}
		.onReceive(download.$progress) { _progress = $0 }
		.onReceive(download.$bytesDownloaded) { _bytes = $0 }
		.onReceive(download.$totalBytes) { _total = $0 }
		.onReceive(download.$unpackageProgress) { _unpack = $0 }
	}

	private var _ring: some View {
		ZStack {
			Circle().stroke(Color.white.opacity(0.12), lineWidth: 5)
			Circle()
				.trim(from: 0, to: max(_overall, 0.02))
				.stroke(
					AngularGradient(
						colors: _isDone ? [Color.green, Color.green] : [Color.accentColor.opacity(0.55), Color.accentColor],
						center: .center
					),
					style: StrokeStyle(lineWidth: 5, lineCap: .round)
				)
				.rotationEffect(.degrees(-90))
			if _isDone {
				Image(systemName: "checkmark")
					.font(.system(size: 18, weight: .heavy))
					.foregroundStyle(Color.green)
					.transition(.scale.combined(with: .opacity))
			} else {
				Text(verbatim: "\(Int(_overall * 100))")
					.font(.system(size: 16, weight: .bold).monospacedDigit())
					.foregroundStyle(.white)
					.contentTransition(.numericText())
			}
		}
		.frame(width: 54, height: 54)
		.animation(.spring(response: 0.4, dampingFraction: 0.75), value: _isDone)
	}

	/// thin bar with a light that sweeps over the filled part
	private var _bar: some View {
		GeometryReader { proxy in
			let filled = max(proxy.size.width * _overall, 6)
			ZStack(alignment: .leading) {
				Capsule().fill(Color.white.opacity(0.1))
				Capsule()
					.fill(LinearGradient(
						colors: _isDone ? [Color.green, Color.green] : [Color.accentColor.opacity(0.7), Color.accentColor],
						startPoint: .leading,
						endPoint: .trailing
					))
					.frame(width: filled)
					.overlay {
						if !_isDone {
							TimelineView(.animation) { context in
								let t = context.date.timeIntervalSinceReferenceDate
								let phase = CGFloat((t * 0.9).truncatingRemainder(dividingBy: 1))
								LinearGradient(
									colors: [.clear, Color.white.opacity(0.55), .clear],
									startPoint: .leading,
									endPoint: .trailing
								)
								.frame(width: 70)
								.offset(x: -70 + (filled + 70) * phase)
								.frame(width: filled, alignment: .leading)
								.clipShape(Capsule())
							}
						}
					}
					.clipShape(Capsule())
			}
		}
		.frame(height: 6)
	}
}

struct DownloadItemView: View {
	let download: Download
	@State private var progress: Double = 0
	@State private var bytesDownloaded: Int64 = 0
	@State private var totalBytes: Int64 = 0
	@State private var unpackageProgress: Double = 0
	
	var body: some View {
		VStack(alignment: .leading, spacing: 4) {
			Text(download.displayName)
				.font(AppFont.subheadline)
				.lineLimit(1)
			
			ProgressView(value: overallProgress)
				.progressViewStyle(.linear)
			
			HStack {
				Text(verbatim: "\(Int(overallProgress * 100))%")
					.contentTransition(.numericText())
				Spacer()
				if totalBytes > 0 {
					Text(verbatim: "\($bytesDownloaded.wrappedValue.formattedByteCount) / \(totalBytes.formattedByteCount)")
						.contentTransition(.numericText())
				}
			}
			.font(AppFont.caption)
			.foregroundColor(.secondary)
		}
		.padding(.vertical, 4)
		.onReceive(download.$progress) { self.progress = $0 }
		.onReceive(download.$bytesDownloaded) { self.bytesDownloaded = $0 }
		.onReceive(download.$totalBytes) { self.totalBytes = $0 }
		.onReceive(download.$unpackageProgress) { self.unpackageProgress = $0 }
	}
	
	private var overallProgress: Double {
		download.onlyArchiving
			? unpackageProgress
			: (0.3 * unpackageProgress) + (0.7 * progress)
	}
}
