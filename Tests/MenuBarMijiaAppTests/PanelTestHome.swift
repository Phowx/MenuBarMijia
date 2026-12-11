import MijiaCore

/// Static fixture for AppKit and SwiftUI tests.
enum PanelTestHome {
    static func defaultHome(includeCamera: Bool = true) -> SynthesizedHome {
        let rooms = [
            RoomArea(id: "living_room", name: L10n.tr("客厅", "Living Room"), sortOrder: 0),
            RoomArea(id: "bedroom", name: L10n.tr("卧室", "Bedroom"), sortOrder: 1),
            RoomArea(id: "study", name: L10n.tr("书房", "Study"), sortOrder: 2)
        ]
        let living = rooms[0].name
        let bedroom = rooms[1].name
        let study = rooms[2].name

        var devices: [SmartDevice] = [
            SmartDevice(
                id: "demo_living_light",
                name: L10n.tr("客厅吸顶灯", "Living Room Ceiling"),
                roomId: rooms[0].id,
                roomName: living,
                model: "demo.light.ceiling",
                isOnline: true,
                kind: .light(LightSpec(
                    entityId: "light.demo_living_ceiling",
                    isOn: true,
                    brightnessPercent: 80,
                    colorTempKelvin: 4200,
                    availableEffects: ["Day", "Night"]
                ))
            ),
            SmartDevice(
                id: "demo_living_climate",
                name: L10n.tr("客厅空调", "Living Room AC"),
                roomId: rooms[0].id,
                roomName: living,
                model: "demo.climate.ac",
                isOnline: true,
                kind: .climate(ClimateSpec(
                    entityId: "climate.demo_living",
                    isOn: false,
                    hvacMode: "off",
                    availableModes: ["off", "cool", "heat", "dry", "fan_only", "auto"],
                    targetTemperature: 26,
                    currentTemperature: 27.5,
                    availableFanModes: ["low", "medium", "high", "auto"]
                ))
            ),
            SmartDevice(
                id: "demo_living_plug",
                name: L10n.tr("电视柜插座", "TV Stand Plug"),
                roomId: rooms[0].id,
                roomName: living,
                model: "demo.plug",
                isOnline: true,
                kind: .plug(PlugSpec(
                    switchEntityId: "switch.demo_living_plug",
                    isOn: true,
                    powerWatts: 42,
                    energyKwh: 1.8
                ))
            ),
            SmartDevice(
                id: "demo_living_sensor",
                name: L10n.tr("客厅温湿度计", "Living Room Sensor"),
                roomId: rooms[0].id,
                roomName: living,
                model: "demo.sensor",
                isOnline: true,
                kind: .sensor(SensorSpec(temperature: 25.8, humidity: 58, battery: 92))
            ),
            SmartDevice(
                id: "demo_living_tv",
                name: L10n.tr("客厅电视", "Living Room TV"),
                roomId: rooms[0].id,
                roomName: living,
                model: "demo.tv",
                isOnline: true,
                kind: .tv(TVSpec(
                    mediaEntityId: "media_player.demo_living_tv",
                    state: "on",
                    volumePercent: 22,
                    currentSource: "HDMI 1",
                    availableSources: ["HDMI 1", "HDMI 2", "Netflix"]
                ))
            ),
            SmartDevice(
                id: "demo_bedroom_light",
                name: L10n.tr("床头灯", "Bedside Lamp"),
                roomId: rooms[1].id,
                roomName: bedroom,
                model: "demo.light.lamp",
                isOnline: true,
                kind: .light(LightSpec(
                    entityId: "light.demo_bedside",
                    isOn: false,
                    brightnessPercent: 40,
                    colorTempKelvin: 3000
                ))
            ),
            SmartDevice(
                id: "demo_bedroom_climate",
                name: L10n.tr("卧室空调", "Bedroom AC"),
                roomId: rooms[1].id,
                roomName: bedroom,
                model: "demo.climate.ac",
                isOnline: true,
                kind: .climate(ClimateSpec(
                    entityId: "climate.demo_bedroom",
                    isOn: false,
                    hvacMode: "off",
                    availableModes: ["off", "cool", "heat", "auto"],
                    targetTemperature: 25,
                    currentTemperature: 24.6
                ))
            ),
            SmartDevice(
                id: "demo_bedroom_plug",
                name: L10n.tr("加湿器插座", "Humidifier Plug"),
                roomId: rooms[1].id,
                roomName: bedroom,
                model: "demo.plug",
                isOnline: true,
                kind: .plug(PlugSpec(
                    switchEntityId: "switch.demo_bedroom_plug",
                    isOn: true,
                    powerWatts: 18
                ))
            ),
            SmartDevice(
                id: "demo_bedroom_sensor",
                name: L10n.tr("卧室温湿度计", "Bedroom Sensor"),
                roomId: rooms[1].id,
                roomName: bedroom,
                model: "demo.sensor",
                isOnline: true,
                kind: .sensor(SensorSpec(temperature: 24.2, humidity: 55, battery: 76))
            ),
            SmartDevice(
                id: "demo_study_light",
                name: L10n.tr("书房台灯", "Study Desk Lamp"),
                roomId: rooms[2].id,
                roomName: study,
                model: "demo.light.lamp",
                isOnline: true,
                kind: .light(LightSpec(
                    entityId: "light.demo_study_lamp",
                    isOn: false,
                    brightnessPercent: 60,
                    colorTempKelvin: 5000
                ))
            ),
            SmartDevice(
                id: "demo_study_climate",
                name: L10n.tr("书房空调", "Study AC"),
                roomId: rooms[2].id,
                roomName: study,
                model: "demo.climate.ac",
                isOnline: true,
                kind: .climate(ClimateSpec(
                    entityId: "climate.demo_study",
                    isOn: false,
                    hvacMode: "off",
                    availableModes: ["off", "cool", "heat", "auto"],
                    targetTemperature: 26,
                    currentTemperature: 26.4
                ))
            ),
            SmartDevice(
                id: "demo_study_plug",
                name: L10n.tr("桌面插座", "Desk Plug"),
                roomId: rooms[2].id,
                roomName: study,
                model: "demo.plug",
                isOnline: true,
                kind: .plug(PlugSpec(
                    switchEntityId: "switch.demo_study_plug",
                    isOn: false,
                    powerWatts: 0
                ))
            ),
            SmartDevice(
                id: "demo_study_sensor",
                name: L10n.tr("书房温湿度计", "Study Sensor"),
                roomId: rooms[2].id,
                roomName: study,
                model: "demo.sensor",
                isOnline: true,
                kind: .sensor(SensorSpec(temperature: 26.4, humidity: 50, battery: 88))
            )
        ]
        if includeCamera {
            devices.append(
                SmartDevice(
                    id: "demo_living_camera",
                    name: L10n.tr("客厅摄像机", "Living Room Camera"),
                    roomId: rooms[0].id,
                    roomName: living,
                    model: "chuangmi.camera.81ac1",
                    isOnline: true,
                    kind: .camera(CameraSpec(
                        entityId: "camera.demo_living_camera",
                        isOn: true,
                        nightShot: "Auto",
                        availableNightShots: ["Off", "On", "Auto"],
                        motionDetectionEntityId: "switch.demo_living_camera_motion",
                        isMotionDetectionOn: true,
                        streamEntityId: "camera.demo_living_camera"
                    ))
                )
            )
        }

        let readings = [
            EnvironmentReading(
                id: "demo_living_sensor",
                label: L10n.tr("客厅温湿度计", "Living Room Sensor"),
                roomName: living,
                temperature: 25.8,
                humidity: 58,
                battery: 92
            ),
            EnvironmentReading(
                id: "demo_bedroom_sensor",
                label: L10n.tr("卧室温湿度计", "Bedroom Sensor"),
                roomName: bedroom,
                temperature: 24.2,
                humidity: 55,
                battery: 76
            ),
            EnvironmentReading(
                id: "demo_study_sensor",
                label: L10n.tr("书房温湿度计", "Study Sensor"),
                roomName: study,
                temperature: 26.4,
                humidity: 50,
                battery: 88
            )
        ]

        let scenes = [
            HomeScene(
                id: "demo_scene_home",
                name: L10n.tr("回家模式", "Welcome Home"),
                entityId: "scene.demo_home",
                iconName: "house.fill"
            ),
            HomeScene(
                id: "demo_scene_movie",
                name: L10n.tr("观影模式", "Movie Night"),
                entityId: "scene.demo_movie",
                iconName: "tv.fill"
            )
        ]

        return SynthesizedHome(rooms: rooms, devices: devices, environmentReadings: readings, scenes: scenes)
    }
}
