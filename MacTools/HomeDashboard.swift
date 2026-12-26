import SwiftUI
import WebKit

struct HomeLayout: Decodable {
    struct Room: Decodable {
        let name, player, speaker: String
        var lights: [[String]]
        var plugs: [[String]]?
        var devices: [String]?
        let fixed: Bool?
        let door: String?
    }
    let group, weather: String
    var rooms: [Room]
    var scenes: [[String]]
    var players: [String] { rooms.map(\.player).filter { !$0.isEmpty } + [group] }
    var ids: [String] {
        players + [weather] + rooms.compactMap(\.door)
            + rooms.flatMap { ($0.lights + ($0.plugs ?? [])).map { $0[1] } }
    }
    // Keep curated labels and switch-as-light assignments, but follow HA's current inventory.
    func resolved(_ states: [String: HomeState]) -> Self {
        guard !states.isEmpty else { return self }
        var result = self
        var presets = [String: (name: String, area: String, light: Bool)]()
        for i in rooms.indices {
            let room = rooms[i]
            for item in room.lights { presets[item[1]] = (item[0], room.name, true) }
            for item in room.plugs ?? [] { presets[item[1]] = (item[0], room.name, false) }
            result.rooms[i].lights = []
            result.rooms[i].plugs = []
        }
        let sceneIDs = states.keys.filter { $0.hasPrefix("scene.") || $0.hasPrefix("script.") }
        let preferred = scenes.map { $0[2] }
        let orderedScenes = preferred.filter { sceneIDs.contains($0) } + sceneIDs.filter { !preferred.contains($0) }.sorted()
        result.scenes = orderedScenes.map { id in
            let name = states[id]?.name ?? id
            let title = name.hasPrefix("ATLAS ") ? String(name.dropFirst(6)) : name
            return [title, states[id]?.icon ?? "", id]
        }
        let known = Set(ids + sceneIDs)
        let ordered = rooms.flatMap { ($0.lights + ($0.plugs ?? [])).map { $0[1] } }
        for id in ordered + states.keys.filter({ !known.contains($0) }).sorted() {
            guard let state = states[id] else { continue }
            let preset = presets[id]
            let area = state.area ?? preset?.area ?? "Ohne Raum"
            if !result.rooms.contains(where: { $0.name == area }) {
                result.rooms.append(Room(name: area, player: "", speaker: "", lights: [], plugs: [], fixed: nil, door: nil))
            }
            guard let i = result.rooms.firstIndex(where: { $0.name == area }) else { continue }
            let item = [preset?.name ?? state.name ?? id, id]
            if preset?.light == true || id.hasPrefix("light.") {
                result.rooms[i].lights.append(item)
            } else if id.hasPrefix("switch.") {
                result.rooms[i].plugs?.append(item)
            } else {
                result.rooms[i].devices = (result.rooms[i].devices ?? []) + [id]
            }
        }
        return result
    }

    static let configured: Self? = {
        guard let json = PrivateMCPAccess.configuration["homeLayout"],
            let layout = try? JSONDecoder().decode(Self.self, from: Data(json.utf8)),
            layout.scenes.allSatisfy({ $0.count >= 3 }),
            layout.rooms.allSatisfy({ ($0.lights + ($0.plugs ?? [])).allSatisfy { $0.count >= 2 } })
        else { return nil }
        return layout
    }()
}

struct HomeState: Decodable, Equatable {
    var state = "unavailable"
    var name, area, deviceModel, icon: String?
    var xboxTitle: String? {
        let model = deviceModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let alias = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard model.localizedCaseInsensitiveContains("Xbox") || alias.localizedCaseInsensitiveContains("Xbox")
        else { return nil }
        if alias.localizedCaseInsensitiveContains("Xbox") { return alias }
        return alias.isEmpty ? model : model + " · " + alias
    }
    var brightness, volume_level, temperature: Double?
    var supported_features: Int?
    var group_members: [String]?
    var canGroup: Bool { ready && (supported_features ?? 0) & 524288 != 0 }
    var media_title, media_artist, entity_picture: String?
    var on: Bool { state == "on" }
    var ready: Bool { !["unavailable", "unknown"].contains(state) }
    var status: String {
        guard ready else { return "Offline" }
        guard on else { return "Aus" }
        return brightness.map { "\(Int(($0 / 2.55).rounded())) %" } ?? "Ein"
    }
}

struct HomeTrack: Decodable {
    let name, uri, artist: String
}

