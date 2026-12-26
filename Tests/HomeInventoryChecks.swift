import AppKit
import WebKit

enum PrivateMCPAccess {
    static let configuration = ["homeLayout": """
        {"weather":"weather.home","group":"media_player.all","scenes":[["Old","film","script.atlas_old"]],
         "rooms":[{"name":"Office","player":"media_player.office","speaker":"Office",
                   "lights":[["Lamp","switch.lamp"],["Gone","light.gone"]]}]}
        """]
}

enum HomeService {
    case home, music
    var url: URL? { URL(string: "https://home.invalid/") }
    func matches(_ target: URL) -> Bool { target.host == url?.host }
}

@main
struct HomeInventoryChecks {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let page = WKWebView(frame: .zero, configuration: config)
        page.loadHTMLString("""
            <home-assistant></home-assistant>
            <script>
            const item = (friendly_name, state='off', attributes={}) =>
              ({state,attributes:{friendly_name,...attributes}});
            const h = document.querySelector('home-assistant').hass = {
              areas:{a:{name:'Office'},b:{name:'Hall'}},
              devices:{tv:{area_id:'a', model:'Apple TV 4K'}},
              entities:{'media_player.tv':{device_id:'tv'},'light.main':{area_id:'a'},
                        'switch.duplicate':{hidden:true}},
              states:{
                'media_player.tv':item('Office'),
                'light.main':item('Main','on'),
                'switch.lamp':item('Outlet'),
                'switch.duplicate':item('Duplicate','off',{device_class:'outlet'}),
                'switch.setting':item('Setting'),
                'script.print':item('Print'),
                'script.atlas_new':item('ATLAS New'),
                'scene.test':item('Scene','unknown')
              }
            };
            </script>
            """, baseURL: HomeService.home.url)
        let model = HomeModel()
        for _ in 0..<100 {
            await model.refresh(page)
            if model.connected { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let first = model.layout!
        precondition(first.rooms.count == 1)
        precondition(first.rooms[0].lights == [["Lamp","switch.lamp"],["Main","light.main"]])
        precondition(first.rooms[0].devices == ["media_player.tv"])
        precondition(model["media_player.tv"].deviceModel == "Apple TV 4K")
        precondition(first.scenes.map { $0[0] } == ["Scene","New"])
        _ = try await page.evaluateJavaScript("""
            delete h.states['script.atlas_new'];
            h.states['scene.test'].attributes.friendly_name = 'Changed';
            h.entities['light.main'].area_id = 'b';
            delete h.states['media_player.tv'];
            """)
        await model.refresh(page)
        let second = model.layout!
        precondition(second.scenes == [["Changed","","scene.test"]])
        precondition(second.rooms[0].devices == nil && second.rooms[0].lights.count == 1)
        precondition(second.rooms.last?.name == "Hall" && second.rooms.last?.lights == [["Main","light.main"]])
        precondition(second.players == first.players)
        _ = try await page.evaluateJavaScript("""
            h.devices.console = {area_id:'a', model:'Xbox Series S'};
            h.entities['media_player.console'] = {device_id:'console', platform:'xbox'};
            h.states['media_player.console'] = item('Gaming','on');
            true
            """)
        await model.refresh(page)
        precondition(model.layout?.rooms.first?.devices == ["media_player.console"])
        precondition(model["media_player.console"].xboxTitle == "Xbox Series S · Gaming")
        _ = try await page.evaluateJavaScript("""
            h.devices.console.area_id = 'b';
            delete h.devices.console.model;
            h.states['media_player.console'] = item('New name','off');
            true
            """)
        await model.refresh(page)
        precondition(model.layout?.rooms.first?.devices == nil)
        precondition(model.layout?.rooms.last?.devices == ["media_player.console"])
        precondition(model["media_player.console"].xboxTitle == "Xbox · New name")
        precondition(HomeState(name: "Xbox Office", deviceModel: "Xbox Series X").xboxTitle == "Xbox Office")
        precondition(HomeState(name: "TV", deviceModel: "Apple TV").xboxTitle == nil)
        print("PASS: console discovered, moved and renamed without restarting")
        _ = try await page.evaluateJavaScript("""
            h.states['scene.office_main'] = item('office_main','unknown',{entity_id:['light.a','light.b']});
            h.states['scene.lucy_office_main'] = item('ATLAS Main','unknown',
                {lucy_name:'Main', entity_id:['light.b','light.a']});
            h.states['scene.office_dim'] = item('Dim','unknown',{entity_id:['light.a','light.b']});
            h.states['scene.old'] = item('Old','unavailable',{restored:true});
            true
            """)
        await model.refresh(page)
        precondition(model.layout!.scenes.map { $0[2] } == ["scene.lucy_office_main"])
        _ = try await page.evaluateJavaScript("""
            h.services = {lucy_scenes:{list:{}}};
            h.states['script.atlas_old'] = item('Old');
            h.records = {old:{name:'Old',entities:{}}, office_main:{name:'Main', entities:{'light.a':{state:'on'}}}};
            h.callWS = async req => ({response:{scenes:h.records}});
            true
            """)
        await model.refresh(page)
        await model.refreshScenes()
        precondition(model.layout!.scenes == [["Main","","lucy.office_main"]])
        _ = try await page.evaluateJavaScript("delete h.records.office_main")
        await model.refreshScenes()
        precondition(model.layout!.scenes.isEmpty)
        _ = try await page.evaluateJavaScript("h.records.old.entities['light.a']={state:'on'}; true")
        await model.refreshScenes()
        precondition(model.layout!.scenes == [["Old","","lucy.old"]])
        print("PASS: only saved Lucy scenes, including deletion of last scene and reuse of empty trigger")
        print("Home inventory and scene refresh passed")
    }
}
