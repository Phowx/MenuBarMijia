import Foundation

/// A local classification for a generic Home Assistant relay. The relay retains its on/off capabilities.
public enum HASwitchType: String, CaseIterable, Sendable {
    case light, fan, toggle, outlet

    public var title: String {
        switch self {
        case .light: L10n.tr("灯", "Light")
        case .fan: L10n.tr("风扇", "Fan")
        case .toggle: L10n.tr("开关", "Switch")
        case .outlet: L10n.tr("插座", "Outlet")
        }
    }

    public func symbol(isOn: Bool) -> String {
        switch self {
        case .light: isOn ? "lightbulb.fill" : "lightbulb"
        case .fan: isOn ? "fan.fill" : "fan"
        case .toggle: isOn ? "lightswitch.on.fill" : "lightswitch.off"
        case .outlet: isOn ? "powerplug.fill" : "powerplug"
        }
    }
}

extension HomeStore {
    static let haSwitchTypesKey = "ha_switch_types"

    public func haSwitchType(for device: SmartDevice) -> HASwitchType? {
        guard let key = haSwitchPreferenceKey(for: device) else { return nil }
        return haSwitchTypes[key].flatMap(HASwitchType.init(rawValue:)) ?? .light
    }

    public func setHASwitchType(_ type: HASwitchType, for deviceID: String) {
        guard let device = devices.first(where: { $0.id == deviceID }),
              let key = haSwitchPreferenceKey(for: device) else { return }
        haSwitchTypes[key] = type == .light ? nil : type.rawValue
        userDefaults.set(haSwitchTypes, forKey: Self.haSwitchTypesKey)
    }

    private func haSwitchPreferenceKey(for device: SmartDevice) -> String? {
        guard homeBackend == .homeAssistant, case .light(let spec) = device.kind,
              spec.isOnOffOnly else { return nil }
        let server = HAWebSocketProvider.canonicalHistoryScopeURL(serverURLString)
        return "\(server)|\(spec.entityId)"
    }
}