@MainActor
final class HomeModel: ObservableObject {
    @Published var states: [String: HomeState] = [:]
    @Published var selected: String?
    @Published var error: String?
    @Published var tracks: [HomeTrack] = []
    @Published var searching = false
    @Published var query = ""
    private weak var page: WKWebView?
    @Published private var savedScenes: [[String]]?
    var layout: HomeLayout? {
        guard var layout = HomeLayout.configured?.resolved(states) else { return nil }
        if let savedScenes { layout.scenes = savedScenes }
        return layout
    }

    // Lucy retains empty triggers after deletion. Only the list service knows
    // which presets still have light values. Keep snapshots inside WebKit.
    func refreshScenes() async {
        guard let page, let url = page.url, HomeService.home.matches(url), connected else { return }
        let script = """
            const h = document.querySelector('home-assistant')?.hass;
            if (!h?.services?.lucy_scenes?.list) return null;
            const result = await h.callWS({type:'call_service', domain:'lucy_scenes',
                service:'list', service_data:{}, return_response:true});
            const records = result.response?.scenes;
            if (!records) return null;
            return Object.entries(records)
                .filter(([key, s]) => s.name && Object.keys(s.entities || {}).length)
                .map(([key, s]) => [s.name, '', 'lucy.' + key]);
            """
        let rows = try? await page.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
        guard !Task.isCancelled, self.page === page else { return }
        let next = rows as? [[String]]
        if savedScenes != next { savedScenes = next }
    }
    var connected: Bool { !states.isEmpty }
    subscript(_ key: String) -> HomeState { states[key] ?? HomeState() }

    // Use the signed-in frontend's existing WebSocket. No tokens leave WebKit.
    func refresh(_ page: WKWebView) async {
        guard let layout = HomeLayout.configured, let url = page.url, HomeService.home.matches(url) else {
            if connected { states = [:] }
            return
        }
        self.page = page
        let script = """
            const h = document.querySelector('home-assistant')?.hass;
            if (!h?.states || h.connected === false) return '{}';
            const data = {};
            const configured = new Set(ids);
            const lucy = h.services?.lucy_scenes || h.config?.components?.includes('lucy_scenes') ||
                Object.values(h.states).some(s => s.attributes.lucy_name);
            for (const id of Object.keys(h.states)) {
              const entry = h.entities?.[id];
              const domain = id.split('.')[0];
              const attrs = h.states[id].attributes;
              if (domain === 'scene' || domain === 'script') {
                if (attrs.restored || (lucy && !attrs.lucy_name)) continue;
              }
              if (!configured.has(id)) {
                if (entry?.hidden || entry?.hidden_by || entry?.entity_category) continue;
                if (!(domain === 'scene' || id.startsWith('script.atlas_') ||
                      domain === 'light' || domain === 'media_player' || domain === 'vacuum' ||
                      (domain === 'switch' && attrs.device_class === 'outlet'))) continue;
                if (domain === 'media_player' && entry?.platform === 'music_assistant' &&
                    h.states[id].state === 'unavailable') continue;
              }
              const device = h.devices?.[entry?.device_id];
              const area = h.areas?.[entry?.area_id || device?.area_id]?.name;
              const deviceModel = entry?.platform === 'xbox' && !device?.model?.toLowerCase().includes('xbox')
                ? 'Xbox' : device?.model || (entry?.platform === 'apple_tv' &&
                  h.states['binary_sensor.' + id.split('.')[1] + '_keyboard_focus'] ? 'Apple TV' : undefined);
              const name = attrs.friendly_name;
              const s = h.states[id];
              if (!s) continue;
              const {group_members,brightness,volume_level,temperature,supported_features,media_title,media_artist,entity_picture} = s.attributes;
              data[id] = {state:s.state,name,area,deviceModel,icon:attrs.icon,group_members,brightness,volume_level,temperature,supported_features,media_title,media_artist,entity_picture};
            }
            return JSON.stringify(data);
            """
        let result = try? await page.callAsyncJavaScript(
            script, arguments: ["ids": layout.ids], in: nil, contentWorld: .page)
        guard !Task.isCancelled else { return }
        let next =
            (result as? String).flatMap { try? JSONDecoder().decode([String: HomeState].self, from: Data($0.utf8)) }
            ?? [:]
        if next != states { states = next }
    }

