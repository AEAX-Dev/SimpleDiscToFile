//
//  OpticalDriveTests.swift
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

import XCTest
@testable import SimpleDiscToFile

/// ドライブから取れた名前（vendor / product）から、画面に出す表示名を決める部分のテスト
final class OpticalDriveTests: XCTestCase {
    private func displayName(vendor: String, product: String) -> String {
        OpticalDrive(id: 1, vendor: vendor, product: product, bsdName: nil).displayName
    }

    func testDisplayName() {
        XCTAssertEqual(displayName(vendor: "PLEXTOR", product: "CD-R   PREMIUM"), "PLEXTOR CD-R   PREMIUM")
        XCTAssertEqual(displayName(vendor: "", product: "CD-R   PREMIUM"), "CD-R   PREMIUM")
        XCTAssertEqual(displayName(vendor: "PLEXTOR", product: ""), "PLEXTOR")
        XCTAssertEqual(displayName(vendor: "", product: ""), "光学ドライブ")
    }
}
