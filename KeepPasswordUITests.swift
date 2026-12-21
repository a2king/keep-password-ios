import XCTest

final class KeepPasswordUITests: XCTestCase {
    @MainActor func testCreateAndOpenLogin() throws {
        #if targetEnvironment(simulator)
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-isolatedUITest", "-simulateUnlockPreview", "-AppleLanguages", "(zh-Hans)"]
        app.launch()
        func tap(_ label: String) {
            let button = app.buttons[label].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 10), label)
            button.tap()
        }
        tap("创建空密码箱")
        for id in ["setup-short-key", "setup-confirm-short-key"] {
            let field = app.secureTextFields[id]
            field.tap()
            field.typeText("123456")
        }
        tap("创建密码箱")
        tap("新建登录条目")
        let name = app.textFields["entry-name"]
        XCTAssertTrue(name.waitForExistence(timeout: 10))
        name.tap()
        name.typeText("Synthetic")
        let password = app.secureTextFields["entry-password"]
        password.tap()
        password.typeText("SampleOnly123")
        tap("保存")
        XCTAssertTrue(app.tabBars.buttons["条目"].waitForExistence(timeout: 8))
        app.tabBars.buttons["条目"].tap()
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Synthetic'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 6))
        row.tap()
        XCTAssertTrue(app.navigationBars["Synthetic"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["SampleOnly123"].exists)
        tap("编辑")
        let field = app.secureTextFields["entry-password"]
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        field.tap()
        field.typeText("4")
        tap("保存")
        tap("密码历史（1）")
        XCTAssertTrue(app.buttons["恢复此密码"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["SampleOnly123"].exists)
        app.tabBars.buttons["首页"].tap()
        tap("设置")
        tap("立即锁定")
        XCTAssertTrue(app.buttons["1"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.tabBars.buttons["首页"].exists)
        XCTAssertFalse(row.exists)
        for digit in 1...6 { app.buttons[String(digit)].tap() }
        let preview = app.buttons["preview-tab-codes"].firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 10))
        XCTAssertFalse(row.exists)
        for id in ["preview-tab-home", "preview-tab-items", "preview-tab-search", "preview-codes"] {
            XCTAssertTrue(app.buttons[id].firstMatch.isHittable, id)
        }
        preview.tap()
        XCTAssertTrue(app.buttons["添加验证码"].waitForExistence(timeout: 5))
        app.tabBars.buttons["首页"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        #else
        throw XCTSkip("仅在隔离模拟器上运行")
        #endif
    }
}
