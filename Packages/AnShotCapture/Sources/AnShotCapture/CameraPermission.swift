//
//  CameraPermission.swift
//  AnShotCapture
//
//  摄像头授权状态与硬件可用性查询（与 `MicrophonePermission` 同构的四态真实 API）。
//

import AVFoundation
import Foundation

/// 摄像头访问权限与设备可用性。
public enum CameraPermission {

    /// 系统真实四态授权结果。
    public enum Status: Sendable, Equatable {
        case notDetermined
        case granted
        case denied
        case restricted

        public var allowsCapture: Bool {
            self == .granted
        }
    }

    /// 当前授权状态。
    public static var status: Status {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .notDetermined: return .notDetermined
        case .authorized:    return .granted
        case .denied:        return .denied
        case .restricted:    return .restricted
        @unknown default:    return .denied
        }
    }

    /// 本机当前是否存在至少一个可用视频采集设备（摄像头）。
    public static var hasAvailableCamera: Bool {
        !availableVideoDevices().isEmpty
    }

    /// 枚举当前可用的全部视频输入设备（默认设备排在首位）。
    public static func availableVideoDevices() -> [CameraInputDevice] {
        let deviceTypes: [AVCaptureDevice.DeviceType]
        if #available(macOS 14.0, *) {
            deviceTypes = [.builtInWideAngleCamera, .external, .continuityCamera]
        } else {
            deviceTypes = [.builtInWideAngleCamera, .externalUnknown]
        }
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: deviceTypes,
            mediaType: .video,
            position: .unspecified
        )
        let defaultID = AVCaptureDevice.default(for: .video)?.uniqueID
        return discovery.devices.map { device in
            CameraInputDevice(
                id: device.uniqueID,
                name: device.localizedName,
                isDefault: device.uniqueID == defaultID
            )
        }.sorted { lhs, rhs in
            if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    /// 请求摄像头授权（仅 `.notDetermined` 弹出系统授权窗）。
    @discardableResult
    public static func request() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .video)
    }

    /// 系统设置中「摄像头」隐私面板链接。
    public static var settingsURL: URL? {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")
    }
}

/// 可用的摄像头设备描述。
public struct CameraInputDevice: Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let isDefault: Bool

    public init(id: String, name: String, isDefault: Bool) {
        self.id = id
        self.name = name
        self.isDefault = isDefault
    }
}
