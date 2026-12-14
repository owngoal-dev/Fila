import Darwin
import FilaProtocol

@discardableResult
func filaWithDirectory<T>(_ canonicalPath: String, _ body: (Int32) throws -> T) throws -> T {
    let descriptor = try filaOpenDirectory(canonicalPath)
    defer { close(descriptor) }
    return try body(descriptor)
}

/// Pins a canonical parent with `O_NOFOLLOW_ANY` so a swapped ancestor fails with `ELOOP`; retries `O_SEARCH` on `EACCES`.
func filaOpenDirectory(_ canonicalPath: String) throws -> Int32 {
    let descriptor = Darwin.open(canonicalPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    if descriptor >= 0 { return descriptor }
    let code = Darwin.errno
    if code == EACCES {
        let searchOnly = Darwin.open(canonicalPath, O_SEARCH | O_NOFOLLOW_ANY | O_CLOEXEC)
        if searchOnly >= 0 { return searchOnly }
    }
    throw FilaFailure(errno: code, path: canonicalPath)
}

func filaSplit(_ canonicalPath: String) -> (directory: String, name: String) {
    canonicalPath == "/" ? ("/", ".") : (FilaPath.directory(of: canonicalPath), FilaPath.name(of: canonicalPath))
}

func filaRename(_ source: String, to target: String, flags: UInt32) throws -> Int32 {
    let (sourceDirectory, sourceName) = filaSplit(source)
    let (targetDirectory, targetName) = filaSplit(target)
    return try filaWithDirectory(sourceDirectory) { from in
        try filaWithDirectory(targetDirectory) { to in
            renameatx_np(from, sourceName, to, targetName, flags) == 0 ? 0 : Darwin.errno
        }
    }
}
