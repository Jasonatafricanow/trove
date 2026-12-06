#if TROVE_VERIFY
import AppKit
import Foundation
import SwiftUI

/// Live 60fps Retina Showcase Reel Recorder (`TroveVerify --record-showcase <DEMOS_DIR> <OUT_DIR>`).
/// Drives the real `TroveNative` Liquid Glass + 120Hz Metal window through choreographed multi-format
/// feature demonstrations across all 4 showcase libraries while `screencapture -v` captures native
/// 60fps Retina footage of the live app window.
///
/// Strictly compiled ONLY under `-DTROVE_VERIFY` (zero symbols in production `TroveNative.app`).
@MainActor
func runShowcaseReelRecorder(demosDir: String, outDir: String, appState st: AppState) async {
    let fm = FileManager.default
    try? fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)

    let env = ProcessInfo.processInfo.environment
    let isLight = env["TROVE_SHOWCASE_APPEARANCE"]?.lowercased() == "light"
    let showcaseAppearance = NSAppearance(named: isLight ? .aqua : .darkAqua)
    let prevAppearance = st.appearanceMode
    let prevLang = TroveL10n.preference
    if let langReq = env["TROVE_SHOWCASE_LANG"]?.lowercased() {
        if langReq == "en" { TroveL10n.preference = .en }
        else if langReq == "zh" || langReq == "zh-hans" { TroveL10n.preference = .zhHans }
    }
    st.appearanceMode = isLight ? .light : .dark

    NSApp.setActivationPolicy(.regular)
    NSApp.appearance = showcaseAppearance
    NSApp.activate(ignoringOtherApps: true)

    st.fontLensState.shouldPersistPreferences = false
    st.lensState.shouldPersistPreferences = false

    // Wait for main window & initial library (01_BrandDesignSystem.trovelib) to be live
    let firstLibPath = URL(fileURLWithPath: demosDir).appendingPathComponent("01_BrandDesignSystem.trovelib").path
    var readyWin: NSWindow? = nil
    var fallbackWin: NSWindow? = nil
    for attempt in 0..<200 {
        if attempt == 5 && st.libHandle == nil && !st.isLoadingLibrary {
            st.openLibrary(path: firstLibPath)
        }
        let mainWin = NSApp.windows.first(where: {
            $0.isVisible && $0.contentView != nil && $0.frame.width > 500 && $0.frame.height > 400
        })
        if attempt == 15 && mainWin == nil {
            let hc = NSHostingController(rootView: ContentView(appState: st))
            let w = NSWindow(
                contentRect: NSRect(x: 80, y: 60, width: 1360, height: 850),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            w.title = "Trove"
            w.toolbarStyle = .unified
            w.appearance = showcaseAppearance
            w.contentViewController = hc
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            fallbackWin = w
        }
        if let w = mainWin ?? fallbackWin,
           !st.isLoadingLibrary,
           st.libHandle != nil,
           st.wallView != nil
        {
            readyWin = w
            break
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
    }

    guard let win = readyWin ?? fallbackWin else {
        let ws = NSApp.windows.map { "\($0.title)(\($0.isVisible),\(Int($0.frame.width))x\(Int($0.frame.height)))" }.joined(separator: "; ")
        fputs("[ShowcaseReel] ERROR: No visible window became ready. windows=[\(ws)] loading=\(st.isLoadingLibrary) lib=\(st.libHandle != nil) wall=\(st.wallView != nil)\n", stderr)
        exit(1)
    }

    // Position window cleanly centered on primary screen at 1360x850 (2720x1700 Retina 2x!)
    let screenFrame = (win.screen ?? NSScreen.main)?.frame ?? NSRect(x: 0, y: 0, width: 1512, height: 982)
    let visFrame = (win.screen ?? NSScreen.main)?.visibleFrame ?? screenFrame
    let winW: CGFloat = min(1360, visFrame.width - 40)
    let winH: CGFloat = min(850, visFrame.height - 32)
    let winX = floor(visFrame.minX + (visFrame.width - winW) * 0.5)
    let winY = floor(visFrame.minY + (visFrame.height - winH) * 0.5)
    win.appearance = showcaseAppearance
    win.setFrame(NSRect(x: winX, y: winY, width: winW, height: winH), display: true)
    win.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
    try? await Task.sleep(nanoseconds: 1_200_000_000)

    // Convert AppKit bottom-left coordinates to screencapture top-left screen coordinates
    let f = win.frame
    let capX = Int(f.minX.rounded())
    let capY = Int((screenFrame.maxY - f.maxY).rounded())
    let capW = Int(f.width.rounded())
    let capH = Int(f.height.rounded())
    let rectArg = "\(capX),\(capY),\(capW),\(capH)"
    fputs("[ShowcaseReel] Window rect for screencapture: \(rectArg)\n", stderr)

    func sleepMs(_ ms: UInt64) async {
        try? await Task.sleep(nanoseconds: ms * 1_000_000)
    }

    func waitForLibraryLoaded() async {
        for _ in 0..<240 {
            if !st.isLoadingLibrary && st.libHandle != nil && st.layoutHandle != nil {
                break
            }
            await sleepMs(60)
        }
        await sleepMs(1100)
    }

    func switchLibrary(_ relName: String) async {
        st.closeLightbox()
        PrivacyVaultController.shared.deactivatePrivacyShield()
        st.showQuickJump = false
        let path = URL(fileURLWithPath: demosDir).appendingPathComponent(relName).path
        fputs("[ShowcaseReel] Opening library: \(relName)\n", stderr)
        st.openLibrary(path: path)
        await waitForLibraryLoaded()
        // Give thumbnails/textures a brief warm-up breath
        await sleepMs(800)
    }

    func folderId(matching substr: String) -> String? {
        st.flatFolders.first(where: { $0.name.localizedCaseInsensitiveContains(substr) })?.id
    }

    func smartFolderId(matching substr: String) -> String? {
        st.smartFolders.first(where: { $0.name.localizedCaseInsensitiveContains(substr) })?.id
    }

    func findItemIdx(matching substr: String, ext: String? = nil) -> UInt32? {
        guard let lib = st.libHandle else { return nil }
        for i in 0..<lib.itemCount {
            let idx = UInt32(i)
            guard let b = lib.itemBrief(itemIdx: idx) else { continue }
            if let ext, b.ext.lowercased() != ext.lowercased() { continue }
            if b.name.localizedCaseInsensitiveContains(substr) {
                return idx
            }
        }
        return nil
    }

    func findItemId(matching substr: String) -> String? {
        guard let lib = st.libHandle, let idx = findItemIdx(matching: substr) else { return nil }
        return lib.itemBrief(itemIdx: idx)?.id
    }

    func recordClip(name: String, seconds: Int, choreography: () async -> Void) async {
        let clipPath = URL(fileURLWithPath: outDir).appendingPathComponent("\(name).mov").path
        try? fm.removeItem(atPath: clipPath)
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        proc.arguments = ["-x", "-v", "-V", "\(seconds)", "-R", rectArg, clipPath]
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        fputs("[ShowcaseReel] Recording \(name).mov (\(seconds)s)...\n", stderr)
        do {
            try proc.run()
        } catch {
            fputs("[ShowcaseReel] Failed starting screencapture for \(name): \(error)\n", stderr)
            return
        }
        // Small lead-in so screencapture starts writing frames before motion starts
        await sleepMs(260)
        await choreography()
        await Task.detached(priority: .userInitiated) {
            proc.waitUntilExit()
        }.value
        let bytes = (try? fm.attributesOfItem(atPath: clipPath)[.size] as? Int) ?? 0
        fputs("[ShowcaseReel] Finished \(name).mov (\(bytes / 1024) KB)\n", stderr)
    }

    // =========================================================================
    // CLIP 01: Brand Design System — 120Hz Metal Wall Smooth Zoom + Scroll + Layouts
    // =========================================================================
    st.setScope(.all)
    st.setLayoutMode(.masonry)
    st.setWorkspaceLens(.mixedWall)
    await sleepMs(1200)

    await recordClip(name: "01_brand_metal_wall_zoom", seconds: 9) {
        if let wall = st.wallView {
            let pinPt = wall.convert(NSPoint(x: wall.bounds.midX, y: wall.bounds.midY), to: nil)
            // Smooth pinch zoom in
            for step in 0...22 {
                let phase: NSEvent.Phase = (step == 0) ? .began : (step == 22 ? .ended : .changed)
                wall.simulateLiveMagnify(delta: step == 22 ? 0.0 : 0.030, windowPoint: pinPt, phase: phase)
                await sleepMs(28)
            }
            await sleepMs(350)
            // Smooth fluid scroll down
            for _ in 0..<28 {
                wall.simulateLiveFastScrollStep(deltaY: 95.0)
                await sleepMs(24)
            }
            await sleepMs(300)
            // Pinch zoom out to macro view
            for step in 0...26 {
                let phase: NSEvent.Phase = (step == 0) ? .began : (step == 26 ? .ended : .changed)
                wall.simulateLiveMagnify(delta: step == 26 ? 0.0 : -0.032, windowPoint: pinPt, phase: phase)
                await sleepMs(26)
            }
            await sleepMs(350)
            wall.resetZoomToDefault()
            wall.scrollToTop()
            await sleepMs(600)
        }
        // Layout morph: Masonry -> Grid -> Justified + QuickJump
        st.setLayoutMode(.grid)
        await sleepMs(900)
        st.setLayoutMode(.justified)
        await sleepMs(900)
        st.setLayoutMode(.masonry)
        await sleepMs(500)
        st.showQuickJump = true
        await sleepMs(1100)
        st.showQuickJump = false
    }

    // =========================================================================
    // CLIP 02: Font Tryout Wall — Live Bilingual Slogan Typing & Scaling
    // =========================================================================
    if let fFont = folderId(matching: "字体") {
        st.setScope(.folder(fFont))
    }
    st.setWorkspaceLens(.fontTryoutWall)
    st.fontLensState.pointSize = 30.0
    st.fontLensState.draftText = "Atelier Kōbō 2026"
    await sleepMs(1100)

    await recordClip(name: "02_font_tryout_wall", seconds: 6) {
        let phrases = [
            "Atelier Kōbō 2026",
            "Atelier Kōbō · 极简美学",
            "Trove Native · 120Hz 字体试字墙",
            "FORM & RHYTHM 2026 · 全资产管理",
        ]
        for (i, text) in phrases.enumerated() {
            st.fontLensState.draftText = text
            st.fontLensState.pointSize = 28.0 + Double(i) * 4.5
            await sleepMs(1250)
        }
    }

    // =========================================================================
    // CLIP 03: Design Atoms (Palette / Spring Easing) + Book PDF + Moodboard + Boss Key
    // =========================================================================
    st.setScope(.all)
    st.setWorkspaceLens(.mixedWall)
    await sleepMs(500)

    let paletteIdx = findItemIdx(matching: "Atelier Kōbō 2026 主品牌色板") ?? findItemIdx(matching: "色板")
    let springIdx = findItemIdx(matching: "Tactile Spring") ?? findItemIdx(matching: "Apple Smooth Out")
    let pdfIdx = findItemIdx(matching: "Brand_Identity_Manual", ext: "pdf") ?? findItemIdx(matching: "Manual", ext: "pdf")

    await recordClip(name: "03_atoms_book_moodboard_bosskey", seconds: 10) {
        if let idx = paletteIdx {
            st.openLightbox(itemIdx: idx)
            await sleepMs(2100)
        }
        if let idx = springIdx {
            st.openLightbox(itemIdx: idx)
            await sleepMs(2400)
        }
        if let idx = pdfIdx {
            st.openLightbox(itemIdx: idx)
            await sleepMs(1800)
        }
        st.closeLightbox()
        await sleepMs(300)
        st.setScope(.moodboards)
        await sleepMs(1900)
        PrivacyVaultController.shared.activatePrivacyShield()
        await sleepMs(1100)
        PrivacyVaultController.shared.deactivatePrivacyShield()
    }

    // =========================================================================
    // CLIP 04: Cinema — Video Wall & 5-Frame Filmstrip (mode=7) + Video Stage
    // =========================================================================
    await switchLibrary("02_CinemaAudioPost.trovelib")
    if let fVid = folderId(matching: "样片") {
        st.setScope(.folder(fVid))
    } else {
        st.setScope(.domain(.motionVideo))
    }
    st.setWorkspaceLens(.videoWall)
    st.videoLensState.displayMode = .grid
    await sleepMs(1400)

    let heroVideoIdx = findItemIdx(matching: "Shot_01_Tokyo_Rain", ext: "mp4") ?? findItemIdx(matching: "Shot_01")

    await recordClip(name: "04_cinema_video_filmstrip", seconds: 8) {
        await sleepMs(1400)
        // Morph Grid -> 5-Frame Filmstrip (mode=7)
        st.videoLensState.displayMode = .filmstrip
        await sleepMs(2200)
        if let wall = st.wallView {
            for _ in 0..<18 {
                wall.simulateLiveFastScrollStep(deltaY: 70.0)
                await sleepMs(30)
            }
        }
        await sleepMs(700)
        if let idx = heroVideoIdx {
            st.openLightbox(itemIdx: idx)
            await sleepMs(2500)
            st.closeLightbox()
        }
    }

    // =========================================================================
    // CLIP 05: 3D LUT GPU Filter Wall + Split-Wipe LUT + Audio Strip & 4-Track Stems
    // =========================================================================
    let refStillId = findItemId(matching: "Still_01_Tokyo_Rain_Neon") ?? findItemId(matching: "Still_04_Director")
    let lutIdx = findItemIdx(matching: "Teal & Orange") ?? findItemIdx(matching: "Kodak 2383")
    let stemIdx = findItemIdx(matching: "CyberTokyo_Theme_Stems")

    if let fLut = folderId(matching: "LUT") {
        st.setScope(.folder(fLut))
    }
    st.lensState.lutReferenceItemId = refStillId
    st.setWorkspaceLens(.lutFilterWall)
    await sleepMs(1800)

    await recordClip(name: "05_lut_wall_and_audio_strip", seconds: 9) {
        await sleepMs(2200)
        if let idx = lutIdx {
            st.openLightbox(itemIdx: idx)
            await sleepMs(2100)
            st.closeLightbox()
        }
        await sleepMs(300)
        st.setScope(.domain(.audioSound))
        st.setWorkspaceLens(.audioStrip)
        await sleepMs(2000)
        if let idx = stemIdx {
            st.openLightbox(itemIdx: idx)
            await sleepMs(2000)
            st.closeLightbox()
        }
    }

    // =========================================================================
    // CLIP 06: 3D GLB Sculpture + 5-Map PBR Material Sphere + 360° HDRI + Prompt/ComfyUI
    // =========================================================================
    await switchLibrary("03_AIGC_3D_TechArt.trovelib")
    st.setScope(.all)
    st.setWorkspaceLens(.mixedWall)
    await sleepMs(1000)

    let glbIdx = findItemIdx(matching: "Copper_TorusKnot", ext: "glb") ?? findItemIdx(matching: "TorusKnot")
    let pbrIdx = findItemIdx(matching: "PBR_01_Brushed_Titanium") ?? findItemIdx(matching: "PBR_04_Gold_Circuit")
    let hdriIdx = findItemIdx(matching: "HDRI_02_Mojave", ext: "hdr") ?? findItemIdx(matching: "HDRI_03_Cyber")
    let promptIdx = findItemIdx(matching: "Liquid Glass Sculpture Prompt")
    let comfyIdx = findItemIdx(matching: "ComfyUI · Flux Liquid Glass")

    await recordClip(name: "06_3d_pbr_hdri_aigc", seconds: 10) {
        if let idx = glbIdx {
            st.openLightbox(itemIdx: idx)
            await sleepMs(2200)
        }
        if let idx = pbrIdx {
            st.openLightbox(itemIdx: idx)
            await sleepMs(2300)
        }
        if let idx = hdriIdx {
            st.openLightbox(itemIdx: idx)
            await sleepMs(1900)
        }
        if let idx = promptIdx {
            st.openLightbox(itemIdx: idx)
            await sleepMs(1700)
        }
        if let idx = comfyIdx {
            st.openLightbox(itemIdx: idx)
            await sleepMs(1600)
        }
        st.closeLightbox()
    }

    // =========================================================================
    // CLIP 07: 60fps Live Metal & GLSL Shader Sandbox (Real GPU Animation!)
    // =========================================================================
    let shader1 = findItemIdx(matching: "Liquid_Glass_Caustics")
    let shader2 = findItemIdx(matching: "Aurora_Silk_FBM")
    let shader3 = findItemIdx(matching: "Synthwave_Horizon_Grid")
    let shader4 = findItemIdx(matching: "Julia_Nebula_Fractal")

    if let idx = shader1 {
        st.openLightbox(itemIdx: idx)
    }
    await sleepMs(1400)

    await recordClip(name: "07_metal_glsl_shaders_live", seconds: 9) {
        await sleepMs(2100)
        if let idx = shader2 {
            st.openLightbox(itemIdx: idx)
            await sleepMs(2100)
        }
        if let idx = shader3 {
            st.openLightbox(itemIdx: idx)
            await sleepMs(2200)
        }
        if let idx = shader4 {
            st.openLightbox(itemIdx: idx)
            await sleepMs(2200)
        }
        st.closeLightbox()
    }

    // =========================================================================
    // CLIP 08: In-Place Zero-Pollution Photography (RAW+JPG + Leica EXIF Smart Folder)
    // =========================================================================
    await switchLibrary("04_PhotoStudio_InPlace")
    st.setScope(.all)
    st.setLayoutMode(.masonry)
    st.setWorkspaceLens(.mixedWall)
    await sleepMs(1000)

    let sfLeica = smartFolderId(matching: "Leica")
    let fKyoto = folderId(matching: "Kyoto")
    let heroPhotoIdx = findItemIdx(matching: "KYOTO_0001") ?? 0

    await recordClip(name: "08_inplace_photo_raw_exif", seconds: 7) {
        await sleepMs(1200)
        if let fid = fKyoto {
            st.setScope(.folder(fid))
            await sleepMs(1500)
        }
        st.handleItemClick(itemIdx: heroPhotoIdx, command: false, shift: false)
        await sleepMs(1400)
        if let sf = sfLeica {
            st.setScope(.smartFolder(sf))
            await sleepMs(1600)
        }
        st.setScope(.all)
        await sleepMs(900)
    }

    st.appearanceMode = prevAppearance
    TroveL10n.preference = prevLang
    fputs("[ShowcaseReel] ALL 8 LIVE 60FPS CLIPS RECORDED SUCCESSFULLY!\n", stderr)
    exit(0)
}
#endif
