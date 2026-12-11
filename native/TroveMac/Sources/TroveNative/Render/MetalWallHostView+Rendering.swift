import AppKit
import CTroveFFI
import Foundation
import Metal
import QuartzCore

// MARK: - 120Hz Render Loop, Prefetch & Zero-Frame-Lag GPU Overlay Chrome

extension MetalWallHostView {
    func onDisplayLinkTick() {
        if isOccludedByModalStage {
            syncModalOcclusionState()
            return
        }
        if renderedInLayoutPass {
            let sinceSync = CACurrentMediaTime() - lastSyncLayoutRenderTime
            if resizeSession != nil && !hasActiveCABoundsAnimation && sinceSync < 0.019 {
                // Active AppKit split-view layout() is presenting synchronously inside the CA transaction.
                // Yield to avoid mixing sync (presentsWithTransaction=true) and async frames mid-slide.
                return
            }
            renderedInLayoutPass = false
            if sinceSync < 0.0055 {
                return
            }
        }
        guard needsRender else {
            if resizeSession == nil && canvasView.metalLayer.presentsWithTransaction {
                canvasView.metalLayer.presentsWithTransaction = false
            }
            #if TROVE_VERIFY
            lastFrameTickTime = 0.0
            #endif
            displayLinkWasPaused = true
            displayLink?.isPaused = true
            return
        }
        let targetNow = CACurrentMediaTime()
        let stillAnimating = renderFrame(presentationTime: targetNow, synchronousPresent: false)
        needsRender = stillAnimating
        if !stillAnimating {
            #if TROVE_VERIFY
            if zoomSession != nil || resizeSession != nil {
                displayLinkPauseCountDuringSession &+= 1
            }
            lastFrameTickTime = 0.0
            #endif
            displayLinkWasPaused = true
            displayLink?.isPaused = true
        }
    }

    private func prefetchVisibleCaptionsSlab(options: CanvasDisplayOptions, lib: TroveLibraryHandle) {
        guard options.captionHeight > 0 else { return }
        let mask: UInt64 = (options.showName ? 1 : 0)
            | (options.showDimensions ? 2 : 0)
            | (options.showFileSize ? 4 : 0)
        guard mask != 0 else { return }
        missingCaptionIndicesScratch.removeAll(keepingCapacity: true)
        for item in overlayItemsScratch where item.width > 64.5 {
            let idx = item.rect.item_idx
            let key = (UInt64(idx) << 8) | mask
            if captionCache.get(key) == nil {
                missingCaptionIndicesScratch.append(idx)
            }
        }
        guard !missingCaptionIndicesScratch.isEmpty else { return }
        // Single C-ABI batch slab fetch for all visible uncached cards — ZERO per-card FFI round-trips!
        let fetched = lib.itemCaptionsSlab(
            itemIndices: missingCaptionIndicesScratch,
            includeName: options.showName,
            includeDims: options.showDimensions,
            includeSize: options.showFileSize
        )
        let n = min(missingCaptionIndicesScratch.count, fetched.count)
        for i in 0..<n {
            let key = (UInt64(missingCaptionIndicesScratch[i]) << 8) | mask
            captionCache.set(key, value: fetched[i])
        }
    }

    /// Batch-fetches heterogeneous rich card metadata in ONE C-ABI `trove_items_card_meta_slab` call
    /// strictly for visible Hero cards that are compound, virtual, video, or use a non-plain-visual card grammar.
    /// Pure raster visual cards incur zero indices and zero FFI calls.
    private func prefetchVisibleCardMetaSlab(lib: TroveLibraryHandle) {
        let rev = lib.rev
        cardMetaCandidatesScratch.removeAll(keepingCapacity: true)
        missingCardMetaIndicesScratch.removeAll(keepingCapacity: true)
        var mask: UInt32 = 0
        let videoSummaryBit: UInt32 = 1 << 6 // CardMetaSlabMask.videoSummary (fps/vc/log/ac/bc)
        for item in overlayItemsScratch where item.width >= 68.0 && item.height >= 48.0 {
            let r = item.rect
            let grammar = r.cardGrammar
            let isVideo = (r.media_kind == MediaKind.video.rawValue || r.assetDomain == .motionVideo)
            let needsMeta = r.isCompound || r.isVirtual || grammar != .visualCanvas || isVideo
            guard needsMeta else { continue }
            if r.isCompound { mask |= CardMetaSlabMask.compound }
            if isVideo { mask |= videoSummaryBit }
            switch grammar {
            case .typoText, .codeSnippet:
                mask |= CardMetaSlabMask.textSnippet
            case .swatchAtom:
                mask |= CardMetaSlabMask.swatchCurve
            case .audioWaveform:
                mask |= CardMetaSlabMask.audioSummary
            case .fontSpecimen:
                mask |= CardMetaSlabMask.fontSummary
            case .archiveContainer:
                mask |= CardMetaSlabMask.archiveDoc
            case .visualCanvas, .lutFilter:
                if r.isVirtual {
                    mask |= (CardMetaSlabMask.textSnippet | CardMetaSlabMask.swatchCurve | CardMetaSlabMask.archiveDoc)
                }
            }
            cardMetaCandidatesScratch.append(r.item_idx)
        }
        guard !cardMetaCandidatesScratch.isEmpty, mask != 0 else {
            cardMetaCache.resetIfNeeded(rev: rev)
            return
        }
        cardMetaCache.collectMissing(
            from: cardMetaCandidatesScratch,
            rev: rev,
            into: &missingCardMetaIndicesScratch
        )
        guard !missingCardMetaIndicesScratch.isEmpty else { return }
        let fetched = lib.itemsCardMetaSlab(itemIndices: missingCardMetaIndicesScratch, fieldsMask: mask)
        cardMetaCache.storeBatch(indices: missingCardMetaIndicesScratch, values: fetched, rev: rev)
    }

    func formattedCaption(for itemIdx: UInt32, options: CanvasDisplayOptions, lib: TroveLibraryHandle) -> String? {
        guard options.captionHeight > 0 else { return nil }
        let mask: UInt64 = (options.showName ? 1 : 0)
            | (options.showDimensions ? 2 : 0)
            | (options.showFileSize ? 4 : 0)
        guard mask != 0 else { return nil }
        let key = (UInt64(itemIdx) << 8) | mask
        if let hit = captionCache.get(key) {
            return hit.isEmpty ? nil : hit
        }
        let built = lib.itemCaptionsSlab(
            itemIndices: [itemIdx],
            includeName: options.showName,
            includeDims: options.showDimensions,
            includeSize: options.showFileSize
        ).first ?? ""
        captionCache.set(key, value: built)
        return built.isEmpty ? nil : built
    }

    func formattedCaption(for rect: TroveCardRect, options: CanvasDisplayOptions, lib: TroveLibraryHandle) -> String? {
        formattedCaption(for: rect.item_idx, options: options, lib: lib)
    }

    func fastItemId(for itemIdx: UInt32, lib: TroveLibraryHandle) -> String? {
        if let hit = mainItemIdCache[itemIdx] {
            return hit
        }
        if let pipeline = mediaPipeline, let fast = pipeline.itemId(for: itemIdx, lib: lib) {
            mainItemIdCache[itemIdx] = fast
            return fast
        }
        guard let fetched = lib.itemId(itemIdx: itemIdx) else { return nil }
        mainItemIdCache[itemIdx] = fetched
        return fetched
    }

    @discardableResult
    func renderFrame(presentationTime: CFTimeInterval = CACurrentMediaTime(), synchronousPresent: Bool = false) -> Bool {
        guard let renderer,
              let pipeline = mediaPipeline,
              bounds.width >= 2.0,
              bounds.height >= 2.0
        else { return false }

        #if TROVE_VERIFY
        let wallNow = CACurrentMediaTime()
        let hadPrevTick = lastFrameTickTime > 0
        let dtMs = hadPrevTick ? (wallNow - lastFrameTickTime) * 1000.0 : 0.0
        let wasZoomingAtTick = (zoomSession != nil)
        let wasResizingAtTick = (resizeSession != nil)
        if hadPrevTick {
            liveFrameTelemetryHook?(dtMs, wasZoomingAtTick, wasResizingAtTick)
        }
        lastFrameTickTime = wallNow
        #endif

        let metalLayer = canvasView.metalLayer
        if metalLayer.device == nil {
            metalLayer.device = renderer.device
        }
        if metalLayer.maximumDrawableCount != 3 {
            metalLayer.maximumDrawableCount = 3
        }
        if metalLayer.drawableSize.width < 2 || metalLayer.drawableSize.height < 2 {
            updateDrawableSize()
        }

        // Step live reflow & animations BEFORE acquiring nextDrawable() so resize settle / presentsWithTransaction
        // is finalized and locked before `nextDrawable()` and NEVER mutated between `nextDrawable()` and `present`.
        var preAnimating = false
        if let st = appState, st.libHandle != nil {
            let opt = st.displayOptions
            if stepResizeReflow(st: st) {
                preAnimating = true
            }
            let animNow = (resizeSession != nil) ? CACurrentMediaTime() : presentationTime
            if stepInteractionAnimations(
                now: animNow,
                selected: st.selectedItemIndices,
                primary: st.primarySelectedIndex,
                layout: activeLayout,
                enableAnimations: opt.enableAnimations
            ) {
                preAnimating = true
            }
        }

        // Only present synchronously with CoreAnimation transaction during active `layout()` passes.
        // On async `onDisplayLink` frames (`synchronousPresent == false`), always reset `presentsWithTransaction = false`
        // BEFORE `nextDrawable()` so `cb.waitUntilScheduled(); drawable.present()` never stalls DisplayLink ticks.
        let useTx = synchronousPresent && (resizeSession != nil)
        if metalLayer.presentsWithTransaction != useTx {
            metalLayer.presentsWithTransaction = useTx
        }

        renderer.beginFrameWait()
        guard let drawable = metalLayer.nextDrawable() else {
            renderer.cancelFrameWait()
            return true
        }

        let pass = reusableRenderPass
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].clearColor = MetalWallRenderer.linearClearColor(isDark: isDarkAppearance)
        defer { pass.colorAttachments[0].texture = nil }

        guard let cb = renderer.commandQueue.makeCommandBuffer() else {
            renderer.cancelFrameWait()
            return true
        }

        let fSeq = renderer.nextFrameNumber()
        let ringSlot = renderer.activeRingSlot
        let doneSeq = renderer.completedFrameNumber
        let renderScale = max(1.0, metalLayer.contentsScale)
        let renderViewportSize = CGSize(
            width: CGFloat(drawable.texture.width) / renderScale,
            height: CGFloat(drawable.texture.height) / renderScale
        )
        let visW = bounds.width > 20.0 ? CGFloat(effectiveVisibleWidth) : bounds.width
        let visibleViewportSize = CGSize(width: visW, height: bounds.height)

        // Bind exact PSO bundle matching live drawable pixelFormat (`.rgba16Float` EDR vs `.bgra8Unorm_srgb` SDR)
        renderer.activeTargetPixelFormat = drawable.texture.pixelFormat
        renderer.activeEDRHeadroom = Float(currentScreenEDRHeadroom)
        renderer.enableHoverLift = (appState?.displayOptions.enableAnimations == true)
            && !cachedReduceMotion

        // Prepare GPU overlay text BEFORE blit phase so newly rasterized glyphs upload in THIS command buffer
        // with 0-frame lag (and preserve smooth gliding section headers during zoom/resize!).
        if let st = appState, let lib = st.libHandle {
            if let rs = resizeSession {
                prepareTransitionSectionHeadersBeforeBlit(
                    renderer: renderer,
                    layout: rs.currentLayout,
                    scrollY: rs.liveScrollY,
                    scaleY: 1.0,
                    anchorScreenY: 0.0,
                    anchorContentY: rs.liveScrollY,
                    viewportSize: visibleViewportSize,
                    scale: renderScale,
                    isDark: isDarkAppearance,
                    frameSeq: fSeq
                )
            } else if let zs = zoomSession,
                      let layIn = zs.layoutsByCols[zs.displayedCols],
                      let scrollIn = zs.scrollYByCols[zs.displayedCols]
            {
                let vwF = max(240.0, Float(visibleViewportSize.width))
                let vhF = Float(max(200.0, visibleViewportSize.height))
                let gx = Float(st.displayOptions.gapX)
                let targetUnitW = Self.targetVisualUnitSize(
                    forFloatCols: zs.renderedFloatCols,
                    in: zs.minCols...zs.maxCols,
                    vw: vwF,
                    gx: gx,
                    mode: st.layoutMode
                )
                let unitIn = max(1.0, Self.visualUnitSize(forCols: zs.displayedCols, vw: vwF, gx: gx, mode: st.layoutMode))
                let scaleIn = max(1.0, targetUnitW / unitIn)
                let (anchorContentY, anchorScreenY) = zoomLayerVerticalAnchor(
                    for: layIn,
                    scrollY: scrollIn,
                    focal: zs.anchor,
                    visVhF: vhF
                )
                prepareTransitionSectionHeadersBeforeBlit(
                    renderer: renderer,
                    layout: layIn,
                    scrollY: scrollIn,
                    scaleY: scaleIn,
                    anchorScreenY: anchorScreenY,
                    anchorContentY: anchorContentY,
                    viewportSize: visibleViewportSize,
                    scale: renderScale,
                    isDark: isDarkAppearance,
                    frameSeq: fSeq
                )
            } else if overlayChromeAlpha <= 0.01 || activeLayout == nil {
                renderer.beginOverlayChromeCollection()
            } else if let curLay = activeLayout {
                prepareNormalWallOverlaysBeforeBlit(
                    renderer: renderer,
                    layout: curLay,
                    scrollY64: currentScrollY64,
                    viewportSize: visibleViewportSize,
                    scale: renderScale,
                    options: st.displayOptions,
                    isDark: isDarkAppearance,
                    lib: lib,
                    frameSeq: fSeq
                )
            }
        } else {
            renderer.beginOverlayChromeCollection()
        }

