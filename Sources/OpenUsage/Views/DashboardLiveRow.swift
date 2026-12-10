import SwiftUI

struct DashboardLiveRow: View {
    let line: DashboardLine
    var resetClaim: ResetClaimService?
    var breakdown: UsageBreakdown?
    var accountStatus = AccountStatus()
    var snapshotDate: Date?
    var accountLines: [MetricLine] = []
    var resetPreview: ResetPreview?
    var onResetPreview: (ResetPreview?) -> Void = { _ in }
    var onToggleMeterStyle: (() -> Void)?
    var onToggleResetDisplay: (() -> Void)?

    @Environment(\.reduceAnimations) private var reduceAnimations
    @Environment(\.colorScheme) private var colorScheme
    @State private var hover = HoverPopoverState()

    var body: some View {
        Group {
            if line.data.resetsAt != nil || !line.data.expiriesAt.isEmpty {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    row(now: context.date)
                }
            } else {
                row(now: Date())
            }
        }
        .onDisappear { hover.dismiss() }
    }

    private func row(now: Date) -> some View {
        let usedAfter = resetPreview.flatMap { ResetPreview.usedAfter($0.scope, lines: accountLines)[line.descriptor.metricLabel] }
        return DashboardMetricRow(
            model: line.data.dashboardRow(now: now),
            onToggleMeterStyle: line.data.hasMeterStyleToggle ? onToggleMeterStyle : nil,
            onToggleResetDisplay: onToggleResetDisplay,
            paceTooltip: line.data.paceTooltip(now: now),
            valueTooltip: line.data.meterStyleTooltip,
            resetTooltip: line.data.resetTooltip(now: now),
            previewFill: usedAfter.flatMap(line.data.fill(afterUsed:)),
            previewValue: usedAfter.flatMap(line.data.previewValueText(afterUsed:)),
            onResetHover: { inside in
                onResetPreview(inside ? ResetPreview(accountID: line.descriptor.providerID, scope: .line(line.descriptor.metricLabel)) : nil)
            },
            figure: figure
        )
    }

    private var figure: (AnyView) -> AnyView {
        // Below the row: hovering a reset previews it on the bars above, so the popover must not cover them.
        if line.data.showsResetExpiries { return { AnyView(hoverTrigger($0, arrowEdge: .bottom) { resetsDetail }) } }
        if case let .window(window, _, _) = line.descriptor.historyRow {
            return {
                AnyView(hoverTrigger($0) {
                    UsageBreakdownDetail(
                        content: breakdown.map(UsageBreakdownDetail.Content.reported)
                            ?? .saved(window, figures: line.data.unboundedFigures, status: accountStatus, date: snapshotDate),
                        provider: provider,
                        animates: !reduceAnimations,
                        onCopy: copy,
                        onHoverChange: { inside in hover.detailHover(inside) }
                    )
                })
            }
        }
        return { $0 }
    }

    private var provider: Provider {
        Provider(id: line.descriptor.providerID, kind: line.descriptor.providerKind)
    }

    private func copy(_ breakdown: UsageBreakdown, showing figure: ModelFigure) -> Bool {
        let card = UsageBreakdownShareCard(provider: provider, breakdown: breakdown, figure: figure, appearance: colorScheme)
        return ShareCardRenderer.copy(card, named: line.descriptor.id)
    }

    private func hoverTrigger<Detail: View>(
        _ figure: AnyView, arrowEdge: Edge = .top, @ViewBuilder detail: @escaping () -> Detail) -> some View {
        let lit = hover.overInline || hover.isPresented
        return Button(action: hover.openDetails) { figure }
            .buttonStyle(.plain)
            .accessibilityHint("Show details")
            .hoverHighlight(lit)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                if case .active = phase { hover.inlineHover(true) } else { hover.inlineHover(false) }
            }
            .motionAwareHoverPopover(
                isPresented: Binding(
                    get: { hover.isPresented },
                    // A click-outside dismiss removes the detail view without an `.ended` hover event,
                    // so a plain assignment would strand the hover bookkeeping and block future hides.
                    set: { if !$0 { hover.dismiss() } }
                ),
                reduceAnimations: reduceAnimations,
                arrowEdge: arrowEdge,
                content: detail
            )
    }

    private var resetsDetail: some View {
        RateLimitResetsDetail(
            count: line.data.resetCreditCount,
            expiries: line.data.expiriesAt,
            credits: resetClaim?.credits ?? [],
            showsActions: hover.openedExplicitly,
            onHoverChange: { inside in hover.detailHover(inside) },
            onPinChange: { pinned in hover.setPinned(pinned) },
            claim: resetClaim.flatMap { service in
                service.isClaimable ? { expiry, redeemRequestID in
                    await service.claim(creditExpiringAt: expiry, redeemRequestID: redeemRequestID)
                } : nil
            },
            confirmDetail: resetClaim?.confirmDetail,
            windowResets: resetClaim?.windowResets ?? [],
            claimWindowReset: resetClaim.map { service in
                { reset, requestID in await service.claim(reset, requestID: requestID) }
            },
            limitLines: accountLines,
            onPreview: { scope in
                onResetPreview(scope.map { ResetPreview(accountID: line.descriptor.providerID, scope: $0) })
            }
        )
    }
}