    func perform(_ domain: String, _ action: String, _ ids: [String], extra: [String: Any] = [:]) {
        guard !ids.isEmpty || (domain == "lucy_scenes" && action == "activate"), let page, let url = page.url, HomeService.home.matches(url), connected else { return }
        error = nil
        Task {
            do {
                _ = try await page.callAsyncJavaScript(
                    """
                    const h = document.querySelector('home-assistant').hass;
                    await h.callService(domain, action, ids.length ? {...extra,entity_id:ids} : extra);
                    return true;
                    """, arguments: ["domain": domain, "action": action, "ids": ids, "extra": extra], in: nil,
                    contentWorld: .page)
                await refresh(page)
            } catch { self.error = "Aktion fehlgeschlagen. Bitte Verbindung und Gerät prüfen." }
        }
    }

    func activateScene(_ scene: [String]) {
        let id = scene[2]
        if id.hasPrefix("lucy.") {
            perform("lucy_scenes", "activate", [], extra: ["name": scene[0]])
        } else {
            perform(id.hasPrefix("scene.") ? "scene" : "script", "turn_on", [id])
        }
    }

    func lights(_ items: [[String]], off: Bool) {
        let ids = items.map { $0[1] }.filter { self[$0].ready && self[$0].on == off }
        perform("homeassistant", off ? "turn_off" : "turn_on", ids)
    }

    @Published var grouping = false

    func group(_ leader: String, members: [String], remove: Bool = false) {
        guard let page, let url = page.url, HomeService.home.matches(url), !grouping,
            self[leader].canGroup, !members.isEmpty, members.allSatisfy({ $0 != leader && self[$0].canGroup })
        else { return }
        grouping = true
        error = nil
        Task {
            defer { grouping = false }
            do {
                _ = try await page.callAsyncJavaScript(
                    """
                    const h = document.querySelector('home-assistant').hass;
                    if (remove) await h.callService('media_player','unjoin',{entity_id:members});
                    else await h.callService('media_player','join',{entity_id:leader,group_members:members});
                    return true;
                    """, arguments: ["leader": leader, "members": members, "remove": remove], in: nil,
                    contentWorld: .page)
                for _ in 0..<12 {
                    try await Task.sleep(nanoseconds: 500_000_000)
                    await refresh(page)
                    let actual = self[leader].group_members ?? []
                    if self[leader].ready && members.allSatisfy({ actual.contains($0) != remove }) { return }
                }
                self.error = "Gruppe nicht vollständig bestätigt. Prüfe die markierten Boxen."
            } catch { self.error = "Diese Boxen lassen sich gerade nicht gemeinsam steuern." }
        }
    }

    func search(player: String) {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, !searching, let page, let url = page.url, HomeService.home.matches(url) else { return }
        searching = true
        error = nil
        tracks = []
        Task {
            defer { searching = false }
            do {
                let result = try await page.callAsyncJavaScript(
                    """
                    const h = document.querySelector('home-assistant').hass;
                    const entry = configured || h.entities?.[player]?.config_entry_id;
                    if (!entry) throw Error('Music Assistant');
                    const search = limit => h.callWS({type:'call_service',domain:'music_assistant',service:'search',
                      service_data:{config_entry_id:entry,name:term,media_type:['track'],limit},return_response:true});
                    let data = await search(12);
                    if (!data.response.tracks.length) data = await search(6);
                    return JSON.stringify(data.response.tracks.map(t=>({name:t.version ? t.name+" ("+t.version+")" : t.name,uri:t.uri,artist:t.artists.map(a=>a.name).join(', ')})));
                    """,
                    arguments: [
                        "term": term, "player": player,
                        "configured": PrivateMCPAccess.configuration["musicEntry"] ?? "",
                    ], in: nil, contentWorld: .page)
                tracks = try JSONDecoder().decode([HomeTrack].self, from: Data((result as? String ?? "").utf8))
                if tracks.isEmpty { self.error = "Keine Titel gefunden." }
            } catch { self.error = "Suche nicht verfügbar. Music Assistant findest du unter „…“." }
        }
    }
}