        let skipHeavyBlits = useTx || (resizeSession != nil && (CACurrentMediaTime() - lastSyncLayoutRenderTime) < 0.05)
        renderer.configureL0Sampler(lodMaxClamp: pipeline.l0LodMaxClamp)
        pipeline.encodeFrameUploadsAndSync(
            commandBuffer: cb,
            ringSlot: ringSlot,
            currentFrame: fSeq,
            completedFrame: doneSeq,
            skipHeavyUploads: skipHeavyBlits
        )
        // Always flush tiny text-atlas uploads (only a few KB) so section headers stay crisp even during live resize
        textAtlas?.encodePendingUploads(
            commandBuffer: cb,
            ringSlot: ringSlot,
            completedFrame: doneSeq
        )

        guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else {
            renderer.signalFrameCompletion(commandBuffer: cb, frameNumber: fSeq)
            cb.commit()
            return true
        }
        renderer.signalFrameCompletion(commandBuffer: cb, frameNumber: fSeq)

        let wallAnimating = encodeWallPass(
            encoder: enc,
            renderer: renderer,
            pipeline: pipeline,
            renderViewportSize: renderViewportSize,
            visibleViewportSize: visibleViewportSize,
            scale: renderScale,
            nowT: presentationTime,
            ringSlot: ringSlot,
            updateSideEffects: true
        )

