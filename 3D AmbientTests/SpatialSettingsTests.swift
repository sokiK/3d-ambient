//  SpatialSettingsTests.swift
//  設定の保存・読み込み（項目の追加に強いマージ、旧キーからの移行）

import Foundation
import Testing
@testable import _D_Ambient

struct SpatialSettingsTests {
    /// テストごとに使い捨ての UserDefaults を使う（本物の設定を汚さない）
    private func makeDefaults() -> UserDefaults {
        let name = "SpatialSettingsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func 保存がなければ初期値() {
        #expect(SpatialSettings.load(from: makeDefaults()) == .defaults)
    }

    @Test func 保存して読み込むと同じ値() {
        let defaults = makeDefaults()
        var settings = SpatialSettings.defaults
        settings.surroundLevel = 1.7
        settings.room = .cathedral
        settings.headTracking = true
        settings.save(to: defaults)

        #expect(SpatialSettings.load(from: defaults) == settings)
    }

    @Test func 一部の項目しか保存されていなくても残りは初期値で補う() throws {
        let defaults = makeDefaults()
        let partial = try JSONSerialization.data(withJSONObject: ["surroundLevel": 1.25])
        defaults.set(partial, forKey: SpatialSettings.key)

        let loaded = SpatialSettings.load(from: defaults)
        var expected = SpatialSettings.defaults
        expected.surroundLevel = 1.25
        #expect(loaded == expected)
    }

    @Test func 壊れたデータなら初期値() {
        let defaults = makeDefaults()
        defaults.set(Data("not json".utf8), forKey: SpatialSettings.key)
        #expect(SpatialSettings.load(from: defaults) == .defaults)
    }

    @Test func 旧キーの設定を新しいキーへ移す() throws {
        let defaults = makeDefaults()
        var old = SpatialSettings.defaults
        old.centerLevel = 1.5
        defaults.set(try JSONEncoder().encode(old), forKey: SpatialSettings.legacyKey)

        #expect(SpatialSettings.load(from: defaults) == old)
        #expect(defaults.data(forKey: SpatialSettings.legacyKey) == nil)
        #expect(defaults.data(forKey: SpatialSettings.key) != nil)
    }

    @Test func 新しいキーがあれば旧キーは使わない() throws {
        let defaults = makeDefaults()
        var current = SpatialSettings.defaults
        current.centerLevel = 0.8
        current.save(to: defaults)
        var old = SpatialSettings.defaults
        old.centerLevel = 1.9
        defaults.set(try JSONEncoder().encode(old), forKey: SpatialSettings.legacyKey)

        #expect(SpatialSettings.load(from: defaults).centerLevel == 0.8)
    }
}