struct HomeDashboard: View {
    @ObservedObject var model: HomeModel
    @Binding var selection: HomeService
    @State private var additions: Set<String> = []
    private let palette: [Color] = [.orange, .yellow, .mint, .blue, .purple, .cyan]
    private let icons = [
        "sofa.fill", "stove.fill", "desktopcomputer", "bed.double.fill", "bed.double.fill", "shower.fill",
    ]

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                if let layout = model.layout {
                    let player =
                        model.selected ?? layout.players.first { model[$0].state == "playing" } ?? layout.players[0]
                    VStack(alignment: .leading, spacing: 15) {
                        if selection == .home {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(
                                        Date.now.formatted(
                                            .dateTime.weekday(.wide).day().month(.wide).locale(
                                                Locale(identifier: "de_DE")))
                                    )
                                    .foregroundStyle(.secondary).font(.callout)
                                    Text("Zuhause").font(.largeTitle.bold())
                                }
                                Spacer()
                                if selection == .home, let temp = model[layout.weather].temperature {
                                    Label("\(Int(temp.rounded())) °C", systemImage: "thermometer.medium")
                                        .padding(9).background(.primary.opacity(0.06), in: Capsule())
                                }
                            }
                        }
                        if let message = model.error {
                            Button {
                                model.error = nil
                            } label: {
                                HStack {
                                    Text(message)
                                    Spacer()
                                    Image(systemName: "xmark")
                                }.foregroundStyle(.orange)
                            }
                        }
                        let horizontal = proxy.size.width > 820 && selection == .home
                        let stack =
                            horizontal ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: 12))
                        stack {
                            if selection == .home && !layout.scenes.isEmpty { scenes(layout) }
                            music(layout, player)
                        }
                        if selection == .home {
                            let lights = layout.rooms.flatMap(\.lights)
                            let count = lights.filter { model[$0[1]].on }.count
                            HStack {
                                Text("Räume").font(.title2.bold())
                                Spacer()
                                Text("\(count) an").foregroundStyle(.secondary)
                                Button {
                                    model.lights(lights, off: true)
                                } label: {
                                    Label("Licht aus", systemImage: "lightbulb.slash").padding(8)
                                        .background(.primary.opacity(0.06), in: Capsule())
                                }.disabled(count == 0)
                            }
                            LazyVGrid(
                                columns: [GridItem(.adaptive(minimum: 310), spacing: 12, alignment: .top)], spacing: 12
                            ) {
                                ForEach(layout.rooms.indices, id: \.self) { i in
                                    room(layout.rooms[i], i)
                                }
                            }
                        } else {
                            search(player)
                            speakers(layout, player)
                                .onChange(of: player) { _ in additions.removeAll() }
                        }
                    }.buttonStyle(.plain).padding(16)
                }
            }.id(selection)
            .task(id: selection) {
                guard selection == .home else { return }
                while !Task.isCancelled {
                    await model.refreshScenes()
                    try? await Task.sleep(nanoseconds: 10_000_000_000)
                }
            }
        }.background(Color(nsColor: .windowBackgroundColor))
    }

    private func sceneStyle(_ icon: String) -> (symbol: String, color: Color) {
        switch icon {
        case "mdi:movie-open": return ("film.fill", .purple)
        case "mdi:silverware-fork-knife": return ("fork.knife", .orange)
        case "mdi:weather-night": return ("moon.stars.fill", .blue)
        default: return ("sparkles", .mint)
        }
    }

    private func scenes(_ layout: HomeLayout) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Szenen").font(.title3.bold())
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 8)], spacing: 8) {
                ForEach(layout.scenes, id: \.self) { scene in
                    let style = sceneStyle(scene[1])
                    let color = style.color
                    Button {
                        model.activateScene(scene)
                    } label: {
                        VStack(alignment: .leading, spacing: 12) {
                            Image(systemName: style.symbol).foregroundStyle(
                                color
                            ).font(.title2)
                            Text(scene[0]).bold().lineLimit(2).minimumScaleFactor(0.8)
                        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                            .background(color.opacity(0.17), in: RoundedRectangle(cornerRadius: 12))
                    }.disabled(model.states[scene[2]]?.state == "unavailable")
                }
            }
        }.homeCard()
    }

    private func room(_ room: HomeLayout.Room, _ index: Int) -> some View {
        let tint = palette[index % palette.count]
        let active = room.lights.filter { model[$0[1]].on }.count
        let items = room.lights + (room.plugs ?? [])
        let audio = model[room.player]
        let linkedColor = HomeLayout.configured.flatMap { model.speakerGroup(room.player, in: $0)?.color }
        return VStack(spacing: 10) {
            HStack {
                Image(systemName: index < icons.count ? icons[index] : "house.fill").foregroundStyle(tint).font(.title3)
                    .frame(width: 36, height: 36).background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 11))
                VStack(alignment: .leading, spacing: 3) {
                    Text(room.name).font(.headline)
                    HStack(spacing: 4) {
                        Text(room.lights.isEmpty ? "Geräte" : active > 0 ? "\(active) an" : "Licht aus")
                        if let door = room.door, model[door].ready { Text(model[door].on ? "· Tür offen" : "· Tür zu") }
                    }.font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if !room.lights.isEmpty {
                    Button {
                        model.lights(room.lights, off: active > 0)
                    } label: {
                        Image(systemName: "lightbulb.2.fill").foregroundStyle(active > 0 ? Color.orange : .secondary)
                            .frame(width: 32, height: 32).background(.primary.opacity(0.06), in: Circle())
                    }.help("Licht in \(room.name) schalten")
                }
            }
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 7) {
                ForEach(items, id: \.self) { item in
                    let id = item[1]
                    let state = model[id]
                    Button {
                        model.perform(id.hasPrefix("switch.") ? "switch" : "light", "toggle", [id])
                    } label: {
                        HStack {
                            Image(systemName: id.hasPrefix("switch.") ? "powerplug.fill" : "lightbulb.fill")
                                .foregroundStyle(state.on ? Color.orange : .secondary)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item[0]).fontWeight(.medium).lineLimit(1).minimumScaleFactor(0.8)
                                Text(state.status).font(.caption).opacity(0.72)
                            }
                        }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                            .foregroundStyle(state.on ? Color.black : .primary)
                            .background(
                                state.on ? Color(red: 1, green: 0.96, blue: 0.87) : .primary.opacity(0.055),
                                in: RoundedRectangle(cornerRadius: 11))
                    }.disabled(!state.ready)
                }
            }
            ForEach(room.devices ?? [], id: \.self) { id in
                deviceRow(id, room: room.name)
            }
            if !room.player.isEmpty, model.states[room.player] != nil {
                Button {
                    model.selected = room.player
                    selection = .music
                } label: {
                    HStack {
                        Image(systemName: audio.state == "playing" ? "waveform" : "hifispeaker.fill")
                        Text(room.speaker)
                        if audio.state == "playing", let title = audio.media_title { Text("· " + title).lineLimit(1) }
                        Spacer()
                        Image(systemName: "chevron.right")
                    }.font(.callout).padding(10).background(
                        linkedColor?.opacity(0.14) ?? Color.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 10)
                    )
                    .foregroundStyle(linkedColor ?? (audio.state == "playing" ? Color.mint : .primary))
                }
            }
        }.homeCard()
    }

    private func deviceRow(_ id: String, room: String) -> some View {
        let state = model[id]
        let vacuum = id.hasPrefix("vacuum.")
        let appleTV = state.deviceModel?.localizedCaseInsensitiveContains("Apple TV") == true
        let xbox = vacuum ? nil : state.xboxTitle
        let name = appleTV ? "Apple TV" : xbox ?? state.name ?? id
        let symbol = vacuum ? "fan" : appleTV ? "appletv.fill" : xbox != nil ? "gamecontroller.fill" : "play.rectangle.fill"
        let status = ["off": "Aus", "on": "Ein", "idle": "Bereit", "playing": "Wiedergabe",
                      "paused": "Pausiert", "docked": "Ladestation", "cleaning": "Reinigt", "returning": "Rückfahrt"]
        let off = state.state == "off"
        let features = state.supported_features ?? 0
        return HStack {
            Image(systemName: symbol)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                Text(state.ready ? (status[state.state] ?? state.state) : "Offline")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !vacuum && state.ready {
                if !off && features & 16385 != 0 {
                    HomePlaybackControls(model: model, player: id, tint: .blue, compact: true)
                }
                if features & (off ? 128 : 256) != 0 {
                    Button {
                        model.perform("media_player", off ? "turn_on" : "turn_off", [id])
                    } label: {
                        Image(systemName: "power").frame(width: 28, height: 28)
                    }.help(name + " in " + room + (off ? " einschalten" : " ausschalten"))
                }
            }
        }.font(.callout).padding(10).background(.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 10))
    }

    private func music(_ layout: HomeLayout, _ player: String) -> some View {
        let audio = model[player]
        let playing = audio.state == "playing"
        let hasTrack = playing || audio.state == "paused"
        let group = model.speakerGroup(player, in: layout)
        let tint = group?.color ?? Color.mint
        let fixed = layout.rooms.contains { $0.player == player && $0.fixed == true }
        return VStack(spacing: 12) {
            HStack {
                Menu {
                    ForEach(layout.players, id: \.self) { id in
                        Button {
                            model.selected = id
                            additions.removeAll()
                        } label: {
                            if id == player {
                                Label(speakerName(id, layout), systemImage: "checkmark")
                            } else {
                                Text(speakerName(id, layout))
                            }
                        }.disabled(!model[id].ready)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Label(speakerName(player, layout), systemImage: "hifispeaker.2.fill")
                            .font(.headline).foregroundStyle(tint)
                        Image(systemName: "chevron.down").font(.caption).foregroundStyle(.secondary)
                    }
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                Spacer()
                if let group {
                    Text("\(group.label) · \(group.members.count)").font(.caption.bold()).foregroundStyle(tint)
                        .padding(.horizontal, 8).padding(.vertical, 4).background(tint.opacity(0.13), in: Capsule())
                }
            }
            HStack(spacing: 10) {
                HomeCover(audio: audio, tint: tint, size: 46)
                VStack(alignment: .leading, spacing: 4) {
                    Text(hasTrack ? audio.media_title ?? "Wiedergabe" : audio.ready ? "Bereit" : "Offline").bold()
                    Text(hasTrack ? audio.media_artist ?? "Wiedergabe" : "Keine Wiedergabe").foregroundStyle(.secondary)
                        .font(.callout)
                }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                HomePlaybackControls(model: model, player: player, tint: tint)
            }
            if selection == .home || player == layout.group || !model.tracks.isEmpty {
                HStack {
                    Image(systemName: "speaker.wave.2.fill")
                    if !fixed, audio.ready, let level = audio.volume_level, (audio.supported_features ?? 0) & 4 != 0 {
                        HomeVolume(level: level, name: speakerName(player, layout)) {
                            model.perform("media_player", "volume_set", [player], extra: ["volume_level": $0])
                        }.id(player)
                    } else {
                        Text(fixed ? "Lautstärke am Mischpult" : "Lautstärke nicht verfügbar").font(.caption)
                    }
                    Spacer()
                    if selection == .home {
                        Button {
                            model.selected = player
                            selection = .music
                        } label: {
                            Label("Suche", systemImage: "magnifyingglass")
                        }.foregroundStyle(.mint)
                    }
                }.foregroundStyle(.secondary)
            }
        }.homeCard()
    }

    private func speakerName(_ id: String, _ layout: HomeLayout) -> String {
        guard let room = layout.rooms.first(where: { $0.player == id }) else { return "Ganzes Zuhause" }
        return room.name + " · " + room.speaker
    }

    private func speakers(_ layout: HomeLayout, _ player: String) -> some View {
        let members = model[player].group_members ?? []
        let leader = members.first ?? player
        let canEdit = player != layout.group && model[leader].canGroup
        let source = layout.rooms.first {
            model[$0.player].state == "playing" && $0.player != player && !members.contains($0.player)
        }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Lautsprecher").font(.title3.bold())
                Spacer()
                if model.grouping { ProgressView().controlSize(.small) }
                if !additions.isEmpty && canEdit {
                    Button("Verbinden (\(additions.count + max(1,members.count)))") {
                        model.group(leader, members: Array(additions))
                        additions.removeAll()
                    }.buttonStyle(.borderedProminent).disabled(model.grouping)
                }
            }
            if let source, model[player].ready {
                Button {
                    model.perform(
                        "music_assistant", "transfer_queue", [player],
                        extra: ["source_player": source.player, "auto_play": true])
                } label: {
                    Label("Musik aus \(source.name) hierher verschieben", systemImage: "arrow.right.circle.fill")
                        .foregroundStyle(.mint).lineLimit(2)
                }
            }
            ForEach(layout.players, id: \.self) { id in
                let state = model[id]
                let chosen = id == player
                let linked = members.contains(id) && id != leader
                let add = additions.contains(id)
                let group = model.speakerGroup(id, in: layout)
                let accent = group?.color ?? Color.mint
                VStack(spacing: 5) {
                    HStack(spacing: 8) {
                        Button {
                            model.selected = id
                            additions.removeAll()
                        } label: {
                            HStack(spacing: 10) {
                                Image(
                                    systemName: chosen
                                        ? "checkmark.circle.fill"
                                        : id == layout.group ? "hifispeaker.2.fill" : "hifispeaker.fill"
                                )
                                .font(.title3).foregroundStyle(chosen || group != nil ? accent : .secondary).frame(
                                    width: 25)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 5) {
                                        Text(speakerName(id, layout)).fontWeight(.semibold).lineLimit(1)
                                        if let group {
                                            Label(group.label, systemImage: "link").font(
                                                .system(size: 10, weight: .semibold)
                                            ).foregroundStyle(accent)
                                                .fixedSize()
                                        }
                                    }
                                    Text(speakerStatus(id, layout)).font(.caption).foregroundStyle(
                                        state.state == "playing" ? accent : .secondary
                                    ).lineLimit(1)
                                }
                                Spacer()
                            }.contentShape(Rectangle())
                        }.disabled(!state.ready || model.grouping)
                        if canEdit && state.canGroup && id != leader && id != layout.group {
                            Button {
                                if linked {
                                    model.group(leader, members: [id], remove: true)
                                } else if add {
                                    additions.remove(id)
                                } else {
                                    model.selected = player
                                    additions.insert(id)
                                }
                            } label: {
                                Label(
                                    linked ? "Trennen" : add ? "Markiert" : "Dazu",
                                    systemImage: linked ? "minus.circle" : add ? "checkmark.circle.fill" : "plus.circle"
                                )
                                .font(.callout).foregroundStyle(linked ? Color.orange : .mint)
                                .padding(.vertical, 7).padding(.horizontal, 9).background(
                                    .primary.opacity(0.06), in: Capsule())
                            }.disabled(model.grouping)
                                .accessibilityLabel(
                                    speakerName(id, layout) + (linked ? " trennen" : add ? " abwählen" : " hinzufügen"))
                        }
                    }
                    if id != layout.group && state.ready {
                        if let level = state.volume_level, (state.supported_features ?? 0) & 4 != 0,
                            !layout.rooms.contains(where: { $0.player == id && $0.fixed == true })
                        {
                            HStack(spacing: 8) {
                                Image(systemName: level == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                    .font(.caption).foregroundStyle(.secondary).frame(width: 25)
                                HomeVolume(level: level, name: speakerName(id, layout)) { value in
                                    model.perform("media_player", "volume_set", [id], extra: ["volume_level": value])
                                }
                            }.controlSize(.small).tint(accent)
                        } else if state.state == "playing" || linked {
                            Text(
                                layout.rooms.contains { $0.player == id && $0.fixed == true }
                                    ? "Lautstärke am Mischpult" : "Lautstärke am Gerät"
                            )
                            .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, 35)
                        }
                    }
                }.padding(10).background(
                    chosen || group != nil ? accent.opacity(chosen ? 0.18 : 0.10) : .primary.opacity(0.05),
                    in: RoundedRectangle(cornerRadius: 12)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12).stroke(
                        accent.opacity(chosen ? 0.75 : group != nil ? 0.36 : 0), lineWidth: chosen ? 1.5 : 1))
            }
        }
    }

    private func speakerStatus(_ id: String, _ layout: HomeLayout) -> String {
        let audio = model[id]
        if !audio.ready { return "Offline" }
        if audio.state == "playing" { return audio.media_title ?? "Wiedergabe" }
        let names = layout.rooms.filter { $0.player != id && (audio.group_members ?? []).contains($0.player) }.map(
            \.name)
        if !names.isEmpty { return (id == layout.group ? "" : "Mit ") + names.joined(separator: ", ") }
        return audio.state == "paused" ? "Pausiert" : "Bereit"
    }

    private func search(_ player: String) -> some View {
        VStack(spacing: 10) {
            HStack {
                Image(systemName: "magnifyingglass")
                TextField("Titel oder Interpret suchen", text: $model.query).textFieldStyle(.plain).onSubmit {
                    model.search(player: player)
                }
                if !model.tracks.isEmpty {
                    Button {
                        model.tracks = []
                        model.query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                }
                if model.searching {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Suchen") { model.search(player: player) }.foregroundStyle(.mint)
                }
            }
            ForEach(model.tracks, id: \.uri) { track in
                Divider()
                Button {
                    model.perform("music_assistant", "play_media", [player], extra: ["media_id": track.uri])
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(track.name).bold()
                            Text(track.artist).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "play.circle.fill").font(.title2).foregroundStyle(.mint)
                    }.contentShape(Rectangle())
                }.disabled(!model[player].ready)
            }
        }.homeCard()
    }
}

