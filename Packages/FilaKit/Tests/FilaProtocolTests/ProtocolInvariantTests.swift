import FilaProtocol
import Testing

@Suite("Protocol architectural invariants")
struct ProtocolInvariantTests {
    @Test
    func `FilaOperation never exposes byte-transfer or generic execution RPCs`() {
        let forbidden: Set<String> = [
            "readfile", "writefile", "read", "write",
            "exec", "execute", "runcommand", "runshell", "shell", "spawn", "system", "popen",
        ]
        var seenNames = Set<String>()
        for operation in FilaOperation.allCases {
            let wireName = operation.name
            let caseName = String(describing: operation)
            #expect(!wireName.isEmpty)
            #expect(seenNames.insert(wireName).inserted, "Duplicate FilaOperation wire name: \(wireName)")
            #expect(!forbidden.contains(wireName.lowercased()), "Forbidden FilaOperation wire name: \(wireName)")
            #expect(!forbidden.contains(caseName.lowercased()), "Forbidden FilaOperation case: \(caseName)")
        }
    }

    @Test
    func `TerminalUser remains a closed set of root and mobile`() {
        #expect(TerminalUser.allCases == [.root, .mobile])
        #expect(TerminalUser.root.rawValue == 0)
        #expect(TerminalUser.mobile.rawValue == 1)
    }

    @Test
    func `FilaTrash uses the Fila-owned folder and xattr names, never system Trash`() {
        #expect(FilaTrash.directoryName == ".fila-trash")
        #expect(!FilaTrash.directoryName.contains(".Trash"))
        #expect(FilaTrash.originAttribute == "wiki.qaq.fila.origin")
        #expect(FilaTrash.jobAttribute == "wiki.qaq.fila.trash-job")
        #expect(FilaTrash.directory(under: "/") == "/.fila-trash")
        #expect(FilaTrash.directory(under: "/var/mobile") == "/var/mobile/.fila-trash")
    }
}
