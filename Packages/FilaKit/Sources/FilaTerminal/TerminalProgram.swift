#if canImport(UIKit)
    public enum TerminalProgram: Sendable, Equatable {
        case loginShell(workingDirectory: String?)
        case executable(path: String)
        case installPackage(path: String)
    }
#endif
