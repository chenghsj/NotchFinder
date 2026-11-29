import Darwin
import Foundation

struct TrashRemovalRequest: Sendable {
    enum RecoveryReason: Sendable, Equatable {
        case permission
        case finderAutomation
    }

    enum FinderEmptyResult: Equatable, Sendable {
        case succeeded
        case cancelled
        case automationDenied(String)
        case failed(String)
    }

    struct AuthorizedCommandResult: Decodable, Sendable {
        let cancelled: Bool
        let denied: Bool
        let errors: [String]
    }

    struct Item: Sendable {
        let name: String
        let inode: ino_t
    }

    let directory: URL
    let device: dev_t
    let inode: ino_t
    let items: [Item]
    let recoveryReason: RecoveryReason

    init(directory: URL, device: dev_t, inode: ino_t, items: [Item], recoveryReason: RecoveryReason = .permission) {
        self.directory = directory
        self.device = device
        self.inode = inode
        self.items = items
        self.recoveryReason = recoveryReason
    }

    // Revalidate after a permission dialog or a trip to System Settings. New items,
    // restored files and replacements are outside the original confirmation.
    func remainingItems() throws -> [Item] {
        var root = stat()
        guard lstat(directory.path, &root) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard root.st_mode & S_IFMT == S_IFDIR, root.st_dev == device, root.st_ino == inode else { throw POSIXError(.ESTALE) }
        return try items.filter { item in
            guard !item.name.isEmpty, item.name != ".", item.name != "..",
                  !item.name.contains("/"), !item.name.contains("\0") else { throw POSIXError(.EINVAL) }
            var info = stat()
            if lstat(directory.appendingPathComponent(item.name, isDirectory: false).path, &info) != 0 {
                if errno == ENOENT { return false }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return info.st_dev == device && info.st_ino == item.inode
        }
    }

    // The authorized fallback uses a system interpreter. The isolated process
    // can change its working directory to inspect a pinned directory without changing
    // the app's cwd. Every mutation uses the open directory descriptors.
    private static let removalScript = #"""
    ObjC.import('Foundation');
    const directoryFlags = \#(O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    ObjC.bindFunction('open', ['int', ['char *', 'int']]);
    ObjC.bindFunction('close', ['int', ['int']]);
    ObjC.bindFunction('openat', ['int', ['int', 'char *', 'int']]);
    ObjC.bindFunction('mkdirat', ['int', ['int', 'char *', 'unsigned short']]);
    ObjC.bindFunction('renameatx_np', ['int', ['int', 'char *', 'int', 'char *', 'unsigned int']]);
    ObjC.bindFunction('removefileat', ['int', ['int', 'char *', 'void *', 'unsigned int']]);
    ObjC.bindFunction('unlinkat', ['int', ['int', 'char *', 'int']]);
    ObjC.bindFunction('fchdir', ['int', ['int']]);
    ObjC.bindFunction('flock', ['int', ['int', 'int']]);
    ObjC.bindFunction('geteuid', ['unsigned int', []]);
    ObjC.bindFunction('__error', ['int *', []]);
    ObjC.bindFunction('strerror', ['char *', ['int']]);

    function checked(result) {
        if (result >= 0) return result;
        const code = $.__error()[0];
        const error = new Error($.strerror(code));
        error.code = code;
        throw error;
    }

    function attributes(directory, name) {
        checked($.fchdir(directory));
        const values = $.NSFileManager.defaultManager.attributesOfItemAtPathError(name, null);
        return values.isNil() ? null : values;
    }

    function identity(values) {
        if (!values) return null;
        return values.objectForKey($.NSFileSystemNumber).stringValue.js + ':' +
               values.objectForKey($.NSFileSystemFileNumber).stringValue.js;
    }

    function move(from, name, to, target) {
        checked($.renameatx_np(from, name, to, target, \#(RENAME_EXCL)));
    }

    // fgetattrlist packs the requested fields in attribute order. Read flags and
    // identity from the open inode before changing any lock, including on rollback.
    ObjC.bindFunction('memset', ['unsigned int *', ['void *', 'int', 'unsigned long']]);
    ObjC.bindFunction('fgetattrlist', ['int', ['int', 'void *', 'void *', 'unsigned long', 'unsigned int']]);
    ObjC.bindFunction('fchflags', ['int', ['int', 'unsigned int']]);
    function lockInfo(fd, regular) {
        const spec = $.NSMutableData.dataWithLength(\#(MemoryLayout<attrlist>.size));
        const fields = $.memset(spec.mutableBytes, 0, spec.length);
        fields[0] = \#(ATTR_BIT_MAP_COUNT);
        fields[1] = \#(ATTR_CMN_DEVID | ATTR_CMN_OWNERID | ATTR_CMN_FLAGS | ATTR_CMN_FILEID);
        fields[4] = regular ? \#(ATTR_FILE_LINKCOUNT) : 0;
        const data = $.NSMutableData.dataWithLength(28);
        const words = $.memset(data.mutableBytes, 0, data.length);
        checked($.fgetattrlist(fd, spec.mutableBytes, data.mutableBytes, data.length, 0));
        const inode = BigInt(words[4]) + (BigInt(words[5]) << 32n);
        return {id: words[1] + ':' + inode, owner: words[2], flags: words[3], links: words[6]};
    }

    function withUserLock(fd, expected, owner, regular, action) {
        const info = lockInfo(fd, regular), flag = \#(UF_IMMUTABLE);
        if (info.id !== expected) throw new Error('Trash item changed');
        if (info.owner !== owner || !(info.flags & flag) || (regular && info.links !== 1)) return action();
        checked($.fchflags(fd, (info.flags & ~flag) >>> 0));
        try { return action(); }
        finally {
            const remaining = lockInfo(fd, regular);
            if (!regular || remaining.links > 0) checked($.fchflags(fd, (remaining.flags | flag) >>> 0));
        }
    }

    function withEntryUnlocked(parent, name, expected, owner, action) {
        const info = attributes(parent, name);
        if (identity(info) !== expected) throw new Error('Trash item changed');
        const type = info.objectForKey($.NSFileType);
        const regular = type.isEqual($.NSFileTypeRegular);
        if ((!regular && !type.isEqual($.NSFileTypeDirectory)) ||
            !info.objectForKey($.NSFileImmutable).boolValue) return action();
        const fd = checked($.openat(parent, name, regular ? \#(O_EVTONLY | O_NOFOLLOW | O_CLOEXEC) : directoryFlags));
        try { return withUserLock(fd, expected, owner, regular, action); }
        finally { $.close(fd); }
    }

    // A root recursive remover can clear flags on a shared inode. Unlink directory
    // entries individually, preserving links outside any app package. Reopen ancestors
    // by identity from staging so even a deep tree uses bounded descriptors.
    function removeTree(staging, claim, expected, owner, inApp) {
        const pending = [{name: claim, id: expected, parent: null, inApp}];
        const device = expected.split(':')[0];
        let current = null, parent = staging;
        function selectParent(target) {
            if (target === current) return;
            const ancestors = [];
            let dir = target;
            while (dir && dir !== current) { ancestors.push(dir); dir = dir.parent; }
            if (dir !== current) {
                if (parent !== staging) $.close(parent);
                parent = staging;
            }
            while (ancestors.length) {
                const ancestor = ancestors.pop();
                const fd = checked($.openat(parent, ancestor.name, directoryFlags));
                if (parent !== staging) $.close(parent);
                parent = fd;
                if (identity(attributes(parent, '.')) !== ancestor.id) throw new Error('Trash directory changed');
            }
            current = target;
        }
        try {
            while (pending.length) {
                const item = pending.pop();
                selectParent(item.parent);
                const info = attributes(parent, item.name);
                if (identity(info) !== item.id) throw new Error('Trash item changed');
                const directory = info.objectForKey($.NSFileType).isEqual($.NSFileTypeDirectory);
                if (directory && !item.expanded) {
                    const childInApp = item.inApp || (item.parent !== null && item.name.toLowerCase().endsWith('.app'));
                    const fd = checked($.openat(parent, item.name, directoryFlags));
                    try {
                        if (identity(attributes(fd, '.')) !== item.id) throw new Error('Trash directory changed');
                        const error = Ref();
                        const names = $.NSFileManager.defaultManager.contentsOfDirectoryAtPathError('.', error);
                        if (names.isNil()) throw new Error(ObjC.unwrap(error[0].localizedDescription));
                        item.inApp = childInApp;
                        item.expanded = true;
                        pending.push(item);
                        for (const name of ObjC.deepUnwrap(names)) {
                            const id = identity(attributes(fd, name));
                            if (!id || id.split(':')[0] !== device) throw new Error('Trash item changed');
                            pending.push({name, id, parent: item, inApp: childInApp});
                        }
                    } finally { $.close(fd); }
                } else {
                    const rawUnlink = () => checked($.unlinkat(parent, item.name, directory ? \#(AT_REMOVEDIR) : 0));
                    const unlink = item.inApp
                        ? () => withEntryUnlocked(parent, item.name, item.id, owner, rawUnlink)
                        : rawUnlink;
                    if (item.parent && item.parent.inApp && attributes(parent, '.').objectForKey($.NSFileImmutable).boolValue) {
                        withUserLock(parent, item.parent.id, owner, false, unlink);
                    } else { unlink(); }
                }
            }
        } finally { if (parent !== staging) $.close(parent); }
    }

    function run([path, rootID, userID, ...pairs]) {
        const root = checked($.open(path, directoryFlags));
        if (identity(attributes(root, '.')) !== rootID) throw new Error('Trash directory changed');
        // A second instance must finish its batch before we claim any of its staging entries.
        checked($.flock(root, \#(LOCK_EX)));
        const stagingName = '.notchfinder-trash-' + $.NSUUID.UUID.UUIDString.js;
        try {
            checked($.mkdirat(root, stagingName, 0o700));
        } catch (error) {
            if (error.code !== \#(EACCES) && error.code !== \#(EPERM)) throw error;
            return JSON.stringify(pairs.filter((_, i) => i % 2 === 0)
                .map(name => ({name, code: error.code, message: error.message})));
        }
        const staging = checked($.openat(root, stagingName, directoryFlags));
        const values = attributes(staging, '.');
        if (values.objectForKey($.NSFileOwnerAccountID).unsignedIntValue !== $.geteuid() ||
            values.objectForKey($.NSFilePosixPermissions).unsignedIntValue !== 0o700) {
            throw new Error('Invalid staging directory');
        }
        const stagingID = identity(values);
        const failures = [];
        for (let i = 0; i < pairs.length; i += 2) {
            const name = pairs[i], expected = pairs[i + 1];
            if (!name || name === '.' || name === '..' || name.includes('/')) throw new Error('Invalid trash item');
            const original = attributes(root, name);
            if (original && identity(original) !== expected) continue;
            const claim = $.NSUUID.UUID.UUIDString.js;
            const isDirectory = original && original.objectForKey($.NSFileType).isEqual($.NSFileTypeDirectory);
            const isApp = isDirectory && name.toLowerCase().endsWith('.app');
            const remove = () => {
                try { move(root, name, staging, claim); }
                catch (error) {
                    if (error.code !== \#(ENOENT)) failures.push({name, code: error.code, message: error.message});
                    return;
                }
                try {
                    const claimed = attributes(staging, claim);
                    if (!claimed) throw new Error('Cannot identify ' + name);
                    if (identity(claimed) === expected) {
                        if (claimed.objectForKey($.NSFileType).isEqual($.NSFileTypeDirectory)) {
                            removeTree(staging, claim, expected, Number(userID), isApp);
                        } else {
                            checked($.unlinkat(staging, claim, 0));
                        }
                        return;
                    }
                } catch (error) {
                    failures.push({name, code: error.code || 0, message: error.message});
                }
                // Never overwrite a replacement when restoring a failed claim.
                try { move(staging, claim, root, name); }
                catch (error) {
                    const recovered = 'Recovered-' + claim;
                    try { move(staging, claim, root, recovered); }
                    catch (restoreError) { throw new Error(path + '/' + stagingName + '/' + claim + ': ' + restoreError.message); }
                    failures.push({name, code: 0, message: path + '/' + recovered});
                }
            };
            if (isApp) {
                try { withEntryUnlocked(root, name, expected, Number(userID), remove); }
                catch (error) { failures.push({name, code: error.code || 0, message: error.message}); }
            } else { remove(); }
        }
        if (identity(attributes(root, stagingName)) === stagingID) {
            checked($.unlinkat(root, stagingName, \#(AT_REMOVEDIR)));
        }
        return JSON.stringify(failures);
    }
    """#

    struct RemovalFailure: Decodable {
        let name: String
        let code: Int
        let message: String
    }

    private var batches: [[String]] {
        var result: [[String]] = []
        var arguments = [String]()
        var bytes = 0
        for item in items {
            let pair = [item.name, "\(device):\(item.inode)"]
            let size = pair.reduce(0) { $0 + $1.utf8.count + 2 }
            if bytes + size > 32 * 1024, !arguments.isEmpty {
                result.append(arguments)
                arguments = []
                bytes = 0
            }
            arguments += pair
            bytes += size
        }
        if !arguments.isEmpty { result.append(arguments) }
        return result
    }

    private func arguments(for batch: [String]) -> [String] {
        ["-l", "JavaScript", "-e", Self.removalScript, directory.path, "\(device):\(inode)", String(getuid())] + batch
    }

    var commands: [String] {
        batches.map { batch in
            "LC_ALL=C " + (["/usr/bin/osascript"] + arguments(for: batch))
                .map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
                .joined(separator: " ")
        }
    }

    func removeWithAdministratorPrivileges() throws {
        guard directory.standardizedFileURL.path ==
                FileManager.default.urls(for: .trashDirectory, in: .userDomainMask).first?.standardizedFileURL.path else {
            throw POSIXError(.EPERM)
        }
        let remaining = try remainingItems()
        guard !remaining.isEmpty else { return }
        if canEmptyEntireTrashWithFinder(remaining: remaining) {
            switch try Self.runFinderEmptyTrash() {
            case .succeeded:
                _ = try waitForRemainingItemsToClear()
                try checkResult(cancelled: false, denied: true, errors: [])
            case .cancelled:
                try checkResult(cancelled: true, errors: [])
            case .automationDenied(let message):
                try checkResult(cancelled: false, denied: true, recoveryReason: .finderAutomation, errors: [message])
            case .failed(let message):
                try checkResult(cancelled: false, denied: true, errors: [message])
            }
            return
        }
        try removeViaExternalStaging(remaining: remaining, runAuthorized: Self.runAuthorizedCommands)
    }

    func checkResult(cancelled: Bool, denied: Bool = false, recoveryReason: RecoveryReason = .permission, errors: [String]) throws {
        if cancelled {
            throw LocalFileOperations.Failure(L10n.text("已取消管理員授權，需要授權的項目仍在垃圾桶中。"))
        }
        let remaining = try remainingItems()
        guard !remaining.isEmpty else {
            if !errors.isEmpty { throw LocalFileOperations.Failure(errors.joined(separator: "\n")) }
            return
        }
        let message = L10n.text("macOS 未能刪除「%@」。", remaining[0].name)
        let isDenied = denied || errors.contains {
            $0.contains("Operation not permitted") || $0.contains("Permission denied")
        }
        if isDenied {
            let pending = Self(directory: directory, device: device, inode: inode, items: remaining, recoveryReason: recoveryReason)
            throw LocalFileOperations.Failure(message, trashRecovery: pending)
        }
        throw LocalFileOperations.Failure(([message] + errors).joined(separator: "\n"))
    }

    private static func runAuthorizedCommands(_ commands: [String], prompt: String) throws -> AuthorizedCommandResult {
        let script = """
        function run(argv) {
            ObjC.import('Foundation');
            const input = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile;
            const commands = JSON.parse(ObjC.unwrap($.NSString.alloc.initWithDataEncoding(input, $.NSUTF8StringEncoding)));
            const app = Application.currentApplication();
            app.includeStandardAdditions = true;
            const result = {cancelled: false, denied: false, errors: []};
            for (const command of commands) {
                try {
                    const output = app.doShellScript(command, {administratorPrivileges: true, withPrompt: argv[0]});
                    for (const failure of JSON.parse(output)) {
                        if (failure.code === \(EPERM) || failure.code === \(EACCES)) result.denied = true;
                        result.errors.push(failure.name + ' (' + failure.message + ')');
                    }
                } catch (error) {
                    if (error.errorNumber === -128 || error.errorNumber === -60006) {
                        result.cancelled = true;
                        break;
                    }
                    result.errors.push(error.message);
                }
            }
            return JSON.stringify(result);
        }
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-l", "JavaScript", "-e", script, prompt]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        let payload = try JSONEncoder().encode(commands)
        try process.run()
        do {
            try input.fileHandleForWriting.write(contentsOf: payload)
            try input.fileHandleForWriting.close()
        } catch {
            try? input.fileHandleForWriting.close()
            process.terminate()
            process.waitUntilExit()
            throw error
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw POSIXError(.EIO) }
        return try JSONDecoder().decode(AuthorizedCommandResult.self, from: data)
    }
}
