//
//  AreaSelector.swift
//  Holdfast
//
//  Created by apple on 2024/4/20.
//

import SwiftUI
import ScreenCaptureKit

/// The Esc monitor of the area selector, and whether its area is being dragged or resized with the mouse
private var keyMonitor: Any?
private var isResizing = false

struct DashWindow: View {
    var body: some View {
        ZStack {
            Rectangle()
                .fill(Color.clear)
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(style: StrokeStyle(lineWidth: 2, dash: [5]))
                        .padding(2)
                        .foregroundColor(.blue.opacity(0.5))
                )
        }
    }
}

struct AreaSizeFields: View {
    private enum Field: Int, Hashable { case width, height }
    @FocusState private var focusedField: Field?
    
    @AppStorage(AppSettings.$areaWidth)  private var areaWidth: Int
    @AppStorage(AppSettings.$areaHeight) private var areaHeight: Int
    @AppStorage(AppSettings.$highRes)    private var highRes: Int
    
    let screen: SCDisplay
    
    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 6, verticalSpacing: 10) {
            GridRow {
                Text("Area Size")
                HStack(spacing: 4) {
                    TextField("Width", value: $areaWidth, format: .number.grouping(.never))
                        .frame(width: 60)
                        .focused($focusedField, equals: .width)
                        .onChange(of: areaWidth) { _, newValue in
                            if !isResizing {
                                areaWidth = min(max(newValue, Int(ScreenshotOverlayView.minimumSide)), screen.width)
                                resize()
                            }
                        }
                    Image(systemName: "xmark").font(.system(size: 10, weight: .medium)).accessibilityHidden(true)
                    TextField("Height", value: $areaHeight, format: .number.grouping(.never))
                        .frame(width: 60)
                        .focused($focusedField, equals: .height)
                        .onChange(of: areaHeight) { _, newValue in
                            if !isResizing {
                                areaHeight = min(max(newValue, Int(ScreenshotOverlayView.minimumSide)), screen.height)
                                resize()
                            }
                        }
                }
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
            }
            GridRow {
                Text("Output Size")
                let scale = AppSettings.recordsPixels(highRes) ? Int(screen.nsScreen?.backingScaleFactor ?? 1) : 1
                Text("\(areaWidth * scale) × \(areaHeight * scale)")
            }
        }.onAppear{ focusedField = .width }
    }
    
    /// Resizes the active area in place on `screen`, preserving its position; recreates the overlay if none is open.
    func resize() {
        let newSize = NSSize(width: areaWidth, height: areaHeight)
        if let overlay = NSApp.windows(.areaSelector).compactMap({ $0.contentView as? ScreenshotOverlayView }).first {
            overlay.resizeInPlace(to: newSize)
        } else {
            AppDelegate.shared.showAreaSelector(size: newSize, display: screen, noPanel: true)
        }
    }
}

struct AreaSelector: View {
    @State private var resizePopoverShowing = false
    @State private var autoStop = 0
    @State private var nsWindow: NSWindow?
    
    let screen: SCDisplay
    var appDelegate = AppDelegate.shared
    
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Button {
                nsWindow?.close()
            } label: {
                Image(systemName: "xmark.circle")
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(.cancelAction)
            .help("Close the area selector")
            .accessibilityLabel("Close")
            SelectorBar(autoStop: $autoStop, start: startRecording) {
                SymbolButton(title: "Window Area", help: "Take the area from a window by clicking it") {
                    nsWindow?.close()
                    for w in NSApp.windows(.areaSelector) { w.close() }
                    appDelegate.stopAreaSelectorMonitor()
                    WindowHighlighter.shared.registerMouseMonitor(mode: .area)
                } icon: {
                    ZStack {
                        Image(systemName: "circle.fill")
                            .font(.system(size: 36))
                            .foregroundStyle(.green)
                        Image("window.select")
                            .resizable().scaledToFit()
                            .frame(width: 27)
                            .blendMode(.destinationOut)
                    }
                    .compositingGroup()
                }
                SymbolButton("Resize", symbol: "viewfinder.circle.fill", color: .blue, help: "Type the size of the area") {
                    resizePopoverShowing = true
                }
                .sheet(isPresented: $resizePopoverShowing) {
                    HStack(spacing: 10) {
                        SymbolButton("Back", symbol: "arrow.uturn.backward.circle.fill", color: .secondary, help: "Back to the area selector") {
                            resizePopoverShowing = false
                        }
                        AreaSizeFields(screen: screen)
                    }.padding()
                }
            }
        }
        .padding(12)
        .fixedSize()
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .focusable(false)
        .background(WindowAccessor(onWindowOpen: { w in nsWindow = w }, onWindowClose: {
            nsWindow = nil
            isResizing = false
            DispatchQueue.main.async {
                // Another panel is up: the selector was opened again or moved to another display. Whatever opened
                // it closed this one's overlay itself; the overlay there now is the new one's, and the monitors
                // go on serving it.
                guard !NSApp.windows(.areaPanel).contains(where: { $0.isVisible }) else { return }
                for w in NSApp.windows(.areaSelector) { w.close() }
                if let monitor = keyMonitor {
                    NSEvent.removeMonitor(monitor)
                    keyMonitor = nil
                }
                appDelegate.stopAreaSelectorMonitor()
            }
        }))
    }
    
    func startRecording() {
        guard withRecorder({ $0.canStart() }) else { return }
        guard let area = ScreenContent.screenArea, area.width >= 1, area.height >= 1 else {
            UserNotice.showAlertLater(title: "Failed to Record", message: "Select an area to record first.")
            return
        }
        guard let nsScreen = screen.nsScreen else {
            UserNotice.showAlertLater(title: "Failed to Record", message: "The display of the area is not connected any more.")
            return
        }
        closeAllWindow()
        appDelegate.stopAreaSelectorMonitor()
        // The area is relative to its screen
        appDelegate.showAreaOverlay(around: area.offsetBy(dx: nsScreen.frame.minX, dy: nsScreen.frame.minY), border: 4)
        // The area as it is now: a selector opened during the countdown has an area of its own
        appDelegate.createCountdownPanel(screen: screen) {
            RecorderController.shared.start(type: .screenarea, display: screen, windows: nil, applications: nil, autoStop: autoStop, area: area)
        }
    }
}

