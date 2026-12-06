import Foundation
import Metal

/// Centralized Metal hardware capability and resource-policy helper for Apple Silicon (`arm64`)
/// and Intel / AMD GPUs (`x86_64`, macOS 13.0+).
///
/// Isolates all `.managed` storage mode and `MTLBlitCommandEncoder.synchronize(resource:)` calls
/// in a single file so macOS 27 SDK deprecation notices stay localized and zero Intel/AMD GPU
/// incompatibilities leak into call sites.
enum TroveMetalCapabilities {
    private final class AtomicIntBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int = 0

        func load() -> Int {
            lock.lock()
            let v = value
            lock.unlock()
            return v
        }

        @discardableResult
        func increment() -> Int {
            lock.lock()
            value &+= 1
            let v = value
            lock.unlock()
            return v
        }
    }

    private static let readbackSyncCounter = AtomicIntBox()

    /// Process-wide singleton Metal device so all wall, stage, LUT, and AI views share a single GPU
    /// without cross-device texture handoff crashes or duplicate GPU wakeups on dual-GPU Intel Macs.
    static let sharedDevice: MTLDevice? = MTLCreateSystemDefaultDevice()

    /// Verification / CI toggle: when `TROVE_GPU_SIMULATE_NON_APPLE=1` is set in the environment,
    /// Apple Silicon behaves like a Tier-1 Intel/AMD GPU (BC7 L0 atlas, `.managed` CPU-upload textures,
    /// non-bindless Tier-1 instanced wall renderer) so all Intel/AMD code paths can be verified natively.
    static let simulateNonAppleGPU: Bool = (
        ProcessInfo.processInfo.environment["TROVE_GPU_SIMULATE_NON_APPLE"] == "1"
    )

    /// ASTC LDR (`astc_8x8_srgb` / `astc_4x4_srgb`) is strictly Apple GPU only (`apple2+`).
    /// Intel UHD/Iris and AMD Radeon Pro GPUs do NOT support ASTC pixel formats.
    static func supportsASTC(for device: MTLDevice) -> Bool {
        !simulateNonAppleGPU && device.supportsFamily(.apple2)
    }

    /// Hardware BC7 (`bc7_rgbaUnorm_srgb`) texture compression is supported on all Intel/AMD Metal Macs
    /// and Apple Silicon Macs (macOS 11+).
    static func supportsBC7(for device: MTLDevice) -> Bool {
        device.supportsBCTextureCompression
    }

    /// Tier-2 argument buffers (`MTLResourceID` / bindless `TextureSlot` buffer).
    /// Intel Gen9/Gen11 UHD/Iris iGPUs are Tier 1 and require the instanced L0/L1 non-bindless path.
    static func supportsBindless(for device: MTLDevice) -> Bool {
        !simulateNonAppleGPU && device.argumentBuffersSupport == .tier2
    }

    /// Legal CPU-uploadable `MTLTexture` storage mode for the given device.
    /// On macOS, `.shared` textures are legal ONLY on Apple Silicon GPUs (`apple1+`);
    /// Intel & AMD GPUs require `.managed` (or `.private` + blit).
    static func cpuUploadTextureStorageMode(for device: MTLDevice) -> MTLStorageMode {
        (!simulateNonAppleGPU && device.supportsFamily(.apple1)) ? .shared : .managed
    }

    /// Synchronizes a GPU-written `.managed` texture back to CPU-visible memory before `getBytes(...)`.
    /// Required on discrete AMD Radeon Pro dGPUs (`hasUnifiedMemory == false`) to avoid reading stale/black data.
    /// No-op on `.shared` or `.private` textures.
    static func synchronizeForCPUReadback(texture: MTLTexture, on commandBuffer: MTLCommandBuffer) {
        guard texture.storageMode == .managed else { return }
        if let blit = commandBuffer.makeBlitCommandEncoder() {
            blit.synchronize(resource: texture)
            blit.endEncoding()
            readbackSyncCounter.increment()
        }
    }

    /// Thread-safe count of `.managed` GPU->CPU texture readback synchronizations encoded in this process.
    /// Inspected by `TroveVerify` under `TROVE_GPU_SIMULATE_NON_APPLE=1`.
    static var managedReadbackSyncCount: Int {
        readbackSyncCounter.load()
    }

    /// Computes a safe GPU memory budget bounded by BOTH host physical RAM and the device's
    /// `recommendedMaxWorkingSetSize` (prevents VRAM exhaustion on 1.5 GB Intel iGPUs and 2–4 GB AMD dGPUs).
    static func vramBudgetBytes(
        for device: MTLDevice,
        physicalFraction: Double,
        vramFraction: Double,
        minBytes: Int,
        maxBytes: Int
    ) -> Int {
        let clampedMin = max(0, minBytes)
        let clampedMax = max(clampedMin, maxBytes)
        let physBytes = Double(ProcessInfo.processInfo.physicalMemory) * max(0.0, physicalFraction)
        let workingSet = device.recommendedMaxWorkingSetSize
        let rawBudget: Double
        if workingSet > 0 {
            let vramBytes = Double(workingSet) * max(0.0, vramFraction)
            rawBudget = min(physBytes, vramBytes)
        } else {
            rawBudget = physBytes
        }
        guard rawBudget.isFinite else { return clampedMin }
        let bounded = Int(min(Double(clampedMax), max(Double(clampedMin), rawBudget)))
        return bounded
    }
}
