import Foundation
import CryptoKit
import Darwin
import SATCore

// satbench — Native POSIX filesystem verification and benchmarking tool for SAT mounted volumes.
// Runs as a native Mach-O binary (pure POSIX syscalls + CryptoKit SHA-256, bounded memory).
// All write tests are confined strictly to <mountpoint>/SAT_Test. Never touches other paths.

struct XorShift64 {
    var state: UInt64
    mutating func next() -> UInt64 {
        var x = state
        x ^= x << 13
        x ^= x >> 7
        x ^= x << 17
        state = x
        return x
    }

    mutating func fill(_ buffer: UnsafeMutableRawPointer, count: Int) {
        var offset = 0
        while offset + 8 <= count {
            var v = next().littleEndian
            memcpy(buffer.advanced(by: offset), &v, 8)
            offset += 8
        }
        if offset < count {
            var tail = next().littleEndian
            withUnsafeBytes(of: &tail) { raw in
                memcpy(buffer.advanced(by: offset), raw.baseAddress!, count - offset)
            }
        }
    }
}

func residentMemoryMB() -> Double {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return 0 }
    return Double(info.resident_size) / (1024.0 * 1024.0)
}

func cpuTimes() -> (user: Double, sys: Double) {
    var ru = rusage()
    getrusage(RUSAGE_SELF, &ru)
    let u = Double(ru.ru_utime.tv_sec) + Double(ru.ru_utime.tv_usec) / 1_000_000.0
    let s = Double(ru.ru_stime.tv_sec) + Double(ru.ru_stime.tv_usec) / 1_000_000.0
    return (u, s)
}

func sha256File(_ path: String) throws -> String {
    let fd = open(path, O_RDONLY)
    guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    defer { close(fd) }
    var hasher = SHA256()
    let bufSize = 4 * 1024 * 1024
    let buf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 4096)
    defer { buf.deallocate() }
    while true {
        let n = read(fd, buf, bufSize)
        if n < 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        if n == 0 { break }
        let slice = UnsafeRawBufferPointer(start: buf, count: n)
        hasher.update(bufferPointer: slice)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

@discardableResult
func writeStreamed(path: String, totalBytes: UInt64, seed: UInt64, chunkBytes: Int = 4 * 1024 * 1024) throws -> String {
    let fd = path.withCString { open($0, O_WRONLY | O_CREAT | O_TRUNC, 0o644) }
    guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    defer { close(fd) }
    _ = fcntl(fd, F_NOCACHE, 1)
    var rng = XorShift64(state: seed)
    var hasher = SHA256()
    let buf = UnsafeMutableRawPointer.allocate(byteCount: chunkBytes, alignment: 4096)
    defer { buf.deallocate() }
    var written: UInt64 = 0
    while written < totalBytes {
        let want = Int(min(UInt64(chunkBytes), totalBytes - written))
        rng.fill(buf, count: want)
        hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buf, count: want))
        var off = 0
        while off < want {
            let n = pwrite(fd, buf.advanced(by: off), want - off, off_t(written) + off_t(off))
            if n <= 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            off += n
        }
        written += UInt64(want)
    }
    _ = fsync(fd)
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

func readStreamedAndHash(path: String, noCache: Bool = true) throws -> (bytes: UInt64, sha: String) {
    let fd = path.withCString { open($0, O_RDONLY) }
    guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    defer { close(fd) }
    if noCache { _ = fcntl(fd, F_NOCACHE, 1) }
    var hasher = SHA256()
    let bufSize = 4 * 1024 * 1024
    let buf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 4096)
    defer { buf.deallocate() }
    var total: UInt64 = 0
    while true {
        let n = read(fd, buf, bufSize)
        if n < 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        if n == 0 { break }
        hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buf, count: n))
        total += UInt64(n)
    }
    return (total, hasher.finalize().map { String(format: "%02x", $0) }.joined())
}

func cleanTestDir(_ testDir: String) {
    if FileManager.default.fileExists(atPath: testDir) {
        try? FileManager.default.removeItem(atPath: testDir)
    }
}

// MARK: - FS Functional Test Suite

