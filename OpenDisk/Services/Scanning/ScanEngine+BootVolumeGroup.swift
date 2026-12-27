import Darwin
import Foundation

extension ScanEngine {
    private static let systemVolumesDirectory = "/System/Volumes"

    private static let rootTreeKey = "root"
    private static func siblingTreeKey(_ name: String) -> String { "sibling:" + name }

    static func subtreeAllowedDevices(forScanRoot path: String) -> Set<dev_t> {
        guard let rootDevice = VolumeAttributes.deviceID(ofPath: path) else { return [] }
        var devices: Set<dev_t> = [rootDevice]
        if let systemDevice = VolumeAttributes.deviceID(ofPath: "/"),
           rootDevice == systemDevice,
           let dataDevice = VolumeAttributes.deviceID(ofPath: DataVolume.mountPoint) {
            devices.insert(dataDevice)
        }
        return devices
    }

    static func scanBootVolumeGroup(
        focus: ScanFocus,
        exclusions: ScanExclusions,
        metrics: ScanMetrics,
        isCancelled: @escaping @Sendable () -> Bool,
        assembler: PartialResultAssembler
    ) async -> FileTree {
        let siblingNames = siblingVolumeNames()
        assembler.setComposer { trees in
            composeBootVolumeGroup(trees, siblingNames: siblingNames)
        }

        let results = Mutex<[String: FileTree]>([:])

        let rootTree = await scanRootTreeUsingCache(
            path: "/", rootName: "/",
            allowedDevices: subtreeAllowedDevices(forScanRoot: "/"),
            focus: focus, exclusions: exclusions, metrics: metrics, isCancelled: isCancelled,
            registerPartial: { assembler.register(rootTreeKey, provider: $0) }
        )
        results.withLock { $0[rootTreeKey] = rootTree }

        for name in siblingNames {
            if isCancelled() { break }
            let mountPoint = systemVolumesDirectory + "/" + name
            let tree = await traverse(
                path: mountPoint, rootName: mountPoint,
                focus: focus, exclusions: exclusions, metrics: metrics, isCancelled: isCancelled,
                registerPartial: { assembler.register(siblingTreeKey(name), provider: $0) }
            )
            results.withLock { $0[siblingTreeKey(name)] = tree }
        }

        return await offload {
            composeBootVolumeGroup(
                results.withLock { $0 }, siblingNames: siblingNames
            )
        }
    }

    private static func composeBootVolumeGroup(
        _ trees: [String: FileTree], siblingNames: [String]
    ) -> FileTree {
        var trees = trees
        var merged = trees.removeValue(forKey: rootTreeKey) ?? FileTree(rootName: "/")
        for name in siblingNames {
            guard let siblingTree = trees.removeValue(forKey: siblingTreeKey(name)) else {
                continue
            }
            let components = ["System", "Volumes", name].map { Substring($0) }
            if let target = merged.nodeID(atComponents: components),
               merged.isDirectory(target) {
                merged.merge(siblingTree, into: target)
            }
        }

        merged.removeChild(named: "Volumes", of: FileTree.rootID)

        merged.rollUpDirectorySizes()
        return merged
    }

    private static func siblingVolumeNames() -> [String] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            atPath: systemVolumesDirectory
        ) else {
            return []
        }
        return entries.filter { name in
            name != "Data"
                && !name.hasPrefix(".")
                && VolumeAttributes.isVolumeRoot(systemVolumesDirectory + "/" + name)
        }
    }
}
