import AppIntents
import Foundation
import GaussEngine

/// macOS 14 AppIntent allowing Apple Shortcuts and Spotlight to evaluate Gauss expressions
/// directly in the background without opening the calculator window.
struct EvaluateExpressionIntent: AppIntent {
    static var title: LocalizedStringResource = "Evaluate in Gauss"
    static var description = IntentDescription(
        "Evaluates mathematical expressions, currency and unit conversions, dates, and formulas using Gauss."
    )
    static var openAppWhenRun: Bool = false

    @Parameter(title: "Expression")
    var expression: String

    @Parameter(title: "Return All Lines", default: false)
    var returnAllLines: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Evaluate \(\.$expression)") {
            \.$returnAllLines
        }
    }

    init() {}

    init(expression: String, returnAllLines: Bool = false) {
        self.expression = expression
        self.returnAllLines = returnAllLines
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let output = try Self.evaluate(expression, returnAllLines: returnAllLines)
        return .result(value: output)
    }

    /// Evaluates single-line or multi-line input with an isolated `GaussEngine` instance.
    /// When `returnAllLines` is `false` (default), returns the last non-empty formatted result;
    /// when `true`, joins all non-empty formatted results with newlines.
    static func evaluate(
        _ expression: String,
        returnAllLines: Bool = false,
        precision: Int? = nil,
        dateFormat: String? = nil
    ) throws -> String {
        let engine = try GaussEngine()
        engine.formatter.maxDecimalPlaces = precision ?? Settings.shared.precision
        engine.formatter.dateFormatString = dateFormat ?? Settings.shared.dateFormat

        let results = engine.evaluateDocument(expression)
        let nonEmpty = results.map(\.formatted).filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return "" }
        return returnAllLines ? nonEmpty.joined(separator: "\n") : (nonEmpty.last ?? "")
    }
}

/// Exposes Gauss shortcuts to the macOS Shortcuts app and Spotlight.
struct GaussShortcutsProvider: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: EvaluateExpressionIntent(),
            phrases: [
                "Evaluate in \(.applicationName)",
                "Calculate in \(.applicationName)",
            ],
            shortTitle: "Evaluate in Gauss",
            systemImageName: "function"
        )
    }
}
