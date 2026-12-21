import AppKit
import SwiftUI
import DictationContracts
@testable import AppUI
@testable import HeyTypeCloud
import XCTest

final class ProviderSettingsTests: XCTestCase {
    @MainActor func testReplacementFieldIsSecureEditableAndClearsWhenDetached() {
        let input = SecureKeyField(text: .constant("fixture-key"), label: "Test API Key",
                                   prompt: "Enter a replacement", focusOnCreation: true, onSubmit: {})
        let coordinator = input.makeCoordinator()
        let field: NSSecureTextField = coordinator.makeField()
        XCTAssertTrue(input.focusOnCreation)
        XCTAssertTrue(field.isEditable && field.isSelectable)
        XCTAssertEqual(field.controlSize, .large)
        XCTAssertEqual(field.stringValue, "fixture-key")
        SecureKeyField.dismantleNSView(field, coordinator: coordinator)
        XCTAssertTrue(field.stringValue.isEmpty)
        XCTAssertNil(field.delegate)
    }

    @MainActor func testNewKeyTrimsInputRejectsWhitespaceAndSavesOnce() {
        let model = PreferencesModel(settings: .init())
        var editor = ProviderKeyEditor()
        var saves = [ProviderID]()
        model.onSaveKey = { [weak model] value, provider in
            XCTAssertEqual(value, "fixture!$&")
            saves.append(provider)
            model?.configuredProviders.insert(provider)
            return true
        }
        XCTAssertEqual(editor.presentation(for: .google, configured: false), .empty)
        editor.update("  \n", for: .google, in: model)
        XCTAssertFalse(editor.canSave(.google))
        editor.save(.google, in: model)
        XCTAssertTrue(saves.isEmpty)
        editor.update("  fixture!$&\n", for: .google, in: model)
        editor.save(.google, in: model)
        editor.save(.google, in: model)
        XCTAssertEqual(saves, [.google])
        XCTAssertTrue(editor.text(for: .google).isEmpty)
        XCTAssertEqual(editor.presentation(for: .google, configured: true), .saved)
    }

    @MainActor func testReplacementNeedsExplicitEditAndPreservesOldKeyUntilSaveSucceeds() {
        var editor = ProviderKeyEditor()
        let model = PreferencesModel(settings: .init())
        model.configuredProviders = [.google, .openAI]
        var saved = "previous"
        model.onSaveKey = { [weak model] value, provider in
            XCTAssertEqual(provider, .google)
            guard value == "replacement" else {
                model?.credentialMessage = "Test failure"
                return false
            }
            saved = value
            return true
        }
        editor.update("replacement", for: .google, in: model)
        editor.save(.google, in: model)
        XCTAssertEqual(saved, "previous")
        editor.replace(.google)
        XCTAssertEqual(editor.presentation(for: .google, configured: true), .replacing)
        XCTAssertTrue(editor.text(for: .google).isEmpty)
        editor.update("bad value", for: .google, in: model)
        editor.save(.google, in: model)
        XCTAssertEqual(saved, "previous")
        XCTAssertNotNil(model.credentialMessage)
        XCTAssertEqual(editor.text(for: .google), "bad value")
        editor.update("replacement", for: .google, in: model)
        XCTAssertNil(model.credentialMessage)
        editor.save(.google, in: model)
        XCTAssertEqual(saved, "replacement")
        XCTAssertEqual(editor.presentation(for: .google, configured: true), .saved)
        XCTAssertTrue(editor.text(for: .google).isEmpty)
    }

    @MainActor func testStaleEditorCannotSaveToAnotherProviderOrOverwriteAnAddedKey() {
        let model = PreferencesModel(settings: .init())
        model.settings.googleTranslationModel = .flash35Lite
        model.onSaveKey = { _, _ in XCTFail("Stale save"); return false }
        var editor = ProviderKeyEditor()
        editor.update("fixture", for: .google, in: model)
        model.settings.provider = .openAI
        XCTAssertTrue(editor.text(for: .openAI).isEmpty)
        editor.update("late callback", for: .google, in: model)
        editor.save(.google, in: model)
        editor.save(.openAI, in: model)
        XCTAssertEqual(editor.text(for: .google), "fixture")
        model.configuredProviders.insert(.google)
        model.settings.provider = .google
        editor.save(.google, in: model)
        XCTAssertEqual(model.settings.googleTranslationModel, .flash35Lite)
        editor = ProviderKeyEditor()
        XCTAssertTrue(editor.text(for: .google).isEmpty)
    }