private struct HomeVolume: View {
    let level: Double
    let name: String
    let commit: (Double) -> Void
    @State private var draft: Double?
    var body: some View {
        Slider(value: Binding(get: { draft ?? level }, set: { draft = $0 }), in: 0...1) { editing in
            if !editing, let value = draft {
                commit(value)
                draft = nil
            }
        }.accessibilityLabel("Lautstärke " + name)
        Text("\(Int(((draft ?? level)*100).rounded())) %").font(.caption.monospacedDigit())
    }
}

extension View {
    fileprivate func homeCard() -> some View {
        padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(.primary.opacity(0.08)))
    }
}

/// Music Assistant reports the coordinator first on every member. A saved
/// whole-house preset is not an active group just because it lists rooms.
struct SpeakerGroup {
    let leader: String
    let members: [String]
    let color: Color
    let label: String
}

extension HomeModel {
    func speakerGroup(_ id: String, in layout: HomeLayout) -> SpeakerGroup? {
        let members = self[id].group_members ?? []
        guard id != layout.group, members.count > 1, members.contains(id), let leader = members.first,
            let index = layout.players.firstIndex(of: leader)
        else { return nil }
        let colors: [Color] = [.cyan, .orange, .purple, .pink, .mint, .yellow]
        return SpeakerGroup(
            leader: leader, members: members, color: colors[index % colors.count],
            label: "Gruppe " + String(Array("ABCDEF")[index % colors.count]))
    }