class ScreenshotOverlayView: NSView {
    var selectionRect: NSRect? {
        didSet {
            updateMaskLayer()
            updateSelectionLayer()
        }
    }
    var initialLocation: NSPoint?
    var isDragging: Bool = false
    var activeHandle: ResizeHandle = .none
    var lastMouseLocation: NSPoint?
    /// The area when the button went down, which a press that draws no area of its own keeps
    private var selectionAtPress: NSRect?
    var size: NSSize
    var force: Bool

    /// The smallest side of an area, whether resized with the handles, typed, or drawn
    static let minimumSide: CGFloat = 20
    private var minimumSide: CGFloat { Self.minimumSide }
    let controlPointSize: CGFloat = 10.0
    let controlPointColor: NSColor = NSColor.systemYellow

    private var maskLayer: CAShapeLayer?
    private var selectionLayer: CAShapeLayer?
    private var controlPointLayers: [CAShapeLayer] = []

    init(frame: CGRect, size: NSSize, force: Bool) {
        self.size = size
        self.force = force
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        return nil
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            isResizing = false
            isDragging = false
            activeHandle = .none
        }
    }

    func resizeInPlace(to newSize: NSSize) {
        let clampedWidth = min(max(minimumSide, newSize.width), bounds.width)
        let clampedHeight = min(max(minimumSide, newSize.height), bounds.height)
        var rect = selectionRect ?? NSRect(x: (bounds.width - clampedWidth) / 2, y: (bounds.height - clampedHeight) / 2, width: clampedWidth, height: clampedHeight)
        rect.size = NSSize(width: clampedWidth, height: clampedHeight)
        rect.origin.x = min(max(0, rect.origin.x), max(0, bounds.width - rect.width))
        rect.origin.y = min(max(0, rect.origin.y), max(0, bounds.height - rect.height))
        selectionRect = rect
        ScreenContent.screenArea = rect
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        var selection = NSRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2, width: size.width, height: size.height).intersection(bounds)
        // The area last used on this display, as far as it is on it now: its resolution may have changed since
        if !force, let name = self.window?.screen?.localizedName, let saved = ScreenContent.savedArea(forScreen: name)?.intersection(bounds),
           saved.width >= minimumSide, saved.height >= minimumSide {
            selection = saved
        }
        // Draws the mask, the area and its handles
        selectionRect = selection
        if self.window != nil {
            AppSettings.areaWidth = Int(selection.width)
            AppSettings.areaHeight = Int(selection.height)
            ScreenContent.screenArea = selection
        }
    }

     private func updateMaskLayer() {
        maskLayer?.removeFromSuperlayer()

        guard let rect = selectionRect else { return }
         
         let path = CGMutablePath()
         path.addRect(bounds)
         path.addRect(rect)

         let mask = CAShapeLayer()
         mask.path = path
         mask.fillRule = .evenOdd
         mask.fillColor = NSColor.black.withAlphaComponent(0.5).cgColor
         self.layer?.addSublayer(mask)
         maskLayer = mask
     }


    private func updateSelectionLayer() {
        selectionLayer?.removeFromSuperlayer()
        controlPointLayers.forEach{
           $0.removeFromSuperlayer()
        }
        controlPointLayers.removeAll()
        
        guard let rect = selectionRect else { return }
    
        let path = CGPath(rect: rect, transform: nil)
    
        let shapeLayer = CAShapeLayer()
        shapeLayer.path = path
        shapeLayer.fillColor = NSColor.init(white: 1, alpha: 0.01).cgColor
        shapeLayer.strokeColor = NSColor.white.cgColor
        shapeLayer.lineWidth = 4.0
        shapeLayer.lineDashPattern = [4,4]
    
        self.layer?.addSublayer(shapeLayer)
        self.selectionLayer = shapeLayer
    
        setupControlPoints()
    }
    
    private func setupControlPoints() {
      guard let rect = selectionRect else { return }
        
      for handle in ResizeHandle.allCases {
        if let point = controlPointForHandle(handle, inRect: rect) {
             let controlPointRect = NSRect(origin: point, size: CGSize(width: controlPointSize, height: controlPointSize))
              let controlPointPath = CGPath(ellipseIn: controlPointRect, transform: nil)
              
              let controlLayer = CAShapeLayer()
              controlLayer.path = controlPointPath
              controlLayer.fillColor = controlPointColor.cgColor
            
             layer?.addSublayer(controlLayer)
             controlPointLayers.append(controlLayer)
        }
      }
    }

    func handleForPoint(_ point: NSPoint) -> ResizeHandle {
        guard let rect = selectionRect else { return .none }

        for handle in ResizeHandle.allCases {
            if let controlPoint = controlPointForHandle(handle, inRect: rect), NSRect(origin: controlPoint, size: CGSize(width: controlPointSize, height: controlPointSize)).contains(point) {
                return handle
            }
        }
        return .none
    }

    func controlPointForHandle(_ handle: ResizeHandle, inRect rect: NSRect) -> NSPoint? {
        switch handle {
        case .topLeft:
            return NSPoint(x: rect.minX - controlPointSize / 2 - 1, y: rect.maxY - controlPointSize / 2 + 1)
        case .top:
            return NSPoint(x: rect.midX - controlPointSize / 2, y: rect.maxY - controlPointSize / 2 + 1)
        case .topRight:
            return NSPoint(x: rect.maxX - controlPointSize / 2 + 1, y: rect.maxY - controlPointSize / 2 + 1)
        case .right:
            return NSPoint(x: rect.maxX - controlPointSize / 2 + 1, y: rect.midY - controlPointSize / 2)
        case .bottomRight:
            return NSPoint(x: rect.maxX - controlPointSize / 2 + 1, y: rect.minY - controlPointSize / 2 - 1)
        case .bottom:
            return NSPoint(x: rect.midX - controlPointSize / 2, y: rect.minY - controlPointSize / 2 - 1)
        case .bottomLeft:
            return NSPoint(x: rect.minX - controlPointSize / 2 - 1, y: rect.minY - controlPointSize / 2 - 1)
        case .left:
            return NSPoint(x: rect.minX - controlPointSize / 2 - 1, y: rect.midY - controlPointSize / 2)
        case .none:
            return nil
        }
    }

    override func mouseDown(with event: NSEvent) {
        let location = convert(event.locationInWindow, from: nil)
        initialLocation = location
        lastMouseLocation = location
        selectionAtPress = selectionRect
        activeHandle = handleForPoint(location)
        if let rect = selectionRect, NSPointInRect(location, rect) { isDragging = true }
        isResizing = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let initialLocation = initialLocation else { return }
        let currentLocation = convert(event.locationInWindow, from: nil)
        if activeHandle != .none {

            // Calculate new rectangle size and position
            var newRect = selectionRect ?? CGRect.zero

            // Get last mouse location
            let lastLocation = lastMouseLocation ?? currentLocation

            let deltaX = currentLocation.x - lastLocation.x
            let deltaY = currentLocation.y - lastLocation.y

            switch activeHandle {
            case .topLeft:
                newRect.origin.x = min(newRect.origin.x + newRect.size.width - minimumSide, newRect.origin.x + deltaX)
                newRect.size.width = max(minimumSide, newRect.size.width - deltaX)
                newRect.size.height = max(minimumSide, newRect.size.height + deltaY)
            case .top:
                newRect.size.height = max(minimumSide, newRect.size.height + deltaY)
            case .topRight:
                newRect.size.width = max(minimumSide, newRect.size.width + deltaX)
                newRect.size.height = max(minimumSide, newRect.size.height + deltaY)
            case .right:
                newRect.size.width = max(minimumSide, newRect.size.width + deltaX)
            case .bottomRight:
                newRect.origin.y = min(newRect.origin.y + newRect.size.height - minimumSide, newRect.origin.y + deltaY)
                newRect.size.width = max(minimumSide, newRect.size.width + deltaX)
                newRect.size.height = max(minimumSide, newRect.size.height - deltaY)
            case .bottom:
                newRect.origin.y = min(newRect.origin.y + newRect.size.height - minimumSide, newRect.origin.y + deltaY)
                newRect.size.height = max(minimumSide, newRect.size.height - deltaY)
            case .bottomLeft:
                newRect.origin.y = min(newRect.origin.y + newRect.size.height - minimumSide, newRect.origin.y + deltaY)
                newRect.origin.x = min(newRect.origin.x + newRect.size.width - minimumSide, newRect.origin.x + deltaX)
                newRect.size.width = max(minimumSide, newRect.size.width - deltaX)
                newRect.size.height = max(minimumSide, newRect.size.height - deltaY)
            case .left:
                newRect.origin.x = min(newRect.origin.x + newRect.size.width - minimumSide, newRect.origin.x + deltaX)
                newRect.size.width = max(minimumSide, newRect.size.width - deltaX)
            default:
                break
            }
            // Within the display: an area cannot be recorded past its edge
            self.selectionRect = newRect.intersection(bounds)
            if let selection = selectionRect {
                AppSettings.areaWidth = Int(selection.width)
                AppSettings.areaHeight = Int(selection.height)
            }
        } else {
            if isDragging {
                // How far the pointer moved
                let deltaX = currentLocation.x - initialLocation.x
                let deltaY = currentLocation.y - initialLocation.y

                // Move the rectangle, keeping it inside the view
                if var moved = self.selectionRect {
                    moved.origin.x = min(max(0.0, moved.origin.x + deltaX), bounds.width - moved.width)
                    moved.origin.y = min(max(0.0, moved.origin.y + deltaY), bounds.height - moved.height)
                    self.selectionRect = moved
                }
                self.initialLocation = currentLocation
            } else {
                // Draw a new rectangle from where the button went down to the pointer, within the display
                let drawn = NSRect(x: min(initialLocation.x, currentLocation.x), y: min(initialLocation.y, currentLocation.y),
                                   width: abs(currentLocation.x - initialLocation.x), height: abs(currentLocation.y - initialLocation.y))
                self.selectionRect = drawn.intersection(bounds)
                if let selection = selectionRect {
                    AppSettings.areaWidth = Int(selection.width)
                    AppSettings.areaHeight = Int(selection.height)
                }
            }
        }
        lastMouseLocation = currentLocation
    }

    override func mouseUp(with event: NSEvent) {
        initialLocation = nil
        activeHandle = .none
        isDragging = false
        isResizing = false
        // A press that barely moved draws an area too small to record, or none: the one from before stays
        if let rect = selectionRect, rect.width < minimumSide || rect.height < minimumSide, let before = selectionAtPress {
            selectionRect = before
            AppSettings.areaWidth = Int(before.width)
            AppSettings.areaHeight = Int(before.height)
        }
        if let rect = selectionRect {
            ScreenContent.screenArea = rect
        }
    }
}

