//
//  TweaksLibraryView.swift
//  AppMaster
//
//  Profile > Features > Modifications (التعديلات): the dylibs the owner uploads from the
//  dashboard, each with its description. v58: no download button — subscribers can read the
//  modifications but cannot save / own the file.
//

import SwiftUI
import NimbleViews

struct TweaksLibraryView: View {
	@StateObject private var _library = TweaksLibrary.shared

	var body: some View {
		NBList(.localized("Modifications")) {
			if _library.items.isEmpty {
				Section {
					if _library.isLoading {
						HStack(spacing: 10) {
							ProgressView()
							Text(.localized("Loading…"))
								.font(AppFont.footnote)
								.foregroundStyle(.secondary)
						}
					} else {
						Text(.localized(_library.loadFailed ? "Couldn't load the modifications. Pull down to retry." : "No modifications yet."))
							.font(AppFont.footnote)
							.foregroundStyle(.secondary)
					}
				}
				.appRowBackground()
			} else {
				Section {
					ForEach(_library.items) { tweak in
						TweakLibraryRow(tweak: tweak, library: _library)
					}
				} footer: {
					Text(.localized("Tap a description to read it in full."))
				}
				.appRowBackground()
			}
		}
		.refreshable { await _library.refresh() }
		.task { await _library.refresh() }
	}
}

// MARK: - Row (name + description)
struct TweakLibraryRow: View {
	let tweak: StoreTweak
	@ObservedObject var library: TweaksLibrary

	var body: some View {
		// the file icon sits beside the name, the description stays under them
		HStack(alignment: .center, spacing: 12) {
			VStack(alignment: .leading, spacing: 8) {
				HStack(spacing: 10) {
					ExecFileIcon(size: 38)
					Text(tweak.name)
						.font(AppFont.headline)
						.lineLimit(2)
						.frame(maxWidth: .infinity, alignment: .leading)
				}
				if !tweak.details.isEmpty {
					TweakDescriptionText(text: tweak.details)
				}
			}
			.frame(maxWidth: .infinity, alignment: .leading)
		}
		.padding(.vertical, 4)
	}
}
