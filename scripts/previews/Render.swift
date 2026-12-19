import AppKit
import SwiftUI
import WidgetKit

/// Render the native views with synthetic data and no polling.
@main
struct PreviewExport {
    static let scale: CGFloat = 3

    @MainActor static func main() throws {
        let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        NSApplication.shared.setActivationPolicy(.prohibited)
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = UsageStore(directory: directory)
        store.configuration = Configuration()
        store.configuration.appearance = "dark"
        let now = Date().timeIntervalSince1970
        for (index, provider) in [Provider.gptmock, .claude, .claude].enumerated() {
            let source = Source(name: ["GPTMock · 01", "Claude · 02", "Claude · 03"][index],
                                container: "demo-source-\(index + 1)", provider: provider)
            store.configuration.sources.append(source)
            let short = UsageWindow(id: "session", title: "5-hour window", scope: "All models",
                                    usedPercent: [42, 67, 12][index], resetsAt: now + [8310, 2910, 5310][index])
            let weekly = UsageWindow(id: "weekly", title: "Weekly window", scope: "All models",
                                     usedPercent: [23, 51, 34.5][index], resetsAt: now + [224000, 112000, 379000][index])
            let runtime = ProviderRuntime(providerVersion: index == 0 ? "2026.12.12" : "2.1.352",
                adapterID: index == 0 ? "codex-wham-v1" : "claude-oauth-v2", protocolVersion: 1,
                resetSupported: false, compatibility: "This runtime is validated with the selected adapter. Live schema and reset eligibility checks still apply.",
                compatibilityStatus: "verified")
            let extras: [ExtraUsage?] = [
                ExtraUsage(title: "Codex credits", enabled: true, balance: 500, unit: "credits"),
                ExtraUsage(title: "Extra usage · monthly", enabled: true, used: 12, limit: 50, unit: "USD"),
                nil
            ]
            let grant = ResetGrant(id: "demo", title: "Full reset", scope: "All models", count: index,
                                   expiresAt: now + 604800, usableNow: false, canReview: false)
            let snapshot = UsageSnapshot(runtime: runtime, provider: provider, accountKey: "demo-\(index)",
                plan: "Demo plan", capturedAt: now, windows: index == 2 ? [weekly] : [short, weekly],
                extra: extras[index], resets: ResetInventory(state: "available", message: "Demo only", items: [grant]),
                offers: [], models: [], warnings: [])
            store.states[source.id] = SourceState(snapshot: snapshot, isLive: true)
        }
        store.configuration.menuAccountIDs = store.accounts.map(\.id)
        for (tab, height) in [("overview", 900), ("sources", 1005), ("settings", 1020)] {
            try render(MainView(compact: false, tab: tab).environmentObject(store),
                       size: NSSize(width: 580, height: height), name: tab, output: output)
        }
        let accounts = store.widgetAccounts
        for (name, family, size, count) in [("widget-small", WidgetFamily.systemSmall, NSSize(width: 180, height: 180), 1),
            ("widget-medium", .systemMedium, NSSize(width: 380, height: 180), 2),
            ("widget-large", .systemLarge, NSSize(width: 380, height: 380), 3)] {
            let view = UsageWidgetView(family: family, entry: UsageEntry(date: .now, accounts: Array(accounts.prefix(count))))
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            try render(view, size: size, name: name, output: output)
            if family == .systemLarge {
                try render(view, size: size, name: "widget-large-light", output: output, scheme: .light)
            }
        }
        let menu = HStack(spacing: 6) {
            Image(nsImage: previewMeters(store.accounts.map {
                ($0.state.snapshot?.mostUsed, $0.provider == .gptmock ? .systemMint : .systemOrange)
            }))
            Text(store.menuTitle).font(.system(size: 13)).monospacedDigit()
        }.frame(width: 240, height: 42).background(Color(nsColor: .windowBackgroundColor))
        try render(menu, size: .init(width: 240, height: 42), name: "menu-bar", output: output)
    }

    @MainActor static func render<V: View>(_ view: V, size: NSSize, name: String, output: URL, scheme: ColorScheme = .dark) throws {
        NSApplication.shared.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        let content = view.frame(width: size.width, height: size.height)
            .environment(\.colorScheme, scheme)
            .environment(\.controlActiveState, .key)
            .environment(\.displayScale, scale)
            .environment(\.locale, Locale(identifier: "en_US"))
        let bitmap: NSBitmapImageRep
        if name.hasPrefix("widget-") || name == "menu-bar" {
            let renderer = ImageRenderer(content: content)
            renderer.scale = scale
            bitmap = NSBitmapImageRep(cgImage: renderer.cgImage!)
        } else {
            // Native controls and scroll views require an AppKit drawing surface.
            let surface = PreviewWindow(contentRect: NSRect(origin: .zero, size: size),
                                        styleMask: .borderless, backing: .buffered, defer: false)
            let host = NSHostingView(rootView: content)
            surface.contentView = host
            host.frame = NSRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            prepare(host.layer)
            bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale),
                pixelsHigh: Int(size.height * scale), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            bitmap.size = size
            host.cacheDisplay(in: host.bounds, to: bitmap)
            surface.contentView = nil
        }
        precondition(bitmap.pixelsWide == Int(size.width * scale) && bitmap.pixelsHigh == Int(size.height * scale))
        try bitmap.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent("\(name).png"))
    }

    // Let symbol images keep their native content. Draw text and shapes at the target scale.
    @MainActor static func prepare(_ layer: CALayer?) {
        guard let layer else { return }
        if layer.contents == nil {
            layer.contentsScale = scale
            layer.rasterizationScale = scale
        }
        for child in layer.sublayers ?? [] { prepare(child) }
    }
}

private final class PreviewWindow: NSWindow {
    override var backingScaleFactor: CGFloat { PreviewExport.scale }
}
