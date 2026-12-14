import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Per-queue syscall dependencies, allowing deterministic short-I/O and failure recovery checks.
struct FileIO {
    var read: (Int32, UnsafeMutableRawPointer, Int) -> Int = systemRead
    var write: (Int32, UnsafeRawPointer, Int) -> Int = systemWrite
    var sync: (Int32) -> Int32 = { fsync($0) }
    var rename: (String, String) -> Int32 = systemRename
}

private func systemRead(_ fd: Int32, _ bytes: UnsafeMutableRawPointer, _ count: Int) -> Int {
    #if canImport(Darwin)
    return Darwin.read(fd, bytes, count)
    #else
    return Glibc.read(fd, bytes, count)
    #endif
}

private func systemWrite(_ fd: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int {
    #if canImport(Darwin)
    return Darwin.write(fd, bytes, count)
    #else
    return Glibc.write(fd, bytes, count)
    #endif
}

private func systemRename(_ from: String, _ to: String) -> Int32 {
    #if canImport(Darwin)
    return Darwin.rename(from, to)
    #else
    return Glibc.rename(from, to)
    #endif
}
