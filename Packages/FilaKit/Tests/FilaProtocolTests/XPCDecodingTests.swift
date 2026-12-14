#if canImport(XPC)
    @testable import FilaProtocol
    import Foundation
    import Testing
    import XPC

    @Suite("Decoding what a peer should not have sent")
    struct XPCDecodingTests {
        @Test
        func `An archive member that is not a dictionary refuses the request`() {
            let request = xpc_dictionary_create(nil, nil, 0)
            ArchiveOptions(members: [ArchiveSelection(index: 0, declaredPath: "a.txt")]).encode(into: request)
            let members = xpc_array_create(nil, 0)
            xpc_array_set_string(members, FilaXPC.arrayAppend, "not a member")
            xpc_dictionary_set_value(request, FilaWireKey.archiveMembers, members)
            #expect(ArchiveOptions(decoding: request) == nil)
        }

        @Test
        func `A search match that is not a dictionary is skipped`() throws {
            let message = SearchBatch(matches: [], limits: []).encoded(jobIdentifier: 7)
            let matches = xpc_array_create(nil, 0)
            xpc_array_set_string(matches, FilaXPC.arrayAppend, "not a match")
            xpc_dictionary_set_value(message, FilaWireKey.matches, matches)
            let decoded = try #require(SearchBatch.decode(message))
            #expect(decoded.jobIdentifier == 7 && decoded.batch.matches.isEmpty)
        }

        @Test(arguments: [Double.nan, .infinity, -.infinity, 1e19, -1e19])
        func `A time the kernel cannot hold refuses the change`(time: Double) {
            #expect(AttributeChange(decoding: AttributeChange(modified: time).encoded()) == nil)
            #expect(AttributeChange(decoding: AttributeChange(accessed: time).encoded()) == nil)
        }

        @Test
        func `A time that is not a number refuses the change`() {
            let change = AttributeChange(mode: 0o644).encoded()
            xpc_dictionary_set_string(change, "mt", "yesterday")
            #expect(AttributeChange(decoding: change) == nil)
        }

        @Test
        func `A node kind that is missing, mistyped or unknown refuses the creation`() {
            for setup: (xpc_object_t) -> Void in [
                { xpc_dictionary_set_uint64($0, FilaWireKey.nodeKind, 99) },
                { xpc_dictionary_set_string($0, FilaWireKey.nodeKind, "file") },
                { _ in },
            ] {
                let request = xpc_dictionary_create(nil, nil, 0)
                setup(request)
                xpc_dictionary_set_string(request, FilaWireKey.linkTarget, "/etc/passwd")
                #expect(NodeTemplate(decoding: request) == nil)
            }
        }

        @Test(arguments: [NodeTemplate.directory, .emptyFile, .symbolicLink(target: "t"), .hardLink(existing: "/a")])
        func `Every node template survives the wire`(_ template: NodeTemplate) {
            let request = xpc_dictionary_create(nil, nil, 0)
            template.encode(into: request)
            #expect(NodeTemplate(decoding: request) == template)
        }

        @Test
        func `Ordinary times still arrive`() throws {
            let decoded = try #require(AttributeChange(decoding: AttributeChange(modified: 1_756_000_000.5, accessed: -1.25).encoded()))
            #expect(decoded.modified == 1_756_000_000.5 && decoded.accessed == -1.25)
        }
    }
#endif
