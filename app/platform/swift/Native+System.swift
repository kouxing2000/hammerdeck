// Native.swift split: this file is one domain slice of the `Native`
// seam (see Native.swift for the class, shared state, and installBindings).
// Feature discovery, system shortcuts, app-focus tracking, data files, app icons / favicons.

import AppKit
import CLua
import SQLite3

extension Native {
    // Returns the bare names of feature modules in `dir`: a subdirectory
    // holding "<name>/lua/init.lua" yields "<name>" (the co-located layout --
    // there is no flat "<name>.lua" form). The registry prefixes "features."
    // and loads them. Drives autodiscovery + hot-plug (reload re-scans).
    func discoverFeatures(_ L: OpaquePointer?) -> Int32 {
        guard let dir = LuaState.string(L, 1) else { return luaError(L, "discover_features: dir required") }
        let fm = FileManager.default
        var names = Set<String>()
        if let entries = try? fm.contentsOfDirectory(atPath: dir) {
            for entry in entries where !entry.hasPrefix(".") {
                let full = (dir as NSString).appendingPathComponent(entry)
                var isDir: ObjCBool = false
                fm.fileExists(atPath: full, isDirectory: &isDir)
                // Co-located layout: a feature is a folder whose Lua entry point
                // lives at <id>/lua/init.lua (the sibling swift/ is the native UI).
                if isDir.boolValue,
                   fm.fileExists(atPath: (full as NSString).appendingPathComponent("lua/init.lua")) {
                    names.insert(entry)
                }
            }
        }
        lua_createtable(L, Int32(names.count), 0)
        for (i, name) in names.sorted().enumerated() {
            lua_pushstring(L, name)
            lua_rawseti(L, -2, lua_Integer(i + 1))
        }
        return 1
    }

    // MARK: - Host machine facts