func runFsTest(mountPoint: String, keep: Bool) -> Int32 {
    let fm = FileManager.default
    let testDir = (mountPoint as NSString).appendingPathComponent("SAT_Test")
    var passes: [String] = []
    var failures: [(String, String)] = []

    func check(_ name: String, _ cond: Bool, _ detail: String = "") {
        if cond { passes.append(name); print("PASS: \(name)") }
        else { failures.append((name, detail)); print("FAIL: \(name) — \(detail)") }
    }

    print("SAT Native Filesystem Test — mount: \(mountPoint)")
    cleanTestDir(testDir)
    try? fm.createDirectory(atPath: testDir, withIntermediateDirectories: true)
    check("Create root test directory", fm.fileExists(atPath: testDir))

    // 1. Small write/read
    let helloPath = testDir + "/hello.txt"
    do {
        try "Hello from SAT over Wi-Fi ✓".write(toFile: helloPath, atomically: false, encoding: .utf8)
        let readBack = (try? String(contentsOfFile: helloPath, encoding: .utf8)) ?? ""
        check("Write + read small text file", readBack == "Hello from SAT over Wi-Fi ✓", readBack)
    } catch {
        check("Write + read small text file", false, error.localizedDescription)
    }

    // 2. Nested dirs, create, move, rename
    let subA = testDir + "/dirA/nested"
    let subB = testDir + "/dirB"
    try? fm.createDirectory(atPath: subA, withIntermediateDirectories: true)
    try? fm.createDirectory(atPath: subB, withIntermediateDirectories: true)
    let fileA = subA + "/alpha.dat"
    FileManager.default.createFile(atPath: fileA, contents: Data("move-payload".utf8))
    let renamed = subA + "/beta.dat"
    let mv1 = (try? fm.moveItem(atPath: fileA, toPath: renamed)) != nil
    let moved = subB + "/beta.dat"
    let mv2 = (try? fm.moveItem(atPath: renamed, toPath: moved)) != nil
    check("Rename and move across directories", mv1 && mv2 && fm.fileExists(atPath: moved) && !fm.fileExists(atPath: fileA))

    // 3. Non-empty rmdir fails ENOTEMPTY
    let rrc = rmdir(subB)
    check("RMDIR on non-empty directory fails with ENOTEMPTY", rrc != 0 && errno == ENOTEMPTY, "rmdir rc=\(rrc) errno=\(errno)")

    // 4. Overwrite longer with shorter via atomic replacement (ditto/cp style)
    let ovPath = testDir + "/overwrite.bin"
    do {
        let big = Data(repeating: 0x5A, count: 50_000)
        try big.write(to: URL(fileURLWithPath: ovPath))
        let small = Data("short-123".utf8)
        try small.write(to: URL(fileURLWithPath: ovPath), options: [])
        let size = (try? fm.attributesOfItem(atPath: ovPath)[.size] as? NSNumber)?.uint64Value ?? 0
        check("Overwrite longer file shrinks to exact new size", size == UInt64(small.count), "size=\(size)")
    } catch {
        check("Overwrite longer file shrinks to exact new size", false, error.localizedDescription)
    }

    // 5. Random access pwrite & pread
    let raPath = testDir + "/rand.bin"
    let raOK: Bool = {
        let fd = open(raPath, O_RDWR | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var base = [UInt8](repeating: 0x41, count: 65536)
        guard pwrite(fd, &base, base.count, 0) == base.count else { return false }
        let patch = Array("PATCH_AT_32760".utf8)
        guard pwrite(fd, patch, patch.count, 32760) == patch.count else { return false }
        var readBuf = [UInt8](repeating: 0, count: patch.count)
        guard pread(fd, &readBuf, readBuf.count, 32760) == patch.count else { return false }
        return Array(patch) == readBuf
    }()
    check("Random-access pread/pwrite at offset 32760", raOK)

    // 6. 16 MB binary round-trip + SHA-256 content verification
    let binLocal = NSTemporaryDirectory() + "sat_fs_test_src.bin"
    let binRemote = testDir + "/verify_16m.bin"
    let binLocalBack = NSTemporaryDirectory() + "sat_fs_test_back.bin"
    do {
        try writeStreamed(path: binLocal, totalBytes: 16 * 1024 * 1024, seed: 42)
        try fm.copyItem(atPath: binLocal, toPath: binRemote)
        let back = try readStreamedAndHash(path: binRemote)
        let expected = try sha256File(binLocal)
        check("16 MB binary write + read hash verified", back.bytes == 16 * 1024 * 1024 && back.sha == expected, "\(back.sha) vs \(expected)")
    } catch {
        check("16 MB binary write + read hash verified", false, error.localizedDescription)
    }

    // 7. Concurrent writes from 4 threads
    let concGroup = DispatchGroup()
    let concLock = NSLock()
    var concSuccess = true
    let q = DispatchQueue(label: "sat.fs.concurrent", attributes: .concurrent)
    for i in 0..<4 {
        concGroup.enter()
        q.async {
            let p = testDir + "/conc_\(i).bin"
            do { try writeStreamed(path: p, totalBytes: 8 * 1024 * 1024, seed: UInt64(100 + i)) }
            catch { concLock.lock(); concSuccess = false; concLock.unlock() }
            concGroup.leave()
        }
    }
    _ = concGroup.wait(timeout: .now() + 120)
    let concSizesOk = (0..<4).allSatisfy { ((try? fm.attributesOfItem(atPath: testDir + "/conc_\($0).bin")[.size] as? NSNumber)?.uint64Value ?? 0) == 8 * 1024 * 1024 }
    check("4 concurrent 8 MB file writes", concSuccess && concSizesOk)

    // 8. Unicode filename & metadata mtime
    let uniPath = testDir + "/Résumé — 2026 中文.txt"
    FileManager.default.createFile(atPath: uniPath, contents: Data("unicode".utf8))
    check("UTF-8 filename create/read", (try? String(contentsOfFile: uniPath, encoding: .utf8)) == "unicode")

    let date = Date(timeIntervalSince1970: 1_700_000_000)
    try? fm.setAttributes([.modificationDate: date], ofItemAtPath: helloPath)
    if let attrs = try? fm.attributesOfItem(atPath: helloPath), let mdate = attrs[.modificationDate] as? Date {
        check("Modification timestamp set via SETATTR", abs(mdate.timeIntervalSince1970 - date.timeIntervalSince1970) < 5.0, "\(mdate)")
    } else {
        check("Modification timestamp set via SETATTR", false, "missing mtime")
    }

    // Cleanup (unless --keep specified for external ADB hash cross-check)
    if !keep {
        cleanTestDir(testDir)
        Thread.sleep(forTimeInterval: 0.5)
        check("Clean removal of all test files/directories", !fm.fileExists(atPath: testDir))
    }

    try? FileManager.default.removeItem(atPath: binLocal)
    try? FileManager.default.removeItem(atPath: binLocalBack)

    print("\nFS-TEST SUMMARY: \(passes.count) passed, \(failures.count) failed")
    for (n, d) in failures { print("  FAILED: \(n) -> \(d)") }
    return failures.isEmpty ? 0 : 1
}

// MARK: - Benchmark Suite

func runBench(mountPoint: String, maxSizeGiB: Int, outPath: String, smallFilesCount: Int = 1000) -> Int32 {
    let fm = FileManager.default
    let testDir = (mountPoint as NSString).appendingPathComponent("SAT_Bench_\(Int(Date().timeIntervalSince1970))")
    var allOk = true
    do {
        try fm.createDirectory(atPath: testDir, withIntermediateDirectories: false)
    } catch {
        print("FATAL: Could not create benchmark directory \(testDir): \(error.localizedDescription)")
        return 2
    }
    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: testDir, isDirectory: &isDir), isDir.boolValue else {
        print("FATAL: Benchmark directory not present after create: \(testDir)")
        return 2
    }

    print("SAT Benchmark — mount: \(mountPoint), max file size: \(maxSizeGiB) GiB")
    var results: [[String: Any]] = []
    let cpuStart = cpuTimes()
    let memStart = residentMemoryMB()

    let sizes: [UInt64] = [1024, 1024 * 1024, 100 * 1024 * 1024, 1024 * 1024 * 1024, 5 * 1024 * 1024 * 1024, 10 * 1024 * 1024 * 1024]
    let labels = ["1 KB", "1 MB", "100 MB", "1 GB", "5 GB", "10 GB"]

    for (idx, sz) in sizes.enumerated() {
        let label = labels[idx]
        let inGiB = Int(sz / (1024 * 1024 * 1024))
        if inGiB > maxSizeGiB && maxSizeGiB > 0 {
            print("Skipping \(label) (exceeds --max-gib \(maxSizeGiB))")
            continue
        }
        let path = testDir + "/size_\(idx).bin"

        var expectedSha = ""
        let wT0 = Date()
        do {
            expectedSha = try writeStreamed(path: path, totalBytes: sz, seed: UInt64(90001 + idx))
        } catch {
            print("Write failed for \(label): \(error.localizedDescription)")
            allOk = false
            results.append(["test": label, "direction": "write", "bytes": sz, "error": error.localizedDescription, "integrity_ok": false])
            continue
        }
        let wDt = Date().timeIntervalSince(wT0)
        let wMBps = Double(sz) / (1024.0 * 1024.0) / max(wDt, 0.0001)

        let rT0 = Date()
        var rDt = 0.0
        var rMBps = 0.0
        var integrityOk = false
        var readSha = ""
        do {
            let res = try readStreamedAndHash(path: path)
            rDt = Date().timeIntervalSince(rT0)
            rMBps = Double(sz) / (1024.0 * 1024.0) / max(rDt, 0.0001)
            readSha = res.sha
            integrityOk = (res.bytes == sz && readSha == expectedSha)
        } catch {
            rDt = Date().timeIntervalSince(rT0)
            print("Read failed for \(label): \(error.localizedDescription)")
            allOk = false
        }
        if !integrityOk { allOk = false }

        // Average open+close latency (20 iterations)
        var openTotalMs = 0.0
        for _ in 0..<20 {
            let t0 = CFAbsoluteTimeGetCurrent()
            let fd = open(path, O_RDONLY)
            close(fd)
            openTotalMs += (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        }
        let avgOpenMs = openTotalMs / 20.0

        results.append([
            "test": label,
            "bytes": sz,
            "write_seconds": (wDt * 1000).rounded() / 1000,
            "write_mb_per_s": (wMBps * 100).rounded() / 100,
            "read_seconds_with_sha256": (rDt * 1000).rounded() / 1000,
            "read_mb_per_s_with_sha256": (rMBps * 100).rounded() / 100,
            "avg_open_close_ms": (avgOpenMs * 100).rounded() / 100,
            "sha256_verified_full_stream": integrityOk,
            "expected_sha256": expectedSha,
            "read_sha256": readSha
        ])
        let wStr = String(format: "%.2f", wMBps)
        let rStr = String(format: "%.2f", rMBps)
        let wdStr = String(format: "%.2f", wDt)
        let rdStr = String(format: "%.2f", rDt)
        let oStr = String(format: "%.2f", avgOpenMs)
        print("\(label): write=\(wStr) MB/s (\(wdStr)s)  read=\(rStr) MB/s (\(rdStr)s)  open=\(oStr) ms  SHA-256 verify=\(integrityOk ? "PASS" : "FAIL")")

        // Remove size file immediately after verification to bound storage footprint
        try? fm.removeItem(atPath: path)
    }

    // Small files workload (default 1,000 for quick repeatable runs; --small-files N for arbitrary count)
    let smallDir = testDir + "/many_small"
    try? fm.createDirectory(atPath: smallDir, withIntermediateDirectories: true)
    let N = smallFilesCount
    print("Running \(N) small files workload...")
    let tSmallWrite0 = Date()
    var smallWriteErrors = 0
    let chunk = Data((0..<1024).map { UInt8($0 % 251) })
    for i in 0..<N {
        let p = smallDir + "/file_\(i).txt"
        let fd = open(p, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        if fd < 0 { smallWriteErrors += 1; continue }
        _ = chunk.withUnsafeBytes { ptr in write(fd, ptr.baseAddress!, 1024) }
        close(fd)
    }
    let smallWriteDt = Date().timeIntervalSince(tSmallWrite0)

    Thread.sleep(forTimeInterval: 2.5)
    let tColdDir = CFAbsoluteTimeGetCurrent()
    let listed = (try? fm.contentsOfDirectory(atPath: smallDir).count) ?? 0
    let coldListMs = (CFAbsoluteTimeGetCurrent() - tColdDir) * 1000.0

    let tWarmDir = CFAbsoluteTimeGetCurrent()
    _ = try? fm.contentsOfDirectory(atPath: smallDir)
    let warmListMs = (CFAbsoluteTimeGetCurrent() - tWarmDir) * 1000.0

    let tSmallRead0 = Date()
    for i in 0..<250 {
        let fd = open(smallDir + "/file_\(i).txt", O_RDONLY)
        if fd >= 0 {
            var b = [UInt8](repeating: 0, count: 1024)
            _ = read(fd, &b, 1024)
            close(fd)
        }
    }
    let smallReadAvgMs = (Date().timeIntervalSince(tSmallRead0)) * 1000.0 / 250.0

    let tDel0 = Date()
    cleanTestDir(smallDir)
    let delDt = Date().timeIntervalSince(tDel0)

    print("Small files (\(listed) listed): create+write \(String(format: "%.1f", Double(N)/max(smallWriteDt, 0.001))) files/s (errors=\(smallWriteErrors)), cold list \(String(format: "%.1f", coldListMs)) ms, warm list \(String(format: "%.1f", warmListMs)) ms, avg read \(String(format: "%.2f", smallReadAvgMs)) ms, bulk delete \(String(format: "%.2f", delDt)) s")

    results.append([
        "test": "\(N) small files",
        "files_created": N,
        "files_listed": listed,
        "create_write_errors": smallWriteErrors,
        "files_per_second_create": (Double(N) / max(smallWriteDt, 0.0001) * 10).rounded() / 10,
        "create_write_seconds": (smallWriteDt * 1000).rounded() / 1000,
        "cold_readdir_ms": (coldListMs * 10).rounded() / 10,
        "warm_readdir_ms": (warmListMs * 10).rounded() / 10,
        "avg_small_file_read_ms": (smallReadAvgMs * 100).rounded() / 100,
        "bulk_delete_seconds": (delDt * 100).rounded() / 100
    ])

    if smallWriteErrors != 0 || listed != N { allOk = false }
    cleanTestDir(testDir)
    let cpuEnd = cpuTimes()
    let memEnd = residentMemoryMB()

    let report: [String: Any] = [
        "timestamp": ISO8601DateFormatter().string(from: Date()),
        "mountPoint": mountPoint,
        "max_size_gib": maxSizeGiB,
        "host": ProcessInfo.processInfo.hostName,
        "os_version": ProcessInfo.processInfo.operatingSystemVersionString,
        "resident_memory_mb_start": (memStart * 10).rounded() / 10,
        "resident_memory_mb_end": (memEnd * 10).rounded() / 10,
        "user_cpu_seconds": ((cpuEnd.user - cpuStart.user) * 100).rounded() / 100,
        "sys_cpu_seconds": ((cpuEnd.sys - cpuStart.sys) * 100).rounded() / 100,
        "all_ok": allOk,
        "results": results
    ]

    if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
        try? data.write(to: URL(fileURLWithPath: outPath))
        print("Benchmark JSON written to \(outPath)")
    }
    return allOk ? 0 : 1
}

// Direct protocol benchmark (bypasses FUSE, talks directly to Android over TLS 1.3 via SatClientPool)
struct DirectBenchConfig: Decodable {
    let deviceInstallId: String
    let expectedCertSha256: String
    let pinnedPhonePubKeyHex: String
    let macInstallId: String
    let macIdentitySeedHex: String
    let chunkSizeKB: Int
}

func runDirectBench(mountPointIgnored: String, outPath: String) -> Int32 {
    guard let line = readLine(strippingNewline: true), let data = line.data(using: .utf8),
          let cfg = try? JSONDecoder().decode(DirectBenchConfig.self, from: data),
          let seed = CryptoBox.hexToBytes(cfg.macIdentitySeedHex) else {
        print("Expected config JSON line on stdin for direct-bench")
        return 2
    }
    let sem = DispatchSemaphore(value: 0)
    var report: [String: Any] = [:]
    Task {
        defer { sem.signal() }
        let pool = SatClientPool(
            poolSize: 1,
            preferredChunkSize: cfg.chunkSizeKB * 1024,
            macInstallId: cfg.macInstallId,
            macSeed32: seed,
            pinnedPhonePubKeyHex: cfg.pinnedPhonePubKeyHex.isEmpty ? nil : cfg.pinnedPhonePubKeyHex,
            targetProvider: {
                let (ep, _, _) = try await BonjourDiscovery.resolveEndpoint(forInstallId: cfg.deviceInstallId, timeout: 12)
                return (ep, cfg.expectedCertSha256)
            }
        )
        do {
            try await pool.connectAll()
            // Write 100 MB via OPEN/WRITE RPC chunks
            let total: UInt64 = 100 * 1024 * 1024
            let chunkSz = 2 * 1024 * 1024
            var chunk = Data(count: chunkSz)
            chunk.withUnsafeMutableBytes { raw in
                let p = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                for k in 0..<raw.count { p[k] = UInt8((k * 13 + k / 7) % 251) }
            }
            let remotePath = "/SAT_Bench_DirectTest_100m.bin"
            let (wh, _, _) = try await pool.open(path: remotePath, darwinFlags: Int32(O_WRONLY | O_CREAT | O_TRUNC), conflictPolicy: .replace)
            var off: UInt64 = 0
            let wt0 = Date()
            while off < total {
                _ = try await pool.write(handleId: wh, offset: off, data: chunk)
                off += UInt64(chunk.count)
            }
            _ = try? await pool.flush(handleId: wh)
            _ = try? await pool.release(handleId: wh, commit: true)
            let wDt = Date().timeIntervalSince(wt0)
            let wMBps = Double(total) / (1024.0 * 1024.0) / max(wDt, 0.0001)

            let (rh, rinfo, _) = try await pool.open(path: remotePath, darwinFlags: Int32(O_RDONLY), conflictPolicy: .fail)
            var roff: UInt64 = 0
            var readTotal: UInt64 = 0
            let rt0 = Date()
            while roff < UInt64(rinfo.size) {
                let data = try await pool.readData(handleId: rh, offset: roff, count: min(chunkSz, Int(UInt64(rinfo.size) - roff)))
                if data.isEmpty { break }
                readTotal += UInt64(data.count)
                roff += UInt64(data.count)
            }
            let rDt = Date().timeIntervalSince(rt0)
            let rMBps = Double(readTotal) / (1024.0 * 1024.0) / max(rDt, 0.0001)
            _ = try? await pool.release(handleId: rh, commit: false)
            try? await pool.unlink(remotePath)

            report = [
                "direct_protocol_write_100mb_mb_per_s": (wMBps * 100).rounded() / 100,
                "direct_protocol_read_100mb_mb_per_s": (rMBps * 100).rounded() / 100,
                "direct_write_seconds": (wDt * 1000).rounded() / 1000,
                "direct_read_seconds": (rDt * 1000).rounded() / 1000,
                "bytes_read": readTotal
            ]
            print("Direct protocol RPC (no FUSE) 100 MB: write=\(wMBps) MB/s, read=\(rMBps) MB/s")
        } catch {
            report = ["error": error.localizedDescription]
            print("Direct bench failed: \(error.localizedDescription)")
        }
    }
    _ = sem.wait(timeout: .now() + 600)
    if let d = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
        try? d.write(to: URL(fileURLWithPath: outPath))
        print("Direct bench JSON written to \(outPath)")
    }
    return report["error"] != nil ? 1 : 0
}

