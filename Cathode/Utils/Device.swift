//
//  Device.swift
//  SwiftTube
//
//  Adapted from the FinStream project — device-idiom checks for platform-adaptive UI.
//

import SwiftUI

public enum Device {
    public static var isIPhone: Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .phone
        #else
        return false
        #endif
    }
}
