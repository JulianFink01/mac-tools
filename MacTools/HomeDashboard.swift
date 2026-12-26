import SwiftUI
import WebKit

struct HomeLayout: Decodable {
    struct Room: Decodable {
        let name, player, speaker: String
        let lights: [[String]]
        let plugs: [[String]]?
        let fixed: Bool?
        let door: String?
    }
    let group, weather: String
    let rooms: [Room]
    let scenes: [[String]]
    var players: [String] { rooms.map(\.player) + [group] }
    var ids: [String] {
        players + [weather] + rooms.compactMap(\.door) + scenes.map { $0[2] }
            + rooms.flatMap { ($0.lights + ($0.plugs ?? [])).map { $0[1] } }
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
            for (const id of ids) {
              const s = h.states[id];
              if (!s) continue;
              const {group_members,brightness,volume_level,temperature,supported_features,media_title,media_artist,entity_picture} = s.attributes;
              data[id] = {state:s.state,group_members,brightness,volume_level,temperature,supported_features,media_title,media_artist,entity_picture};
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
        guard !ids.isEmpty, let page, let url = page.url, HomeService.home.matches(url), connected else { return }
        error = nil
        Task {
            do {
                _ = try await page.callAsyncJavaScript(
                    """
                    const h = document.querySelector('home-assistant').hass;
                    await h.callService(domain, action, {...extra,entity_id:ids});
                    return true;
                    """, arguments: ["domain": domain, "action": action, "ids": ids, "extra": extra], in: nil,
                    contentWorld: .page)
                await refresh(page)
            } catch { self.error = "Aktion fehlgeschlagen. Bitte Verbindung und Gerät prüfen." }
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
                if let layout = HomeLayout.configured {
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
                            if selection == .home { scenes(layout) }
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
        }.background(Color(nsColor: .windowBackgroundColor))
    }

    private func scenes(_ layout: HomeLayout) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Szenen").font(.title3.bold())
            HStack {
                ForEach(layout.scenes.indices, id: \.self) { i in
                    let scene = layout.scenes[i]
                    let color = [Color.purple, .orange, .blue][i % 3]
                    Button {
                        model.perform("script", "turn_on", [scene[2]])
                    } label: {
                        VStack(alignment: .leading, spacing: 12) {
                            Image(systemName: ["film.fill", "fork.knife", "moon.stars.fill"][i % 3]).foregroundStyle(
                                color
                            ).font(.title2)
                            Text(scene[0]).bold().lineLimit(1).minimumScaleFactor(0.8)
                        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                            .background(color.opacity(0.17), in: RoundedRectangle(cornerRadius: 12))
                    }.disabled(!model[scene[2]].ready)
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
                Image(systemName: icons[index % icons.count]).foregroundStyle(tint).font(.title3)
                    .frame(width: 36, height: 36).background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 11))
                VStack(alignment: .leading, spacing: 3) {
                    Text(room.name).font(.headline)
                    HStack(spacing: 4) {
                        Text(room.lights.isEmpty ? "Audio" : active > 0 ? "\(active) an" : "Licht aus")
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
        }.homeCard()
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