    @MainActor func testRemovalMustBeConfirmedForTheSameConfiguredProviderOnce() {
        let model = PreferencesModel(settings: .init())
        model.configuredProviders = [.google, .openAI]
        var removed = [ProviderID]()
        model.onRemoveKey = { [weak model] provider in
            removed.append(provider)
            model?.configuredProviders.remove(provider)
        }
        var editor = ProviderKeyEditor()
        editor.requestRemoval(.google)
        XCTAssertTrue(removed.isEmpty)
        editor = ProviderKeyEditor()
        editor.confirmRemoval(of: .google, in: model)
        editor.requestRemoval(.google)
        editor.confirmRemoval(of: .openAI, in: model)
        model.settings.provider = .openAI
        editor.confirmRemoval(of: .google, in: model)
        XCTAssertTrue(removed.isEmpty)
        XCTAssertNil(editor.removing)
        editor.requestRemoval(.openAI)
        editor.confirmRemoval(of: .openAI, in: model)
        editor.confirmRemoval(of: .openAI, in: model)
        XCTAssertEqual(removed, [.openAI])
        XCTAssertEqual(model.configuredProviders, [.google])
    }
}

extension ProviderSettingsTests {
    @MainActor func testQwenURLAndKeyAreSavedTogetherAndFailedChangeKeepsBoth() {
        var editor = ProviderKeyEditor()
        let model = PreferencesModel(settings: .init())
        model.settings.provider = .qwen
        let url = "https://ws-demo.ap-southeast-1.maas.aliyuncs.com"
        var writes = 0
        model.onSaveKey = { [weak model] _, provider in
            XCTAssertEqual(provider, .qwen)
            writes += 1
            model?.configuredProviders.insert(.qwen)
            return writes == 1
        }
        editor.update("fixture", for: .qwen, in: model)
        editor.urlDraft = QwenEndpoint.template
        editor.save(.qwen, in: model)
        XCTAssertEqual(writes, 0)
        editor.urlDraft = url + "/compatible-mode/v1"
        editor.save(.qwen, in: model)
        XCTAssertEqual(model.settings.qwenBaseURL, url)
        XCTAssertNil(editor.urlDraft)
        editor.replace(.qwen)
        editor.urlDraft = "https://ws-demo.us-east-1.maas.aliyuncs.com"
        editor.update("replacement", for: .qwen, in: model)
        editor.save(.qwen, in: model)
        XCTAssertEqual(writes, 2)
        XCTAssertEqual(model.settings.qwenBaseURL, url)
    }

    @MainActor func testProviderSettingsHostsCleanlyAcrossCloudByokAndOfflineRoutes() {
        var settings = DictationSettings()
        let model = PreferencesModel(settings: settings)
        model.configuredProviders = [.google]
        model.offlineCacheBytes = 4_600_000

        let sampleAccount = AccountSummary(StoredSession(
            userID: "u1",
            email: "tester@example.com",
            deviceID: "d1",
            refreshToken: "rt",
            refreshExpiresAt: 1_900_000_000
        ))
        for signedIn in [false, true] {
            model.cloud.account = signedIn ? sampleAccount : nil
            for route in ServiceRoute.allCases {
                settings.serviceRoute = route
                model.settings = settings
                let host = NSHostingView(rootView: ProviderSettings(model: model, editor: .constant(ProviderKeyEditor())))
                host.frame = NSRect(x: 0, y: 0, width: 580, height: 640)
                host.layoutSubtreeIfNeeded()
                XCTAssertGreaterThan(host.fittingSize.height, 0)
            }
        }
    }

    @MainActor func testCorrectionSettingsViewHostsLocalOnlyWhenOfflineRouteSelected() {
        var settings = DictationSettings()
        settings.learnDictionaryCorrections = true
        settings.provider = .google
        settings.followsProvider = true
        settings.serviceRoute = .offline
        for engine in OfflineEngine.allCases {
            settings.offlineEngine = engine
            let model = PreferencesModel(settings: settings)
            let host = NSHostingView(rootView: VStack { CorrectionSettingsView(model: model) })
            host.frame = NSRect(x: 0, y: 0, width: 580, height: 640)
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.height, 0)
        }
    }
}
