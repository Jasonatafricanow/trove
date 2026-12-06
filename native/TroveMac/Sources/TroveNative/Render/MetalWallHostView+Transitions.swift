import AppKit
import CTroveFFI
import Foundation
import QuartzCore

// MARK: - 120Hz Real-Time Reflow Resize, Zoom Sessions & Active-Only Springs

extension MetalWallHostView {
    override func layout() {
        super.layout()
        syncSubViewFramesAndDrawable()

        guard Float(bounds.width) > 20.0 else { return }
        let modelW = Float(bounds.width)
        let curW = effectiveVisibleWidth
        let heightChanged = abs(bounds.height - lastLayoutBoundsHeight) > 0.5
        lastLayoutBoundsHeight = bounds.height

        if lastReportedViewportWidth <= 20.0 {
            lastReportedViewportWidth = modelW
            syncDocumentSize()
            appState?.commitViewportWidthSettled(modelW)
            requestRender()
            return
        }

        let trackedW = resizeSession?.latestViewportWidth ?? lastReportedViewportWidth
        let widthChanged = abs(curW - trackedW) > 0.5 || abs(modelW - trackedW) > 0.5 || hasActiveCABoundsAnimation
        if !widthChanged {
            if resizeSession == nil {
                syncDocumentSize()
            }
            if heightChanged {
                if resizeSession != nil && window?.isVisible == true && bounds.width >= 20.0 && bounds.height >= 20.0 {
                    presentSynchronouslyInLayoutPass()
                } else {
                    requestRender()
                }
            }
            return
        }

        guard let st = appState, st.layoutMode != .list else {
            lastReportedViewportWidth = curW
            syncDocumentSize()
            appState?.commitViewportWidthSettled(curW)
            return
        }

        var resolvedBaseLayout: TroveLayoutHandle? = resizeSession?.currentLayout
        var baseScrollY: Float = resizeSession?.liveScrollY ?? currentScrollY
        if resolvedBaseLayout == nil, let zs = zoomSession {
            let targetCols = Self.nearestZoomRung(
                for: zs.springTargetCols ?? zs.renderedFloatCols,
                in: zs.minCols...zs.maxCols
            )
            let refW = max(240.0, lastReportedViewportWidth)
            let gx = Float(st.displayOptions.gapX)
            let cw = Self.cardWidthForExactCols(targetCols, vw: refW, gx: gx)
            liveCardWidth = cw
            resolvedBaseLayout = zs.layoutsByCols[targetCols] ?? zs.layoutsByCols[zs.displayedCols] ?? activeLayout
            baseScrollY = zs.scrollYByCols[targetCols] ?? zs.scrollYByCols[zs.displayedCols] ?? currentScrollY
            zoomSession = nil
            DispatchQueue.main.async { [weak st] in
                guard let st else { return }
                let clamped = min(2600.0, max(16.0, cw))
                if abs(st.cardWidth - clamped) > 0.5 {
                    st.displayOptions.cardWidth = Double(clamped)
                    st.saveDisplayOptionsIfAllowed()
                }
            }
        }
        if resolvedBaseLayout == nil {
            resolvedBaseLayout = activeLayout
        }

        if let baseLayout = resolvedBaseLayout {
            if zoomSession != nil {
                zoomSession = nil
            }
            smoothScrollTargetY = nil
            clearAnimatedRects()

            let now = CACurrentMediaTime()
            var session: ResizeSession
            if let existing = resizeSession {
                session = existing
            } else {
                // Immediately clear stale pre-resize overlay chrome (RC-3.1)
                overlayChromeAlpha = 0.0
                renderer?.beginOverlayChromeCollection()

                let topMinY = -Float(topContentInset + displayedTopExtra)
                let pinnedToTop = (baseScrollY <= topMinY + 6.0)
                let initialSY = pinnedToTop ? topMinY : baseScrollY
                let focal: ZoomFocalAnchor? = pinnedToTop
                    ? nil
                    : captureViewportFocalAnchor(
                        layout: baseLayout,
                        scrollY: initialSY,
                        preferSelected: true,
                        extraOffsetX: 0.0
                    )

                let baseW = max(240.0, lastReportedViewportWidth)
                let baseMetrics = Self.effectiveLayoutMetrics(
                    viewportWidth: baseW,
                    cardWidth: liveCardWidth,
                    baseGapX: Float(st.displayOptions.gapX),
                    baseGapY: Float(st.displayOptions.gapY),
                    baseCaptionH: st.displayOptions.captionHeight
                )
                let baseAvail = max(64.0, baseW - baseMetrics.padX * 2.0)

                let useSpringMorph = seedResizeSpringsIfEligible(
                    layout: baseLayout,
                    scrollY: initialSY,
                    enableAnimations: st.displayOptions.enableAnimations
                )

                session = ResizeSession(
                    focalAnchor: focal,
                    pinnedToTop: pinnedToTop,
                    currentLayout: baseLayout,
                    renderedWidth: baseW,
                    renderedAvailWidth: baseAvail,
                    latestViewportWidth: curW,
                    liveScrollY: initialSY,
                    lastLayoutMs: 0.0,
                    lastLayoutChangeTime: now,
                    skipNextLayout: false,
                    settleWork: nil,
                    settleRequested: false,
                    useSpringMorph: useSpringMorph,
                    springsActive: false,
                    lastSpringTime: now
                )
            }

            session.settleWork?.cancel()
            session.settleRequested = false
            session.latestViewportWidth = curW

            let wi = DispatchWorkItem { [weak self] in
                guard let self, var rs = self.resizeSession else { return }
                rs.settleRequested = true
                rs.latestViewportWidth = self.effectiveVisibleWidth
                self.resizeSession = rs
                self.requestRender()
            }
            session.settleWork = wi
            resizeSession = session
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: wi)

            if window?.isVisible == true && bounds.width >= 20.0 && bounds.height >= 20.0 {
                presentSynchronouslyInLayoutPass()
            } else {
                requestRender()
            }
        } else {
            lastReportedViewportWidth = curW
            syncDocumentSize()
            st.commitViewportWidthSettled(curW)
            requestRender()
        }
    }

    private func presentSynchronouslyInLayoutPass() {
        let syncNow = CACurrentMediaTime()
        let stillAnim = renderFrame(presentationTime: syncNow, synchronousPresent: true)
        renderedInLayoutPass = true
        lastSyncLayoutRenderTime = CACurrentMediaTime()
        if stillAnim || resizeSession != nil {
            requestRender()
        }
    }

    /// Seeds screen-space spring state for standard browsing densities (`cols <= 16` and `<= 450` visible cards).
    private func seedResizeSpringsIfEligible(
        layout: TroveLayoutHandle,
        scrollY sy: Float,
        enableAnimations: Bool
    ) -> Bool {
        clearResizeSprings()
        guard enableAnimations && layout.cols <= 16 else { return false }
        let vh = Float(max(200.0, bounds.height))
        resizeSpringSeenGen &+= 1
        if resizeSpringSeenGen == 0 { resizeSpringSeenGen = 1 }
        let gen = resizeSpringSeenGen
        var count = 0
        var exceeded = false
        layout.forEachVisibleRect(minY: sy - 340.0, maxY: sy + vh + 340.0, stamp: &dedupStamp, stampGen: &stampGen) { _, r in
            count += 1
            if count > 450 {
                exceeded = true
                return
            }
            resizeSprings[r.item_idx] = ResizeCardSpring(
                rect: SIMD4<Float>(r.x, r.y - sy, r.w, r.h),
                vel: .zero,
                enterStart: 0.0,
                lastSeenGen: gen
            )
        }
        if exceeded {
            clearResizeSprings()
            return false
        }
        return true
    }

    /// Steps 120Hz real-time layout reflow with lockstep same-column scaling and silky critically-damped
    /// spring morphs ONLY on genuine topology transitions (column-count or Justified row breaks).
    /// Uses a single monotonic `CACurrentMediaTime()` clock so synchronous `layout()` presents and `CADisplayLink` ticks never conflict.
    /// Returns `true` while the resize session remains active so DisplayLink stays locked to vsync.
    func stepResizeReflow(st: AppState) -> Bool {
        guard var rs = resizeSession else { return false }

        let now = CACurrentMediaTime()
        let liveW = effectiveVisibleWidth
        rs.latestViewportWidth = liveW
        var topologyChangedThisStep = false

        if abs(liveW - rs.renderedWidth) >= 0.5 {
            if rs.skipNextLayout && !rs.settleRequested {
                rs.skipNextLayout = false
            } else {
                let prevLayout = rs.currentLayout
                let prevAvail = max(64.0, rs.renderedAvailWidth)
                let prevSY = rs.liveScrollY
                let t0 = CACurrentMediaTime()
                if let newLayout = st.computeLayoutDirect(viewportWidth: liveW, cardWidth: liveCardWidth) {
                    let computeMs = (CACurrentMediaTime() - t0) * 1000.0
                    rs.lastLayoutMs = computeMs
                    rs.skipNextLayout = (computeMs > 8.0)

                    let targetSY: Float
                    if rs.pinnedToTop {
                        targetSY = -Float(topContentInset + displayedTopExtra)
                    } else if let focal = rs.focalAnchor {
                        targetSY = clampedScrollY(for: newLayout, focal: focal, pinnedToTop: false)
                    } else {
                        let (minSY, maxSY) = scrollYBounds(forContentHeight: newLayout.totalHeight)
                        targetSY = min(maxSY, max(minSY, prevSY))
                    }

                    let curMetrics = Self.effectiveLayoutMetrics(
                        viewportWidth: liveW,
                        cardWidth: liveCardWidth,
                        baseGapX: Float(st.displayOptions.gapX),
                        baseGapY: Float(st.displayOptions.gapY),
                        baseCaptionH: st.displayOptions.captionHeight
                    )
                    let curAvail = max(64.0, liveW - curMetrics.padX * 2.0)
                    let colsChanged = (newLayout.cols != prevLayout.cols)
                    if colsChanged {
                        topologyChangedThisStep = true
                    }

                    if rs.useSpringMorph {
                        if newLayout.cols > 16 || !st.displayOptions.enableAnimations {
                            rs.useSpringMorph = false
                            rs.springsActive = false
                            clearResizeSprings()
                        } else if rs.springsActive && !colsChanged {
                            // While an earlier column-change glide is still settling and the viewport keeps
                            // narrowing, gently scale x/w/h uniformly (preserving true aspect ratio and NEVER
                            // mutating spring velocity) so cards stay inside the right edge without squishing.
                            let widthRatio = curAvail / prevAvail
                            if widthRatio < 0.9999 && !resizeSprings.isEmpty {
                                let padX = curMetrics.padX
                                var idx = resizeSprings.startIndex
                                while idx != resizeSprings.endIndex {
                                    var sp = resizeSprings.values[idx]
                                    sp.rect.x = padX + (sp.rect.x - padX) * widthRatio
                                    sp.rect.z *= widthRatio
                                    sp.rect.w *= widthRatio
                                    resizeSprings.values[idx] = sp
                                    resizeSprings.formIndex(after: &idx)
                                }
                            }
                        }
                    }

                    rs.currentLayout = newLayout
                    rs.renderedWidth = liveW
                    rs.renderedAvailWidth = curAvail
                    rs.liveScrollY = targetSY
                    rs.lastLayoutChangeTime = now
                    resizeSession = rs

                    // Only touch @Published HUD state on column-count transitions to avoid per-vsync SwiftUI relayouts
                    if colsChanged {
                        if st.hudState.layoutCols != newLayout.cols {
                            st.hudState.layoutCols = newLayout.cols
                        }
                        if abs(st.hudState.viewportWidth - liveW) > 0.5 {
                            st.hudState.viewportWidth = liveW
                        }
                    }
                } else {
                    rs.renderedWidth = liveW
                    rs.skipNextLayout = false
                }
            }
        }

        // Integrate per-visible-card critically-damped springs (single 100%-opaque layer, zero heap churn)
        if rs.useSpringMorph {
            let clampedNow = max(rs.lastSpringTime, now)
            let rawDt = rs.lastSpringTime > 0 ? Float(clampedNow - rs.lastSpringTime) : (1.0 / 120.0)
            let dt = min(Float(1.0 / 24.0), max(0.0, rawDt))
            rs.lastSpringTime = clampedNow

            let sy = rs.liveScrollY
            let vh = Float(max(200.0, bounds.height))
            resizeSpringSeenGen &+= 1
            if resizeSpringSeenGen == 0 { resizeSpringSeenGen = 1 }
            let gen = resizeSpringSeenGen

            rectOverridesScratch.removeAll(keepingCapacity: true)
            resizeSpringAlphaScratch.removeAll(keepingCapacity: true)

            // Same-column Grid/Masonry scaling has 100% invariant column assignments in Rust V4:
            // track 1:1 with zero spring lag, zero aspect distortion, and zero micro-jitter!
            let directSameColTrack = !topologyChangedThisStep && !rs.springsActive && st.layoutMode != .justified
            let justifiedQuietTrack = !topologyChangedThisStep && !rs.springsActive && st.layoutMode == .justified

            let omega: Float = 20.0
            let decay = dt > 0.0001 ? expf(-omega * dt) : 1.0
            let revealDuration: CFTimeInterval = 0.075
            var anySpringMoving = false
            var anyRevealing = false
            var visibleCount = 0
            var exceededCap = false

            rs.currentLayout.forEachVisibleRect(minY: sy - 340.0, maxY: sy + vh + 340.0, stamp: &dedupStamp, stampGen: &stampGen) { _, r in
                visibleCount += 1
                if visibleCount > 450 {
                    exceededCap = true
                    return
                }
                let tgt = SIMD4<Float>(r.x, r.y - sy, r.w, r.h)
                let onScreenNow = (tgt.y + tgt.w > -8.0 && tgt.y < vh + 8.0)

                if directSameColTrack {
                    resizeSprings[r.item_idx] = ResizeCardSpring(
                        rect: tgt,
                        vel: .zero,
                        enterStart: 0.0,
                        lastSeenGen: gen
                    )
                    rectOverridesScratch[r.item_idx] = SIMD4<Float>(tgt.x, tgt.y + sy, tgt.z, tgt.w)
                    return
                }

                if var sp = resizeSprings[r.item_idx] {
                    if justifiedQuietTrack {
                        let diff = tgt - sp.rect
                        // In Justified mode, smooth in-row width/height changes track 1:1; only genuine
                        // row-wrap jumps wake up the silky critically-damped spring.
                        if abs(diff.y) <= 8.0 && abs(diff.x) <= 18.0 && abs(diff.z) <= 18.0 && abs(diff.w) <= 12.0 {
                            sp.rect = tgt
                            sp.vel = .zero
                            sp.enterStart = 0.0
                            sp.lastSeenGen = gen
                            resizeSprings[r.item_idx] = sp
                            rectOverridesScratch[r.item_idx] = SIMD4<Float>(tgt.x, tgt.y + sy, tgt.z, tgt.w)
                            return
                        }
                    }

                    if dt > 0.0001 {
                        let d0 = sp.rect - tgt
                        let c2 = sp.vel + omega * d0
                        sp.rect = tgt + decay * (d0 + c2 * dt)
                        sp.vel = decay * (sp.vel - omega * c2 * dt)
                    }
                    let rem = sp.rect - tgt
                    let maxDiff = max(max(abs(rem.x), abs(rem.y)), max(abs(rem.z), abs(rem.w)))
                    let maxVel = max(max(abs(sp.vel.x), abs(sp.vel.y)), max(abs(sp.vel.z), abs(sp.vel.w)))
                    if maxDiff <= 0.5 && maxVel <= 6.0 {
                        sp.rect = tgt
                        sp.vel = .zero
                    } else {
                        anySpringMoving = true
                    }
                    if sp.enterStart > 0.0 {
                        let elapsed = now - sp.enterStart
                        if elapsed < revealDuration {
                            let alpha = Self.smoothstep01(Float(max(0.0, elapsed) / revealDuration))
                            resizeSpringAlphaScratch[r.item_idx] = alpha
                            anyRevealing = true
                        } else {
                            sp.enterStart = 0.0
                        }
                    }
                    sp.lastSeenGen = gen
                    resizeSprings[r.item_idx] = sp
                    rectOverridesScratch[r.item_idx] = SIMD4<Float>(sp.rect.x, sp.rect.y + sy, sp.rect.z, sp.rect.w)
                } else {
                    // Newly entering card: only fade-reveal cards that actually pop inside the visible viewport;
                    // off-screen buffer arrivals enter cleanly at alpha 1.0 without waking springs.
                    let shouldFadeIn = onScreenNow && (topologyChangedThisStep || rs.springsActive || st.layoutMode == .justified)
                    resizeSprings[r.item_idx] = ResizeCardSpring(
                        rect: tgt,
                        vel: .zero,
                        enterStart: shouldFadeIn ? now : 0.0,
                        lastSeenGen: gen
                    )
                    if shouldFadeIn {
                        resizeSpringAlphaScratch[r.item_idx] = 0.0
                        anyRevealing = true
                    }
                    rectOverridesScratch[r.item_idx] = SIMD4<Float>(tgt.x, tgt.y + sy, tgt.z, tgt.w)
                }
            }

            if exceededCap {
                rs.useSpringMorph = false
                rs.springsActive = false
                clearResizeSprings()
            } else {
                // Step any surviving visible cards whose new target rect moved beyond ±340pt
                // (e.g., bottom-row cards gliding smoothly off-screen on 4→3 or 3→2 expand)
                // and only prune once their current spring rect leaves [-140, vh + 140].
                if resizeSprings.count > visibleCount {
                    resizeSpringUnseenKeysScratch.removeAll(keepingCapacity: true)
                    for (k, v) in resizeSprings where v.lastSeenGen != gen {
                        resizeSpringUnseenKeysScratch.append(k)
                    }
                    resizeSpringPruneKeysScratch.removeAll(keepingCapacity: true)
                    for k in resizeSpringUnseenKeysScratch {
                        if directSameColTrack {
                            resizeSpringPruneKeysScratch.append(k)
                            continue
                        }
                        guard var sp = resizeSprings[k] else { continue }
                        let curMinY = sp.rect.y
                        let curMaxY = sp.rect.y + sp.rect.w
                        if curMaxY < -140.0 || curMinY > vh + 140.0 {
                            resizeSpringPruneKeysScratch.append(k)
                            continue
                        }
                        guard let targetR = rs.currentLayout.rect(for: k) else {
                            resizeSpringPruneKeysScratch.append(k)
                            continue
                        }
                        let tgt = SIMD4<Float>(targetR.x, targetR.y - sy, targetR.w, targetR.h)
                        if dt > 0.0001 {
                            let d0 = sp.rect - tgt
                            let c2 = sp.vel + omega * d0
                            sp.rect = tgt + decay * (d0 + c2 * dt)
                            sp.vel = decay * (sp.vel - omega * c2 * dt)
                        }
                        let nextMinY = sp.rect.y
                        let nextMaxY = sp.rect.y + sp.rect.w
                        if nextMaxY < -140.0 || nextMinY > vh + 140.0 {
                            resizeSpringPruneKeysScratch.append(k)
                            continue
                        }
                        if sp.enterStart > 0.0 {
                            let elapsed = clampedNow - sp.enterStart
                            if elapsed < revealDuration {
                                let alpha = Self.smoothstep01(Float(max(0.0, elapsed) / revealDuration))
                                resizeSpringAlphaScratch[k] = alpha
                                anyRevealing = true
                            } else {
                                sp.enterStart = 0.0
                            }
                        }
                        sp.lastSeenGen = gen
                        resizeSprings[k] = sp
                        rectOverridesScratch[k] = SIMD4<Float>(sp.rect.x, sp.rect.y + sy, sp.rect.z, sp.rect.w)
                        anySpringMoving = true
                    }
                    for k in resizeSpringPruneKeysScratch {
                        resizeSprings.removeValue(forKey: k)
                    }
                }
                rs.springsActive = anySpringMoving || anyRevealing
            }
        }

        let inLiveWinResize = (window?.inLiveResize == true) || inLiveResize
        let presMatchesModel = !hasActiveCABoundsAnimation
        let springsSettled = !rs.useSpringMorph || !rs.springsActive || (now - rs.lastLayoutChangeTime > 0.60)

        if rs.settleRequested
            && !inLiveWinResize
            && presMatchesModel
            && springsSettled
            && abs(liveW - rs.renderedWidth) < 0.5
        {
            let finalLayout = rs.currentLayout
            let settledW = max(240.0, Float(bounds.width))
            let finalSY = rs.liveScrollY
            rs.settleWork?.cancel()
            resizeSession = nil // didSet clears springs & unconditionally restores presentsWithTransaction = false
            lastReportedViewportWidth = settledW
            lastLayoutIdentity = ObjectIdentifier(finalLayout)
            syncDocumentSize(forContentHeight: finalLayout.totalHeight, viewportWidth: CGFloat(settledW))
            st.commitViewportWidthOnly(settledW, layout: finalLayout, scrollY: finalSY)
            return false
        }

        resizeSession = rs
        return true
    }

    func willChangeLayout() {
        guard let st = appState, st.displayOptions.enableAnimations, let lay = activeLayout else { return }
        let sy = currentScrollY
        let vh = Float(max(200.0, bounds.height))
        lay.forEachVisibleRect(minY: sy - 260, maxY: sy + vh + 260, stamp: &dedupStamp, stampGen: &stampGen) { _, r in
            animatedRects[r.item_idx] = SIMD4<Float>(r.x, r.y, r.w, r.h)
        }
        if animatedRects.count > 420 {
            animatedRects.removeAll(keepingCapacity: true)
        }
    }

    func clearAnimatedRects() {
        animatedRects.removeAll(keepingCapacity: true)
        rectOverridesScratch.removeAll(keepingCapacity: true)
    }

    func syncLiveZoomHudState(for session: ZoomSession) {
        guard let st = appState else { return }
        let range = session.minCols...session.maxCols
        let cols = Self.nearestZoomRung(for: session.renderedFloatCols, in: range)
        let norm = Self.normalizedZoom(forFloatCols: session.renderedFloatCols, range: range)
        if st.hudState.liveZoomCols != cols {
            st.hudState.liveZoomCols = cols
        }
        if let curNorm = st.hudState.liveZoomNorm {
            if abs(curNorm - norm) > 0.002 {
                st.hudState.liveZoomNorm = norm
            }
        } else {
            st.hudState.liveZoomNorm = norm
        }
    }

    func clearLiveZoomHudState() {
        guard let st = appState else { return }
        if st.hudState.liveZoomCols != nil {
            st.hudState.liveZoomCols = nil
        }
        if st.hudState.liveZoomNorm != nil {
            st.hudState.liveZoomNorm = nil
        }
    }

    func captureFocalAnchor(atWindowPoint winPt: CGPoint?) -> ZoomFocalAnchor? {
        if let winPt, let lay = activeLayout {
            let docPt = documentView.convert(winPt, from: nil)
            let sy = currentScrollY
            let contentX = Float(docPt.x)
            let contentY = Float(docPt.y)

            var chosen: TroveCardRect?
            if let hitIdx = lay.hitTestItem(x: contentX, y: contentY), let hitRect = lay.rect(for: hitIdx) {
                chosen = hitRect
            } else {
                var bestDist = Float.greatestFiniteMagnitude
                lay.forEachVisibleRect(minY: contentY - 320.0, maxY: contentY + 320.0, stamp: &dedupStamp, stampGen: &stampGen) { _, r in
                    let dx = max(0.0, max(r.x - contentX, contentX - (r.x + r.w)))
                    let dy = max(0.0, max(r.y - contentY, contentY - (r.y + r.h)))
                    let d2 = dx * dx + dy * dy
                    if d2 < bestDist {
                        bestDist = d2
                        chosen = r
                    }
                }
            }

            if let r = chosen {
                let normX = min(1.0, max(0.0, (contentX - r.x) / max(1.0, r.w)))
                let normY = min(1.0, max(0.0, (contentY - r.y) / max(1.0, r.h)))
                return ZoomFocalAnchor(
                    itemIdx: r.item_idx,
                    normX: normX,
                    normY: normY,
                    targetScreenX: r.x + r.w * normX,
                    targetScreenY: (r.y - sy) + r.h * normY
                )
            }
        }
        guard let lay = activeLayout else { return nil }
        return captureViewportFocalAnchor(layout: lay, scrollY: currentScrollY, preferSelected: true, extraOffsetX: 0.0)
    }

    func captureViewportFocalAnchor(
        layout lay: TroveLayoutHandle,
        scrollY sy: Float,
        preferSelected: Bool,
        extraOffsetX: Float
    ) -> ZoomFocalAnchor? {
        let topPad = Float(topContentInset + displayedTopExtra)
        let botPad = Float(72.0 + displayedBottomExtra)
        let usableH = max(80.0, Float(bounds.height) - topPad - botPad)
        let centerScreenY = topPad + usableH * 0.44
        let centerScreenX = Float(bounds.width) * 0.5

        if preferSelected, let st = appState, let selIdx = st.primarySelectedIndex, let r = lay.rect(for: selIdx) {
            let screenTop = r.y - sy
            let screenBot = screenTop + r.h
            if screenBot >= topPad - 30.0 && screenTop <= Float(bounds.height) - 30.0 {
                return ZoomFocalAnchor(
                    itemIdx: r.item_idx,
                    normX: 0.5,
                    normY: 0.5,
                    targetScreenX: r.x + extraOffsetX + r.w * 0.5,
                    targetScreenY: screenTop + r.h * 0.5
                )
            }
        }

        let targetContentY = sy + centerScreenY
        let targetContentX = max(16.0, centerScreenX - extraOffsetX)
        var bestRect: TroveCardRect?
        var bestDist = Float.greatestFiniteMagnitude
        lay.forEachVisibleRect(minY: sy - 120.0, maxY: sy + Float(bounds.height) + 120.0, stamp: &dedupStamp, stampGen: &stampGen) { _, r in
            let cx = r.x + r.w * 0.5
            let cy = r.y + r.h * 0.5
            let dx = cx - targetContentX
            let dy = cy - targetContentY
            let d2 = dx * dx + dy * dy
            if d2 < bestDist {
                bestDist = d2
                bestRect = r
            }
        }
        guard let r = bestRect else { return nil }
        return ZoomFocalAnchor(
            itemIdx: r.item_idx,
            normX: 0.5,
            normY: 0.5,
            targetScreenX: r.x + extraOffsetX + r.w * 0.5,
            targetScreenY: (r.y - sy) + r.h * 0.5
        )
    }

    func clampedScrollY(for layout: TroveLayoutHandle, focal: ZoomFocalAnchor, pinnedToTop: Bool = false) -> Float {
        let (minSY, maxSY) = scrollYBounds(forContentHeight: layout.totalHeight)
        if pinnedToTop {
            return minSY
        }
        if let r = layout.rect(for: focal.itemIdx) {
            let rawY = r.y + r.h * focal.normY - focal.targetScreenY
            return min(maxSY, max(minSY, rawY))
        }
        return min(maxSY, max(minSY, resizeSession?.liveScrollY ?? currentScrollY))
    }

    func zoomLayerVerticalAnchor(
        for layout: TroveLayoutHandle,
        scrollY: Float,
        focal: ZoomFocalAnchor,
        visVhF: Float
    ) -> (contentY: Float, screenY: Float) {
        let (minSY, maxSY) = scrollYBounds(forContentHeight: layout.totalHeight)
        if scrollY <= minSY + 0.5 {
            let padTop: Float = 14.0
            return (padTop, padTop - minSY)
        }
        if maxSY > minSY + 1.0 && scrollY >= maxSY - 0.5 {
            let bottomY = layout.totalHeight
            return (bottomY, bottomY - maxSY)
        }
        if let r = layout.rect(for: focal.itemIdx) {
            return (r.y + r.h * focal.normY, (r.y - scrollY) + r.h * focal.normY)
        }
        return (scrollY + visVhF * 0.5, visVhF * 0.5)
    }

    func activeDisplayedZoomScale(for session: ZoomSession, vw: Float, st: AppState) -> Float {
        let gx = Float(st.displayOptions.gapX)
        let targetUnitW = Self.targetVisualUnitSize(
            forFloatCols: session.renderedFloatCols,
            in: session.minCols...session.maxCols,
            vw: vw,
            gx: gx,
            mode: st.layoutMode
        )
        let unitDisp = max(1.0, Self.visualUnitSize(forCols: session.displayedCols, vw: vw, gx: gx, mode: st.layoutMode))
        return max(1.0, targetUnitW / unitDisp)
    }

    func captureFocalAnchorInActiveZoom(session: ZoomSession, atWindowPoint winPt: CGPoint, st: AppState) -> ZoomFocalAnchor? {
        guard let lay = session.layoutsByCols[session.displayedCols] ?? session.layoutsByCols.values.first else {
            return nil
        }
        let scroll = session.scrollYByCols[session.displayedCols] ?? currentScrollY
        let vw = max(240.0, Float(bounds.width))
        let vh = Float(max(200.0, bounds.height))
        let pivotX = vw * 0.5
        let scale = activeDisplayedZoomScale(for: session, vw: vw, st: st)
        let (anchorContentY, anchorScreenY) = zoomLayerVerticalAnchor(
            for: lay,
            scrollY: scroll,
            focal: session.anchor,
            visVhF: vh
        )

        let localPt = convert(winPt, from: nil)
        let screenX = Float(localPt.x)
        let screenY = Float(bounds.height - localPt.y)
        let safeScale = max(0.20, scale)
        let contentX = pivotX + (screenX - pivotX) / safeScale
        let contentY = anchorContentY + (screenY - anchorScreenY) / safeScale

        var chosen: TroveCardRect?
        if let hitIdx = lay.hitTestItem(x: contentX, y: contentY), let hitRect = lay.rect(for: hitIdx) {
            chosen = hitRect
        } else {
            var bestDist = Float.greatestFiniteMagnitude
            lay.forEachVisibleRect(minY: contentY - 320.0, maxY: contentY + 320.0, stamp: &dedupStamp, stampGen: &stampGen) { _, r in
                let dx = max(0.0, max(r.x - contentX, contentX - (r.x + r.w)))
                let dy = max(0.0, max(r.y - contentY, contentY - (r.y + r.h)))
                let d2 = dx * dx + dy * dy
                if d2 < bestDist {
                    bestDist = d2
                    chosen = r
                }
            }
        }
        guard let r = chosen else { return nil }
        let normX = min(1.0, max(0.0, (contentX - r.x) / max(1.0, r.w)))
        let normY = min(1.0, max(0.0, (contentY - r.y) / max(1.0, r.h)))
        let currentScreenY = anchorScreenY + (r.y + r.h * normY - anchorContentY) * scale
        return ZoomFocalAnchor(
            itemIdx: r.item_idx,
            normX: normX,
            normY: normY,
            targetScreenX: pivotX,
            targetScreenY: currentScreenY
        )
    }

    func triggerZoomHandoff(in zs: inout ZoomSession, to nextCols: Int, now: CFTimeInterval) {
        let clampedNext = min(zs.maxCols, max(zs.minCols, nextCols))
        guard clampedNext != zs.displayedCols else { return }
        if let existingFrom = zs.handoffFromCols {
            let rawT = min(1.0, max(0.0, Float((now - zs.handoffStart) / max(0.01, zs.handoffDuration))))
            if let revTopAlpha = zs.handoffReverseTopAlpha {
                // Currently fading interrupted layer `existingFrom` down from `revTopAlpha -> 0` on top of opaque `displayedCols`
                if clampedNext == existingFrom {
                    let curTopAlpha = revTopAlpha * (1.0 - Self.smoothstep01(rawT))
                    let eqT = Double(min(0.84, max(0.0, curTopAlpha * 0.85)))
                    zs.handoffFromCols = zs.displayedCols
                    zs.displayedCols = clampedNext
                    zs.handoffReverseTopAlpha = nil
                    zs.handoffDuration = 0.135
                    zs.handoffStart = now - eqT * 0.135
                    return
                }
            } else if rawT < 0.45 {
                if clampedNext == existingFrom {
                    // Rapid reversal mid-handoff (DEFECT-Z1): never invert opaque base & partially-faded top layer.
                    if rawT < 0.18 {
                        zs.displayedCols = existingFrom
                        zs.handoffFromCols = nil
                        zs.handoffReverseTopAlpha = nil
                    } else {
                        let curAlphaB = Self.smoothstep01(rawT / 0.85)
                        let oldDisplayed = zs.displayedCols
                        zs.displayedCols = existingFrom
                        zs.handoffFromCols = oldDisplayed
                        zs.handoffStart = now
                        zs.handoffDuration = max(0.055, 0.135 * Double(curAlphaB))
                        zs.handoffReverseTopAlpha = curAlphaB
                    }
                    return
                }
                // Fast multi-rung sweep: keep original outgoing layer fading smoothly out
                zs.displayedCols = clampedNext
                return
            }
        }
        zs.handoffFromCols = zs.displayedCols
        zs.displayedCols = clampedNext
        zs.handoffStart = now
        zs.handoffDuration = 0.135
        zs.handoffReverseTopAlpha = nil
    }

    func updateZoomDisplayedRung(in zs: inout ZoomSession, now: CFTimeInterval, enableAnimations: Bool) {
        if zs.handoffFromCols != nil {
            let elapsed = now - zs.handoffStart
            if elapsed >= zs.handoffDuration {
                zs.handoffFromCols = nil
                zs.handoffReverseTopAlpha = nil
            }
        }

        let range = zs.minCols...zs.maxCols
        let fc = min(Float(zs.maxCols), max(Float(zs.minCols), zs.renderedFloatCols))
        if !enableAnimations {
            zs.displayedCols = Self.nearestZoomRung(for: fc, in: range)
            zs.handoffFromCols = nil
            zs.handoffReverseTopAlpha = nil
            return
        }

        let rungs = Self.zoomRungs(for: range)
        let (_, hiRung) = Self.bracketRungs(for: fc, in: range)
        let prevRung = rungs.last(where: { $0 < zs.displayedCols })
        let nextRung = rungs.first(where: { $0 > zs.displayedCols })
        let spTargetInt = zs.springTargetCols.map { min(zs.maxCols, max(zs.minCols, Int($0.rounded()))) }

        let logFC = logf(max(1.0, fc))
        let logDisp = logf(Float(max(1, zs.displayedCols)))

        // Switch UP (zooming out): +2.5% log-space hysteresis
        let allowUp = (spTargetInt == nil || spTargetInt! > zs.displayedCols)
        if allowUp, let nextR = nextRung {
            let logNext = logf(Float(max(1, nextR)))
            let upThreshold = logDisp + 0.025 * (logNext - logDisp)
            if logFC >= upThreshold {
                var dest = max(nextR, hiRung)
                if let sp = spTargetInt { dest = min(dest, sp) }
                triggerZoomHandoff(in: &zs, to: dest, now: now)
                return
            }
        }

        // Switch DOWN (zooming in): -6.0% log-space hysteresis (~8.5% total deadband) + minCols & springTarget guards
        let allowDown = (spTargetInt == nil || spTargetInt! < zs.displayedCols)
        if allowDown, let prevR = prevRung {
            let logPrev = logf(Float(max(1, prevR)))
            let downThreshold = logPrev - 0.06 * (logDisp - logPrev)
            if logFC <= downThreshold {
                var dest = min(prevR, hiRung)
                if let sp = spTargetInt { dest = max(dest, sp) }
                triggerZoomHandoff(in: &zs, to: dest, now: now)
                return
            }
            if prevR == zs.minCols && fc <= Float(zs.minCols) + 0.015 {
                triggerZoomHandoff(in: &zs, to: zs.minCols, now: now)
                return
            }
            if let sp = spTargetInt, sp <= prevR {
                let springReachThreshold = logPrev + 0.015 * (logDisp - logPrev)
                if logFC <= springReachThreshold {
                    triggerZoomHandoff(in: &zs, to: prevR, now: now)
                    return
                }
            }
        }
    }

    func ensureZoomBracketLayouts(in session: inout ZoomSession, st: AppState) {
        let vw = max(240.0, Float(bounds.width))
        let gx = Float(st.displayOptions.gapX)
        let range = session.minCols...session.maxCols
        let (loRung, hiRung) = Self.bracketRungs(for: session.renderedFloatCols, in: range)
        let (targetLo, targetHi) = Self.bracketRungs(for: session.targetFloatCols, in: range)

        var neededCols: Set<Int> = [loRung, hiRung, targetLo, targetHi, session.displayedCols]
        if let fromCols = session.handoffFromCols {
            neededCols.insert(fromCols)
        }
        if let spTarget = session.springTargetCols {
            neededCols.insert(min(session.maxCols, max(session.minCols, Int(spTarget.rounded()))))
        }

        let missingCols = Array(neededCols.filter { session.layoutsByCols[$0] == nil })
        if !missingCols.isEmpty {
            let computed = st.computeRungsDirect(viewportWidth: vw, colsList: missingCols)
            for (cols, lay) in computed {
                session.layoutsByCols[cols] = lay
                session.scrollYByCols[cols] = clampedScrollY(for: lay, focal: session.anchor, pinnedToTop: session.pinnedToTop)
            }
            for cols in missingCols where session.layoutsByCols[cols] == nil {
                let cw = Self.cardWidthForExactCols(cols, vw: vw, gx: gx)
                if let lay = st.computeLayoutDirect(viewportWidth: vw, cardWidth: cw) {
                    session.layoutsByCols[cols] = lay
                    session.scrollYByCols[cols] = clampedScrollY(for: lay, focal: session.anchor, pinnedToTop: session.pinnedToTop)
                }
            }
        }

        let maxCachedRungs = (st.matchedTotal > 100_000) ? 3 : 8
        if session.layoutsByCols.count > maxCachedRungs {
            let curLog = logf(max(1.0, session.renderedFloatCols))
            let sortedExtras = session.layoutsByCols.keys
                .filter { !neededCols.contains($0) }
                .sorted { abs(logf(Float($0)) - curLog) > abs(logf(Float($1)) - curLog) }
            for k in sortedExtras {
                if session.layoutsByCols.count <= maxCachedRungs { break }
                session.layoutsByCols.removeValue(forKey: k)
                session.scrollYByCols.removeValue(forKey: k)
            }
        }
    }

    func startOrReuseZoomSession(source: ZoomSession.Source, atWindowPoint winPt: CGPoint?) -> ZoomSession? {
        guard let st = appState, st.layoutMode != .list else { return nil }

        // Clean mutual-exclusion handoff if zoom starts during an active resize session
        if let rs = resizeSession {
            let curBoundsW = max(240.0, Float(bounds.width))
            let handedLayout: TroveLayoutHandle
            let handedW: Float
            let handedSY: Float
            if abs(rs.renderedWidth - curBoundsW) > 1.0,
               let recomputed = st.computeLayoutDirect(viewportWidth: curBoundsW, cardWidth: liveCardWidth)
            {
                handedLayout = recomputed
                handedW = curBoundsW
                if rs.pinnedToTop {
                    handedSY = -Float(topContentInset + displayedTopExtra)
                } else if let focal = rs.focalAnchor {
                    handedSY = clampedScrollY(for: recomputed, focal: focal, pinnedToTop: false)
                } else {
                    let (minSY, maxSY) = scrollYBounds(forContentHeight: recomputed.totalHeight)
                    handedSY = min(maxSY, max(minSY, rs.liveScrollY))
                }
            } else {
                handedLayout = rs.currentLayout
                handedW = rs.renderedWidth
                handedSY = rs.liveScrollY
            }
            rs.settleWork?.cancel()
            resizeSession = nil // didSet clears springs & unconditionally restores presentsWithTransaction = false
            lastReportedViewportWidth = handedW
            lastLayoutIdentity = ObjectIdentifier(handedLayout)
            syncDocumentSize(forContentHeight: handedLayout.totalHeight, viewportWidth: CGFloat(handedW))
            setScrollY(handedSY)
            st.viewportWidth = handedW
            st.layoutHandle = handedLayout
            st.layoutCols = handedLayout.cols
        }

        guard let curLayout = activeLayout else { return nil }
        syncSubViewFramesAndDrawable()
        smoothScrollTargetY = nil
        clearAnimatedRects()

        // Immediately clear stale pre-zoom overlay chrome (RC-3.1)
        overlayChromeAlpha = 0.0
        renderer?.beginOverlayChromeCollection()

        let vw = max(240.0, Float(bounds.width))
        let gx = Float(st.displayOptions.gapX)
        let range = Self.columnRange(forViewportWidth: vw, gapX: gx)

        if var existing = zoomSession {
            let oldAnchor = existing.anchor
            existing.source = source
            existing.minCols = range.lowerBound
            existing.maxCols = range.upperBound
            existing.renderedFloatCols = min(Float(range.upperBound), max(Float(range.lowerBound), existing.renderedFloatCols))
            if source != .animatedStep {
                // Resume cleanly from current on-screen renderedFloatCols instead of lurching
                // toward an abandoned previous spring snap target.
                existing.targetFloatCols = existing.renderedFloatCols
                existing.springVelocity = 0.0
            } else {
                existing.targetFloatCols = min(Float(range.upperBound), max(Float(range.lowerBound), existing.targetFloatCols))
            }
            existing.displayedCols = min(range.upperBound, max(range.lowerBound, existing.displayedCols))
            if let fromCols = existing.handoffFromCols,
               (fromCols < range.lowerBound || fromCols > range.upperBound || fromCols == existing.displayedCols)
            {
                existing.handoffFromCols = nil
                existing.handoffReverseTopAlpha = nil
            }
            existing.springTargetCols = nil
            if let winPt, let newAnchor = captureFocalAnchorInActiveZoom(session: existing, atWindowPoint: winPt, st: st) {
                let vh = Float(max(200.0, bounds.height))
                var acceptNewAnchor = true
                if !existing.pinnedToTop,
                   let layDisp = existing.layoutsByCols[existing.displayedCols],
                   let rDisp = layDisp.rect(for: newAnchor.itemIdx)
                {
                    let (minSY, maxSY) = scrollYBounds(forContentHeight: layDisp.totalHeight)
                    let prevDispScroll = existing.scrollYByCols[existing.displayedCols] ?? currentScrollY
                    let wasEdgeClamped = (prevDispScroll <= minSY + 0.5) || (maxSY > minSY + 1.0 && prevDispScroll >= maxSY - 0.5)
                    let rawDispScroll = (rDisp.y + rDisp.h * newAnchor.normY) - newAnchor.targetScreenY
                    let wouldEdgeClamp = (rawDispScroll <= minSY + 0.5) || (maxSY > minSY + 1.0 && rawDispScroll >= maxSY - 0.5)
                    if !wasEdgeClamped && wouldEdgeClamp {
                        acceptNewAnchor = false
                    }
                }
                if acceptNewAnchor {
                    var preservedHandoffScroll: Float? = nil
                    if let fromCols = existing.handoffFromCols,
                       let layOut = existing.layoutsByCols[fromCols],
                       let oldScrollOut = existing.scrollYByCols[fromCols]
                    {
                        if existing.pinnedToTop {
                            let (minSYOut, _) = scrollYBounds(forContentHeight: layOut.totalHeight)
                            preservedHandoffScroll = minSYOut
                        } else if let rOutNew = layOut.rect(for: newAnchor.itemIdx) {
                            let targetUnitW = Self.targetVisualUnitSize(
                                forFloatCols: existing.renderedFloatCols,
                                in: existing.minCols...existing.maxCols,
                                vw: vw,
                                gx: gx,
                                mode: st.layoutMode
                            )
                            let unitOut = max(1.0, Self.visualUnitSize(forCols: fromCols, vw: vw, gx: gx, mode: st.layoutMode))
                            let scaleOut = max(1.0, targetUnitW / unitOut)
                            let (oldContentYOut, oldScreenYOut) = zoomLayerVerticalAnchor(
                                for: layOut,
                                scrollY: oldScrollOut,
                                focal: oldAnchor,
                                visVhF: vh
                            )
                            let newContentYOut = rOutNew.y + rOutNew.h * newAnchor.normY
                            let newScreenYOut = oldScreenYOut + (newContentYOut - oldContentYOut) * scaleOut
                            let (minSYOut, maxSYOut) = scrollYBounds(forContentHeight: layOut.totalHeight)
                            preservedHandoffScroll = min(maxSYOut, max(minSYOut, newContentYOut - newScreenYOut))
                        } else {
                            preservedHandoffScroll = oldScrollOut
                        }
                    }

                    existing.anchor = newAnchor
                    for (c, lay) in existing.layoutsByCols {
                        if let fromCols = existing.handoffFromCols, c == fromCols, let kept = preservedHandoffScroll {
                            existing.scrollYByCols[c] = kept
                        } else {
                            existing.scrollYByCols[c] = clampedScrollY(for: lay, focal: newAnchor, pinnedToTop: existing.pinnedToTop)
                        }
                    }
                }
            }
            return existing
        }

        let curCols = min(range.upperBound, max(range.lowerBound, curLayout.cols))
        guard let anchor = captureFocalAnchor(atWindowPoint: winPt) else { return nil }

        let (minSY, maxSY) = scrollYBounds(forContentHeight: curLayout.totalHeight)
        let curSY = min(maxSY, max(minSY, currentScrollY))
        let pinnedToTop = (curSY <= minSY + 6.0)
        let initialSY = pinnedToTop ? minSY : curSY

        return ZoomSession(
            source: source,
            anchor: anchor,
            pinnedToTop: pinnedToTop,
            minCols: range.lowerBound,
            maxCols: range.upperBound,
            targetFloatCols: Float(curCols),
            renderedFloatCols: Float(curCols),
            displayedCols: curCols,
            handoffFromCols: nil,
            handoffStart: 0.0,
            handoffDuration: 0.135,
            springTargetCols: nil,
            springVelocity: 0.0,
            layoutsByCols: [curCols: curLayout],
            scrollYByCols: [curCols: initialSY]
        )
    }

    func commitZoomSession(cols targetCols: Int, session: ZoomSession) {
        guard let st = appState else {
            zoomSession = nil
            return
        }
        let c = min(session.maxCols, max(session.minCols, targetCols))
        let vw = max(240.0, Float(bounds.width))
        let gx = Float(st.displayOptions.gapX)
        let cw = Self.cardWidthForExactCols(c, vw: vw, gx: gx)

        let finalLayout: TroveLayoutHandle
        if let cached = session.layoutsByCols[c] {
            finalLayout = cached
        } else if let built = st.computeLayoutDirect(viewportWidth: vw, cardWidth: cw) {
            finalLayout = built
        } else {
            zoomSession = nil
            st.commitCardWidth(cw)
            return
        }

        let finalScrollY = session.scrollYByCols[c] ?? clampedScrollY(for: finalLayout, focal: session.anchor, pinnedToTop: session.pinnedToTop)
        zoomSession = nil
        st.commitZoomLayout(finalLayout, cardWidth: cw, scrollY: finalScrollY)
    }

    func applyCommittedZoomLayout(_ layout: TroveLayoutHandle, cardWidth cw: Float, scrollY: Float) {
        lastLayoutIdentity = ObjectIdentifier(layout)
        liveCardWidth = cw
        syncDocumentSize()
        setScrollY(scrollY)
        requestRender()
    }

    func setLiveZoomNormalized(_ normalized: Float, isEnded: Bool) {
        guard let st = appState else { return }
        if st.layoutMode == .list || activeLayout == nil || activeLayout?.count == 0 {
            let vw = max(240.0, Float(bounds.width))
            let gx = Float(st.displayOptions.gapX)
            let range = Self.columnRange(forViewportWidth: vw, gapX: gx)
            let fc = Self.floatCols(forNormalized: normalized, range: range)
            let cw = Self.cardWidthForExactCols(Int(fc.rounded()), vw: vw, gx: gx)
            if isEnded { st.commitCardWidth(cw) } else { liveCardWidth = cw }
            return
        }
        guard var session = startOrReuseZoomSession(source: .slider, atWindowPoint: nil) else { return }
        let range = session.minCols...session.maxCols
        let targetFC = Self.floatCols(forNormalized: normalized, range: range)
        session.targetFloatCols = targetFC
        if !st.displayOptions.enableAnimations {
            session.renderedFloatCols = targetFC
            session.displayedCols = Self.nearestZoomRung(for: targetFC, in: range)
            session.handoffFromCols = nil
        }
        let gx = Float(st.displayOptions.gapX)
        let vw = max(240.0, Float(bounds.width))
        liveCardWidth = Self.cardWidthForExactCols(Int(targetFC.rounded()), vw: vw, gx: gx)
        ensureZoomBracketLayouts(in: &session, st: st)

        if isEnded {
            let snapCols = Self.nearestZoomRung(for: targetFC, in: range)
            if !st.displayOptions.enableAnimations
                || (abs(Float(snapCols) - session.renderedFloatCols) < 0.002
                    && session.displayedCols == snapCols
                    && session.handoffFromCols == nil)
            {
                commitZoomSession(cols: snapCols, session: session)
            } else {
                session.targetFloatCols = Float(snapCols)
                session.springTargetCols = Float(snapCols)
                zoomSession = session
                syncLiveZoomHudState(for: session)
            }
        } else {
            zoomSession = session
            syncLiveZoomHudState(for: session)
        }
        requestRender()
    }

    func stepZoomColumns(_ deltaSteps: Int) {
        guard let st = appState, st.layoutMode != .list, activeLayout != nil else { return }
        let prevVelocity = zoomSession?.springVelocity ?? 0.0
        let prevBaseTarget = zoomSession?.springTargetCols.map { Int($0.rounded()) }
        guard var session = startOrReuseZoomSession(source: .animatedStep, atWindowPoint: nil) else { return }
        session.springVelocity = prevVelocity
        let range = session.minCols...session.maxCols
        let rungs = Self.zoomRungs(for: range)
        let curCols = prevBaseTarget ?? Self.nearestZoomRung(for: session.targetFloatCols, in: range)
        let curIdx = rungs.firstIndex(of: curCols)
            ?? rungs.enumerated().min(by: { abs($0.element - curCols) < abs($1.element - curCols) })?.offset
            ?? 0
        let nextIdx = min(rungs.count - 1, max(0, curIdx + deltaSteps))
        let nextCols = rungs[nextIdx]
        if !st.displayOptions.enableAnimations
            || (nextCols == Self.nearestZoomRung(for: session.renderedFloatCols, in: range)
                && abs(session.renderedFloatCols - Float(nextCols)) < 0.002
                && session.displayedCols == nextCols
                && session.handoffFromCols == nil)
        {
            commitZoomSession(cols: nextCols, session: session)
            return
        }
        session.targetFloatCols = Float(nextCols)
        session.springTargetCols = Float(nextCols)
        ensureZoomBracketLayouts(in: &session, st: st)
        zoomSession = session
        syncLiveZoomHudState(for: session)
        requestRender()
    }

    func resetZoomToDefault() {
        guard let st = appState, st.layoutMode != .list else { return }
        let vw = max(240.0, Float(bounds.width))
        let gx = Float(st.displayOptions.gapX)
        let range = Self.columnRange(forViewportWidth: vw, gapX: gx)
        let rawDefaultCols = Self.colsForCardWidth(220.0, vw: vw, gx: gx)
        let defaultCols = Self.nearestZoomRung(for: Float(rawDefaultCols), in: range)
        if activeLayout == nil || !st.displayOptions.enableAnimations {
            st.commitCardWidth(Self.cardWidthForExactCols(defaultCols, vw: vw, gx: gx))
            return
        }
        guard var session = startOrReuseZoomSession(source: .animatedStep, atWindowPoint: nil) else { return }
        session.targetFloatCols = Float(defaultCols)
        session.springTargetCols = Float(defaultCols)
        ensureZoomBracketLayouts(in: &session, st: st)
        zoomSession = session
        syncLiveZoomHudState(for: session)
        requestRender()
    }

    // MARK: - 120Hz Active-Only Interaction Animations

    func stepInteractionAnimations(
        now: CFTimeInterval,
        selected: Set<UInt32>,
        primary: UInt32? = nil,
        layout: TroveLayoutHandle?,
        enableAnimations: Bool
    ) -> Bool {
        let shouldAnimate = enableAnimations && !cachedReduceMotion
        let refreshHz = max(60.0, Double(window?.screen?.maximumFramesPerSecond ?? 120))
        let nominalDt = Float(1.0 / refreshHz)
        let clampedAnimNow = max(lastAnimTime, now)
        let isIdleWake = displayLinkWasPaused || lastAnimTime <= 0.0 || (clampedAnimNow - lastAnimTime) > 0.12
        let rawDt = isIdleWake ? nominalDt : Float(clampedAnimNow - lastAnimTime)
        let dt = min(Float(1.0 / 24.0), max(Float(1.0 / 240.0), rawDt))
        lastAnimTime = clampedAnimNow
        displayLinkWasPaused = false
        let alpha = 1.0 - exp(-dt * 18.0)
        let selectAlpha = 1.0 - exp(-dt * 28.0)
        var animating = false

        // Smart floating top/bottom headroom lockstep glide (zero jump when scrolled down)
        let kHeadroom = 1.0 - exp(-dt * 22.0)
        var headroomInsetsDirty = false
        var nextHeadroomScrollY: Float? = nil

        if abs(displayedTopExtra - floatingTopExtra) > 0.05 {
            if !shouldAnimate {
                displayedTopExtra = floatingTopExtra
            } else {
                let next = displayedTopExtra + (floatingTopExtra - displayedTopExtra) * CGFloat(kHeadroom)
                if abs(floatingTopExtra - next) <= 0.25 {
                    displayedTopExtra = floatingTopExtra
                } else {
                    displayedTopExtra = next
                    animating = true
                }
            }
            headroomInsetsDirty = true
            if lockTopDuringHeadroomAnim {
                nextHeadroomScrollY = -Float(topContentInset + displayedTopExtra)
            }
            if abs(displayedTopExtra - floatingTopExtra) <= 0.05 {
                lockTopDuringHeadroomAnim = false
            }
        } else if lockTopDuringHeadroomAnim {
            displayedTopExtra = floatingTopExtra
            lockTopDuringHeadroomAnim = false
        }

        if abs(displayedBottomExtra - floatingBottomExtra) > 0.05 {
            if !shouldAnimate {
                displayedBottomExtra = floatingBottomExtra
            } else {
                let next = displayedBottomExtra + (floatingBottomExtra - displayedBottomExtra) * CGFloat(kHeadroom)
                if abs(floatingBottomExtra - next) <= 0.25 {
                    displayedBottomExtra = floatingBottomExtra
                } else {
                    displayedBottomExtra = next
                    animating = true
                }
            }
            headroomInsetsDirty = true
            if lockBottomDuringHeadroomAnim && nextHeadroomScrollY == nil {
                let minY = -Float(topContentInset + displayedTopExtra)
                let docH = Float(documentView.frame.height)
                let vh = Float(bounds.height)
                let botIns = Float(72.0 + displayedBottomExtra)
                nextHeadroomScrollY = max(minY, docH + botIns - vh)
            }
            if abs(displayedBottomExtra - floatingBottomExtra) <= 0.05 {
                lockBottomDuringHeadroomAnim = false
            }
        } else if lockBottomDuringHeadroomAnim {
            displayedBottomExtra = floatingBottomExtra
            lockBottomDuringHeadroomAnim = false
        }

        if headroomInsetsDirty {
            applyScrollContentInsets(targetScrollY: nextHeadroomScrollY ?? currentScrollY)
        }

        if let targetY = smoothScrollTargetY {
            let minY = -Float(scrollView.contentInsets.top)
            let maxY = max(minY, Float(documentView.frame.height + scrollView.contentInsets.bottom - bounds.height))
            let clampedTarget = min(maxY, max(minY, targetY))
            if !shouldAnimate {
                setScrollY(clampedTarget, resetVelocity: false)
                smoothScrollTargetY = nil
            } else {
                let curY = currentScrollY
                let kScroll = 1.0 - exp(-dt * 20.0)
                let nextY = curY + (clampedTarget - curY) * kScroll
                if abs(clampedTarget - nextY) <= 0.4 {
                    setScrollY(clampedTarget, resetVelocity: false)
                    smoothScrollTargetY = nil
                } else {
                    setScrollY(nextY, resetVelocity: false)
                    animating = true
                }
            }
        }

        // Hover active-only transition map (removed once settled at 0.0 or 1.0)
        if hoveredIdx != prevHoveredIdx {
            if shouldAnimate {
                if let old = prevHoveredIdx, hoverAnim[old] == nil {
                    hoverAnim[old] = 1.0
                }
                if let cur = hoveredIdx, hoverAnim[cur] == nil {
                    hoverAnim[cur] = 0.0
                }
            } else {
                hoverAnim.removeAll(keepingCapacity: true)
            }
            prevHoveredIdx = hoveredIdx
        }
        if !hoverAnim.isEmpty {
            if !shouldAnimate {
                hoverAnim.removeAll(keepingCapacity: true)
            } else {
                for key in Array(hoverAnim.keys) {
                    let target: Float = (hoveredIdx == key) ? 1.0 : 0.0
                    let cur = hoverAnim[key] ?? 0.0
                    let next = cur + (target - cur) * alpha
                    if abs(target - next) <= 0.004 {
                        hoverAnim.removeValue(forKey: key)
                    } else {
                        hoverAnim[key] = next
                        animating = true
                    }
                }
            }
        }

        // Selection active-only transition map (lightweight O(1) CoW check + crisp ~110ms settle + safe >256 swap snap)
        let selectionChanged = (selected.count != prevSelectedCount)
            || (primary != prevSelectedPrimary)
            || (selected != prevSelectedSnapshot)
        if selectionChanged {
            if !shouldAnimate
                || abs(selected.count - prevSelectedCount) > 256
                || (selected.count > 256 && prevSelectedCount > 256)
            {
                selectAnim.removeAll(keepingCapacity: true)
            } else {
                var deltaCount = 0
                var exceeded = false
                for added in selected where !prevSelectedSnapshot.contains(added) {
                    deltaCount += 1
                    if deltaCount > 256 {
                        exceeded = true
                        break
                    }
                    if selectAnim[added] == nil { selectAnim[added] = 0.0 }
                }
                if !exceeded {
                    for removed in prevSelectedSnapshot where !selected.contains(removed) {
                        deltaCount += 1
                        if deltaCount > 256 {
                            exceeded = true
                            break
                        }
                        if selectAnim[removed] == nil { selectAnim[removed] = 1.0 }
                    }
                }
                if exceeded {
                    selectAnim.removeAll(keepingCapacity: true)
                }
            }
            prevSelectedSnapshot = selected
            prevSelectedCount = selected.count
            prevSelectedPrimary = primary
        }
        if !selectAnim.isEmpty {
            if !shouldAnimate {
                selectAnim.removeAll(keepingCapacity: true)
            } else {
                for key in Array(selectAnim.keys) {
                    let target: Float = selected.contains(key) ? 1.0 : 0.0
                    let cur = selectAnim[key] ?? 0.0
                    let next = cur + (target - cur) * selectAlpha
                    if abs(target - next) <= 0.01 {
                        selectAnim.removeValue(forKey: key)
                    } else {
                        selectAnim[key] = next
                        animating = true
                    }
                }
            }
        }

        if resizeSession == nil {
            if !shouldAnimate {
                animatedRects.removeAll(keepingCapacity: true)
                rectOverridesScratch.removeAll(keepingCapacity: true)
            } else if !animatedRects.isEmpty, zoomSession == nil, let layout {
                let morphAlpha = 1.0 - exp(-dt * 24.0)
                rectOverridesScratch.removeAll(keepingCapacity: true)
                for key in Array(animatedRects.keys) {
                    guard let cur = animatedRects[key], let targetRect = layout.rect(for: key) else {
                        animatedRects.removeValue(forKey: key)
                        continue
                    }
                    let tgt = SIMD4<Float>(targetRect.x, targetRect.y, targetRect.w, targetRect.h)
                    let delta = tgt - cur
                    let maxDiff = max(max(abs(delta.x), abs(delta.y)), max(abs(delta.z), abs(delta.w)))
                    if maxDiff <= 0.45 {
                        animatedRects.removeValue(forKey: key)
                    } else {
                        let next = cur + delta * morphAlpha
                        animatedRects[key] = next
                        rectOverridesScratch[key] = next
                        animating = true
                    }
                }
            } else {
                rectOverridesScratch.removeAll(keepingCapacity: true)
            }
        }

        if var zs = zoomSession, let st = appState {
            if let target = zs.springTargetCols {
                let omega: Float = 24.0
                let decay = expf(-omega * dt)
                let d0 = zs.renderedFloatCols - target
                let c2 = zs.springVelocity + omega * d0
                zs.renderedFloatCols = min(Float(zs.maxCols), max(Float(zs.minCols), target + decay * (d0 + c2 * dt)))
                zs.springVelocity = decay * (zs.springVelocity - omega * c2 * dt)
                zs.targetFloatCols = target

                updateZoomDisplayedRung(in: &zs, now: now, enableAnimations: enableAnimations)
                ensureZoomBracketLayouts(in: &zs, st: st)

                let finalCols = min(zs.maxCols, max(zs.minCols, Int(target.rounded())))
                if abs(target - zs.renderedFloatCols) < 0.0015 && abs(zs.springVelocity) < 0.015 {
                    zs.renderedFloatCols = Float(finalCols)
                    zs.springVelocity = 0.0
                    if zs.displayedCols != finalCols {
                        triggerZoomHandoff(in: &zs, to: finalCols, now: now)
                        ensureZoomBracketLayouts(in: &zs, st: st)
                        zoomSession = zs
                        syncLiveZoomHudState(for: zs)
                        animating = true
                    } else if zs.handoffFromCols != nil {
                        zoomSession = zs
                        syncLiveZoomHudState(for: zs)
                        animating = true
                    } else {
                        commitZoomSession(cols: finalCols, session: zs)
                    }
                } else {
                    zoomSession = zs
                    syncLiveZoomHudState(for: zs)
                    animating = true
                }
            } else {
                let prevFC = zs.renderedFloatCols
                let kZoom = 1.0 - exp(-dt * 42.0)
                let nextFC = prevFC + (zs.targetFloatCols - prevFC) * kZoom
                if abs(zs.targetFloatCols - nextFC) <= 0.0005 {
                    zs.renderedFloatCols = zs.targetFloatCols
                    zs.springVelocity = 0.0
                } else {
                    let instVel = (nextFC - prevFC) / max(0.004, dt)
                    zs.springVelocity = zs.springVelocity * 0.5 + instVel * 0.5
                    zs.renderedFloatCols = nextFC
                }
                updateZoomDisplayedRung(in: &zs, now: now, enableAnimations: enableAnimations)
                ensureZoomBracketLayouts(in: &zs, st: st)
                zoomSession = zs
                syncLiveZoomHudState(for: zs)
                animating = true
            }
        }

        // Overlay chrome immediately hidden during resize/zoom motion (zero frozen badges),
        // then smoothly fades back in once settled.
        if resizeSession != nil || zoomSession != nil {
            overlayChromeAlpha = 0.0
        } else if !enableAnimations {
            overlayChromeAlpha = 1.0
        } else if overlayChromeAlpha < 0.996 {
            let kOv = 1.0 - exp(-dt * 18.0)
            let nextOv = overlayChromeAlpha + (1.0 - overlayChromeAlpha) * kOv
            if nextOv >= 0.996 {
                overlayChromeAlpha = 1.0
            } else {
                overlayChromeAlpha = nextOv
                animating = true
            }
        } else {
            overlayChromeAlpha = 1.0
        }

        let timeSinceScroll = now - lastScrollTime
        if timeSinceScroll < 0.08 {
            animating = true
        } else if scrollVelocity > 0.0 {
            scrollVelocity = 0.0
            scrollSignedVelocity = 0.0
        }

        let activeNow = (resizeSession != nil) || (zoomSession != nil) || (scrollVelocity > 80.0) || (timeSinceScroll < 0.08)
        notifyInteractionActivity(activeNow)

        return animating
    }
}