    func livePlayers(in layout: HomeLayout) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for player in layout.players where ["playing", "paused"].contains(self[player].state) {
            let coordinator = speakerGroup(player, in: layout)?.leader ?? player
            guard seen.insert(coordinator).inserted else { continue }
            result.append(["playing", "paused"].contains(self[coordinator].state) ? coordinator : player)
        }
        return result
    }

    func place(_ player: String, in layout: HomeLayout) -> String {
        if player == layout.group { return "Ganzes Zuhause" }
        let ids = speakerGroup(player, in: layout)?.members ?? [player]
        return ids.compactMap { id in layout.rooms.first { $0.player == id }?.name }.joined(separator: " · ")
    }

    func apartmentSummary(_ layout: HomeLayout) -> String {
        let lights = layout.rooms.flatMap(\.lights).map { self[$0[1]] }
        let doors = layout.rooms.compactMap(\.door).map { self[$0] }
        let on = lights.filter(\.on).count
        let open = doors.filter(\.on).count
        let unavailable = (lights + doors).filter { !$0.ready }.count
        var parts: [String] = []
        if lights.contains(where: \.ready) { parts.append(on == 1 ? "1 Licht an" : "\(on) Lichter an") }
        if open > 0 {
            parts.append(open == 1 ? "1 Tür offen" : "\(open) Türen offen")
        } else if !doors.isEmpty && doors.allSatisfy(\.ready) {
            parts.append("Türen zu")
        }
        if unavailable > 0 { parts.append("\(unavailable) offline") }
        return parts.joined(separator: " · ")
    }
}

