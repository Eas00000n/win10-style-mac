import AppKit

enum TransferKind { case copy, move }

final class TransferJob {
    let kind: TransferKind
    var totalBytes: Int64 = 0
    var doneBytes: Int64 = 0
    var fileBase: Int64 = 0
    var totalItems = 0
    var doneItems = 0
    var currentName = ""
    var cancelled = false
    var scanning = true
    let start = Date()
    var srcName = ""
    var dstName = ""
    init(kind: TransferKind) { self.kind = kind }
}

private let copyCallback: copyfile_callback_t = { what, stage, state, _, _, ctx in
    guard let ctx else { return COPYFILE_CONTINUE }
    let job = Unmanaged<TransferJob>.fromOpaque(ctx).takeUnretainedValue()
    if job.cancelled { return COPYFILE_QUIT }
    if what == COPYFILE_COPY_DATA && stage == COPYFILE_PROGRESS {
        var copied: off_t = 0
        copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
        job.doneBytes = job.fileBase + Int64(copied)
    }
    return COPYFILE_CONTINUE
}

final class FileOps {
    static let shared = FileOps()
    let undo = UndoManager()
    private let fm = FileManager.default

    init() { undo.groupsByEvent = false }

    private func registerUndo(_ name: String, _ action: @escaping () -> Void) {
        undo.beginUndoGrouping()
        undo.registerUndo(withTarget: self) { _ in action() }
        undo.setActionName(name)
        undo.endUndoGrouping()
    }

    // MARK: naming

    func uniqueURL(in dir: URL, base: String, ext: String) -> URL {
        func make(_ n: String) -> URL { dir.appendingPathComponent(ext.isEmpty ? n : "\(n).\(ext)") }
        var u = make(base)
        var i = 2
        while fm.fileExists(atPath: u.path) || (try? u.checkResourceIsReachable()) == true {
            u = make("\(base) (\(i))")
            i += 1
        }
        return u
    }

