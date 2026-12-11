import Foundation
import Testing
@testable import MijiaCore

struct HADeviceDiscoveryTests {
    @Test("Generic HA relays are on/off lights even when their device reports board temperature", arguments: [true, false])
    func switchAsLight(registered: Bool) throws {
        let load = "switch.hallway"
        let statusLED = "switch.hallway_status_led"
        let sensor = "sensor.board_temperature"
        let home = DeviceSynthesizer.synthesize(
            areas: [],
            devices: registered ? [HADeviceEntry(id: "wall", name: "Hallway")] : [],
            entities: registered ? [statusLED, load, sensor].map { HAEntityEntry(entity_id: $0, device_id: "wall") } : [],
            states: registered ? [
                load: HAEntityState(entityId: load, state: "off"),
                statusLED: HAEntityState(entityId: statusLED, state: "on"),
                sensor: HAEntityState(entityId: sensor, state: "35", attributes: ["device_class": .string("temperature")])
            ] : [load: HAEntityState(entityId: load, state: "off")]
        )

        #expect(home.devices.count == 1)
        #expect(home.environmentReadings.isEmpty)
        let device = try #require(home.devices.first)
        #expect(device.id == (registered ? "wall" : load))
        #expect(device.isPrimaryToggleable)
        #expect(!device.hasDetailDrawer)
        guard case .light(let spec) = device.kind else {
            Issue.record("Expected an on/off light from the primary switch")
            return
        }
        #expect(spec.entityId == load)
        #expect(!spec.isOn)

        for isOn in [true, false] {
            let call = HAWebSocketProvider.mapCommandToService(.setLightPower(entityId: spec.entityId, isOn: isOn))
            #expect(call.domain == "switch")
            #expect(call.service == (isOn ? "turn_on" : "turn_off"))
            #expect(call.payload["entity_id"] as? String == load)
        }
    }