struct HomePlaybackControls: View {
    @ObservedObject var model: HomeModel
    let player: String
    let tint: Color
    var compact = false

    var body: some View {
        let playing = model[player].state == "playing"
        HStack(spacing: compact ? 5 : 10) {
            control("backward.end.fill", "Vorheriger Titel", "media_previous_track", 16)
            control(
                playing ? "pause.fill" : "play.fill", playing ? "Pausieren" : "Wiedergabe",
                playing ? "media_pause" : "media_play", playing ? 1 : 16384, main: true)
            control("forward.end.fill", "Nächster Titel", "media_next_track", 32)
        }.buttonStyle(.plain)
    }

    private func control(_ icon: String, _ label: String, _ action: String, _ flag: Int, main: Bool = false)
        -> some View
    {
        let audio = model[player]
        let size: CGFloat = compact ? 26 : 32
        return Button {
            model.perform("media_player", action, [player])
        } label: {
            Image(systemName: icon).font(.system(size: compact ? 11 : 13))
                .frame(width: main ? size : 22, height: size)
                .foregroundStyle(main ? Color.white : .primary).background(main ? tint : .clear, in: Circle())
                .contentShape(Rectangle())
        }.disabled(!audio.ready || (audio.supported_features ?? 0) & flag == 0)
            .help(label).accessibilityLabel(label)
    }
}

struct HomeCover: View {
    let audio: HomeState
    let tint: Color
    let size: CGFloat

    var body: some View {
        ZStack {
            tint.opacity(0.2)
            Image(systemName: "music.note").foregroundStyle(tint)
            if ["playing", "paused"].contains(audio.state), let path = audio.entity_picture,
                let base = HomeService.home.url, let url = URL(string: path, relativeTo: base),
                HomeService.home.matches(url)
            {
                AsyncImage(url: url.absoluteURL) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Color.clear
                }
            }
        }.frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: 9))
    }
}