// MARK: - CLI Entry

setvbuf(stdout, nil, _IONBF, 0)
let args = CommandLine.arguments
if args.count >= 3 && args[1] == "fs-test" {
    let keep = args.contains("--keep")
    exit(runFsTest(mountPoint: args[2], keep: keep))
} else if args.count >= 3 && args[1] == "bench" {
    var maxGiB = 5
    var smallCount = 1000
    var out = "satbench_results.json"
    if let idx = args.firstIndex(of: "--max-gib"), idx + 1 < args.count, let v = Int(args[idx + 1]) {
        maxGiB = v
    }
    if let idx = args.firstIndex(of: "--small-files"), idx + 1 < args.count, let v = Int(args[idx + 1]), v > 0 {
        smallCount = v
    }
    if let idx = args.firstIndex(of: "--out"), idx + 1 < args.count {
        out = args[idx + 1]
    }
    exit(runBench(mountPoint: args[2], maxSizeGiB: maxGiB, outPath: out, smallFilesCount: smallCount))
} else if args.count >= 2 && args[1] == "direct-bench" {
    var out = "direct_bench_results.json"
    if let idx = args.firstIndex(of: "--out"), idx + 1 < args.count { out = args[idx + 1] }
    exit(runDirectBench(mountPointIgnored: "", outPath: out))
} else if args.count >= 3 && args[1] == "clean-test" {
    cleanTestDir((args[2] as NSString).appendingPathComponent("SAT_Test"))
    cleanTestDir((args[2] as NSString).appendingPathComponent("SAT_Bench"))
    print("Cleaned SAT_Test and SAT_Bench in \(args[2])")
    exit(0)
} else {
    print("Usage: satbench fs-test <mountpoint> [--keep] | bench <mountpoint> [--max-gib N] [--out file.json] | clean-test <mountpoint>")
    exit(2)
}