/// The area selector's panel with its buttons and size fields. It takes the keyboard without activating the app,
/// so Esc (the selector's key monitor) and typing reach it while another app is in front.
final class AreaPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func close() {
        super.close()
        contentView = nil
    }
}

class ScreenshotWindow: NSPanel {
    
    init(contentRect: NSRect, backing bufferingType: NSWindow.BackingStoreType, defer flag: Bool, size: NSSize, force: Bool = false) {
        let overlayView = ScreenshotOverlayView(frame: contentRect, size:size, force: force)
        super.init(contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel], backing: bufferingType, defer: flag)
        self.isOpaque = false
        self.hasShadow = false
        self.level = .statusBar
        self.backgroundColor = NSColor.clear
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        self.isReleasedWhenClosed = false
        self.contentView = overlayView
        
        if keyMonitor != nil { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: ScreenshotWindow.escape)
    }
    
    required init?(coder: NSCoder) {
        return nil
    }

    override func close() {
        super.close()
        contentView = nil
    }

    /// Esc closes the selector only when the selector itself has focus (not a sheet, popover, or another window)
    private static func escape(_ event: NSEvent) -> NSEvent? {
        guard event.keyCode == 53 && !event.isARepeat else { return event }
        guard let key = NSApp.keyWindow,
              key.identifier == .areaPanel || key.identifier == .areaSelector,
              key.attachedSheet == nil,
              !(key.childWindows?.contains(where: { $0.isVisible }) ?? false)
        else { return event }
        isResizing = false
        for w in NSApp.windows(.areaSelector, .areaPanel) { w.close() }
        AppDelegate.shared.stopAreaSelectorMonitor()
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        return nil
    }
}

enum ResizeHandle: CaseIterable {
    case none
    case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left
}