    @Test("A wall panel exposes separate HA relay cards while preserving the primary card ID")
    @MainActor
    func multiChannelSwitchPanel() async throws {
        let first = "switch.wall_on_1"
        let second = "switch.wall_channel_2"
        let third = "switch.wall_channel_3"
        let excluded = [
            HAEntityEntry(entity_id: "switch.wall_status_led", device_id: "wall"),
            HAEntityEntry(entity_id: "switch.wall_lock", device_id: "wall", entity_category: "config"),
            HAEntityEntry(entity_id: "switch.wall_hidden", device_id: "wall", hidden_by: "user"),
            HAEntityEntry(entity_id: "switch.wall_disabled", device_id: "wall", disabled_by: "user"),
        ]
        var states = Dictionary(uniqueKeysWithValues: excluded.map {
            ($0.entity_id, HAEntityState(entityId: $0.entity_id, state: "on"))
        })
        states[first] = HAEntityState(entityId: first, state: "on")
        states[second] = HAEntityState(entityId: second, state: "off", attributes: ["friendly_name": .string("Dining light")])
        states[third] = HAEntityState(entityId: third, state: "unavailable")

        let home = DeviceSynthesizer.synthesize(
            areas: [HAAreaEntry(area_id: "hall", name: "Hall"), HAAreaEntry(area_id: "dining", name: "Dining")],
            devices: [HADeviceEntry(id: "wall", area_id: "hall", name: "Wall panel")],
            entities: [
                HAEntityEntry(entity_id: second, device_id: "wall", area_id: "dining"),
                HAEntityEntry(entity_id: first, device_id: "wall", name: "Hall light"),
                HAEntityEntry(entity_id: third, device_id: "wall", original_name: "Porch light"),
            ] + excluded,
            states: states
        )

        #expect(Set(home.devices.map(\.id)) == ["wall", second, third])
        let main = try #require(home.devices.first { $0.id == "wall" })
        let secondary = try #require(home.devices.first { $0.id == second })
        let offline = try #require(home.devices.first { $0.id == third })
        #expect(main.name == "Hall light")
        #expect(main.roomId == "hall")
        #expect(main.isActiveOn)
        #expect(secondary.name == "Dining light")
        #expect(secondary.roomId == "dining")
        #expect(!secondary.isActiveOn)
        #expect(offline.name == "Porch light")
        #expect(!offline.isOnline)

        let suite = "test.ha-multi-channel-relays.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let provider = MockHomeProvider(snapshot: home)
        let store = HomeStore(provider: provider, defaultsSuiteName: suite)
        try await store.waitForInitialSnapshot()
        store.setHASwitchType(.fan, for: secondary.id)
        #expect(store.haSwitchType(for: main) == .light)
        #expect(store.haSwitchType(for: secondary) == .fan)

        let toggleMain = try #require(store.togglePrimary(main))
        #expect(await toggleMain.value)
        let toggleSecondary = try #require(store.togglePrimary(secondary))
        #expect(await toggleSecondary.value)
        #expect(await provider.executedCommands == [
            .setLightPower(entityId: first, isOn: false),
            .setLightPower(entityId: second, isOn: true),
        ])
    }

    @Test("An HA switch's selected type is saved per server and retains its original control")
    @MainActor
    func switchTypePreference() async throws {
        let entityID = "switch.room_relay"
        let device = SmartDevice(
            id: "relay", name: "Relay", roomId: "room", roomName: "Room",
            model: "", isOnline: true, kind: .light(LightSpec(entityId: entityID, isOn: true))
        )
        let suite = "test.ha-switch-types.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let snapshot = SynthesizedHome(devices: [device])
        let provider = MockHomeProvider(snapshot: snapshot)
        let store = HomeStore(provider: provider, defaultsSuiteName: suite)
        try await store.waitForInitialSnapshot()

        #expect(store.haSwitchType(for: device) == .light)
        store.setHASwitchType(.fan, for: device.id)
        store.executeQuickAction(.lightsOff)
        #expect(store.devices.first?.isActiveOn == true)
        #expect(await provider.executedCommands.isEmpty)

        let reloaded = HomeStore(provider: MockHomeProvider(snapshot: snapshot), defaultsSuiteName: suite)
        #expect(reloaded.haSwitchType(for: device) == .fan)
        reloaded.serverURLString = "https://other.example.test"
        #expect(reloaded.haSwitchType(for: device) == .light)

        store.setHASwitchType(.outlet, for: device.id)
        #expect(store.allOffTargets.isEmpty)
        store.setJoinsAllOff(true, deviceId: device.id)
        #expect(store.allOffTargets.map(\.id) == [device.id])
        let toggle = try #require(store.togglePrimary(device))
        #expect(await toggle.value)
        #expect(await provider.executedCommands == [.setLightPower(entityId: entityID, isOn: false)])
        store.setHASwitchType(.light, for: device.id)
        #expect(store.haSwitchType(for: device) == .light)
    }

    @Test("A thermometer's auxiliary switch does not replace its environment readings")
    func thermometerWithAuxiliarySwitch() throws {
        let home = DeviceSynthesizer.synthesize(
            areas: [],
            devices: [HADeviceEntry(id: "thermometer", name: "Room thermometer", model: "generic.sensor")],
            entities: [
                HAEntityEntry(entity_id: "sensor.room_temperature", device_id: "thermometer"),
                HAEntityEntry(entity_id: "sensor.room_humidity", device_id: "thermometer"),
                HAEntityEntry(entity_id: "switch.status_led", device_id: "thermometer")
            ],
            states: [
                "sensor.room_temperature": HAEntityState(entityId: "sensor.room_temperature", state: "24", attributes: ["device_class": .string("temperature")]),
                "sensor.room_humidity": HAEntityState(entityId: "sensor.room_humidity", state: "55", attributes: ["device_class": .string("humidity")]),
                "switch.status_led": HAEntityState(entityId: "switch.status_led", state: "on")
            ]
        )
        let device = try #require(home.devices.first)
        #expect(device.id == "thermometer")
        if case .sensor(let sensor) = device.kind {
            #expect(sensor.temperature == 24)
            #expect(sensor.humidity == 55)
        } else {
            Issue.record("Thermometer was classified as a controllable outlet")
        }
        #expect(home.environmentReadings.first?.temperature == 24)
        #expect(home.environmentReadings.first?.humidity == 55)
    }

    @Test("User-renamed outlets are not excluded by auxiliary name substrings", arguments: ["switch.commuter_charger", "switch.indicator_lamp", "switch.child_locksmith"])
    func renamedOutlet(entityId: String) throws {
        let home = DeviceSynthesizer.synthesize(
            areas: [],
            devices: [HADeviceEntry(id: "outlet", name: "Outlet", model: "cuco.plug.v3")],
            entities: [HAEntityEntry(entity_id: entityId, device_id: "outlet")],
            states: [entityId: HAEntityState(entityId: entityId, state: "on", attributes: ["device_class": .string("outlet")])]
        )
        let device = try #require(home.devices.first)
        if case .plug(let plug) = device.kind {
            #expect(plug.switchEntityId == entityId)
            #expect(plug.isOn)
        } else {
            Issue.record("User-renamed outlet was not synthesized as an outlet")
        }
    }

    @Test("Explicit outlet metadata selects the load switch over status lights and board temperature")
    func outletWithAuxiliaryTelemetry() throws {
        let home = DeviceSynthesizer.synthesize(
            areas: [],
            devices: [HADeviceEntry(id: "outlet", name: "Outlet", model: "TS011F")],
            entities: [
                HAEntityEntry(entity_id: "switch.status_led", device_id: "outlet"),
                HAEntityEntry(entity_id: "switch.load", device_id: "outlet"),
                HAEntityEntry(entity_id: "sensor.board_temperature", device_id: "outlet")
            ],
            states: [
                "switch.status_led": HAEntityState(entityId: "switch.status_led", state: "on"),
                "switch.load": HAEntityState(entityId: "switch.load", state: "off", attributes: ["device_class": .string("outlet")]),
                "sensor.board_temperature": HAEntityState(entityId: "sensor.board_temperature", state: "35", attributes: ["device_class": .string("temperature")])
            ]
        )
        let device = try #require(home.devices.first)
        if case .plug(let plug) = device.kind {
            #expect(plug.switchEntityId == "switch.load")
            #expect(!plug.isOn)
        } else {
            Issue.record("Explicit outlet metadata was ignored")
        }
    }

    @Test("Home Assistant Wake on LAN button entities synthesize as standalone momentary action devices (#100)")
    func wakeOnLanButtonSynthesizedAsMomentaryDevice() throws {
        let home = DeviceSynthesizer.synthesize(
            areas: [HAAreaEntry(area_id: "study", name: "书房")],
            devices: [
                HADeviceEntry(id: "wol_pc", area_id: "study", name: "书房台式机", model: "Wake on LAN"),
                HADeviceEntry(id: "router", area_id: "study", name: "路由器", model: "OpenWrt"),
                HADeviceEntry(id: "disabled_wol", area_id: "study", name: "禁用台式机", model: "Wake on LAN", disabled_by: "user")
            ],
            entities: [
                HAEntityEntry(entity_id: "button.wake_on_lan_aa_bb_cc_dd_ee_ff", device_id: "wol_pc"),
                HAEntityEntry(entity_id: "button.router_reboot", device_id: "router", entity_category: "config"),
                HAEntityEntry(entity_id: "button.router_restart", device_id: "router"),
                HAEntityEntry(entity_id: "button.wake_on_lan_disabled", device_id: "disabled_wol")
            ],
            states: [
                // HA stateless button entities report "unknown" before their first press since startup
                "button.wake_on_lan_aa_bb_cc_dd_ee_ff": HAEntityState(
                    entityId: "button.wake_on_lan_aa_bb_cc_dd_ee_ff",
                    state: "unknown",
                    attributes: ["friendly_name": .string("书房台式机")]
                ),
                "button.router_reboot": HAEntityState(
                    entityId: "button.router_reboot",
                    state: "unknown",
                    attributes: ["device_class": .string("restart")]
                ),
                "button.router_restart": HAEntityState(
                    entityId: "button.router_restart",
                    state: "unknown"
                ),
                "button.wake_on_lan_disabled": HAEntityState(
                    entityId: "button.wake_on_lan_disabled",
                    state: "unknown",
                    attributes: ["friendly_name": .string("禁用台式机")]
                ),
                // Orphan YAML-configured Wake on LAN button without a device registry entry
                "button.wake_on_lan_nas": HAEntityState(
                    entityId: "button.wake_on_lan_nas",
                    state: "2026-10-31T10:00:00+00:00",
                    attributes: ["friendly_name": .string("唤醒 NAS")]
                )
            ]
        )

        #expect(home.devices.count == 2)
        let firstMatch = home.devices.first(where: { $0.id == "wol_pc" })
        let pc = try #require(firstMatch)
        #expect(pc.name == "书房台式机")
        #expect(pc.roomName == "书房")
        #expect(pc.isOnline)
        #expect(pc.sfSymbolName == "desktopcomputer")
        #expect(pc.statusSubtitle == "点击触发" || pc.statusSubtitle == "Tap to trigger")
        if case .plug(let spec) = pc.kind {
            #expect(spec.switchEntityId == "button.wake_on_lan_aa_bb_cc_dd_ee_ff")
            #expect(!spec.isOn)
        } else {
            Issue.record("Expected Wake on LAN button device to synthesize as .plug")
        }

        let secondMatch = home.devices.first(where: { $0.id == "button.wake_on_lan_nas" })
        let nas = try #require(secondMatch)
        #expect(nas.name == "唤醒 NAS")
        #expect(nas.isOnline)

        let mappedPress = HAWebSocketProvider.mapCommandToService(.pressButton(entityId: "button.wake_on_lan_aa_bb_cc_dd_ee_ff"))
        #expect(mappedPress.domain == "button")
        #expect(mappedPress.service == "press")

        let reply = IntentReply.describe(
            [DeviceIntent(targetId: pc.id, operation: .power(true))],
            devices: home.devices,
            scenes: []
        )
        #expect(reply == "已触发书房台式机" || reply == "Triggered 书房台式机")
    }
}
