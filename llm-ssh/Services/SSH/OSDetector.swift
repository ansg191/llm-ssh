import Foundation

/// Works out a server's OS and version from a small, read-only command's output.
nonisolated enum OSDetector {
    /// Prints the kernel, /etc/os-release and the macOS or FreeBSD version, whichever exist.
    /// Parses the same in sh, bash, zsh and fish.
    static let command = "uname -sr; cat /etc/os-release 2>/dev/null; sw_vers -productVersion 2>/dev/null; freebsd-version 2>/dev/null; true"

    struct Result: Equatable {
        var family: OSFamily
        var version: String
    }

    static func parse(_ output: String) -> Result? {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let kernel = lines.first else { return nil }
        var release: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let equals = line.firstIndex(of: "="), !line.hasPrefix("#") else { continue }
            let key = String(line[..<equals])
            var value = String(line[line.index(after: equals)...])
            if value.count >= 2, let quote = value.first, quote == "\"" || quote == "'", value.last == quote {
                value = String(value.dropFirst().dropLast())
            }
            release[key] = value
        }
        let versionLines = lines.dropFirst().filter { !$0.contains("=") && $0.first?.isNumber == true }

        if kernel.hasPrefix("Darwin") {
            return Result(family: .macOS, version: versionLines.last ?? "")
        }
        if kernel.hasPrefix("FreeBSD") {
            // "14.1-RELEASE-p3" from freebsd-version, else the kernel's "FreeBSD 14.1-RELEASE".
            let raw = versionLines.last ?? kernel.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            let version = raw.split(separator: "-").first.map(String.init) ?? raw
            return Result(family: .freeBSD, version: version)
        }
        guard !release.isEmpty else { return nil }

        let id = (release["ID"] ?? "").lowercased()
        let version = release["VERSION_ID"] ?? ""
        let family: OSFamily? = switch id {
        case "ubuntu": .ubuntu
        case "debian": .debian
        case "rocky": .rocky
        case "fedora": .fedora
        case "alpine": .alpine
        case "arch", "archarm": .arch
        default: nil
        }
        if let family {
            return Result(family: family, version: version)
        }
        // Anything else is "Other", with its full name as the version so the label still says what it is.
        let name = release["PRETTY_NAME"] ?? [release["NAME"], release["VERSION"] ?? release["VERSION_ID"]].compactMap { $0 }.joined(separator: " ")
        return name.isEmpty ? nil : Result(family: .other, version: name)
    }
}
