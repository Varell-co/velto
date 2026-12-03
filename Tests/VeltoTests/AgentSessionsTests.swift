import Foundation
import Testing
@testable import VeltoCore

@Suite struct AgentSessionsTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func ms(_ date: Date) -> Int { Int(date.timeIntervalSince1970 * 1000) }

    @Test("claude agents output maps to states, most urgent first") func parse() throws {
        let json = """
        [
          {"id":"a1","cwd":"/w/portfolio","kind":"background","startedAt":\(ms(now - 3600)),"sessionId":"s-blocked","name":"Backup script","state":"blocked"},
          {"id":"a2","cwd":"/w/dressup","kind":"background","startedAt":\(ms(now - 3 * 86_400)),"sessionId":"s-old","name":"Old","state":"done"},
          {"id":"a3","cwd":"/w/dressup","kind":"background","startedAt":\(ms(now - 600)),"sessionId":"s-done","name":"App capabilities","state":"done"},
          {"pid":101,"cwd":"/w/velto","kind":"interactive","startedAt":\(ms(now - 100)),"sessionId":"s-busy","name":"velto-65","status":"busy"},
          {"pid":102,"cwd":"/w/api","kind":"interactive","startedAt":\(ms(now - 100)),"sessionId":"s-stuck","name":"api","status":"busy"},
          {"pid":103,"cwd":"/w/site","kind":"interactive","startedAt":\(ms(now - 100)),"sessionId":"s-idle","name":"","status":"idle"},
          {"unexpected":true},
          "not an object"
        ]
        """
        let files: [Int32: AgentSessions.SessionFile] = [
            101: .init(updatedAt: now - 30, nameIsDerived: true),
            102: .init(updatedAt: now - 3600, nameIsDerived: false),
        ]
        let sessions = try AgentSessions.parse(Data(json.utf8), files: files, now: now)
        #expect(sessions.map(\.id) == ["s-blocked", "s-busy", "s-done", "s-stuck", "s-idle"], "urgency order, old done dropped, junk skipped")
        #expect(sessions.map(\.state) == [.waiting, .working, .done, .stuck, .idle])
        #expect(sessions[1].pid == 101 && sessions[1].nameIsDerived, "pid and derived name come from the session file")
        #expect(sessions[4].name == "site", "an empty name falls back to the folder")
        #expect(sessions[0].pid == nil && sessions[0].folder == "portfolio")
        #expect(throws: (any Error).self) { try AgentSessions.parse(Data("{}".utf8)) }
    }

    @Test("Abandoned background sessions drop out after a day without activity") func abandoned() throws {
        let json = """
        [
          {"id":"g","cwd":"/w/portfolio","kind":"background","startedAt":\(ms(now - 80 * 86_400)),"sessionId":"s-ghost","state":"blocked"},
          {"id":"r","cwd":"/w/site","kind":"background","startedAt":\(ms(now - 80 * 86_400)),"sessionId":"s-recent","state":"blocked"},
          {"id":"n","cwd":"/w/api","kind":"background","startedAt":\(ms(now - 3600)),"sessionId":"s-new","state":"blocked"},
          {"pid":5,"cwd":"/w/x","kind":"interactive","startedAt":\(ms(now - 80 * 86_400)),"sessionId":"s-live","status":"waiting"}
        ]
        """
        let sessions = try AgentSessions.parse(Data(json.utf8), now: now) { id, _ in id == "s-recent" ? now - 600 : nil }
        #expect(sessions.map(\.id).sorted() == ["s-live", "s-new", "s-recent"],
                "no transcript and old start: gone; recent transcript or start: kept; interactive: kept")
    }

    @Test("A busy session without a session file is working, not stuck") func busyWithoutFile() throws {
        let json = #"[{"pid":7,"cwd":"/w/x","sessionId":"s","name":"x","status":"busy"}]"#
        #expect(try AgentSessions.parse(Data(json.utf8), now: now).first?.state == .working)
    }

    @Test("A busy session with a quiet state file but a fresh transcript is working") func busyWithSubagent() throws {
        let json = #"[{"pid":7,"cwd":"/w/x","sessionId":"s","name":"x","status":"busy"}]"#
        let files: [Int32: AgentSessions.SessionFile] = [7: .init(updatedAt: now - 3600, nameIsDerived: false)]
        let fresh = try AgentSessions.parse(Data(json.utf8), files: files, now: now) { _, _ in now - 5 }
        let quiet = try AgentSessions.parse(Data(json.utf8), files: files, now: now) { _, _ in now - 3600 }
        #expect(fresh.first?.state == .working && quiet.first?.state == .stuck)
    }

    @Test("Session files give the latest update and whether the name is derived") func sessionFile() {
        let data = Data(#"{"pid":94436,"name":"velto-65","nameSource":"derived","status":"busy","updatedAt":1800000000000,"statusUpdatedAt":1799999000000}"#.utf8)
        let parsed = AgentSessions.sessionFile(data)
        #expect(parsed?.pid == 94436 && parsed?.file.updatedAt == now && parsed?.file.nameIsDerived == true)
        #expect(AgentSessions.sessionFile(Data("{}".utf8)) == nil)
    }

    @Test("The transcript's last ai-title names the session") func title() {
        let tail = """
        partial line from the middle of the file"}
        {"type":"ai-title","aiTitle":"First title","sessionId":"s"}
        {"type":"user","message":"mentions \\"ai-title\\" in text"}
        {"type":"ai-title","aiTitle":"Pulse #1 issue and PRs","sessionId":"s"}
        {"type":"assistant"}
        """
        #expect(AgentSessions.title(transcriptTail: tail) == "Pulse #1 issue and PRs")
        #expect(AgentSessions.title(transcriptTail: #"{"type":"user"}"#) == nil)
        let url = AgentSessions.transcriptURL(home: URL(fileURLWithPath: "/Users/me"), cwd: "/Users/me/Dev/my.app", sessionID: "abc")
        #expect(url.path == "/Users/me/.claude/projects/-Users-me-Dev-my-app/abc.jsonl", "slashes and dots become dashes")
    }

    @Test("Menu blocks keep their order, appear once and never leave the menu empty") func menuBlocks() throws {
        #expect(MenuBlock.normalized([.sessions, .sources, .sessions]) == [.sessions, .sources])
        #expect(MenuBlock.normalized([]) == [.sources])
        #expect(MenuBlock.parse("sessions, Sources") == [.sessions, .sources])
        #expect(MenuBlock.parse("sources,weather") == nil, "an unknown name is refused, not dropped")
        #expect(MenuBlock.parse("") == nil)

        #expect(try JSONDecoder().decode(Config.self, from: Data("{}".utf8)).menuBlocks == [.sources], "older configs show sources only")
        let custom = try JSONDecoder().decode(Config.self, from: Data(#"{"menuBlocks":["sessions","weather","sources"]}"#.utf8))
        #expect(custom.menuBlocks == [.sessions, .sources], "unknown blocks from a newer Velto are skipped")
        let empty = try JSONDecoder().decode(Config.self, from: Data(#"{"menuBlocks":[]}"#.utf8))
        #expect(empty.menuBlocks == [.sources])
        let round = try JSONDecoder().decode(Config.self, from: JSONEncoder().encode(Config(menuBlocks: [.sessions, .sources])))
        #expect(round.menuBlocks == [.sessions, .sources])
    }
}
