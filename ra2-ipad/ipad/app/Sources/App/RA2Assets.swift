import Foundation
import CryptoKit

/// Read-only game assets and the separate writable user directory.
/// The runtime overlays user_dir over game_dir; the shell never copies assets.
enum RA2Assets {
    // Keep in sync with ra2-ipad/tools/pack_ipad_assets.py (11 required files).
    static let requiredGameFiles = [
        "ra2.mix", "ra2md.mix", "language.mix", "langmd.mix",
        "multi.mix", "multimd.mix", "expandSPAWN06.mix",
        "ares.mix", "game.fnt", "spawner2.xdp", "RA2MD.ini"
    ]

    private struct BakedManifest: Decodable {
        struct Module: Decodable {
            let file: String
            let size_of_image: Int
            let sha256: String
        }
        let modules: [String: Module]
    }

    private static let bakedModules = [
        ("gamemd-spawn.exe", "gamemd_baked.bin"),
        ("HTEsport.dll", "htesport_baked.bin")
    ]

    private enum DirectoryError: LocalizedError {
        case backupExclusion(String)

        var errorDescription: String? {
            switch self {
            case .backupExclusion(let reason):
                return "无法将用户数据目录排除出 iCloud 备份：" + reason
            }
        }
    }

    private static var home: URL { URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true) }

    static var documentsURL: URL {
        (FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? home.appendingPathComponent("Documents", isDirectory: true))
            .appendingPathComponent("RA2", isDirectory: true)
    }

    static var assetsURL: URL {
        #if RA2_ASSETS_IN_BUNDLE
        return (Bundle.main.resourceURL ?? Bundle.main.bundleURL)
            .appendingPathComponent("RA2Assets", isDirectory: true)
        #else
        return documentsURL
        #endif
    }

    static var userURL: URL {
        (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? home.appendingPathComponent("Library/Application Support", isDirectory: true))
            .appendingPathComponent("RA2", isDirectory: true)
    }

    #if RA2_ASSETS_IN_BUNDLE
    static let importInstructions = "当前为开发构建，请确认 App 包内的 RA2Assets/ 包含完整的游戏资产和 baked 文件，然后重新安装。"
    #else
    static let importInstructions = "请打开“文件”App，进入“我的 iPad” → RA2 iPad → RA2（应用的 Documents/RA2/），把游戏资产、gamemd_baked.bin、htesport_baked.bin 和 baked 的 manifest.json 直接放入该文件夹，然后点“重新检查”。"
    #endif

    static func prepareUserDirectory() throws {
        var dir = userURL
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try dir.setResourceValues(values)
        } catch {
            throw DirectoryError.backupExclusion(error.localizedDescription)
        }
    }

    /// Creates only the empty import directory; does not write game data into it.
    static func prepareDirectories() -> [String] {
        var errors: [String] = []
        do {
            try prepareUserDirectory()
        } catch {
            errors.append("无法准备用户数据目录 Library/Application Support/RA2/：" + error.localizedDescription)
        }
        #if !RA2_ASSETS_IN_BUNDLE
        do {
            try FileManager.default.createDirectory(at: documentsURL, withIntermediateDirectories: true)
        } catch {
            errors.append("无法创建 Documents/RA2/：" + error.localizedDescription)
        }
        #endif
        return errors
    }

    static func validate() -> [String] {
        var problems = prepareDirectories()
        let root = assetsURL
        let user = userURL

        for name in requiredGameFiles {
            // Same lookup order as the runtime: user_dir first, then game_dir.
            let overlay = locate(name, in: user)
            guard let file = overlay ?? locate(name, in: root) else {
                problems.append("缺少游戏文件：" + name)
                continue
            }
            guard let size = readableSize(file), size > 0 else {
                problems.append("游戏文件为空或无法读取：" + name)
                continue
            }
        }

        let manifestURL = root.appendingPathComponent("manifest.json")
        var manifest: BakedManifest?
        if readableSize(manifestURL) == nil {
            problems.append("缺少或无法读取 baked 清单：manifest.json")
        } else {
            do {
                manifest = try JSONDecoder().decode(BakedManifest.self, from: Data(contentsOf: manifestURL))
            } catch {
                problems.append("baked 清单 manifest.json 格式错误：" + error.localizedDescription)
            }
        }

        for (moduleName, expectedFile) in bakedModules {
            let url = root.appendingPathComponent(expectedFile)
            guard let size = readableSize(url), size > 0 else {
                problems.append("缺少、为空或无法读取 baked 文件：" + expectedFile)
                continue
            }
            guard let manifest = manifest else { continue }
            guard let entry = manifest.modules[moduleName], entry.file == expectedFile else {
                problems.append("manifest.json 中缺少或不匹配的条目：" + moduleName)
                continue
            }
            if size != entry.size_of_image {
                problems.append("baked 文件大小与 manifest.json 不符：" + expectedFile)
                continue
            }
            do {
                if try sha256(url) != entry.sha256.lowercased() {
                    problems.append("baked 文件校验失败，请重新导入：" + expectedFile)
                }
            } catch {
                problems.append("无法读取 baked 文件：" + expectedFile + "：" + error.localizedDescription)
            }
        }

        if let manifest = manifest {
            let expected = Set(bakedModules.map { $0.0 })
            for name in manifest.modules.keys.sorted() where !expected.contains(name) {
                problems.append("manifest.json 包含未知模块：" + name)
            }
        }
        return problems
    }

    private static func locate(_ name: String, in root: URL) -> URL? {
        let fm = FileManager.default
        let exact = root.appendingPathComponent(name)
        if fm.fileExists(atPath: exact.path) { return exact }
        guard let entries = try? fm.contentsOfDirectory(atPath: root.path),
              let match = entries.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else {
            return nil
        }
        return root.appendingPathComponent(match)
    }

    private static func readableSize(_ url: URL) -> Int? {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              fm.isReadableFile(atPath: url.path),
              let size = attrs[.size] as? NSNumber else { return nil }
        return size.intValue
    }

    private static func sha256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            hash.update(data: chunk)
        }
        return hash.finalize().map { String(format: "%02x", Int($0)) }.joined()
    }
}