    /// "name - 副本.ext", "name - 副本 (2).ext"
    func copyName(for src: URL, in dir: URL) -> URL {
        let ext = src.pathExtension
        let base = (src.lastPathComponent as NSString).deletingPathExtension
        let isDir = (try? src.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]))
        let treatDir = (isDir?.isDirectory ?? false) && !(isDir?.isPackage ?? false)
        if treatDir { return uniqueURL(in: dir, base: src.lastPathComponent + L(" - 副本"), ext: "") }
        return uniqueURL(in: dir, base: base + L(" - 副本"), ext: ext)
    }

    func keepBothName(for name: String, in dir: URL) -> URL {
        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        return uniqueURL(in: dir, base: base, ext: ext)
    }

    // MARK: simple ops

    func newFolder(in dir: URL) throws -> URL {
        let u = uniqueURL(in: dir, base: L("新建文件夹"), ext: "")
        try fm.createDirectory(at: u, withIntermediateDirectories: false)
        registerUndo(L("新建")) { [weak self] in try? self?.fm.trashItem(at: u, resultingItemURL: nil) }
        return u
    }

    func newFile(in dir: URL, base: String, ext: String, data: Data) throws -> URL {
        let u = uniqueURL(in: dir, base: base, ext: ext)
        guard fm.createFile(atPath: u.path, contents: data) else {
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError, userInfo: [NSLocalizedDescriptionKey: L("无法在此位置创建文件。")])
        }
        registerUndo(L("新建")) { [weak self] in try? self?.fm.trashItem(at: u, resultingItemURL: nil) }
        return u
    }

    func makeShortcut(to target: URL, in dir: URL) throws -> URL {
        let base = (target.lastPathComponent as NSString).deletingPathExtension
        let u = uniqueURL(in: dir, base: (base.isEmpty ? target.lastPathComponent : base) + L(" - 快捷方式"), ext: "")
        let data = try target.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
        try URL.writeBookmarkData(data, to: u)
        registerUndo(L("新建")) { [weak self] in try? self?.fm.trashItem(at: u, resultingItemURL: nil) }
        return u
    }

    func rename(_ url: URL, to newName: String) throws -> URL {
        let dst = url.deletingLastPathComponent().appendingPathComponent(newName)
        if newName.lowercased() == url.lastPathComponent.lowercased() && newName != url.lastPathComponent {
            let tmp = url.deletingLastPathComponent().appendingPathComponent(".re-tmp-\(UUID().uuidString)")
            try fm.moveItem(at: url, to: tmp)
            try fm.moveItem(at: tmp, to: dst)
        } else {
            try fm.moveItem(at: url, to: dst)
        }
        registerUndo(L("重命名")) { [weak self] in try? self?.fm.moveItem(at: dst, to: url) }
        return dst
    }

    func trash(_ urls: [URL]) -> (done: [URL], errors: [String]) {
        var pairs: [(URL, URL)] = []
        var errors: [String] = []
        for u in urls {
            var out: NSURL?
            do {
                try fm.trashItem(at: u, resultingItemURL: &out)
                if let o = out as URL? { pairs.append((u, o)) }
            } catch {
                errors.append("\(u.lastPathComponent): \(error.localizedDescription)")
            }
        }
        if !pairs.isEmpty {
            registerUndo(L("删除")) { [weak self] in
                for (orig, t) in pairs { try? self?.fm.moveItem(at: t, to: orig) }
            }
        }
        return (pairs.map { $0.0 }, errors)
    }

    func deletePermanently(_ urls: [URL], completion: @escaping ([String]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            var errs: [String] = []
            for u in urls {
                do { try FileManager.default.removeItem(at: u) } catch { errs.append("\(u.lastPathComponent): \(error.localizedDescription)") }
            }
            DispatchQueue.main.async { completion(errs) }
        }
    }

    func zip(_ urls: [URL], completion: @escaping (URL?, String?) -> Void) {
        guard let first = urls.first else { return }
        let dir = first.deletingLastPathComponent()
        let base = urls.count == 1 ? (first.lastPathComponent as NSString).deletingPathExtension : (first.lastPathComponent as NSString).deletingPathExtension
        let dst = uniqueURL(in: dir, base: base.isEmpty ? first.lastPathComponent : base, ext: "zip")
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.currentDirectoryURL = dir
            if urls.count == 1 {
                p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                p.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", first.lastPathComponent, dst.path]
            } else {
                p.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
                p.arguments = ["-r", "-q", "-y", dst.path] + urls.map { $0.lastPathComponent } + ["-x", "*.DS_Store"]
            }
            let errPipe = Pipe()
            p.standardError = errPipe
            do {
                try p.run()
                p.waitUntilExit()
                let ok = p.terminationStatus == 0
                let msg = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
                DispatchQueue.main.async {
                    if ok { self.registerUndo(L("压缩")) { try? FileManager.default.trashItem(at: dst, resultingItemURL: nil) } }
                    completion(ok ? dst : nil, ok ? nil : msg)
                }
            } catch {
                DispatchQueue.main.async { completion(nil, error.localizedDescription) }
            }
        }
    }

    func extract(_ zipURL: URL, completion: @escaping (URL?, String?) -> Void) {
        let dir = zipURL.deletingLastPathComponent()
        let dst = uniqueURL(in: dir, base: (zipURL.lastPathComponent as NSString).deletingPathExtension, ext: "")
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            p.arguments = ["-x", "-k", zipURL.path, dst.path]
            do {
                try p.run()
                p.waitUntilExit()
                let ok = p.terminationStatus == 0
                DispatchQueue.main.async { completion(ok ? dst : nil, ok ? nil : L("解压缩失败。")) }
            } catch {
                DispatchQueue.main.async { completion(nil, error.localizedDescription) }
            }
        }
    }

    // MARK: transfer (copy / move)

    private func sameVolume(_ a: URL, _ b: URL) -> Bool {
        let ka = try? a.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject
        let kb = try? b.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject
        guard let x = ka, let y = kb else { return false }
        return x.isEqual(y)
    }

    func defaultKind(for sources: [URL], to dest: URL) -> TransferKind {
        guard let s = sources.first else { return .copy }
        return sameVolume(s, dest) ? .move : .copy
    }

    /// Copies or moves `sources` into folder `dest`. Shows Win10 progress + conflict dialogs.
    func transfer(_ sources: [URL], to dest: URL, kind: TransferKind, parent: NSWindow?, completion: @escaping ([URL]) -> Void) {
        let job = TransferJob(kind: kind)
        job.totalItems = sources.count
        job.srcName = sources.first.map { Places.displayName($0.deletingLastPathComponent()) } ?? ""
        job.dstName = Places.displayName(dest)
        var dialog: ProgressDialog?
        var finished = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            if !finished {
                dialog = ProgressDialog(job: job, parent: parent)
                dialog?.window.orderFront(nil)
            }
        }

        DispatchQueue.global(qos: .userInitiated).async { [self] in
            // scan
            var total: Int64 = 0
            for s in sources {
                total += self.treeSize(s, job: job)
                if job.cancelled { break }
            }
            job.totalBytes = total
            job.scanning = false

            var created: [URL] = []
            var copiedForUndo: [URL] = []
            var undoPairs: [(from: URL, to: URL)] = []
            var removedDirectories: [URL] = []
            var errors: [String] = []
            var applyAll: ConflictChoice?

            func resolveConflict(_ name: String, remaining: Int) -> ConflictChoice {
                if let a = applyAll { return a }
                var choice = ConflictChoice.cancel
                var all = false
                DispatchQueue.main.sync {
                    let d = ConflictDialog(name: name, srcName: job.srcName, dstName: job.dstName, remaining: remaining, kind: kind, parent: dialog?.window ?? parent)
                    d.runModal()
                    choice = d.choice
                    all = d.applyAll
                }
                if all { applyAll = choice }
                return choice
            }

            for (idx, src) in sources.enumerated() {
                if job.cancelled { break }
                job.currentName = src.lastPathComponent
                let srcParent = src.deletingLastPathComponent()
                if Places.same(srcParent, dest) {
                    if kind == .move { job.doneItems += 1; continue }
                    let dst = self.copyName(for: src, in: dest)
                    do {
                        try self.copyTree(src, dst, job: job, didCreate: { copiedForUndo.append($0) }, conflict: { _ in .replace })
                        created.append(dst)
                    } catch { errors.append(self.msg(src, error)) }
                    job.doneItems += 1
                    continue
                }
                let destPath = dest.standardizedFileURL.path
                let srcPath = src.standardizedFileURL.path
                if destPath == srcPath || destPath.hasPrefix(srcPath + "/") {
                    errors.append(Lf("%@: 目标文件夹是源文件夹的子文件夹。", "\(src.lastPathComponent)"))
                    job.doneItems += 1
                    continue
                }
                var dst = dest.appendingPathComponent(src.lastPathComponent)
                var mergeDir = false
                if self.fm.fileExists(atPath: dst.path) {
                    let srcIsDir = self.isRealDir(src), dstIsDir = self.isRealDir(dst)
                    if srcIsDir && dstIsDir {
                        mergeDir = true
                    } else {
                        switch resolveConflict(src.lastPathComponent, remaining: sources.count - idx) {
                        case .replace: try? self.fm.removeItem(at: dst)
                        case .skip: job.doneItems += 1; job.doneBytes += self.treeSize(src, job: nil); continue
                        case .keepBoth: dst = self.keepBothName(for: src.lastPathComponent, in: dest)
                        case .cancel: job.cancelled = true
                        }
                    }
                }
                if job.cancelled { break }
                do {
                    if kind == .move {
                        if mergeDir {
                            _ = try self.mergeMoveDir(src, into: dst, job: job, moved: &undoPairs, removedDirs: &removedDirectories,
                                                      conflict: { resolveConflict($0, remaining: 1) })
                        } else {
                            try self.moveItem(src, to: dst, job: job, moved: &undoPairs)
                        }
                    } else {
                        try self.copyTree(src, dst, job: job, didCreate: { copiedForUndo.append($0) },
                                          conflict: { name in resolveConflict(name, remaining: 1) })
                    }
                    if job.cancelled { break }
                    created.append(dst)
                } catch {
                    if !job.cancelled { errors.append(self.msg(src, error)) }
                }
                job.doneItems += 1
            }

            DispatchQueue.main.async {
                finished = true
                dialog?.close()
                if kind == .copy && !copiedForUndo.isEmpty {
                    let c = copiedForUndo
                    self.registerUndo(L("复制")) { _ = self.trash(c) }
                } else if kind == .move && (!undoPairs.isEmpty || !removedDirectories.isEmpty) {
                    let pairs = undoPairs
                    let directories = removedDirectories
                    self.registerUndo(L("移动")) {
                        // Recreate emptied source directories top-down before moving items back.
                        for dir in directories.reversed() { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false) }
                        for p in pairs { try? FileManager.default.moveItem(at: p.to, to: p.from) }
                    }
                }
                if !errors.isEmpty {
                    _ = MessageBox.run(kind == .copy ? L("复制项目") : L("移动项目"), L("部分项目无法完成:\n\n") + errors.prefix(8).joined(separator: "\n"), icon: .error, parent: parent)
                }
                completion(created)
            }
        }
    }

    private func msg(_ u: URL, _ e: Error) -> String { "\(u.lastPathComponent): \(e.localizedDescription)" }

    private func isRealDir(_ u: URL) -> Bool {
        let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey])
        return (v?.isDirectory ?? false) && !(v?.isPackage ?? false) && !(v?.isSymbolicLink ?? false)
    }

    private func treeSize(_ u: URL, job: TransferJob?) -> Int64 {
        let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .isSymbolicLinkKey])
        if v?.isSymbolicLink == true { return 0 }
        if v?.isDirectory != true { return Int64(v?.fileSize ?? 0) }
        var total: Int64 = 0
        if let en = fm.enumerator(at: u, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey], options: [], errorHandler: { _, _ in true }) {
            for case let f as URL in en {
                if job?.cancelled == true { break }
                total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        }
        return total
    }

    /// Moves a single item (file, package, or whole directory) to a non-existent `dst`.
    private func moveItem(_ src: URL, to dst: URL, job: TransferJob, moved: inout [(from: URL, to: URL)]) throws {
        job.currentName = src.lastPathComponent
        if sameVolume(src, dst.deletingLastPathComponent()) {
            try fm.moveItem(at: src, to: dst)
            job.doneBytes += treeSize(dst, job: nil)
        } else {
            try copyTree(src, dst, job: job, conflict: { name in
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EEXIST),
                              userInfo: [NSLocalizedDescriptionKey: Lf("目标已包含一个名为“%@”的文件", name)])
            })
            if job.cancelled { return }
            try fm.removeItem(at: src)
        }
        moved.append((src, dst))
    }

    /// Recursively merges directory `src` into existing directory `dst`, removing `src` only when emptied.
    /// Returns `true` if `src` was emptied and removed.
    private func mergeMoveDir(_ src: URL, into dst: URL, job: TransferJob, moved: inout [(from: URL, to: URL)], removedDirs: inout [URL], conflict: (String) -> ConflictChoice) throws -> Bool {
        var keepBoth: [URL] = []
        var hasRemaining = false
        for child in try fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil, options: []) {
            if job.cancelled { return false }
            let target = dst.appendingPathComponent(child.lastPathComponent)
            if fm.fileExists(atPath: target.path) {
                if isRealDir(child) && isRealDir(target) {
                    if !(try mergeMoveDir(child, into: target, job: job, moved: &moved, removedDirs: &removedDirs, conflict: conflict)) {
                        hasRemaining = true
                    }
                    continue
                }
                switch conflict(child.lastPathComponent) {
                case .replace:
                    try fm.removeItem(at: target)
                    try moveItem(child, to: target, job: job, moved: &moved)
                case .keepBoth:
                    // Defer until siblings keep their original names so renamed copies don't collide with them.
                    keepBoth.append(child)
                case .skip:
                    hasRemaining = true
                    job.doneBytes += treeSize(child, job: nil)
                case .cancel:
                    job.cancelled = true
                    return false
                }
            } else {
                try moveItem(child, to: target, job: job, moved: &moved)
            }
        }
        for child in keepBoth {
            if job.cancelled { return false }
            try moveItem(child, to: keepBothName(for: child.lastPathComponent, in: dst), job: job, moved: &moved)
        }
        guard !hasRemaining, !job.cancelled else { return false }
        // Atomic rmdir ensures a directory that still holds entries is never deleted.
        if rmdir(src.path) == 0 {
            removedDirs.append(src)
            return true
        }
        let code = errno
        if code != ENOTEMPTY && code != EEXIST {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        return false
    }

    /// Recursive copy; merges into existing folders, asks for file conflicts.
    private func copyTree(_ src: URL, _ dst: URL, job: TransferJob, didCreate: ((URL) -> Void)? = nil, conflict: (String) throws -> ConflictChoice) throws {
        if job.cancelled { return }
        let v = try? src.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey])
        let isDir = (v?.isDirectory ?? false) && !(v?.isSymbolicLink ?? false)
        if isDir && !(v?.isPackage ?? false) {
            // Cross-volume moves must catch names that collide on a case-insensitive destination.
            let merging = job.kind == .copy && fm.fileExists(atPath: dst.path)
            if !merging {
                try fm.createDirectory(at: dst, withIntermediateDirectories: false)
                didCreate?(dst)
            }
            let kids = try fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil, options: [])
            for k in kids {
                if job.cancelled { return }
                var target = dst.appendingPathComponent(k.lastPathComponent)
                if fm.fileExists(atPath: target.path) && !(isRealDir(k) && isRealDir(target)) {
                    switch try conflict(k.lastPathComponent) {
                    case .replace: try? fm.removeItem(at: target)
                    case .skip: continue
                    case .keepBoth: target = keepBothName(for: k.lastPathComponent, in: dst)
                    case .cancel: job.cancelled = true; return
                    }
                }
                // A newly created folder is already recorded as a whole.
                try copyTree(k, target, job: job, didCreate: merging ? didCreate : nil, conflict: conflict)
            }
            // copy folder metadata (dates etc)
            if let attrs = try? fm.attributesOfItem(atPath: src.path) {
                try? fm.setAttributes([.modificationDate: attrs[.modificationDate] as Any], ofItemAtPath: dst.path)
            }
        } else {
            job.currentName = src.lastPathComponent
            try copyFile(src, dst, job: job)
            if !job.cancelled { didCreate?(dst) }
        }
    }

    private func copyFile(_ src: URL, _ dst: URL, job: TransferJob) throws {
        let size = Int64((try? src.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        job.fileBase = job.doneBytes
        let state = copyfile_state_alloc()
        defer { copyfile_state_free(state) }
        let ctx = Unmanaged.passUnretained(job).toOpaque()
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(copyCallback, to: UnsafeRawPointer.self))
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), ctx)
        var flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_NOFOLLOW_SRC | COPYFILE_EXCL)
        if (try? src.resourceValues(forKeys: [.isPackageKey]).isPackage) == true || (try? src.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            flags |= copyfile_flags_t(COPYFILE_RECURSIVE)
        } else {
            flags |= copyfile_flags_t(COPYFILE_CLONE)
        }
        let r = copyfile(src.path, dst.path, state, flags)
        if job.cancelled {
            try? fm.removeItem(at: dst)
            return
        }
        if r != 0 {
            let code = errno
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(code))])
        }
        job.doneBytes = job.fileBase + size
    }
}
