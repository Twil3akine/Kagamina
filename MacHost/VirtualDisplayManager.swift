import Foundation
import CoreGraphics

/// Dynamically creates a macOS virtual display via CoreGraphics private classes (`CGVirtualDisplay*`)
/// using Objective-C runtime reflection so no private framework linking is required.
/// If Apple changes private selectors on a future OS version, creation fails gracefully and returns nil.
final class VirtualDisplayManager: @unchecked Sendable {
    private var activeDisplay: AnyObject?
    private(set) var displayID: CGDirectDisplayID?
    private var currentLogicalWidth: Int = 0
    private var currentLogicalHeight: Int = 0
    private var currentHiDPI: Bool = true

    func createDisplay(width: Int, height: Int, hiDPI: Bool = true, name: String = "Kagamina Virtual") -> CGDirectDisplayID? {
        if let existingID = displayID,
           activeDisplay != nil,
           currentLogicalWidth == width,
           currentLogicalHeight == height,
           currentHiDPI == hiDPI {
            return existingID
        }

        destroyDisplay()

        guard
            let descriptorClass = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
            let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
            let modeClass = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type,
            let displayClass = NSClassFromString("CGVirtualDisplay") as? NSObject.Type
        else {
            return nil
        }

        let descriptor = descriptorClass.init()
        let pixelWidth = hiDPI ? width * 2 : width
        let pixelHeight = hiDPI ? height * 2 : height

        descriptor.setValue(name, forKey: "name")
        descriptor.setValue(UInt32(pixelWidth), forKey: "maxPixelsWide")
        descriptor.setValue(UInt32(pixelHeight), forKey: "maxPixelsHigh")
        descriptor.setValue(NSValue(size: CGSize(width: 340, height: 190)), forKey: "sizeInMillimeters")
        descriptor.setValue(UInt32(0x1234), forKey: "vendorID")
        descriptor.setValue(UInt32(0x5678), forKey: "productID")
        descriptor.setValue(UInt32(0x0001), forKey: "serialNum")
        descriptor.setValue(DispatchQueue.main, forKey: "queue")

        let initDisplaySel = NSSelectorFromString("initWithDescriptor:")
        guard displayClass.instancesRespond(to: initDisplaySel) else { return nil }

        let allocatedDisplay = displayClass.perform(NSSelectorFromString("alloc"))?.takeUnretainedValue() as? NSObject
        guard let display = allocatedDisplay?.perform(initDisplaySel, with: descriptor)?.takeUnretainedValue() as? NSObject else {
            return nil
        }

        // Build mode via initWithWidth:height:refreshRate:
        let modeSel = NSSelectorFromString("initWithWidth:height:refreshRate:")
        guard modeClass.instancesRespond(to: modeSel) else { return nil }

        typealias ModeInitIMP = @convention(c) (AnyObject, Selector, UInt, UInt, Double) -> AnyObject?
        guard let modeMethod = class_getInstanceMethod(modeClass, modeSel) else { return nil }
        let modeImp = unsafeBitCast(method_getImplementation(modeMethod), to: ModeInitIMP.self)

        var modes: [AnyObject] = []
        if let alloc1 = modeClass.perform(NSSelectorFromString("alloc"))?.takeUnretainedValue(),
           let mode1 = modeImp(alloc1, modeSel, UInt(width), UInt(height), 60.0) {
            modes.append(mode1)
        }

        let settings = settingsClass.init()
        settings.setValue(hiDPI ? 1 : 0, forKey: "hiDPI")
        settings.setValue(modes, forKey: "modes")

        let applySel = NSSelectorFromString("applySettings:")
        guard display.responds(to: applySel) else { return nil }
        _ = display.perform(applySel, with: settings)

        if let idVal = display.value(forKey: "displayID") as? UInt32, idVal != 0 {
            self.activeDisplay = display
            self.displayID = CGDirectDisplayID(idVal)
            self.currentLogicalWidth = width
            self.currentLogicalHeight = height
            self.currentHiDPI = hiDPI
            return self.displayID
        }

        return nil
    }

    func destroyDisplay() {
        activeDisplay = nil
        displayID = nil
        currentLogicalWidth = 0
        currentLogicalHeight = 0
    }

    deinit {
        destroyDisplay()
    }
}
