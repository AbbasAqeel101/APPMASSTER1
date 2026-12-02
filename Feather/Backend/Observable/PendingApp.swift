//
//  PendingApp.swift
//  Feather
//
//  AppMaster: stands in for an app that is still downloading / being signed, so the iOS
//  install prompt can open immediately (the manifest only needs name, identifier, version).
//

import Foundation

struct PendingApp: AppInfoPresentable {
	var name: String?
	var version: String?
	var identifier: String?
	var date: Date? = nil
	var icon: String? = nil
	var uuid: String? = UUID().uuidString
	var source: URL? = nil
	var isSigned: Bool { false }
}
