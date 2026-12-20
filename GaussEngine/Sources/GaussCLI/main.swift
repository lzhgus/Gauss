import Foundation
import GaussEngine

private let gaussCLIVersion = "1.3.0"

private struct CLILineOutput: Encodable {
    let input: String
    let formatted: String
    let parsable: String
}

private func printUsage(to stream: FileHandle = .standardOutput) {
    let usage = """
    Usage: gauss [options] [expression ...]

    Evaluate mathematical expressions, currency/unit conversions, dates, and formulas.
    Reads expressions from positional arguments or from stdin when piped.

    Options:
      --json, -j               Output structured JSON array (input, formatted, parsable)
      --precision, -p <0-10>   Maximum decimal places (default: 2)
      --version, -v            Show version information
      --help, -h               Show this help message

    Examples:
      gauss "0.1 + 0.2"
      gauss --json "100 usd in cny" "10 加 20"
      printf "a = 10\\na * 2\\n" | gauss
    """
    if let data = (usage + "\n").data(using: .utf8) {
        stream.write(data)
    }
}

private func printError(_ message: String) {
    if let data = ("gauss: \(message)\n").data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
}

private func run() -> Int32 {
    let args = Array(CommandLine.arguments.dropFirst())

    var jsonOutput = false
    var precision: Int? = nil
    var expressions: [String] = []
    var parsingOptions = true

    var i = 0
    while i < args.count {
        let arg = args[i]

        if parsingOptions {
            if arg == "--" {
                parsingOptions = false
                i += 1
                continue
            }
            if arg == "--help" || arg == "-h" {
                printUsage()
                return 0
            }
            if arg == "--version" || arg == "-v" {
                print("gauss \(gaussCLIVersion)")
                return 0
            }
            if arg == "--json" || arg == "-j" {
                jsonOutput = true
                i += 1
                continue
            }
            if arg == "--precision" || arg == "-p" {
                guard i + 1 < args.count, let value = Int(args[i + 1]), (0...10).contains(value) else {
                    printError("invalid value for \(arg); expected integer between 0 and 10")
                    return 2
                }
                precision = value
                i += 2
                continue
            }
            if arg.hasPrefix("--precision=") {
                let raw = String(arg.dropFirst("--precision=".count))
                guard let value = Int(raw), (0...10).contains(value) else {
                    printError("invalid value for --precision; expected integer between 0 and 10")
                    return 2
                }
                precision = value
                i += 1
                continue
            }
            if arg.hasPrefix("-"), arg.count > 1 {
                // Allow negative numeric expressions like "-5 + 10" as positional arguments
                let secondChar = arg[arg.index(after: arg.startIndex)]
                if secondChar.isNumber || secondChar == "." {
                    expressions.append(arg)
                    i += 1
                    continue
                }
                printError("unknown option: \(arg)")
                printUsage(to: .standardError)
                return 2
            }
        }

        expressions.append(arg)
        i += 1
    }

    let documentText: String
    if !expressions.isEmpty {
        documentText = expressions.joined(separator: "\n")
    } else if isatty(STDIN_FILENO) == 0 {
        let data = FileHandle.standardInput.readDataToEndOfFile()
        guard var stdinText = String(data: data, encoding: .utf8) else {
            printError("failed to decode stdin as UTF-8")
            return 1
        }
        // Normalize CRLF line endings to LF before splitting lines
        stdinText = stdinText.replacingOccurrences(of: "\r\n", with: "\n")
        // Trim a single trailing newline from piped input so we don't emit a spurious empty line
        if stdinText.hasSuffix("\n") {
            stdinText.removeLast()
        }
        documentText = stdinText
    } else {
        printUsage()
        return 0
    }

    let engine: GaussEngine
    do {
        engine = try GaussEngine()
    } catch {
        printError("failed to initialize GaussEngine: \(error)")
        return 1
    }

    if let precision {
        engine.formatter.maxDecimalPlaces = precision
    }

    let inputLines = documentText.components(separatedBy: "\n")
    let results = engine.evaluateDocument(documentText)

    if jsonOutput {
        var outputs: [CLILineOutput] = []
        outputs.reserveCapacity(results.count)
        for (idx, result) in results.enumerated() {
            let lineInput = idx < inputLines.count ? inputLines[idx] : ""
            outputs.append(CLILineOutput(
                input: lineInput,
                formatted: result.formatted,
                parsable: result.parsableString
            ))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let jsonData = try encoder.encode(outputs)
            if let jsonString = String(data: jsonData, encoding: .utf8) {
                print(jsonString)
            }
        } catch {
            printError("failed to encode JSON output: \(error)")
            return 1
        }
    } else {
        for result in results where !result.formatted.isEmpty {
            print(result.formatted)
        }
    }

    return 0
}

exit(run())
