//
//  AppSelector.swift
//  Holdfast
//
//  Created by apple on 2024/4/16.
//

import SwiftUI
import ScreenCaptureKit

struct AppSelector: View {
    @StateObject var viewModel = AppSelectorViewModel()
    @State private var selected = [SCRunningApplication]()
    @State private var selectedTab = 0
    @State private var hasPickedInitialTab = false
    @State private var autoStop = 0
    var appDelegate = AppDelegate.shared

    private var sortedDisplays: [(key: SCDisplay, value: [SCRunningApplication])] {
        viewModel.allApps.sorted(by: { $0.key.displayID < $1.key.displayID })
    }

    private var activeDisplay: SCDisplay? {
        let displays = sortedDisplays
        guard !displays.isEmpty else { return nil }
        return displays[min(max(0, selectedTab), displays.count - 1)].key
    }
    
    var body: some View {
        let allApps = sortedDisplays
        SelectorWindow(prompt: "Select one or more applications to record") {
            Group {
                if !viewModel.isReady {
                    ProgressView("Loading applications…")
                } else if allApps.isEmpty {
                    Text("No recordable applications found.")
                        .foregroundStyle(.secondary)
                } else {
                    TabView(selection: $selectedTab) {
                        ForEach(Array(allApps.enumerated()), id: \.element.key) { index, element in
                            let (screen, apps) = element
                            Group {
                                if apps.isEmpty {
                                    Text("No recordable applications on this display.")
                                        .foregroundStyle(.secondary)
                                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                                } else {
                                    ScrollView(.vertical) {
                                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 12)], spacing: 8) {
                                            ForEach(apps, id: \.self) { item in
                                                let name = item.applicationName != "" ? item.applicationName : item.bundleIdentifier
                                                Button {
                                                    if !selected.contains(item) {
                                                        selected.append(item)
                                                    } else {
                                                        selected.removeAll{ $0 == item }
                                                    }
                                                } label: {
                                                    VStack {
                                                        if let icon = viewModel.icon(for: item) {
                                                            Image(nsImage: icon)
                                                        } else {
                                                            Image(systemName: "app.dashed").font(.system(size: 56))
                                                        }
                                                        Text(name)
                                                            .foregroundStyle(.secondary)
                                                            .lineLimit(1)
                                                            .truncationMode(.tail)
                                                    }
                                                    .frame(maxWidth: .infinity)
                                                    .modifier(SelectableItem(isSelected: selected.contains(item)))
                                                }
                                                .buttonStyle(.plain)
                                                .help("Record \(name)")
                                                .accessibilityLabel(name)
                                            }
                                        }
                                        .padding(12)
                                    }
                                }
                            }
                            .tag(index)
                            .tabItem { Text(screen.nsScreen?.localizedName ?? "Display \(index)") }
                        }
                    }
                    .onChange(of: selectedTab) { selected.removeAll() }
                }
            }
            .onReceive(viewModel.$isReady) { isReady in
                guard isReady else { return }
                let displays = sortedDisplays
                if !hasPickedInitialTab {
                    hasPickedInitialTab = true
                    if let s = NSApp.windows(.appSelector).first?.screen,
                       let index = displays.firstIndex(where: { $0.key.displayID == s.displayID }) {
                        selectedTab = index
                        return
                    }
                }
                if selectedTab >= displays.count {
                    selectedTab = max(0, displays.count - 1)
                }
            }
        } bar: {
            SelectorBar(autoStop: $autoStop, canStart: !selected.isEmpty && activeDisplay != nil, start: startRecording) {
                SymbolButton("Refresh", symbol: "arrow.clockwise.circle.fill", color: .blue, help: "Look for the running applications again") {
                    // What was selected belongs to the list that is replaced: an app that has quit would stay selected unseen
                    selected.removeAll()
                    viewModel.updateAppList()
                }
            }
        }
    }
    
    func startRecording() {
        guard withRecorder({ $0.canStart() }), let display = activeDisplay else { return }
        closeAllWindow()
        appDelegate.createCountdownPanel(screen: display) {
            RecorderController.shared.start(type: .application, display: display, windows: nil, applications: selected, autoStop: autoStop)
        }
    }
}

/// The applications with a window on each display
@MainActor
final class AppSelectorViewModel: ObservableObject {
    @Published private(set) var allApps = [SCDisplay: [SCRunningApplication]]()
    @Published private(set) var isReady = false
    private var appIcons = [String: NSImage]()
    private var generation = 0
    
    init() {
        updateAppList()
    }

    func icon(for app: SCRunningApplication) -> NSImage? {
        appIcons[app.bundleIdentifier]
    }
    
    func updateAppList() {
        generation += 1
        let run = generation
        isReady = false
        ScreenContent.updateAvailableContent { [weak self] in
            guard let self, run == self.generation else { return }
            let screens = ScreenContent.availableContent?.displays ?? []
            var list = [SCDisplay: [SCRunningApplication]]()
            var icons = self.appIcons
            for screen in screens {
                var apps = [SCRunningApplication]()
                let windows = ScreenContent.getWindows().filter({ NSIntersectsRect(screen.frame, $0.frame) })
                for app in windows.compactMap({ $0.owningApplication }) where !apps.contains(app) { apps.append(app) }
                if AppSettings.hideSelf { apps = apps.filter({ $0.bundleIdentifier != Bundle.main.bundleIdentifier }) }
                for app in apps where icons[app.bundleIdentifier] == nil {
                    if let icon = ScreenContent.getAppIcon(app) { icons[app.bundleIdentifier] = icon }
                }
                list[screen] = apps
            }
            self.appIcons = icons
            self.allApps = list
            self.isReady = true
        }
    }
}