        enc.endEncoding()
        if useTx {
            cb.commit()
            cb.waitUntilScheduled()
            drawable.present()
        } else {
            cb.present(drawable)
            cb.commit()
        }
        return preAnimating || wallAnimating
    }

    private static let badgeExtCacheFlag: UInt64 = 0x80
    private static let starBadgeStrings: [String] = ["", "★", "★★", "★★★", "★★★★", "★★★★★"]
    private static let stackBadgeStrings: [String] = (0...32).map { "⧉ \($0)" }

    private static func extractUppercaseExt(fromPath path: String) -> String? {
        let fname = path.split(separator: "/").last ?? Substring(path)
        guard let dot = fname.lastIndex(of: "."), dot != fname.startIndex else { return nil }
        let ext = fname[fname.index(after: dot)...]
        guard !ext.isEmpty, ext.count <= 10 else { return nil }
        return ext.uppercased()
    }

    private func cachedUppercaseExt(for itemIdx: UInt32, lib: TroveLibraryHandle) -> String? {
        let key = (UInt64(itemIdx) << 8) | Self.badgeExtCacheFlag
        if let hit = captionCache.get(key) {
            return hit.isEmpty ? nil : hit
        }
        let resolved: String
        if let path = lib.originalPath(itemIdx: itemIdx),
           let ext = Self.extractUppercaseExt(fromPath: path)
        {
            resolved = ext
        } else if let ext = lib.itemBrief(itemIdx: itemIdx)?.ext
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased(),
            !ext.isEmpty
        {
            resolved = ext
        } else {
            resolved = ""
        }
        captionCache.set(key, value: resolved)
        return resolved.isEmpty ? nil : resolved
    }

    static func cardBadgeText(for r: TroveCardRect, ext: String? = nil) -> String? {
        if (r.flags & 1) != 0 { return TroveL10n.t("wall.badge.missing", fallback: "缺失") }
        if r.media_kind == MediaKind.video.rawValue {
            if r.duration > 0.5 { return "▶ \(TroveFormat.duration(Double(r.duration)))" }
            return "VIDEO"
        }
        if (r.flags & 2) != 0 { return "GIF" }
        let normalizedExt = ext?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let validExt = (normalizedExt?.isEmpty == false) ? normalizedExt : nil
        if r.media_kind == MediaKind.raw.rawValue { return validExt ?? "RAW" }
        if r.media_kind == MediaKind.design.rawValue { return validExt ?? "DESIGN" }
        if r.media_kind == MediaKind.audio.rawValue { return validExt ?? "AUDIO" }
        if r.media_kind == MediaKind.font.rawValue { return validExt ?? "FONT" }
        if r.media_kind == MediaKind.doc.rawValue { return validExt ?? "DOC" }
        return nil
    }

    func probeAnimatedAsyncIfNeeded(
        itemIdx: UInt32,
        lib: TroveLibraryHandle,
        triggerHoverItemId: String? = nil
    ) {
        guard animatedProbeCache[itemIdx] == nil, animatedProbeInFlight.insert(itemIdx).inserted else { return }
        guard let path = lib.originalPath(itemIdx: itemIdx),
              !path.isEmpty,
              !ICloudPlatformService.isDataless(path: path)
        else {
            animatedProbeInFlight.remove(itemIdx)
            animatedProbeCache[itemIdx] = false
            return
        }
        let revSnapshot = lastRenderedRev
        DispatchQueue.global(qos: .utility).async { [weak self] in
            // Ultra-fast 64-byte header sniff first: static JPEGs return nil in ~0.02 ms without opening CGImageSource.
            let sniffBadge = MediaImageDecoder.sniffActualContainerBadge(atPath: path)
            let isAnim = (sniffBadge != nil) && (MediaImageDecoder.imageFrameCount(atPath: path) > 1)
            DispatchQueue.main.async {
                guard let self, self.lastRenderedRev == revSnapshot else { return }
                self.animatedProbeInFlight.remove(itemIdx)
                if self.animatedProbeCache.count > 8192 {
                    self.animatedProbeCache.removeAll(keepingCapacity: true)
                    self.animatedBadgeCache.removeAll(keepingCapacity: true)
                }
                self.animatedProbeCache[itemIdx] = isAnim
                if isAnim, let badge = sniffBadge {
                    self.animatedBadgeCache[itemIdx] = badge
                }
                if isAnim,
                   let iid = triggerHoverItemId,
                   self.hoveredIdx == itemIdx,
                   self.hoveredAnimItemIdx != itemIdx
                {
                    self.hoveredAnimItemIdx = itemIdx
                    self.skimCache?.noteAnimatedImageHover(itemId: iid, originalPathProvider: { lib.originalPath(itemIdx: itemIdx) })
                }
                self.requestRender()
            }
        }
    }

    private func resolvedCardBadgeText(for r: TroveCardRectV4, lib: TroveLibraryHandle) -> String? {
        if (r.flags & 1) != 0 { return TroveL10n.t("wall.badge.missing", fallback: "缺失") }
        let isHDR = (r.media_flags & TroveMediaFlags.hdr) != 0
        if r.media_kind == MediaKind.video.rawValue {
            return r.duration > 0.5 ? "▶ \(TroveFormat.duration(Double(r.duration)))" : "VIDEO"
        }
        // O(1) zero-FFI extension resolution via Rust `ext_code` table (only falls back on legacy V3 where ext_code==0)
        let ext = TroveExtCodeTable.uppercasedExt(for: r.ext_code)
            ?? (r.ext_code == 0 ? cachedUppercaseExt(for: r.item_idx, lib: lib) : nil)

        // True multi-frame animation detection from Rust `MEDIA_FLAG_ANIMATED` (static WebP never gets false "GIF"!)
        if (r.media_flags & TroveMediaFlags.animated) != 0 {
            if let realBadge = animatedBadgeCache[r.item_idx] { return realBadge }
            if ext == "PNG" || ext == "APNG" { return "APNG" }
            if ext == "WEBP" { return "WEBP" }
            if ext == "AVIF" { return "AVIF" }
            if ext == "GIF" || ext == "HEICS" { return ext }
            // Disguised extension (e.g. animated WebP saved as `.jpg`/`.jpeg`/`.jfif`): sniff true container badge once.
            probeAnimatedAsyncIfNeeded(itemIdx: r.item_idx, lib: lib)
            return "WEBP"
        }
        if let confirmedAnim = animatedProbeCache[r.item_idx] {
            if confirmedAnim {
                if let realBadge = animatedBadgeCache[r.item_idx] { return realBadge }
                return ext == "PNG" ? "APNG" : (ext ?? "ANIM")
            }
            if (r.flags & 2) != 0 {
                return isHDR ? "HDR" : nil
            }
        }
        if (r.flags & 2) != 0 {
            if ext == "GIF" {
                return "GIF"
            }
            if r.ext_code == 0 {
                probeAnimatedAsyncIfNeeded(itemIdx: r.item_idx, lib: lib)
            }
            return isHDR ? "HDR" : nil
        }

        if (r.media_flags & TroveMediaFlags.raw) != 0 || r.media_kind == MediaKind.raw.rawValue {
            let tag = ext ?? "RAW"
            return isHDR ? "\(tag) · HDR" : tag
        }
        switch r.media_kind {
        case MediaKind.design.rawValue:
            return ext ?? "DESIGN"
        case MediaKind.audio.rawValue:
            return ext ?? "AUDIO"
        case MediaKind.font.rawValue:
            return ext ?? "FONT"
        case MediaKind.doc.rawValue:
            return ext ?? "DOC"
        case MediaKind.model3d.rawValue:
            return ext ?? "3D"
        default:
            if r.isVirtual {
                switch r.cardGrammar {
                case .typoText: return "PROMPT"
                case .codeSnippet: return "CODE"
                case .swatchAtom: return "SWATCH"
                case .archiveContainer: return "WEB"
                default: break
                }
            }
            return isHDR ? "HDR" : nil
        }
    }

    /// Emits already-shaped glyph quads with zero redundant `textAtlas.shapedQuads` calls.
    @inline(__always)
    private func emitShapedQuads(
        _ shaped: ShapedTextQuads,
        originX: Float,
        originY: Float,
        color: SIMD4<Float>,
        clipTop: Float,
        clipBottom: Float,
        renderer: MetalWallRenderer
    ) {
        for q in shaped.quads {
            let qColor = q.isColor ? SIMD4<Float>(1.0, 1.0, 1.0, color.w) : color
            renderer.appendOverlayText(
                OverlayTextInstance(
                    rect: SIMD4<Float>(
                        originX + Float(q.offsetPt.x),
                        originY + Float(q.offsetPt.y),
                        Float(q.sizePt.width),
                        Float(q.sizePt.height)
                    ),
                    uvRect: q.uvRect,
                    color: qColor,
                    params: SIMD4<Float>(clipTop, clipBottom, q.isColor ? 1.0 : 0.0, 0.0)
                )
            )
        }
    }

    /// Emits a rounded overlay pill shape together with its pre-shaped glyph quads (single shape pass).
    @inline(__always)
    private func emitBadgePill(
        _ shaped: ShapedTextQuads,
        rect: SIMD4<Float>,
        fillColor: SIMD4<Float>,
        strokeColor: SIMD4<Float>,
        cornerRadius: Float = 5.5,
        strokeWidth: Float = 0.0,
        textColor: SIMD4<Float>,
        centerHorizontally: Bool = true,
        leftPadding: Float = 5.0,
        clipTop: Float,
        clipBottom: Float,
        renderer: MetalWallRenderer
    ) {
        renderer.appendOverlayShape(
            OverlayShapeInstance(
                rect: rect,
                fillColor: fillColor,
                strokeColor: strokeColor,
                params: SIMD4<Float>(cornerRadius, strokeWidth, 0.0, clipTop)
            )
        )
        let textX = centerHorizontally
            ? (rect.x + (rect.z - Float(shaped.totalSizePt.width)) * 0.5)
            : (rect.x + leftPadding)
        let textY = rect.y + (rect.w - Float(shaped.totalSizePt.height)) * 0.5
        emitShapedQuads(
            shaped,
            originX: textX,
            originY: textY,
            color: textColor,
            clipTop: clipTop,
            clipBottom: clipBottom,
            renderer: renderer
        )
    }

    /// Emits positioned glyph-level `OverlayTextInstance` quads (supporting R8 grayscale + RGBA8 color Emoji/symbols).
    @discardableResult
    private func emitGlyphText(
        renderer: MetalWallRenderer,
        textAtlas: WallGpuTextAtlas,
        text: String,
        fontKind: TextFontKind,
        originX: Float,
        originY: Float,
        maxWidthPt: CGFloat,
        scale: CGFloat,
        maxLines: Int = 1,
        centered: Bool = false,
        color: SIMD4<Float>,
        clipTop: Float,
        clipBottom: Float,
        frameSeq: UInt64
    ) -> CGSize? {
        guard let shaped = textAtlas.shapedQuads(
            text: text,
            fontKind: fontKind,
            maxWidthPt: maxWidthPt,
            scale: scale,
            maxLines: maxLines,
            centered: centered,
            currentFrame: frameSeq
        ) else { return nil }
        emitShapedQuads(
            shaped,
            originX: originX,
            originY: originY,
            color: color,
            clipTop: clipTop,
            clipBottom: clipBottom,
            renderer: renderer
        )
        return shaped.totalSizePt
    }

    /// Shared single-shape section header renderer used by both normal wall overlays and zoom/resize transitions.
    private func emitSectionHeaders(
        renderer: MetalWallRenderer,
        textAtlas: WallGpuTextAtlas,
        sections: [LayoutSectionHeader],
        viewportSize: CGSize,
        scale: CGFloat,
        isDark: Bool,
        frameSeq fSeq: UInt64,
        hoverKey: String?,
        sectionY: (LayoutSectionHeader) -> Float
    ) {
        let vw = Float(max(1.0, viewportSize.width))
        let vh = Float(max(1.0, viewportSize.height))
        let clipTop = Float(topContentInset)
        let zeroCol = SIMD4<Float>(0, 0, 0, 0)
        let lineCol = isDark ? SIMD4<Float>(1, 1, 1, 0.10) : SIMD4<Float>(0, 0, 0, 0.08)
        let hoverPillCol = isDark ? SIMD4<Float>(1, 1, 1, 0.075) : SIMD4<Float>(0, 0, 0, 0.055)
        let titleCol = isDark ? SIMD4<Float>(0.95, 0.95, 0.97, 0.94) : SIMD4<Float>(0.015, 0.015, 0.02, 0.92)
        let subCol = isDark ? SIMD4<Float>(0.55, 0.56, 0.58, 0.78) : SIMD4<Float>(0.15, 0.16, 0.18, 0.78)
        let width = max(120.0, vw - 32.0)
        let titleMaxW = CGFloat(max(60.0, width - 108.0))

        for s in sections {
            let secY = sectionY(s)
            if secY + s.h < -8 || secY > vh + 40 { continue }
            if let hoverKey, hoverKey == s.key {
                renderer.appendOverlayShape(
                    OverlayShapeInstance(
                        rect: SIMD4<Float>(10.0, secY + 2.0, max(132.0, vw - 20.0), max(16.0, s.h - 5.0)),
                        fillColor: hoverPillCol,
                        strokeColor: zeroCol,
                        params: SIMD4<Float>(8.0, 0.0, 0.0, clipTop)
                    )
                )
            }
            renderer.appendOverlayShape(
                OverlayShapeInstance(
                    rect: SIMD4<Float>(16.0, secY + s.h - 1.0, width, 1.0),
                    fillColor: lineCol,
                    strokeColor: zeroCol,
                    params: SIMD4<Float>(0.0, 0.0, 3.0, clipTop)
                )
            )
            let chev = s.collapsed ? "▶" : "▼"
            if let shapedC = textAtlas.shapedQuads(text: chev, fontKind: .sectionChevron, maxWidthPt: 16, scale: scale, currentFrame: fSeq) {
                emitShapedQuads(shapedC, originX: 18.0, originY: secY + (s.h - Float(shapedC.totalSizePt.height)) * 0.5, color: subCol, clipTop: clipTop, clipBottom: vh, renderer: renderer)
            }
            if let shapedT = textAtlas.shapedQuads(text: s.label, fontKind: .sectionTitle, maxWidthPt: titleMaxW, scale: scale, currentFrame: fSeq) {
                emitShapedQuads(shapedT, originX: 38.0, originY: secY + (s.h - Float(shapedT.totalSizePt.height)) * 0.5, color: titleCol, clipTop: clipTop, clipBottom: vh, renderer: renderer)
            }
            let cntStr = TroveL10n.f("wall.section.item_count", fallback: "%d 项", s.itemCount)
            if let shapedCnt = textAtlas.shapedQuads(text: cntStr, fontKind: .sectionCount, maxWidthPt: 76, scale: scale, currentFrame: fSeq) {
                let cx = vw - 16.0 - Float(shapedCnt.totalSizePt.width)
                emitShapedQuads(shapedCnt, originX: cx, originY: secY + (s.h - Float(shapedCnt.totalSizePt.height)) * 0.5, color: subCol, clipTop: clipTop, clipBottom: vh, renderer: renderer)
            }
        }
    }

    /// Preserves smooth, transformed section headers during active Zoom / Resize sessions.
    func prepareTransitionSectionHeadersBeforeBlit(
        renderer: MetalWallRenderer,
        layout: TroveLayoutHandle,
        scrollY sy: Float,
        scaleY: Float,
        anchorScreenY: Float,
        anchorContentY: Float,
        viewportSize: CGSize,
        scale: CGFloat,
        isDark: Bool,
        frameSeq: UInt64
    ) {
        let sections = layout.sections
        guard !sections.isEmpty, let textAtlas else {
            renderer.beginOverlayChromeCollection()
            return
        }
        let useScale = abs(scaleY - 1.0) > 0.001
        let emitPass = {
            renderer.beginOverlayChromeCollection()
            self.emitSectionHeaders(
                renderer: renderer,
                textAtlas: textAtlas,
                sections: sections,
                viewportSize: viewportSize,
                scale: scale,
                isDark: isDark,
                frameSeq: frameSeq,
                hoverKey: nil
            ) { s in
                useScale ? (anchorScreenY + (s.y - anchorContentY) * scaleY) : (s.y - sy)
            }
        }
        textAtlas.beginCollectPass()
        emitPass()
        if textAtlas.didRotateDuringCollect {
            textAtlas.beginCollectPass()
            emitPass()
        }
    }

    /// Collects visible overlay items and rasterizes all text into `WallGpuTextAtlas` BEFORE the blit pass.
    /// Batch-fetches uncached viewport captions in ONE C-ABI `trove_items_captions_slab` call.
    /// If the atlas rotates mid-pass, retries once on the fresh epoch so 100% of UVs match the bound texture.
    func prepareNormalWallOverlaysBeforeBlit(
        renderer: MetalWallRenderer,
        layout: TroveLayoutHandle,
        scrollY64 sy64: Double,
        viewportSize: CGSize,
        scale: CGFloat,
        options opt: CanvasDisplayOptions,
        isDark: Bool,
        lib: TroveLibraryHandle,
        frameSeq: UInt64
    ) {
        overlayItemsScratch.removeAll(keepingCapacity: true)
        let vh = Float(max(1.0, viewportSize.height))
        let hasOverrides = !rectOverridesScratch.isEmpty
        layout.forEachVisibleRectV4(minY: sy64 - 140.0, maxY: sy64 + Double(vh) + 140.0, stamp: &dedupStamp, stampGen: &stampGen) { _, r in
            guard overlayItemsScratch.count < 1024 else { return }
            let ov = hasOverrides ? rectOverridesScratch[r.item_idx] : nil
            let cx = ov?.x ?? r.x
            let cy64 = ov.map { Double($0.y) } ?? r.y
            let cw = ov?.z ?? r.w
            let ch = ov?.w ?? r.h
            guard cw >= 52.0 && ch >= 42.0 else { return }
            let screenY = Float(cy64 - sy64)
            guard screenY + ch >= -24.0 && screenY <= vh + 24.0 else { return }
            overlayItemsScratch.append((r, cx, screenY, cw, ch))
        }

        prefetchVisibleCaptionsSlab(options: opt, lib: lib)
        prefetchVisibleCardMetaSlab(lib: lib)

        textAtlas?.beginCollectPass()
        populateOverlayChrome(
            renderer: renderer,
            layout: layout,
            scrollY64: sy64,
            viewportSize: viewportSize,
            scale: scale,
            options: opt,
            isDark: isDark,
            lib: lib,
            frameSeq: frameSeq
        )
        if textAtlas?.didRotateDuringCollect == true {
            textAtlas?.beginCollectPass()
            populateOverlayChrome(
                renderer: renderer,
                layout: layout,
                scrollY64: sy64,
                viewportSize: viewportSize,
                scale: scale,
                options: opt,
                isDark: isDark,
                lib: lib,
                frameSeq: frameSeq
            )
        }
    }

    func prepareNormalWallOverlaysBeforeBlit(
        renderer: MetalWallRenderer,
        layout: TroveLayoutHandle,
        scrollY sy: Float,
        viewportSize: CGSize,
        scale: CGFloat,
        options opt: CanvasDisplayOptions,
        isDark: Bool,
        lib: TroveLibraryHandle,
        frameSeq: UInt64
    ) {
        prepareNormalWallOverlaysBeforeBlit(
            renderer: renderer,
            layout: layout,
            scrollY64: Double(sy),
            viewportSize: viewportSize,
            scale: scale,
            options: opt,
            isDark: isDark,
            lib: lib,
            frameSeq: frameSeq
        )
    }

    private func populateOverlayChrome(
        renderer: MetalWallRenderer,
        layout: TroveLayoutHandle?,
        scrollY64 sy64: Double,
        viewportSize: CGSize,
        scale: CGFloat,
        options opt: CanvasDisplayOptions,
        isDark: Bool,
        lib: TroveLibraryHandle,
        frameSeq fSeq: UInt64
    ) {
        renderer.beginOverlayChromeCollection()
        guard let textAtlas else { return }

        let vh = Float(max(1.0, viewportSize.height))
        let clipTop = Float(topContentInset)

        let pillBg = SIMD4<Float>(0.02, 0.02, 0.025, 0.66)
        let stackBorder = SIMD4<Float>(1.0, 1.0, 1.0, 0.28)
        let zeroCol = SIMD4<Float>(0, 0, 0, 0)
        let whiteText = SIMD4<Float>(0.98, 0.98, 0.98, 1.0)
        let goldText = SIMD4<Float>(
            MetalWallRenderer.srgbToLinear(1.0),
            MetalWallRenderer.srgbToLinear(0.80),
            MetalWallRenderer.srgbToLinear(0.16),
            1.0
        )
        let capCol = isDark ? SIMD4<Float>(0.90, 0.90, 0.92, 0.90) : SIMD4<Float>(0.02, 0.02, 0.03, 0.88)

        // Section headers
        if let sections = layout?.sections, !sections.isEmpty {
            emitSectionHeaders(
                renderer: renderer,
                textAtlas: textAtlas,
                sections: sections,
                viewportSize: viewportSize,
                scale: scale,
                isDark: isDark,
                frameSeq: fSeq,
                hoverKey: hoveredSectionKey
            ) { s in
                Float(s.y64 - sy64)
            }
        }

        // Card overlays (GPU 28pt soft top fade smoothly dissolves elements into titlebar)
        let curLibRev = lib.rev
        let compoundBg = SIMD4<Float>(
            MetalWallRenderer.srgbToLinear(0.11),
            MetalWallRenderer.srgbToLinear(0.16),
            MetalWallRenderer.srgbToLinear(0.28),
            0.84
        )
        let compoundBorder = SIMD4<Float>(
            MetalWallRenderer.srgbToLinear(0.55),
            MetalWallRenderer.srgbToLinear(0.75),
            MetalWallRenderer.srgbToLinear(1.0),
            0.42
        )
        let cardTitleCol = isDark ? SIMD4<Float>(0.94, 0.94, 0.96, 0.96) : SIMD4<Float>(0.02, 0.02, 0.03, 0.94)
        let cardBodyCol = isDark ? SIMD4<Float>(0.76, 0.78, 0.82, 0.86) : SIMD4<Float>(0.10, 0.12, 0.16, 0.84)
        let cardMetaCol = isDark ? SIMD4<Float>(0.52, 0.56, 0.64, 0.82) : SIMD4<Float>(0.24, 0.28, 0.34, 0.80)
        // O(1) short-circuit on local libraries: 0 dictionary lookups or itemId probes when not an active iCloud badge pass.
        let cloudResidencyMap: [String: CloudItemResidency]? = {
            guard let st = appState,
                  st.isICloudLibrary,
                  opt.showCloudBadge,
                  !st.cloudItemResidencyById.isEmpty
            else { return nil }
            return st.cloudItemResidencyById
        }()
        let audioHoverVis = AudioHoverPreviewController.shared.visualState
        let isVideoLens = (appState?.lensState.resolvedLens == .videoWall)
        let isVideoFilmstripMode = isVideoLens && (appState?.videoLensState.displayMode == .filmstrip)
        let selectedSet = appState?.selectedItemIndices
        let isMultiSelect = (selectedSet?.count ?? 0) >= 2
        let primarySelIdx = appState?.primarySelectedIndex
        let winActive = (window == nil) ? true : (window!.isKeyWindow && NSApp.isActive)
        let highContrast = cachedIncreaseContrast

        cardMetaCache.withReadAccess(rev: curLibRev) { lookupCardMeta in
        for item in overlayItemsScratch {
            let r = item.rect
            let x = item.screenX
            let y = item.screenY
            let w = item.width
            let h = item.height
            if y + h < -24.0 || y > vh + 24.0 { continue }

            let grammar = r.cardGrammar
            let isVideoCard = (r.media_kind == MediaKind.video.rawValue || r.assetDomain == .motionVideo)
            let isAudioCard = (grammar == .audioWaveform || r.media_kind == MediaKind.audio.rawValue)
            let effectiveGrammar: CardGrammar = (grammar == .visualCanvas && isAudioCard) ? .audioWaveform : grammar
            let cardMeta: WallCardMeta? = (r.isCompound || r.isVirtual || effectiveGrammar != .visualCanvas || isVideoCard)
                ? lookupCardMeta(r.item_idx)
                : nil
            let activeAudioHover = (isAudioCard && audioHoverVis?.itemIdx == Int(r.item_idx)) ? audioHoverVis : nil
            let hasStarBadgeVisible = opt.showStarBadge && r.star > 0 && w >= 60 && h >= 42

            // Heterogeneous Hero card interior grammar (TypoText / Code / Swatch / Easing Curve / Audio Micro-Bars)
            if w >= 84.0 && h >= 68.0 {
                let padX: Float = 10.0
                let innerW = max(24.0, w - padX * 2.0)
                let contentTop = y + 28.0
                let contentBottom = y + h - 10.0

                switch effectiveGrammar {
                case .typoText, .codeSnippet:
                    if r.has_thumb == 0 || r.isVirtual {
                        let isCode = (grammar == .codeSnippet)
                        if let ex = cardMeta?.excerpt, !ex.isEmpty {
                            let availH = contentBottom - contentTop - 16.0
                            let bodyLines = availH >= 54.0 ? 4 : (availH >= 36.0 ? 3 : 2)
                            _ = emitGlyphText(
                                renderer: renderer,
                                textAtlas: textAtlas,
                                text: ex,
                                fontKind: isCode ? .cardMono : .cardBody,
                                originX: x + padX,
                                originY: contentTop,
                                maxWidthPt: CGFloat(innerW),
                                scale: scale,
                                maxLines: bodyLines,
                                color: cardBodyCol,
                                clipTop: clipTop,
                                clipBottom: min(vh, contentBottom - 12.0),
                                frameSeq: fSeq
                            )
                        }
                        var metaParts: [String] = []
                        if let lang = cardMeta?.codeLang, !lang.isEmpty {
                            metaParts.append(lang.uppercased())
                        }
                        if let vc = cardMeta?.variableCount, vc > 0 {
                            metaParts.append("{{\(vc)}} vars")
                        }
                        if !metaParts.isEmpty {
                            let metaStr = metaParts.joined(separator: " · ")
                            _ = emitGlyphText(
                                renderer: renderer,
                                textAtlas: textAtlas,
                                text: metaStr,
                                fontKind: .cardMeta,
                                originX: x + padX,
                                originY: y + h - 19.0,
                                maxWidthPt: CGFloat(innerW),
                                scale: scale,
                                maxLines: 1,
                                color: cardMetaCol,
                                clipTop: clipTop,
                                clipBottom: vh,
                                frameSeq: fSeq
                            )
                        }
                    }

                case .swatchAtom:
                    if let curve = cardMeta?.curve, curve.count == 4 {
                        // Analytic cubic-bezier curve SDF (`shapeKind = 5`), animated at 120Hz via card `hoverT`
                        let hovT = hoverAnim[r.item_idx] ?? (hoveredIdx == r.item_idx ? 1.0 : 0.0)
                        let curveY = contentTop
                        let curveH = max(24.0, contentBottom - curveY)
                        renderer.appendOverlayShape(
                            OverlayShapeInstance(
                                rect: SIMD4<Float>(x + padX, curveY, innerW, curveH),
                                fillColor: SIMD4<Float>(curve[0], curve[1], curve[2], curve[3]),
                                strokeColor: SIMD4<Float>(cachedAccentLinear.x, cachedAccentLinear.y, cachedAccentLinear.z, 0.96),
                                params: SIMD4<Float>(6.0, hovT, 5.0, clipTop)
                            )
                        )
                    } else if let swatches = cardMeta?.swatches, !swatches.isEmpty {
                        let count = min(6, swatches.count)
                        let bandTop = contentTop + 2.0
                        let bandH = max(20.0, contentBottom - bandTop - 4.0)
                        let gap: Float = count > 1 ? 3.0 : 0.0
                        let bandW = max(6.0, (innerW - gap * Float(count - 1)) / Float(count))
                        for i in 0..<count {
                            let c = swatches[i]
                            let lin = SIMD4<Float>(
                                MetalWallRenderer.srgbToLinear(c.x),
                                MetalWallRenderer.srgbToLinear(c.y),
                                MetalWallRenderer.srgbToLinear(c.z),
                                0.98
                            )
                            let bx = x + padX + Float(i) * (bandW + gap)
                            renderer.appendOverlayShape(
                                OverlayShapeInstance(
                                    rect: SIMD4<Float>(bx, bandTop, bandW, bandH),
                                    fillColor: lin,
                                    strokeColor: zeroCol,
                                    params: SIMD4<Float>(5.0, 0.0, 0.0, clipTop)
                                )
                            )
                        }
                    }

                case .audioWaveform:
                    if let vis = activeAudioHover {
                        // Interactive 120Hz Audio Hover-to-Listen & Hover-Scrubbing GPU ribbon
                        let ribbonH = min(44.0, max(26.0, h * 0.34))
                        let ribbonX = x + 6.0
                        let ribbonW = max(24.0, w - 12.0)
                        let ribbonY = max(y + 24.0, y + h - ribbonH - 11.0)
                        renderer.appendOverlayShape(
                            OverlayShapeInstance(
                                rect: SIMD4<Float>(ribbonX, ribbonY, ribbonW, ribbonH),
                                fillColor: SIMD4<Float>(0.015, 0.018, 0.025, 0.80),
                                strokeColor: SIMD4<Float>(1.0, 1.0, 1.0, 0.16),
                                params: SIMD4<Float>(7.0, 0.65, 0.0, clipTop)
                            )
                        )

                        let wavePadX: Float = 7.0
                        let waveX = ribbonX + wavePadX
                        let waveW = max(12.0, ribbonW - wavePadX * 2.0)
                        let waveMaxH = max(12.0, ribbonH - 10.0)
                        let waveCenterY = ribbonY + ribbonH * 0.5
                        let barCount = max(16, min(36, Int(waveW / 4.2)))
                        let barGap: Float = 1.5
                        let barW = max(1.5, (waveW - barGap * Float(barCount - 1)) / Float(barCount))

                        let memPeaks = AudioWaveformStore.shared.cachedMemoryPeaks(for: vis.itemId)
                        let slabPeaks = cardMeta?.audioPeaks
                        let prog = max(0.0, min(1.0, vis.progress))
                        let playedCol = SIMD4<Float>(cachedAccentLinear.x, cachedAccentLinear.y, cachedAccentLinear.z, 0.96)
                        let unplayedCol = SIMD4<Float>(0.92, 0.94, 0.98, 0.34)

                        for b in 0..<barCount {
                            let frac = (Float(b) + 0.5) / Float(barCount)
                            let amp: Float
                            if let mp = memPeaks, !mp.isEmpty {
                                let idx = min(mp.count - 1, Int(frac * Float(mp.count)))
                                amp = max(0.10, min(1.0, mp[idx]))
                            } else if let sp = slabPeaks, !sp.isEmpty {
                                let idx = min(sp.count - 1, Int(frac * Float(sp.count)))
                                amp = max(0.10, Float(sp[idx]) / 255.0)
                            } else {
                                // Smooth deterministic silhouette while waveform peaks warm up asynchronously
                                amp = 0.25 + 0.45 * abs(sinf(Float(b) * 0.55 + 0.7))
                            }
                            let bh = max(3.0, waveMaxH * amp)
                            let bx = waveX + Float(b) * (barW + barGap)
                            renderer.appendOverlayShape(
                                OverlayShapeInstance(
                                    rect: SIMD4<Float>(bx, waveCenterY - bh * 0.5, barW, bh),
                                    fillColor: (frac <= prog) ? playedCol : unplayedCol,
                                    strokeColor: zeroCol,
                                    params: SIMD4<Float>(1.0, 0.0, 0.0, clipTop)
                                )
                            )
                        }

                        // Scrub ghost hairline (when pointer scrubs ahead/behind live playhead)
                        if let scrubFrac = vis.scrubFraction {
                            let sx = waveX + waveW * max(0.0, min(1.0, scrubFrac))
                            renderer.appendOverlayShape(
                                OverlayShapeInstance(
                                    rect: SIMD4<Float>(sx - 0.5, ribbonY + 3.0, 1.0, ribbonH - 6.0),
                                    fillColor: SIMD4<Float>(1.0, 1.0, 1.0, 0.65),
                                    strokeColor: zeroCol,
                                    params: SIMD4<Float>(0.5, 0.0, 0.0, clipTop)
                                )
                            )
                        }

                        // 2pt glowing white playhead needle
                        let phX = waveX + waveW * prog
                        renderer.appendOverlayShape(
                            OverlayShapeInstance(
                                rect: SIMD4<Float>(phX - 1.0, ribbonY + 2.5, 2.0, ribbonH - 5.0),
                                fillColor: SIMD4<Float>(1.0, 1.0, 1.0, 0.98),
                                strokeColor: zeroCol,
                                params: SIMD4<Float>(1.0, 0.0, 0.0, clipTop)
                            )
                        )

                        // Compact status / timecode pill above ribbon (`🔊 0:14 / 1:32` or unavailable reason)
                        let statusText: String = {
                            if let reason = vis.unavailableReason, !reason.isEmpty {
                                return reason
                            }
                            let dur = vis.durationSeconds > 0.05 ? vis.durationSeconds : Double(r.duration)
                            let prefix = vis.isPlaying ? "🔊 " : ""
                            if dur > 0.05 {
                                return "\(prefix)\(TroveFormat.duration(vis.currentSeconds)) / \(TroveFormat.duration(dur))"
                            }
                            return "\(prefix)\(TroveFormat.duration(vis.currentSeconds))"
                        }()
                        if let shaped = textAtlas.shapedQuads(text: statusText, fontKind: .badgePill, maxWidthPt: CGFloat(max(32.0, w - 16.0)), scale: scale, currentFrame: fSeq) {
                            let pw = min(w - 14.0, Float(shaped.totalSizePt.width) + 10.0)
                            let ph: Float = 17.0
                            let px = max(x + 7.0, min(x + w - pw - 7.0, phX - pw * 0.5))
                            let py = max(y + 26.0, ribbonY - ph - 3.5)
                            emitBadgePill(
                                shaped,
                                rect: SIMD4<Float>(px, py, pw, ph),
                                fillColor: SIMD4<Float>(0.015, 0.018, 0.024, 0.84),
                                strokeColor: SIMD4<Float>(1.0, 1.0, 1.0, 0.22),
                                strokeWidth: 0.65,
                                textColor: whiteText,
                                clipTop: clipTop,
                                clipBottom: vh,
                                renderer: renderer
                            )
                        }
                    } else {
                        // P1-2 fix: At rest, ONLY draw fallback overlay bars when the card lacks a baked thumbnail/waveform cover!
                        if r.has_thumb == 0, let peaks = cardMeta?.audioPeaks, !peaks.isEmpty {
                            let barCount = min(32, peaks.count)
                            let step = max(1, peaks.count / barCount)
                            let barGap: Float = 1.5
                            let barW = max(1.5, (innerW - barGap * Float(barCount - 1)) / Float(barCount))
                            let waveMaxH = min(32.0, max(14.0, h * 0.30))
                            let waveBaseY = y + h - (hasStarBadgeVisible ? 38.0 : 24.0)
                            let barCol = SIMD4<Float>(cachedAccentLinear.x, cachedAccentLinear.y, cachedAccentLinear.z, 0.82)
                            for b in 0..<barCount {
                                let pk = Float(peaks[min(peaks.count - 1, b * step)]) / 255.0
                                let bh = max(2.5, waveMaxH * pk)
                                let bx = x + padX + Float(b) * (barW + barGap)
                                renderer.appendOverlayShape(
                                    OverlayShapeInstance(
                                        rect: SIMD4<Float>(bx, waveBaseY - bh, barW, bh),
                                        fillColor: barCol,
                                        strokeColor: zeroCol,
                                        params: SIMD4<Float>(1.0, 0.0, 0.0, clipTop)
                                    )
                                )
                            }
                        }
                        if let bpm = cardMeta?.audioBpm, bpm > 0 {
                            let keyPart = (cardMeta?.audioKey).map { " · \($0)" } ?? ""
                            let txt = "\(Int(bpm.rounded())) BPM\(keyPart)"
                            // P1-2 fix: Shift BPM·Key cleanly above star badge when stars occupy bottom-left!
                            let bpmY: Float = hasStarBadgeVisible ? (y + h - 38.0) : (y + h - 18.0)
                            if bpmY >= y + 26.0 {
                                _ = emitGlyphText(
                                    renderer: renderer,
                                    textAtlas: textAtlas,
                                    text: txt,
                                    fontKind: .cardMeta,
                                    originX: x + padX,
                                    originY: bpmY,
                                    maxWidthPt: CGFloat(innerW),
                                    scale: scale,
                                    maxLines: 1,
                                    color: cardMetaCol,
                                    clipTop: clipTop,
                                    clipBottom: vh,
                                    frameSeq: fSeq
                                )
                            }
                        }
                    }

                case .fontSpecimen:
                    if let fam = cardMeta?.fontFamily, !fam.isEmpty, r.has_thumb == 0 {
                        _ = emitGlyphText(
                            renderer: renderer,
                            textAtlas: textAtlas,
                            text: fam,
                            fontKind: .cardTitle,
                            originX: x + padX,
                            originY: contentTop,
                            maxWidthPt: CGFloat(innerW),
                            scale: scale,
                            maxLines: 2,
                            color: cardTitleCol,
                            clipTop: clipTop,
                            clipBottom: min(vh, contentBottom),
                            frameSeq: fSeq
                        )
                    }

                case .archiveContainer:
                    if let sub = cardMeta?.subtitle, !sub.isEmpty, r.has_thumb == 0 {
                        _ = emitGlyphText(
                            renderer: renderer,
                            textAtlas: textAtlas,
                            text: sub,
                            fontKind: .cardBody,
                            originX: x + padX,
                            originY: contentTop,
                            maxWidthPt: CGFloat(innerW),
                            scale: scale,
                            maxLines: 2,
                            color: cardBodyCol,
                            clipTop: clipTop,
                            clipBottom: min(vh, contentBottom),
                            frameSeq: fSeq
                        )
                    }

                case .visualCanvas, .lutFilter:
                    break
                }
            }

            let hasTriageDot = opt.showTriageBadge && r.triage_flag > 0 && w >= 52 && h >= 42
            if hasTriageDot {
                let kind: Float = (r.triage_flag == 1) ? 1.0 : 2.0
                let fill = (r.triage_flag == 1)
                    ? SIMD4<Float>(MetalWallRenderer.srgbToLinear(0.16), MetalWallRenderer.srgbToLinear(0.80), MetalWallRenderer.srgbToLinear(0.44), 0.95)
                    : SIMD4<Float>(MetalWallRenderer.srgbToLinear(0.92), MetalWallRenderer.srgbToLinear(0.25), MetalWallRenderer.srgbToLinear(0.25), 0.95)
                renderer.appendOverlayShape(
                    OverlayShapeInstance(
                        rect: SIMD4<Float>(x + w - 20.0, y + 6.5, 13.5, 13.5),
                        fillColor: fill,
                        strokeColor: SIMD4<Float>(0.98, 0.98, 0.98, 0.85),
                        params: SIMD4<Float>(6.75, 1.0, kind, clipTop)
                    )
                )
            }

            // Top-right compound bundle micro-deck badge (distinct from bottom-right manual `⧉ N` stack pill)
            var topRightPad: Float = hasTriageDot ? 24.0 : 7.0
            if opt.showCompoundBadge && r.isCompound && w >= 68 && h >= 48 {
                let effectiveKind = (r.compoundKind != .none) ? r.compoundKind : (cardMeta?.compoundKind ?? .customBundle)
                let cText = effectiveKind.badgeText(memberCount: cardMeta?.memberCount)
                if !cText.isEmpty,
                   let shaped = textAtlas.shapedQuads(text: cText, fontKind: .stackPill, maxWidthPt: CGFloat(max(28, w - 30)), scale: scale, currentFrame: fSeq)
                {
                    let cw = min(w - 24.0, Float(shaped.totalSizePt.width) + 10.0)
                    let ch: Float = 17.0
                    let cx = x + w - cw - topRightPad
                    let cy = y + 7.0
                    emitBadgePill(
                        shaped,
                        rect: SIMD4<Float>(cx, cy, cw, ch),
                        fillColor: compoundBg,
                        strokeColor: compoundBorder,
                        strokeWidth: 0.75,
                        textColor: whiteText,
                        centerHorizontally: false,
                        leftPadding: 5.0,
                        clipTop: clipTop,
                        clipBottom: vh,
                        renderer: renderer
                    )
                    topRightPad += cw + 4.0
                }
            }

            var bottomLeftPad: Float = 6.5
            if opt.showStarBadge && r.star > 0 && w >= 60 && h >= 42 {
                let starTxt = Self.starBadgeStrings[min(5, Int(r.star))]
                if let shaped = textAtlas.shapedQuads(text: starTxt, fontKind: .badgePill, maxWidthPt: CGFloat(max(20, w - 16)), scale: scale, currentFrame: fSeq) {
                    let pw = Float(shaped.totalSizePt.width) + 10.0
                    let ph: Float = 16.0
                    emitBadgePill(
                        shaped,
                        rect: SIMD4<Float>(x + 6.5, y + h - 22.5, pw, ph),
                        fillColor: pillBg,
                        strokeColor: zeroCol,
                        textColor: goldText,
                        centerHorizontally: false,
                        leftPadding: 5.0,
                        clipTop: clipTop,
                        clipBottom: vh,
                        renderer: renderer
                    )
                    bottomLeftPad = 6.5 + pw + 4.0
                }
            }

            var topLeftPad: Float = 7.0
            if opt.showFormatBadge, w >= 68, h >= 48, let bText = resolvedCardBadgeText(for: r, lib: lib) {
                if let shaped = textAtlas.shapedQuads(text: bText, fontKind: .badgePill, maxWidthPt: CGFloat(max(24, w - 24)), scale: scale, currentFrame: fSeq) {
                    let pw = min(w - 16.0, Float(shaped.totalSizePt.width) + 10.0)
                    let ph: Float = 17.5
                    emitBadgePill(
                        shaped,
                        rect: SIMD4<Float>(x + 7.0, y + 7.0, pw, ph),
                        fillColor: pillBg,
                        strokeColor: zeroCol,
                        textColor: whiteText,
                        clipTop: clipTop,
                        clipBottom: vh,
                        renderer: renderer
                    )
                    topLeftPad = 7.0 + pw + 4.0
                }
            }

            // Top-right Video Technical Micro-Pill (`4K·60`, `HDR`, `LOG`, `ALPHA`, `⚑N`) — strictly avoids top-left/triage/cloud collisions!
            if opt.showFormatBadge && isVideoCard && w >= 104.0 && h >= 54.0,
               let techText = videoTechBadgeText(for: r, meta: cardMeta, isVideoLens: isVideoLens)
            {
                let maxAvail = w - topLeftPad - topRightPad - 4.0
                if maxAvail >= 28.0,
                   let shaped = textAtlas.shapedQuads(text: techText, fontKind: .badgePill, maxWidthPt: CGFloat(maxAvail), scale: scale, currentFrame: fSeq)
                {
                    let tw = min(maxAvail, Float(shaped.totalSizePt.width) + 9.0)
                    let th: Float = 17.0
                    let tx = x + w - tw - topRightPad
                    let ty = y + 7.0
                    if tx >= x + topLeftPad + 2.0 {
                        let isHighlightSpec = ((r.media_flags & (TroveMediaFlags.hdr | TroveMediaFlags.logColorSpace | TroveMediaFlags.hasAlpha)) != 0)
                            || (cardMeta?.videoLogProfile?.isEmpty == false)
                        let techBorder = isHighlightSpec
                            ? SIMD4<Float>(cachedAccentLinear.x, cachedAccentLinear.y, cachedAccentLinear.z, 0.52)
                            : SIMD4<Float>(1.0, 1.0, 1.0, 0.18)
                        emitBadgePill(
                            shaped,
                            rect: SIMD4<Float>(tx, ty, tw, th),
                            fillColor: SIMD4<Float>(0.02, 0.022, 0.03, 0.74),
                            strokeColor: techBorder,
                            strokeWidth: 0.65,
                            textColor: whiteText,
                            clipTop: clipTop,
                            clipBottom: vh,
                            renderer: renderer
                        )
                        topRightPad += tw + 4.0
                    }
                }
            }

            // Video hover filmstrip playhead needle + live GPU hover-scrub timecode pill (`0:14 / 1:22`)
            if isVideoCard, let hs = hoveredSkim, hs.itemIdx == r.item_idx, w >= 72.0, h >= 46.0 {
                let p = max(0.02, min(0.98, hs.progress))
                let needleX = x + max(5.0, min(w - 5.0, w * p))
                if isVideoFilmstripMode {
                    // Subtle dark halo + crisp 2pt white playhead spanning the 5-frame horizontal contact sheet
                    renderer.appendOverlayShape(
                        OverlayShapeInstance(
                            rect: SIMD4<Float>(needleX - 1.8, y + 2.0, 3.6, max(10.0, h - 10.0)),
                            fillColor: SIMD4<Float>(0.0, 0.0, 0.0, 0.52),
                            strokeColor: zeroCol,
                            params: SIMD4<Float>(1.5, 0.0, 0.0, clipTop)
                        )
                    )
                    renderer.appendOverlayShape(
                        OverlayShapeInstance(
                            rect: SIMD4<Float>(needleX - 0.9, y + 2.0, 1.8, max(10.0, h - 10.0)),
                            fillColor: SIMD4<Float>(1.0, 1.0, 1.0, 0.96),
                            strokeColor: zeroCol,
                            params: SIMD4<Float>(0.9, 0.0, 0.0, clipTop)
                        )
                    )
                }
                if r.duration > 0.25 && w >= 92.0 {
                    let curSec = Double(r.duration) * Double(p)
                    let audioPrefix = (skimCache?.isLiveHoverAudioActive == true) ? "🔊 " : ""
                    let tcText = "\(audioPrefix)\(TroveFormat.duration(curSec)) / \(TroveFormat.duration(Double(r.duration)))"
                    if let shaped = textAtlas.shapedQuads(text: tcText, fontKind: .badgePill, maxWidthPt: CGFloat(max(36.0, w - 16.0)), scale: scale, currentFrame: fSeq) {
                        let pw = min(w - 14.0, Float(shaped.totalSizePt.width) + 10.0)
                        let ph: Float = 17.0
                        let px = max(x + 7.0, min(x + w - pw - 7.0, needleX - pw * 0.5))
                        let py = max(y + 26.0, y + h - ph - 11.5)
                        emitBadgePill(
                            shaped,
                            rect: SIMD4<Float>(px, py, pw, ph),
                            fillColor: SIMD4<Float>(0.015, 0.018, 0.025, 0.84),
                            strokeColor: SIMD4<Float>(1.0, 1.0, 1.0, 0.24),
                            strokeWidth: 0.65,
                            textColor: whiteText,
                            clipTop: clipTop,
                            clipBottom: vh,
                            renderer: renderer
                        )
                    }
                }
            }

            if let cloudMap = cloudResidencyMap,
               w >= 56.0, h >= 44.0,
               let itemId = fastItemId(for: r.item_idx, lib: lib),
               let residency = cloudMap[itemId]
            {
                emitCloudResidencyBadge(
                    residency: residency,
                    cardX: x,
                    cardY: y,
                    cardW: w,
                    cardH: h,
                    topLeftPad: topLeftPad,
                    topRightPad: topRightPad,
                    clipTop: clipTop,
                    vh: vh,
                    scale: scale,
                    frameSeq: fSeq,
                    renderer: renderer,
                    textAtlas: textAtlas
                )
            }

            var bottomRightPad: Float = 7.0
            if r.stack_count >= 2 && w >= 62 && h >= 46 {
                let sc = Int(r.stack_count)
                let sText = sc < Self.stackBadgeStrings.count ? Self.stackBadgeStrings[sc] : "⧉ \(sc)"
                if let shaped = textAtlas.shapedQuads(text: sText, fontKind: .stackPill, maxWidthPt: CGFloat(max(24, w - 16)), scale: scale, currentFrame: fSeq) {
                    let sw = Float(shaped.totalSizePt.width) + 10.0
                    let sh: Float = 17.5
                    emitBadgePill(
                        shaped,
                        rect: SIMD4<Float>(x + w - sw - 7.0, y + h - 24.5, sw, sh),
                        fillColor: SIMD4<Float>(0.02, 0.02, 0.025, 0.72),
                        strokeColor: stackBorder,
                        strokeWidth: 0.75,
                        textColor: whiteText,
                        centerHorizontally: false,
                        leftPadding: 5.0,
                        clipTop: clipTop,
                        clipBottom: vh,
                        renderer: renderer
                    )
                    bottomRightPad = 7.0 + sw + 4.0
                }
            }

            // Editorial multi-select circular checkmark badge (bottom-right, shifts cleanly left of stack pill; 0 clutter on single-select)
            if isMultiSelect && w >= 52.0 && h >= 44.0 {
                let isSel = selectedSet?.contains(r.item_idx) == true
                let badgeAlpha = selectAnim[r.item_idx] ?? (isSel ? 1.0 : 0.0)
                if badgeAlpha > 0.05 {
                    let checkSize: Float = 16.0
                    var cx = x + w - checkSize - bottomRightPad
                    var cy = y + h - checkSize - 7.5
                    if cx < x + bottomLeftPad && h >= 68.0 {
                        cx = x + w - checkSize - 7.0
                        cy = y + h - checkSize - 27.5
                    }
                    if cx >= x + 5.0 {
                        let isPrimary = (primarySelIdx == r.item_idx)
                        let fillA: Float = !winActive ? 0.56 : (highContrast ? 1.0 : (isPrimary ? 0.92 : 0.80))
                        let strokeA: Float = !winActive ? 0.45 : (highContrast ? 1.0 : (isDark ? (isPrimary ? 0.96 : 0.72) : 0.92))
                        let strokeW: Float = highContrast ? 1.5 : (isDark ? 1.25 : 1.0)
                        renderer.appendOverlayShape(
                            OverlayShapeInstance(
                                rect: SIMD4<Float>(cx, cy, checkSize, checkSize),
                                fillColor: SIMD4<Float>(0.012, 0.012, 0.014, fillA * badgeAlpha),
                                strokeColor: SIMD4<Float>(0.95, 0.95, 0.97, strokeA * badgeAlpha),
                                params: SIMD4<Float>(checkSize * 0.5, strokeW, 1.0, clipTop)
                            )
                        )
                    }
                }
            }

            if opt.captionHeight > 0 && w > 64.5 {
                let capTaper = Self.smoothstep01((w - 64.0) / 32.0)
                if capTaper > 0.01,
                   let capTxt = formattedCaption(for: r.item_idx, options: opt, lib: lib)
                {
                    var fadedCapCol = capCol
                    fadedCapCol.w *= capTaper
                    _ = emitGlyphText(renderer: renderer, textAtlas: textAtlas, text: capTxt, fontKind: .caption, originX: x + 3.0, originY: y + h + 4.0, maxWidthPt: CGFloat(max(12.0, w - 6.0)), scale: scale, maxLines: 2, color: fadedCapCol, clipTop: clipTop, clipBottom: vh, frameSeq: fSeq)
                }
            }
        }
        }
    }

    private func videoTechBadgeText(for r: TroveCardRectV4, meta: WallCardMeta?, isVideoLens: Bool) -> String? {
        var parts: [String] = []
        parts.reserveCapacity(4)

        let maxDim = max(r.width_px, r.height_px)
        let resTag: String? = {
            if maxDim >= 7000 { return "8K" }
            if maxDim >= 3400 { return "4K" }
            if maxDim >= 2400 { return "2K" }
            return nil
        }()

        let fpsTag: String? = {
            guard let fps = meta?.videoFps, fps.isFinite, fps >= 10.0 else { return nil }
            let rounded = Int(fps.rounded())
            if isVideoLens || rounded >= 48 || resTag != nil {
                return "\(rounded)"
            }
            return nil
        }()

        if let resTag, let fpsTag {
            parts.append("\(resTag)·\(fpsTag)")
        } else if let resTag {
            parts.append(resTag)
        } else if let fpsTag {
            parts.append("\(fpsTag)p")
        }

        if (r.media_flags & TroveMediaFlags.hdr) != 0 {
            parts.append("HDR")
        }
        if (r.media_flags & TroveMediaFlags.logColorSpace) != 0 || (meta?.videoLogProfile?.isEmpty == false) {
            parts.append("LOG")
        }
        if (r.media_flags & TroveMediaFlags.hasAlpha) != 0 {
            parts.append("ALPHA")
        }
        if let bc = meta?.videoBookmarkCount, bc > 0 {
            parts.append("⚑\(bc)")
        }
        guard !parts.isEmpty else { return nil }
        return parts.prefix(3).joined(separator: "·")
    }

    private func emitCloudResidencyBadge(
        residency: CloudItemResidency,
        cardX x: Float,
        cardY y: Float,
        cardW w: Float,
        cardH h: Float,
        topLeftPad: Float,
        topRightPad: Float,
        clipTop: Float,
        vh: Float,
        scale: CGFloat,
        frameSeq fSeq: UInt64,
        renderer: MetalWallRenderer,
        textAtlas: WallGpuTextAtlas
    ) {
        let placeCorner = { (bw: Float) -> (Float, Float)? in
            let bx = x + w - bw - topRightPad
            if bx >= x + topLeftPad { return (bx, y + 7.0) }
            guard h >= 72.0 else { return nil }
            return (x + w - bw - 7.0, y + 27.5)
        }

        let symbolName: String
        let fallbackGlyph: String
        let bgCol: SIMD4<Float>
        let borderCol: SIMD4<Float>
        switch residency {
        case .localOnly, .downloadedSynced:
            return
        case .downloading(let progress):
            let side: Float = 18.0
            guard let (bx, by) = placeCorner(side) else { return }
            renderer.appendOverlayShape(
                OverlayShapeInstance(
                    rect: SIMD4<Float>(bx, by, side, side),
                    fillColor: SIMD4<Float>(0.02, 0.02, 0.025, 0.76),
                    strokeColor: SIMD4<Float>(cachedAccentLinear.x, cachedAccentLinear.y, cachedAccentLinear.z, 0.98),
                    params: SIMD4<Float>(side * 0.5, Float(min(1.0, max(0.0, progress))), 6.0, clipTop)
                )
            )
            return
        case .cloudOnly:
            symbolName = "icloud.and.arrow.down"
            fallbackGlyph = "☁↓"
            bgCol = SIMD4<Float>(0.02, 0.02, 0.025, 0.68)
            borderCol = SIMD4<Float>(1.0, 1.0, 1.0, 0.24)
        case .uploading:
            symbolName = "icloud.and.arrow.up"
            fallbackGlyph = "☁↑"
            bgCol = SIMD4<Float>(MetalWallRenderer.srgbToLinear(0.08), MetalWallRenderer.srgbToLinear(0.28), MetalWallRenderer.srgbToLinear(0.58), 0.82)
            borderCol = SIMD4<Float>(MetalWallRenderer.srgbToLinear(0.45), MetalWallRenderer.srgbToLinear(0.76), 1.0, 0.45)
        case .conflicted:
            symbolName = "exclamationmark.icloud.fill"
            fallbackGlyph = "☁!"
            bgCol = SIMD4<Float>(MetalWallRenderer.srgbToLinear(0.76), MetalWallRenderer.srgbToLinear(0.14), MetalWallRenderer.srgbToLinear(0.16), 0.88)
            borderCol = SIMD4<Float>(1.0, MetalWallRenderer.srgbToLinear(0.62), MetalWallRenderer.srgbToLinear(0.62), 0.50)
        case .error:
            symbolName = "xmark.icloud"
            fallbackGlyph = "☁!"
            bgCol = SIMD4<Float>(MetalWallRenderer.srgbToLinear(0.76), MetalWallRenderer.srgbToLinear(0.14), MetalWallRenderer.srgbToLinear(0.16), 0.88)
            borderCol = SIMD4<Float>(1.0, MetalWallRenderer.srgbToLinear(0.62), MetalWallRenderer.srgbToLinear(0.62), 0.50)
        }

        let ph: Float = 17.5
        if let sym = textAtlas.sfSymbolEntry(symbolName: symbolName, pointSize: 9.5, color: .white, scale: scale, currentFrame: fSeq) {
            let symW = Float(sym.sizePt.width)
            let symH = Float(sym.sizePt.height)
            let pw = max(21.0, symW + 7.0)
            guard let (bx, by) = placeCorner(pw) else { return }
            renderer.appendOverlayShape(
                OverlayShapeInstance(
                    rect: SIMD4<Float>(bx, by, pw, ph),
                    fillColor: bgCol,
                    strokeColor: borderCol,
                    params: SIMD4<Float>(5.5, 0.70, 0.0, clipTop)
                )
            )
            renderer.appendOverlayText(
                OverlayTextInstance(
                    rect: SIMD4<Float>(bx + (pw - symW) * 0.5, by + (ph - symH) * 0.5, symW, symH),
                    uvRect: sym.uvRect,
                    color: SIMD4<Float>(1.0, 1.0, 1.0, 1.0),
                    params: SIMD4<Float>(clipTop, vh, 1.0, 0.0)
                )
            )
        } else if let shaped = textAtlas.shapedQuads(text: fallbackGlyph, fontKind: .badgePill, maxWidthPt: CGFloat(max(22.0, w - 16.0)), scale: scale, currentFrame: fSeq) {
            let pw = min(w - 16.0, Float(shaped.totalSizePt.width) + 9.0)
            guard let (bx, by) = placeCorner(pw) else { return }
            emitBadgePill(
                shaped,
                rect: SIMD4<Float>(bx, by, pw, ph),
                fillColor: bgCol,
                strokeColor: borderCol,
                strokeWidth: 0.70,
                textColor: SIMD4<Float>(0.98, 0.98, 0.98, 1.0),
                clipTop: clipTop,
                clipBottom: vh,
                renderer: renderer
            )
        }
    }

    func encodeWallPass(
        encoder enc: MTLRenderCommandEncoder,
        renderer: MetalWallRenderer,
        pipeline: MediaDecodePipeline,
        renderViewportSize: CGSize,
        visibleViewportSize: CGSize? = nil,
        scale: CGFloat,
        nowT: CFTimeInterval,
        ringSlot: Int = 0,
        updateSideEffects: Bool
    ) -> Bool {
        let isDark = isDarkAppearance
        var stillAnimating = false

        renderer.isWindowActive = (window == nil) ? true : (window!.isKeyWindow && NSApp.isActive)
        renderer.isHighContrast = cachedIncreaseContrast

        if !updateSideEffects {
            // Offscreen snapshot/verify render targets always use `.bgra8Unorm_srgb`
            renderer.activeTargetPixelFormat = .bgra8Unorm_srgb
        }

        if updateSideEffects {
            pendingDecodeVisible.removeAll(keepingCapacity: true)
            pendingDecodePrefetch.removeAll(keepingCapacity: true)
        }

        if let st = appState, let lay = activeLayout, let lib = st.libHandle {
            let opt = st.displayOptions
            let isFontTryoutLens = (st.lensState.resolvedLens == .fontTryoutWall)
            if !isFontTryoutLens && fontLiveWallCache != nil {
                releaseFontLiveWallCache()
            }
            let liveFontCache: FontLiveWallCache? = isFontTryoutLens ? ensureFontLiveWallCache() : nil
            let liveFontText: String = isFontTryoutLens ? st.fontLensState.liveText : ""
            let liveFontPt: CGFloat = isFontTryoutLens ? CGFloat(st.fontLensState.pointSize) : 34.0
            let liveFontGen: UInt64 = isFontTryoutLens ? st.fontLensState.generation : 0
            let isLutFilterLens = (st.lensState.resolvedLens == .lutFilterWall)
            if !isLutFilterLens && st.lutLensState.currentGpuBytes > 0 {
                st.lutLensState.releaseAll()
            }
            let liveLutRenderer: LutWallRenderer? = isLutFilterLens
                ? st.lutLensState.ensureRenderer(device: pipeline.device)
                : nil
            let liveLutIntensity: Float = isLutFilterLens ? Float(st.lutLensState.intensity) : 1.0
            let isVideoFilmstripMode = (st.lensState.resolvedLens == .videoWall && st.videoLensState.displayMode == .filmstrip)
            if !isVideoFilmstripMode && videoFilmstripCache != nil {
                releaseVideoFilmstripCache()
            }
            let liveFilmstripCache: VideoFilmstripCache? = isVideoFilmstripMode ? ensureVideoFilmstripCache() : nil
            let sy64 = resizeSession.map { Double($0.liveScrollY) } ?? currentScrollY64
            let sy = Float(sy64)
            let timeSinceScroll = nowT - lastScrollTime
            let ballisticScroll = timeSinceScroll < 0.08 && scrollVelocity > 4000.0
            let isResizing = (resizeSession != nil)
            let isZooming = (zoomSession != nil)
            let decodeBucketCap: Int = ballisticScroll ? 256 : ((isResizing || isZooming) ? 512 : 2048)
            let visSize = visibleViewportSize ?? renderViewportSize
            let visVwF = Float(max(200.0, visSize.width))
            let visVhF = Float(max(200.0, visSize.height))
            let centerX = visVwF * 0.5
            let centerY = visVhF * 0.5

            let maxVisibleEnqueue = lay.cols >= 16 ? 1600 : 320
            let marqViewRect: CGRect? = marqueeCurrentContentRect.map { r in
                CGRect(x: r.origin.x, y: r.origin.y - CGFloat(sy), width: r.width, height: r.height)
            }
            let accentLinear = cachedAccentLinear
            let l0Tex = pipeline.l0ArrayTexture
            let l1Tex = pipeline.l1ArrayTexture

            func cachedOriginalPath(for itemIdx: UInt32) -> String? {
                if let cached = self.fontPathCache[itemIdx] {
                    return cached.isEmpty ? nil : cached
                }
                let fetched = lib.originalPath(itemIdx: itemIdx) ?? ""
                if self.fontPathCache.count >= 4096 {
                    self.fontPathCache.removeAll(keepingCapacity: true)
                }
                self.fontPathCache[itemIdx] = fetched
                return fetched.isEmpty ? nil : fetched
            }

            func resolveCardTexture(
                rect: TroveCardRectV4,
                desiredBucket: Int,
                allowVideoSkim: Bool,
                screenX: Float,
                screenY: Float,
                width: Float,
                height: Float,
                lookupByIdx: (UInt32, Int) -> TextureLookupHit?
            ) -> CardTextureBinding? {
                // Video Filmstrip mode (`mode = 7`): bind wide 5-frame horizontal Display P3 contact sheet
                if let filmstripCache = liveFilmstripCache,
                   rect.media_kind == MediaKind.video.rawValue,
                   rect.w >= 96.0,
                   let iid = self.fastItemId(for: rect.item_idx, lib: lib),
                   let stripTex = filmstripCache.texture(
                       for: iid,
                       originalPathProvider: { lib.originalPath(itemIdx: rect.item_idx) },
                       allowEnqueue: updateSideEffects && !ballisticScroll
                   )
                {
                    return CardTextureBinding(
                        texture: stripTex,
                        pixelWidth: stripTex.width,
                        pixelHeight: stripTex.height,
                        atlasUv: SIMD4<Float>(0, 0, 1, 1),
                        uploadedAt: 0.0,
                        isSRGBSource: false
                    )
                }

                // Video hover skim / zero-copy live playback (with BT.709->P3 color space & portrait rotation)
                if allowVideoSkim && !ballisticScroll && (opt.enableVideoSkimming || self.enableHoverLivePlayback) && rect.w >= 56.0 {
                    if rect.media_kind == MediaKind.video.rawValue,
                       let skim = self.hoveredSkim,
                       skim.itemIdx == rect.item_idx,
                       let iid = self.fastItemId(for: rect.item_idx, lib: lib),
                       let sample = self.skimCache?.textureSample(
                           for: iid,
                           progress: skim.progress,
                           originalPathProvider: { lib.originalPath(itemIdx: rect.item_idx) }
                       ) {
                        return CardTextureBinding(
                            texture: sample.texture,
                            pixelWidth: sample.texture.width,
                            pixelHeight: sample.texture.height,
                            atlasUv: SIMD4<Float>(0, 0, 1, 1),
                            uploadedAt: 0.0,
                            isSRGBSource: sample.isSRGBSource,
                            isHDR: sample.texture.pixelFormat == .rgba16Float,
                            rotationQuarterTurns: sample.rotationQuarterTurns
                        )
                    }
                }

                // P1-8 fix: Decouple animated image hover playback from `enableVideoSkimming` toggle!
                if allowVideoSkim && !ballisticScroll && self.enableHoverLivePlayback && rect.w >= 56.0,
                   let animIdx = self.hoveredAnimItemIdx,
                   animIdx == rect.item_idx,
                   let iid = self.fastItemId(for: rect.item_idx, lib: lib),
                   let animTex = self.skimCache?.animatedImageTexture(for: iid)
                {
                    return CardTextureBinding(
                        texture: animTex,
                        pixelWidth: animTex.width,
                        pixelHeight: animTex.height,
                        atlasUv: SIMD4<Float>(0, 0, 1, 1),
                        uploadedAt: 0.0,
                        isSRGBSource: false
                    )
                }

                // Decouple VRAM lookup from background decode cap: ALWAYS pass true desiredBucket to lookupByIdx
                // so resident 512/1024px Display P3 L2 textures are NEVER downgraded to 244px sRGB L1.
                let decodeBucket = min(desiredBucket, decodeBucketCap)
                let dist = hypotf((screenX + width * 0.5) - centerX, (screenY + height * 0.5) - centerY)

                let reqDomain = rect.assetDomain
                let reqGrammar = rect.cardGrammar
                let reqTraits = rect.renderTraits

                if let fontCache = liveFontCache,
                   rect.w >= 48.0,
                   (rect.media_kind == MediaKind.font.rawValue || reqDomain == .typography || reqGrammar == .fontSpecimen),
                   let fontPath = cachedOriginalPath(for: rect.item_idx)
                {
                    let liveTex: MTLTexture?
                    if updateSideEffects {
                        liveTex = fontCache.texture(
                            forFontPath: fontPath,
                            text: liveFontText,
                            pointSize: liveFontPt,
                            darkMode: isDark,
                            generation: liveFontGen
                        ) ?? fontCache.latestTexture(forFontPath: fontPath, darkMode: isDark)
                    } else {
                        liveTex = fontCache.latestTexture(forFontPath: fontPath, darkMode: isDark)
                    }
                    if let liveTex {
                        return CardTextureBinding(
                            texture: liveTex,
                            pixelWidth: liveTex.width,
                            pixelHeight: liveTex.height,
                            atlasUv: SIMD4<Float>(0, 0, 1, 1),
                            uploadedAt: 0.0,
                            isSRGBSource: false
                        )
                    }
                }

                if let lutRenderer = liveLutRenderer,
                   rect.w >= 48.0,
                   (reqGrammar == .lutFilter || reqTraits.contains(.lut3D)),
                   let lutPath = cachedOriginalPath(for: rect.item_idx)
                {
                    let gradedTex: MTLTexture?
                    if updateSideEffects {
                        gradedTex = lutRenderer.gradedTileTexture(
                            forLutPath: lutPath,
                            intensity: liveLutIntensity
                        ) { [weak self] in
                            DispatchQueue.main.async {
                                self?.requestRender()
                            }
                        }
                    } else {
                        gradedTex = lutRenderer.latestGradedTile(forLutPath: lutPath)
                    }
                    if let gradedTex {
                        return CardTextureBinding(
                            texture: gradedTex,
                            pixelWidth: gradedTex.width,
                            pixelHeight: gradedTex.height,
                            atlasUv: SIMD4<Float>(0, 0, 1, 1),
                            uploadedAt: 0.0,
                            isSRGBSource: false
                        )
                    }
                }

                if let hit = lookupByIdx(rect.item_idx, desiredBucket) {
                    if updateSideEffects && !hit.isExact && self.pendingDecodeVisible.count < maxVisibleEnqueue {
                        self.pendingDecodeVisible.append(
                            DecodeRequest(rect: rect, bucketPx: decodeBucket, priority: 0, sortScore: dist)
                        )
                    }
                    return hit.binding
                } else if updateSideEffects && self.pendingDecodeVisible.count < maxVisibleEnqueue {
                    self.pendingDecodeVisible.append(
                        DecodeRequest(rect: rect, bucketPx: decodeBucket, priority: 0, sortScore: dist)
                    )
                }
                return nil
            }

            if let rs = resizeSession {
                let useOverrides = rs.useSpringMorph && !rectOverridesScratch.isEmpty
                let useAlphas = useOverrides && !resizeSpringAlphaScratch.isEmpty
                let anyFading = pipeline.beginFrameIndexLookup { lookupByIdx in
                    renderer.encodePass(
                        encoder: enc,
                        viewportSize: renderViewportSize,
                        backingScale: scale,
                        scrollY: sy,
                        layout: rs.currentLayout,
                        mode: st.layoutMode,
                        gridFitMode: st.gridFitMode,
                        isDark: isDark,
                        accentLinear: accentLinear,
                        selected: st.selectedItemIndices,
                        primarySelectedIndex: st.primarySelectedIndex,
                        hovered: hoveredIdx,
                        hoverProgress: hoverAnim,
                        selectProgress: selectAnim,
                        marqueeViewportRect: marqViewRect,
                        nowTime: nowT,
                        cornerRadius: Float(opt.cornerRadius),
                        checkerboardMode: opt.checkerboardMode,
                        showTriageBadge: opt.showTriageBadge,
                        rectOverrides: useOverrides ? rectOverridesScratch : nil,
                        cardAlphaOverrides: useAlphas ? resizeSpringAlphaScratch : nil,
                        skimProgress: nil,
                        l0ArrayTexture: l0Tex,
                        l1ArrayTexture: l1Tex,
                        textureForCard: { rect, bucket in
                            if useOverrides, let ov = rectOverridesScratch[rect.item_idx] {
                                return resolveCardTexture(
                                    rect: rect, desiredBucket: bucket, allowVideoSkim: false,
                                    screenX: ov.x, screenY: ov.y - sy, width: ov.z, height: ov.w,
                                    lookupByIdx: lookupByIdx
                                )
                            }
                            return resolveCardTexture(
                                rect: rect, desiredBucket: bucket, allowVideoSkim: false,
                                screenX: rect.x, screenY: Float(rect.y - Double(sy)), width: rect.w, height: rect.h,
                                lookupByIdx: lookupByIdx
                            )
                        }
                    )
                }
                if updateSideEffects && anyFading { stillAnimating = true }
            } else if var zs = zoomSession {
                ensureZoomBracketLayouts(in: &zs, st: st)
                zoomSession = zs
                let vw = max(240.0, visVwF)
                let gx = Float(st.displayOptions.gapX)
                let pivotX = vw * 0.5
                let targetUnitW = Self.targetVisualUnitSize(
                    forFloatCols: zs.renderedFloatCols,
                    in: zs.minCols...zs.maxCols,
                    vw: vw,
                    gx: gx,
                    mode: st.layoutMode
                )

                if let layIn = zs.layoutsByCols[zs.displayedCols],
                   let scrollIn = zs.scrollYByCols[zs.displayedCols]
                {
                    let unitIn = max(1.0, Self.visualUnitSize(forCols: zs.displayedCols, vw: vw, gx: gx, mode: st.layoutMode))
                    let scaleIn = max(1.0, targetUnitW / unitIn)
                    let (anchorContentYIn, anchorScreenYIn) = zoomLayerVerticalAnchor(
                        for: layIn,
                        scrollY: scrollIn,
                        focal: zs.anchor,
                        visVhF: visVhF
                    )

                    let layerA: ZoomLayerPassSpec
                    let layerB: ZoomLayerPassSpec?
                    let scrollAForTex: Float
                    let scrollBForTex: Float

                    if let fromCols = zs.handoffFromCols,
                       fromCols != zs.displayedCols,
                       let layOut = zs.layoutsByCols[fromCols],
                       let scrollOut = zs.scrollYByCols[fromCols]
                    {
                        let rawT = min(1.0, max(0.0, Float((nowT - zs.handoffStart) / max(0.01, zs.handoffDuration))))
                        let unitOut = max(1.0, Self.visualUnitSize(forCols: fromCols, vw: vw, gx: gx, mode: st.layoutMode))
                        let scaleOut = max(1.0, targetUnitW / unitOut)
                        let (anchorContentYOut, anchorScreenYOut) = zoomLayerVerticalAnchor(
                            for: layOut,
                            scrollY: scrollOut,
                            focal: zs.anchor,
                            visVhF: visVhF
                        )

                        if let revTopAlpha = zs.handoffReverseTopAlpha {
                            // Mid-handoff rapid reversal (DEFECT-Z1): keep opaque `displayedCols` base underneath
                            // while smoothly fading interrupted `handoffFromCols` down from its exact current alpha -> 0.
                            let topFade = revTopAlpha * (1.0 - Self.smoothstep01(rawT))
                            layerA = ZoomLayerPassSpec(
                                layout: layIn,
                                alpha: 1.0,
                                scale: scaleIn,
                                anchorScreen: SIMD2<Float>(pivotX, anchorScreenYIn),
                                anchorContent: SIMD2<Float>(pivotX, anchorContentYIn),
                                extraOffsetX: 0.0,
                                excludedItemIdx: nil
                            )
                            layerB = ZoomLayerPassSpec(
                                layout: layOut,
                                alpha: topFade,
                                scale: scaleOut,
                                anchorScreen: SIMD2<Float>(pivotX, anchorScreenYOut),
                                anchorContent: SIMD2<Float>(pivotX, anchorContentYOut),
                                extraOffsetX: 0.0,
                                excludedItemIdx: nil
                            )
                            scrollAForTex = scrollIn
                            scrollBForTex = scrollOut
                        } else {
                            let alphaA = 1.0 - Self.smoothstep01((rawT - 0.50) / 0.50)
                            let alphaB = Self.smoothstep01(rawT / 0.85)
                            layerA = ZoomLayerPassSpec(
                                layout: layOut,
                                alpha: alphaA,
                                scale: scaleOut,
                                anchorScreen: SIMD2<Float>(pivotX, anchorScreenYOut),
                                anchorContent: SIMD2<Float>(pivotX, anchorContentYOut),
                                extraOffsetX: 0.0,
                                excludedItemIdx: nil
                            )
                            layerB = ZoomLayerPassSpec(
                                layout: layIn,
                                alpha: alphaB,
                                scale: scaleIn,
                                anchorScreen: SIMD2<Float>(pivotX, anchorScreenYIn),
                                anchorContent: SIMD2<Float>(pivotX, anchorContentYIn),
                                extraOffsetX: 0.0,
                                excludedItemIdx: nil
                            )
                            scrollAForTex = scrollOut
                            scrollBForTex = scrollIn
                        }
                    } else {
                        // Single-layer crisp full-bleed zoom (alpha = 1.0, scale >= 1.0, pivotX = vw * 0.5)
                        layerA = ZoomLayerPassSpec(
                            layout: layIn,
                            alpha: 1.0,
                            scale: scaleIn,
                            anchorScreen: SIMD2<Float>(pivotX, anchorScreenYIn),
                            anchorContent: SIMD2<Float>(pivotX, anchorContentYIn),
                            extraOffsetX: 0.0,
                            excludedItemIdx: nil
                        )
                        layerB = nil
                        scrollAForTex = scrollIn
                        scrollBForTex = scrollIn
                    }

                    let anyFading = pipeline.beginFrameIndexLookup { lookupByIdx in
                        let fading = renderer.encodeZoomCrossfadePass(
                            encoder: enc,
                            viewportSize: renderViewportSize,
                            backingScale: scale,
                            layerA: layerA,
                            layerB: layerB,
                            focalCard: nil,
                            mode: st.layoutMode,
                            gridFitMode: st.gridFitMode,
                            isDark: isDark,
                            accentLinear: accentLinear,
                            selected: st.selectedItemIndices,
                            primarySelectedIndex: st.primarySelectedIndex,
                            hovered: hoveredIdx,
                            hoverProgress: hoverAnim,
                            selectProgress: selectAnim,
                            marqueeViewportRect: marqViewRect,
                            nowTime: nowT,
                            cornerRadius: Float(opt.cornerRadius),
                            checkerboardMode: opt.checkerboardMode,
                            showTriageBadge: opt.showTriageBadge,
                            skimProgress: nil,
                            l0ArrayTexture: l0Tex,
                            l1ArrayTexture: l1Tex,
                            textureForLayerA: { rect, bucket in
                                resolveCardTexture(
                                    rect: rect, desiredBucket: bucket, allowVideoSkim: false,
                                    screenX: rect.x, screenY: Float(rect.y - Double(scrollAForTex)), width: rect.w, height: rect.h,
                                    lookupByIdx: lookupByIdx
                                )
                            },
                            textureForLayerB: { rect, bucket in
                                resolveCardTexture(
                                    rect: rect, desiredBucket: bucket, allowVideoSkim: false,
                                    screenX: rect.x, screenY: Float(rect.y - Double(scrollBForTex)), width: rect.w, height: rect.h,
                                    lookupByIdx: lookupByIdx
                                )
                            }
                        )

                        if updateSideEffects {
                            let (tgtLo, tgtHi) = Self.bracketRungs(for: zs.targetFloatCols, in: zs.minCols...zs.maxCols)
                            let prefCols = zs.targetFloatCols > zs.renderedFloatCols ? tgtHi : tgtLo
                            if let tgtLay = zs.layoutsByCols[prefCols],
                               let tgtSY = zs.scrollYByCols[prefCols]
                            {
                                let tgtSY64 = Double(tgtSY)
                                tgtLay.forEachVisibleRectV4(minY: tgtSY64 - 120.0, maxY: tgtSY64 + Double(visVhF) + 120.0, stamp: &dedupStamp, stampGen: &stampGen) { _, rT in
                                    guard rT.has_thumb != 0, self.pendingDecodePrefetch.count < 140 else { return }
                                    let desiredB = TextureKey.bucket(forDisplayMaxSide: max(rT.w, rT.h), backingScale: scale, l0CellPx: pipeline.l0CellPx)
                                    let prefB = min(desiredB, decodeBucketCap)
                                    if lookupByIdx(rT.item_idx, desiredB)?.isExact != true {
                                        let distT = hypotf((rT.x + rT.w * 0.5) - centerX, (Float(rT.y - tgtSY64) + rT.h * 0.5) - centerY)
                                        self.pendingDecodePrefetch.append(
                                            DecodeRequest(rect: rT, bucketPx: prefB, priority: 1, sortScore: distT)
                                        )
                                    }
                                }
                            }
                        }
                        return fading
                    }
                    if updateSideEffects && anyFading {
                        stillAnimating = true
                    }
                }
            } else {
                let effectiveSkimProgress: (itemIdx: UInt32, progress: Float)? = {
                    if let hs = hoveredSkim { return hs }
                    if let av = AudioHoverPreviewController.shared.visualState,
                       av.isPlaying || av.isDwelling || av.scrubFraction != nil
                    {
                        return (UInt32(av.itemIdx), max(0.01, min(1.0, av.scrubFraction ?? av.progress)))
                    }
                    return nil
                }()
                let anyFading = pipeline.beginFrameIndexLookup { lookupByIdx in
                    let fading = renderer.encodePass(
                        encoder: enc,
                        viewportSize: renderViewportSize,
                        backingScale: scale,
                        scrollY: sy,
                        scrollY64: sy64,
                        layout: lay,
                        mode: st.layoutMode,
                        gridFitMode: st.gridFitMode,
                        isDark: isDark,
                        accentLinear: accentLinear,
                        selected: st.selectedItemIndices,
                        primarySelectedIndex: st.primarySelectedIndex,
                        hovered: hoveredIdx,
                        hoverProgress: hoverAnim,
                        selectProgress: selectAnim,
                        marqueeViewportRect: marqViewRect,
                        nowTime: nowT,
                        cornerRadius: Float(opt.cornerRadius),
                        checkerboardMode: opt.checkerboardMode,
                        showTriageBadge: opt.showTriageBadge,
                        rectOverrides: rectOverridesScratch.isEmpty ? nil : rectOverridesScratch,
                        skimProgress: effectiveSkimProgress,
                        l0ArrayTexture: l0Tex,
                        l1ArrayTexture: l1Tex,
                        textureForCard: { rect, bucket in
                            let ov = rectOverridesScratch[rect.item_idx]
                            let cx = ov?.x ?? rect.x
                            let cy64 = ov.map { Double($0.y) } ?? rect.y
                            let cw = ov?.z ?? rect.w
                            let ch = ov?.w ?? rect.h
                            return resolveCardTexture(
                                rect: rect, desiredBucket: bucket, allowVideoSkim: true,
                                screenX: cx, screenY: Float(cy64 - sy64), width: cw, height: ch,
                                lookupByIdx: lookupByIdx
                            )
                        }
                    )

                    if updateSideEffects {
                        // Zone B: Kinematic Inertial Landing Prediction (64-bit Y)
                        let visVh64 = Double(visVhF)
                        let maxDocY64 = max(0.0, lay.totalHeight64 - visVh64)
                        if scrollVelocity > 1200.0 || isScrollMomentumActive {
                            let dir: Double = scrollSignedVelocity >= 0 ? 1.0 : -1.0
                            let yLand = min(maxDocY64, max(0.0, sy64 + dir * Double(min(4500.0, scrollVelocity)) * 0.28))
                            let landMinY = max(0.0, yLand - visVh64 * 0.5)
                            let landMaxY = yLand + visVh64 * 1.5
                            lay.forEachVisibleRectV4(minY: landMinY, maxY: landMaxY, stamp: &dedupStamp, stampGen: &stampGen) { _, rL in
                                guard rL.has_thumb != 0, self.pendingDecodePrefetch.count < 160 else { return }
                                let bucket = TextureKey.bucket(forDisplayMaxSide: max(rL.w, rL.h), backingScale: scale, l0CellPx: pipeline.l0CellPx)
                                if lookupByIdx(rL.item_idx, bucket)?.isExact != true {
                                    self.pendingDecodePrefetch.append(
                                        DecodeRequest(
                                            rect: rL,
                                            bucketPx: bucket,
                                            priority: 1,
                                            sortScore: Float(abs(rL.y - yLand))
                                        )
                                    )
                                }
                            }
                        }

                        // Zone C: Asymmetric Scroll Runway (3.5xVH ahead, 1.5xVH behind, 64-bit Y)
                        let aheadMin = lastScrollDirection >= 0 ? (sy64 + visVh64 + 40.0) : max(0.0, sy64 - visVh64 * 3.5)
                        let aheadMax = lastScrollDirection >= 0 ? (sy64 + visVh64 * 4.5) : max(0.0, sy64 - 40.0)
                        let maxPrefetch = lay.cols >= 20 ? 220 : 120
                        if aheadMax > aheadMin {
                            lay.forEachVisibleRectV4(minY: aheadMin, maxY: aheadMax, stamp: &dedupStamp, stampGen: &stampGen) { _, r in
                                guard r.has_thumb != 0, self.pendingDecodePrefetch.count < maxPrefetch else { return }
                                let bucket = TextureKey.bucket(forDisplayMaxSide: max(r.w, r.h), backingScale: scale, l0CellPx: pipeline.l0CellPx)
                                if lookupByIdx(r.item_idx, bucket)?.isExact != true {
                                    self.pendingDecodePrefetch.append(
                                        DecodeRequest(
                                            rect: r,
                                            bucketPx: bucket,
                                            priority: 2,
                                            sortScore: Float(abs(r.y - sy64))
                                        )
                                    )
                                }
                            }
                        }
                        let behindMin = lastScrollDirection >= 0 ? max(0.0, sy64 - visVh64 * 1.5) : (sy64 + visVh64 + 40.0)
                        let behindMax = lastScrollDirection >= 0 ? max(0.0, sy64 - 40.0) : (sy64 + visVh64 * 2.5)
                        if behindMax > behindMin && self.pendingDecodePrefetch.count < maxPrefetch {
                            lay.forEachVisibleRectV4(minY: behindMin, maxY: behindMax, stamp: &dedupStamp, stampGen: &stampGen) { _, r in
                                guard r.has_thumb != 0, self.pendingDecodePrefetch.count < maxPrefetch else { return }
                                let bucket = TextureKey.bucket(forDisplayMaxSide: max(r.w, r.h), backingScale: scale, l0CellPx: pipeline.l0CellPx)
                                if lookupByIdx(r.item_idx, bucket)?.isExact != true {
                                    self.pendingDecodePrefetch.append(
                                        DecodeRequest(
                                            rect: r,
                                            bucketPx: bucket,
                                            priority: 2,
                                            sortScore: Float(abs(r.y - sy64) + visVh64)
                                        )
                                    )
                                }
                            }
                        }
                    }

                    return fading
                }

                if updateSideEffects && anyFading {
                    stillAnimating = true
                }
            }

            // Draw pre-populated & already-blitted GPU Overlay Chrome
            // (during zoom/resize, smoothly glides section headers while fading card badges).
            let activeOverlayAlpha: Float = (resizeSession != nil || zoomSession != nil) ? 0.90 : overlayChromeAlpha
            if activeOverlayAlpha > 0.01 {
                renderer.encodeOverlayChromePass(
                    encoder: enc,
                    viewportSize: renderViewportSize,
                    backingScale: scale,
                    isDark: isDark,
                    accentLinear: accentLinear,
                    textAtlas: textAtlas,
                    ringSlot: ringSlot,
                    overlayAlpha: activeOverlayAlpha
                )
            }

            if updateSideEffects && (!pendingDecodeVisible.isEmpty || !pendingDecodePrefetch.isEmpty) {
                pipeline.submitBatch(
                    visible: pendingDecodeVisible,
                    prefetch: pendingDecodePrefetch,
                    lib: lib,
                    preservePendingVisibleL2: isResizing || isZooming
                )
            }
        }

        return stillAnimating
    }
}