    /// The architecture slice this process is actually executing, and whether it is
    /// being translated. A universal build can run either slice, and "which one" is
    /// exactly the question when a bug reproduces on one machine and not another.
    ///
    /// Lives here rather than beside its only caller (Diagnostics) because
    /// `uname`/`sysctlbyname` are OS calls, and those belong in the seam -- the one
    /// inviolable rule. Not exposed to Lua: no feature has any business asking.
    nonisolated static func machineArchitecture() -> String {
        var sysinfo = utsname()
        uname(&sysinfo)
        let machine = withUnsafePointer(to: &sysinfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(_SYS_NAMELEN)) { String(cString: $0) }
        }
        var translated: Int32 = 0
        var size = MemoryLayout<Int32>.size
        // Returns non-zero on an Intel Mac, where the key simply does not exist.
        // That is "not translated", not an error.
        let rc = sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0)
        if rc == 0 && translated == 1 { return "\(machine) (translated under Rosetta)" }
        return machine
    }

    // MARK: - System shortcuts (read-only)

    // system_hotkeys(): the user's currently-enabled macOS system shortcuts,
    // returned as hotkey-shaped specs { mods = {...}, key = "...", name = "..." }
    // so the config UI can warn before a binding collides with Spotlight,
    // input-source switching, Mission Control, etc. macOS owns these
    // (com.apple.symbolichotkeys) -- we only READ them, never rebind.
    func systemHotkeys(_ L: OpaquePointer?) -> Int32 {
        let entries = Native.readSymbolicHotkeys()
        lua_createtable(L, Int32(entries.count), 0)
        for (i, e) in entries.enumerated() {
            lua_createtable(L, 0, 3)
            lua_createtable(L, Int32(e.mods.count), 0)
            for (j, m) in e.mods.enumerated() {
                lua_pushstring(L, m)
                lua_rawseti(L, -2, lua_Integer(j + 1))
            }
            lua_setfield(L, -2, "mods")
            lua_pushstring(L, e.key);  lua_setfield(L, -2, "key")
            lua_pushstring(L, e.name); lua_setfield(L, -2, "name")
            lua_rawseti(L, -2, lua_Integer(i + 1))
        }
        return 1
    }

    /// Parse ~/Library/Preferences/com.apple.symbolichotkeys.plist into the
    /// enabled shortcuts we can represent (mods + a key our keyCodes map knows).
    /// Each plist entry is { enabled, value = { parameters = (char, keyCode,
    /// modifierMask) } }; modifierMask uses the Cocoa NSEvent flag bits.
    static func readSymbolicHotkeys() -> [(mods: [String], key: String, name: String)] {
        guard let raw = CFPreferencesCopyAppValue("AppleSymbolicHotKeys" as CFString,
                                                  "com.apple.symbolichotkeys" as CFString)
                as? [String: Any] else { return [] }
        var out: [(mods: [String], key: String, name: String)] = []
        for (idStr, v) in raw {
            guard let entry = v as? [String: Any] else { continue }
            let enabled: Bool = (entry["enabled"] as? Bool)
                ?? ((entry["enabled"] as? NSNumber)?.intValue != 0 ? true : false)
            guard enabled,
                  let value = entry["value"] as? [String: Any],
                  let params = value["parameters"] as? [Any], params.count >= 3,
                  let keyCode = (params[1] as? NSNumber)?.intValue,
                  let mask = (params[2] as? NSNumber)?.intValue,
                  let keyName = Native.codeToKeyName[keyCode]
            else { continue }
            var mods: [String] = []
            if mask & 0x100000 != 0 { mods.append("cmd") }
            if mask & 0x080000 != 0 { mods.append("alt") }
            if mask & 0x040000 != 0 { mods.append("ctrl") }
            if mask & 0x020000 != 0 { mods.append("shift") }
            let name = Native.symbolicHotkeyNames[Int(idStr) ?? -1] ?? "a macOS system shortcut"
            out.append((mods: mods, key: keyName, name: name))
        }
        return out
    }

    /// Reverse of HotkeyCenter.keyCodes (positional code -> a key name our
    /// trigger specs use). Canonical spellings win over their aliases so the
    /// emitted key string matches what the editor stores (e.g. "return", not
    /// "enter") for the conflict comparison.
    static let codeToKeyName: [Int: String] = {
        let preferred: Set<String> = ["return", "delete", "escape", "space", "tab",
                                      "left", "right", "up", "down"]
        var map: [Int: String] = [:]
        for (name, code) in HotkeyCenter.keyCodes {
            if let cur = map[code] {
                if preferred.contains(name) && !preferred.contains(cur) { map[code] = name }
            } else {
                map[code] = name
            }
        }
        return map
    }()

    /// Friendly names for the well-known symbolic-hotkey ids, for the warning
    /// text. Detection works without these (id absent -> generic wording); they
    /// only make the message specific ("Spotlight" vs "a macOS system shortcut").
    static let symbolicHotkeyNames: [Int: String] = [
        32: "Mission Control",
        33: "Application Windows",
        36: "Show Desktop",
        28: "Save screenshot to file",
        29: "Copy screenshot to clipboard",
        30: "Save screenshot of area to file",
        31: "Copy screenshot of area to clipboard",
        60: "Select previous input source",
        61: "Select next input source",
        64: "Spotlight",
        65: "Spotlight (Finder window)",
        79: "Move to space on the left",
        81: "Move to space on the right",
        118: "Switch to Desktop 1",
        160: "Launchpad",
        162: "Quick Note",
        175: "Notification Center",
        184: "Screenshot and recording options",
    ]

    // focus_window(id): raise the window and activate its app. The id must
    // come from the most recent list_windows() call.
    // MARK: - App focus tracking

    func frontmostApp(_ L: OpaquePointer?) -> Int32 {
        if let name = NSWorkspace.shared.frontmostApplication?.localizedName {
            lua_pushstring(L, name)
        } else {
            lua_pushnil(L)
        }
        return 1
    }

    // on_app_activated(fn): fn(appName) fires whenever an application becomes
    // frontmost. NSWorkspace notification -- no Accessibility needed.
    func onAppActivated(_ L: OpaquePointer?) -> Int32 {
        let ref = lua.makeRef(at: 1)
        let center = NSWorkspace.shared.notificationCenter
        let token = center.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                       object: nil, queue: .main) { note in
            let name = (note.userInfo?[NSWorkspace.applicationUserInfoKey]
                        as? NSRunningApplication)?.localizedName
            MainActor.assumeIsolated {
                Native.shared.lua.callRef(ref) { L in
                    if let name { lua_pushstring(L, name) } else { lua_pushnil(L) }
                    return 1
                }
            }
        }
        let id = registerResource { center.removeObserver(token); Native.shared.lua.releaseRef(ref) }
        lua_pushinteger(L, lua_Integer(id))
        return 1
    }

    // frontmost_app_info() -> { name, bundleId } for the frontmost app (both "" if
    // none). The frontmostApp SIGNAL reads this so it can match by the stable bundle
    // id (the from-trigger / feature path still uses frontmost_app() -> name).
    func frontmostAppInfo(_ L: OpaquePointer?) -> Int32 {
        pushAppInfo(L, NSWorkspace.shared.frontmostApplication)
        return 1
    }

    // on_app_activated_info(fn): fn({name, bundleId}) on each activation -- the
    // bundle-id-carrying twin of on_app_activated, used only by the frontmostApp
    // signal so a rule matches on the bundle id, not the locale-sensitive name.
    func onAppActivatedInfo(_ L: OpaquePointer?) -> Int32 {
        let ref = lua.makeRef(at: 1)
        let center = NSWorkspace.shared.notificationCenter
        let token = center.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                       object: nil, queue: .main) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                Native.shared.lua.callRef(ref) { L in Native.shared.pushAppInfo(L, app); return 1 }
            }
        }
        let id = registerResource { center.removeObserver(token); Native.shared.lua.releaseRef(ref) }
        lua_pushinteger(L, lua_Integer(id))
        return 1
    }

    // Push { name = <localizedName>, bundleId = <bundleIdentifier> } (each "" when
    // absent) -- the shared shape for frontmost_app_info + on_app_activated_info.
    private func pushAppInfo(_ L: OpaquePointer?, _ app: NSRunningApplication?) {
        lua_createtable(L, 0, 2)
        lua_pushstring(L, app?.localizedName ?? "");    lua_setfield(L, -2, "name")
        lua_pushstring(L, app?.bundleIdentifier ?? ""); lua_setfield(L, -2, "bundleId")
    }

    // appearance() -> "dark" | "light" -- the system interface style. The global
    // AppleInterfaceStyle pref is "Dark" only in dark mode (absent = light). Read
    // via CFPreferences on the global domain (NOT UserDefaults.standard, whose
    // cached snapshot can lag the appearanceChanged notification that re-reads this).
    func appearance(_ L: OpaquePointer?) -> Int32 {
        let style = CFPreferencesCopyAppValue("AppleInterfaceStyle" as CFString,
                                              kCFPreferencesAnyApplication) as? String
        let dark = (style ?? "").lowercased() == "dark"
        lua_pushstring(L, dark ? "dark" : "light")
        return 1
    }

    // set_appearance(mode) -> bool. mode: "dark" | "light" | "toggle" (default).
    // Sets the SYSTEM appearance via System Events -- the only public path -- so the
    // first use prompts for Automation permission; returns false on denial/error.
    // Pairs with a schedule as an automatable action ("at sunset -> dark").
    func setAppearance(_ L: OpaquePointer?) -> Int32 {
        let mode = LuaState.string(L, 1) ?? "toggle"
        let value: String
        switch mode {
        case "dark":   value = "true"
        case "light":  value = "false"
        case "toggle": value = "not dark mode"
        default:
            // An unknown mode used to silently TOGGLE -- wrong half the time.
            return luaError(L, "set_appearance: unknown mode '\(mode)' (dark|light|toggle)")
        }
        let script = "tell application \"System Events\" to tell appearance preferences "
            + "to set dark mode to \(value)"
        // NOT liveness-gated: System Events is an on-demand system agent that is
        // MEANT to auto-launch, so gating on it would break the call outright.
        // Bounded instead -- this action is automatable (a schedule can fire it
        // with nobody watching), so an unbounded wait here would freeze the app
        // exactly when no one is present to notice.
        guard runAppleScript(script, timeout: 10, label: "set appearance") != nil else {
            lua_pushboolean(L, 0)
            return 1
        }
        lua_pushboolean(L, 1)
        return 1
    }

    // running_apps_info() -> [{ name, bundleId }] -- every running regular app.
    // Backs the `runningApps` SET signal so a "launches/quits X" rule matches on the
    // stable bundle id (not the locale-sensitive name), the way frontmost_app_info
    // does for the frontmost signal. Regular-app filter (skips daemons/agents);
    // bundleId is "" for the rare app without one (pushAppInfo fills the blanks).
    func runningAppsInfo(_ L: OpaquePointer?) -> Int32 {
        let apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
        lua_createtable(L, Int32(apps.count), 0)
        for (i, a) in apps.enumerated() {
            pushAppInfo(L, a)
            lua_rawseti(L, -2, lua_Integer(i + 1))
        }
        return 1
    }

    // app_name() -> the user-visible app display name. Single source of truth
    // shared with Lua (features build "<app> needs Accessibility" messages off
    // it via ctx.appName). See AppInfo for where the value comes from.
    func appName(_ L: OpaquePointer?) -> Int32 {
        lua_pushstring(L, AppInfo.displayName)
        return 1
    }

    // locale() -> the resolved UI locale code (e.g. "en", "zh-Hans"). Single
    // authority for both layers; Lua reads it via adapter.locale().
    func locale(_ L: OpaquePointer?) -> Int32 {
        lua_pushstring(L, LocaleResolver.current)
        return 1
    }

    // MARK: - Data files (Application Support)

    // App-owned durable data directory (distinct from cache_dir: the OS may
    // purge caches; usage logs and other feature data must survive).
    func dataDir(_ L: OpaquePointer?) -> Int32 {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("Hammerdeck", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        lua_pushstring(L, dir.path)
        return 1
    }

    // The user's home directory -- features build their durable-storage paths
    // off this (e.g. usage_stats' configurable ~/.computer-usage folder), so
    // the seam stays the only thing that reads the OS environment.
    func homeDir(_ L: OpaquePointer?) -> Int32 {
        lua_pushstring(L, NSHomeDirectory())
        return 1
    }

    func mkdir(_ L: OpaquePointer?) -> Int32 {
        guard let path = LuaState.string(L, 1) else { return luaError(L, "mkdir: path required") }
        let ok = (try? FileManager.default.createDirectory(
            atPath: path, withIntermediateDirectories: true)) != nil
        lua_pushboolean(L, ok ? 1 : 0)
        return 1
    }

    // Retention operates on direct children only. Pin the opened month so
    // a symlink cannot redirect a read or an unlink into another directory.
    func removeSubdir(_ L: OpaquePointer?) -> Int32 {
        guard let base = LuaState.string(L, 1), let rel = LuaState.string(L, 2),
              base.hasPrefix("/"), !base.contains(".."), Self.simpleName(rel),
              let headers = LuaState.any(L, 3) as? [String: String], !headers.isEmpty else {
            lua_pushboolean(L, 0)
            return 1
        }
        let removed = Self.expireFiles(base: base, directory: rel, headers: headers)
        lua_pushboolean(L, removed ? 1 : 0)
        return 1
    }

    private static func simpleName(_ s: String) -> Bool {
        !s.isEmpty && s != "." && s != ".." && !s.contains("/")
    }

    private static func expireFiles(base: String, directory: String, headers: [String: String]) -> Bool {
        let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path
        let root = URL(fileURLWithPath: base).resolvingSymlinksInPath().standardizedFileURL.path
        guard root == home || root.hasPrefix(home + "/") else { return false }
        let parent = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parent >= 0 else { return false }
        defer { close(parent) }
        let dir = openat(parent, directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { return false }
        defer { close(dir) }

        var removed = false
        for (name, header) in headers where simpleName(name) && !header.isEmpty {
            let fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var file = stat(), current = stat()
            guard fstat(fd, &file) == 0, file.st_mode & S_IFMT == S_IFREG,
                  file.st_nlink == 1 else { continue }
            let expected = Array((header + "\n").utf8)
            var bytes = [UInt8](repeating: 0, count: expected.count)
            guard read(fd, &bytes, expected.count) == expected.count, bytes == expected,
                  fstatat(dir, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  current.st_ino == file.st_ino, current.st_dev == file.st_dev else { continue }
            if unlinkat(dir, name, 0) == 0 { removed = true }
        }
        // AT_REMOVEDIR fails on non-empty directories, including hidden files.
        if removed { _ = unlinkat(parent, directory, AT_REMOVEDIR) }
        return removed
    }

    // MARK: - Disk / Trash (rule-effect system actions)

    // empty_trash() -> Int  -- remove every item from the user's home Trash
    // (~/.Trash) and return the count removed, or -1 when the Trash could not be
    // read or emptied (see emptyDirectory). Deliberately NO Finder prompt (a
    // rule fires unattended); best-effort per item, so a locked/SIP item is
    // skipped, not fatal. Scope is the home Trash -- per-external-volume .Trashes
    // are left alone. The Test button confirms first (see disruptiveTestKinds).
    func emptyTrash(_ L: OpaquePointer?) -> Int32 {
        let fm = FileManager.default
        let trash = (try? fm.url(for: .trashDirectory, in: .userDomainMask,
                                 appropriateFor: nil, create: false))
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".Trash")
        lua_pushinteger(L, lua_Integer(Native.emptyDirectory(trash)))
        return 1
    }

    // Remove every item in `dir` and return the count removed, or -1 when the
    // directory could not be read or nothing in it could be removed. Both are
    // almost always a Full Disk Access (TCC) denial on ~/.Trash, and the rule
    // must log a real failure for them. A failed read must not be counted as an
    // empty directory: that reports "already empty" for a full Trash. A directory
    // that reads back empty, or does not exist, returns 0 -- there is nothing to
    // remove, and "grant Full Disk Access" would send the user after a fix that
    // changes nothing.
    nonisolated static func emptyDirectory(_ dir: URL) -> Int {
        let fm = FileManager.default
        let items: [URL]
        do {
            items = try fm.contentsOfDirectory(at: dir,
                        includingPropertiesForKeys: nil, options: [])
        } catch CocoaError.fileReadNoSuchFile {
            return 0
        } catch {
            return -1
        }
        var removed = 0
        for item in items {
            if (try? fm.removeItem(at: item)) != nil { removed += 1 }
        }
        return (!items.isEmpty && removed == 0) ? -1 : removed
    }

    // eject() -> Int  -- unmount and eject every ejectable/removable EXTERNAL
    // volume and return the count ejected. The boot disk isn't ejectable so it's
    // naturally excluded (and the explicit !internal guard double-checks); a
    // volume with open files may refuse, counted as a miss rather than throwing.
    func eject(_ L: OpaquePointer?) -> Int32 {
        let keys: Set<URLResourceKey> = [.volumeIsEjectableKey,
                                         .volumeIsRemovableKey, .volumeIsInternalKey]
        let fm = FileManager.default
        let vols = fm.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys),
                                        options: [.skipHiddenVolumes]) ?? []
        var candidates = 0, ejected = 0
        for v in vols {
            let rv = try? v.resourceValues(forKeys: keys)
            let removable = (rv?.volumeIsEjectable ?? false) || (rv?.volumeIsRemovable ?? false)
            let internalVol = rv?.volumeIsInternal ?? false
            if removable && !internalVol {
                candidates += 1
                if (try? NSWorkspace.shared.unmountAndEjectDevice(at: v)) != nil { ejected += 1 }
            }
        }
        // Had ejectable volumes but none came out (all busy / refused) -> -1, a real
        // failure. No external volumes at all returns 0 (a clean "nothing to do").
        lua_pushinteger(L, (candidates > 0 && ejected == 0) ? -1 : lua_Integer(ejected))
        return 1
    }

    func appIcon(_ L: OpaquePointer?) -> Int32 {
        if let bundleID = LuaState.string(L, 1) {
            lua_pushstring(L, "appicon:" + bundleID)
        } else {
            lua_pushnil(L)
        }
        return 1
    }

    // installed_apps() -> [{name, bundleId, path}]: every installed .app
    // bundle, by PLAIN DIRECTORY SCAN -- deliberately NOT
    // Spotlight/NSMetadataQuery, so it keeps working when indexing is disabled
    // or broken (the reason app_launcher exists). Synchronous on purpose: a
    // local FileManager walk, measured ~120ms cold / ~1ms warm, not the
    // cross-process blocking the bounded-wait rule is about. The host's
    // AppCatalog.installedApps() wraps this same scan -- one enumerator.
    func installedApps(_ L: OpaquePointer?) -> Int32 {
        let apps = Self.scanInstalledApps()
        lua_createtable(L, Int32(apps.count), 0)
        for (i, a) in apps.enumerated() {
            lua_createtable(L, 0, 3)
            lua_pushstring(L, a.name);     lua_setfield(L, -2, "name")
            lua_pushstring(L, a.bundleId); lua_setfield(L, -2, "bundleId")
            lua_pushstring(L, a.path);     lua_setfield(L, -2, "path")
            lua_rawseti(L, -2, lua_Integer(i + 1))
        }
        return 1
    }

    /// FileManager walk of the standard install roots, one subfolder level deep
    /// (Utilities, vendor folders), plus Finder's CoreServices bundle. Entries
    /// are visited sorted with /Applications first, so dedupe keeps the
    /// user-visible copy of an app that exists in two roots. Names come from
    /// Finder's display name (the same derivation AppCatalog uses everywhere),
    /// so the launcher and host's app pickers agree on what an app is called.
    nonisolated static func scanInstalledApps()
            -> [(name: String, bundleId: String, path: String)] {
        let fm = FileManager.default
        let roots = ["/Applications", "/System/Applications",
                     NSHomeDirectory() + "/Applications"]
        var seen = Set<String>()
        var out: [(name: String, bundleId: String, path: String)] = []
        func add(_ path: String) {
            guard let b = Bundle(path: path), let bid = b.bundleIdentifier,
                  !seen.contains(bid) else { return }
            let name = AppCatalog.cleanAppName(fm.displayName(atPath: path))
            seen.insert(bid)
            out.append((name, bid, path))
        }
        for root in roots {
            guard let entries = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for e in entries.sorted() where !e.hasPrefix(".") {
                let p = root + "/" + e
                if e.hasSuffix(".app") {
                    add(p)
                } else {
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue,
                          let subs = try? fm.contentsOfDirectory(atPath: p) else { continue }
                    for s in subs.sorted() where s.hasSuffix(".app") { add(p + "/" + s) }
                }
            }
        }
        // Finder lives alongside OS agents outside the Applications roots.
        add("/System/Library/CoreServices/Finder.app")
        return out
    }

    // extract_favicons(outDir, domains, cb): pull REAL site icons from
    // Chrome's local Favicons sqlite DB (the donor's extract_favicons.py,
    // ported to Swift -- no python). The DB is copied first (Chrome holds a
    // lock), the largest PNG per domain wins, PNG magic verified. Works
    // offline and covers <link rel> icons the sites never serve at
    // /favicon.ico. cb(savedDomains[]). Existing files are not overwritten.
    func extractFavicons(_ L: OpaquePointer?) -> Int32 {
        guard let outDir = LuaState.string(L, 1) else {
            return luaError(L, "extract_favicons: outDir required")
        }
        let domains = LuaState.stringArray(L, 2)
        let ref = lua.makeRef(at: 3)
        // Cancelable one-shot: the scan itself can't be aborted mid-flight (a
        // synchronous DB copy + PNG walk on a utility queue), but dropping the
        // callback is what matters -- teardown must not deliver results into a
        // feature that is no longer enabled. Returns the resource id.
        let id = allocOneShot()
        DispatchQueue.global(qos: .utility).async {
            let saved = Self.extractFaviconsSync(outDir: outDir, domains: domains)
            Native.fireOneShot(id, ref) { L in
                lua_createtable(L, Int32(saved.count), 0)
                for (i, d) in saved.enumerated() {
                    lua_pushstring(L, d)
                    lua_rawseti(L, -2, lua_Integer(i + 1))
                }
                return 1
            }
        }
        armOneShot(id, ref)
        lua_pushinteger(L, lua_Integer(id))
        return 1
    }

    /// The donor's extract_favicons.py, in-process: copy the DB (Chrome holds
    /// a lock), largest PNG per domain, magic verified. Pure helper, any queue.
    private nonisolated static func extractFaviconsSync(outDir: String,
                                                        domains: [String]) -> [String] {
        let fm = FileManager.default
        let dbPath = NSHomeDirectory()
            + "/Library/Application Support/Google/Chrome/Default/Favicons"
        guard fm.fileExists(atPath: dbPath) else { return [] }
        // UUID, not pid: two overlapping extractions in this process must not
        // share (and defer-delete) each other's DB copy.
        let tmp = NSTemporaryDirectory() + "hammerdeck-favicons-\(UUID().uuidString).db"
        defer { try? fm.removeItem(atPath: tmp) }
        do { try fm.copyItem(atPath: dbPath, toPath: tmp) } catch { return [] }

        var db: OpaquePointer?
        guard sqlite3_open_v2(tmp, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_close(db) }
        // The host must END at the domain (next char "/" / ":" / end-of-url),
        // so "github.com" never matches a lookalike like github.com.evil.io.
        let sql = """
        SELECT fb.image_data FROM icon_mapping im
        JOIN favicons f ON im.icon_id = f.id
        JOIN favicon_bitmaps fb ON f.id = fb.icon_id
        WHERE im.page_url LIKE ? OR im.page_url LIKE ? OR im.page_url LIKE ?
        ORDER BY fb.width * fb.height DESC LIMIT 1
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        try? fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        var saved: [String] = []
        for domain in domains {
            let out = outDir + "/" + domain + ".png"
            guard !fm.fileExists(atPath: out) else { continue }
            sqlite3_reset(stmt)
            sqlite3_bind_text(stmt, 1, "%://\(domain)/%", -1, transient)
            sqlite3_bind_text(stmt, 2, "%://\(domain):%", -1, transient)
            sqlite3_bind_text(stmt, 3, "%://\(domain)", -1, transient)
            if sqlite3_step(stmt) == SQLITE_ROW,
               let blob = sqlite3_column_blob(stmt, 0) {
                let n = Int(sqlite3_column_bytes(stmt, 0))
                let data = Data(bytes: blob, count: n)
                if n > 8, data.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]),
                   (try? data.write(to: URL(fileURLWithPath: out))) != nil {
                    saved.append(domain)
                }
            }
        }
        return saved
    }
}
