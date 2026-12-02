import Foundation
import os
import Testing
@testable import VeltoCore

@Suite struct ProbeTests {
    @Test("Successful shell output survives login-shell noise (#12)") func shellNoise() async throws {
        let output = try await Shell.run(
            ["/bin/sh", "-c", "echo 'command not found: pyenv' >&2; echo ready"], loginShell: false
        )
        #expect(output == "ready")
        do {
            _ = try await Shell.run(["/bin/sh", "-c", "exit 127"], loginShell: false)
            Issue.record("Exit 127 must fail")
        } catch FetchError.notInstalled {
            // Expected for a missing command.
        }
    }

    @Test("CPU sampling is independent per source (#101)") func sourceCPUSampling() async {
        let sampler = CPUSampler()
        let sourceA = UUID()
        let sourceB = UUID()
        let ticksA = OSAllocatedUnfairLock(initialState: [[UInt32(100), 0, 0, 0], [0, 0, 0, 0]])
        let ticksB = OSAllocatedUnfairLock(initialState: [[UInt32(0), 0, 100, 0], [0, 0, 0, 0]])
        #expect(await sampler.percent(for: sourceA) { ticksA.withLock { $0.popLast() ?? [0, 0, 0, 0] } } == 100)
        #expect(await sampler.percent(for: sourceA) { nil } == 100)
        #expect(await sampler.percent(for: sourceB) { ticksB.withLock { $0.popLast() ?? [0, 0, 0, 0] } } == 0)
    }

    @Test("Top processes sort by resident memory (#82)") func sortTopMemory() {
        let output = """
        %CPU RSS COMM
          90 200 b
          30 100 c
           5  10 d
           1 800 a
        """
        #expect(ThisMac.topProcesses(psOutput: output, by: .memory) == "Top: a 819 KB · b 205 KB · c 102 KB")
        #expect(ThisMac.topProcesses(psOutput: output, by: .cpu) == "Top: b 90% · c 30% · d 5%")
    }

    @Test("Probes and target health") func probes() async throws {
        var probes = Source(name: "lab", kind: .probes)
        #expect(!probes.isComplete && probes.alertsURL() == nil, "probes without targets are incomplete")
        probes.probes = [Probe(type: .tcp, target: "  ")]
        #expect(!probes.isComplete, "blank target is incomplete")
        probes.probes.append(Probe(name: "Site", type: .tls, target: "example.com", expectStatus: 200...204, warnDays: 30, critDays: 10))
        #expect(probes.isComplete && probes.displayName == "lab", "one target is enough")
        let decoded = try Store.decoder.decode(Source.self, from: Store.encoder.encode(probes))
        #expect(decoded.probes == probes.probes, "probe config round-trips")
        #expect(try Store.decoder.decode(Probe.self, from: Data(#"{"target":"x"}"#.utf8)).warnDays == 14, "sparse probe loads")

        let site = probes.probes[1]
        #expect(site.tlsState(daysLeft: 30) == .ok && site.tlsState(daysLeft: 29) == .warn && site.tlsState(daysLeft: 10) == .warn && site.tlsState(daysLeft: 9) == .crit, "TLS day thresholds")
        #expect(Probe().tlsState(daysLeft: 14) == .ok && Probe().tlsState(daysLeft: 6) == .crit, "default TLS thresholds")
        #expect(site.statusIsUp(204) && !site.statusIsUp(301), "expected status range")
        #expect(Probe().statusIsUp(302) && !Probe().statusIsUp(404) && !Probe().statusIsUp(500), "default status range")
        #expect(Probe.hostAndPort("db.example.com:5432", defaultPort: nil)! == ("db.example.com", 5432), "host:port")
        #expect(Probe.hostAndPort("example.com", defaultPort: 443)! == ("example.com", 443) && Probe.hostAndPort("example.com", defaultPort: nil) == nil, "default port")
        #expect(Probe.hostAndPort("https://example.com/x", defaultPort: nil)! == ("example.com", 443) && Probe.hostAndPort("[::1]:22", defaultPort: nil)! == ("::1", 22), "url and IPv6")

        func targets(_ health: [String]) -> Data {
            Data(("{\"status\":\"success\",\"data\":{\"activeTargets\":[" + health.map { "{\"health\":\"\($0)\",\"labels\":{}}" }.joined(separator: ",") + "],\"droppedTargets\":[]}}").utf8)
        }
        let allUp = try TargetHealth.check(from: targets(Array(repeating: "up", count: 5) + ["unknown"]))
        #expect(allUp.state == .ok && allUp.display == "6/6", "all targets up")
        let someDown = try TargetHealth.check(from: targets(Array(repeating: "up", count: 214) + ["down", "down"]))
        #expect(someDown.state == .warn && someDown.display == "214/216" && someDown.message == "2 down", "some targets down")
        #expect(try TargetHealth.check(from: targets(Array(repeating: "up", count: 8) + ["down", "down"])).state == .crit, "more than 10% down")
        #expect(try TargetHealth.check(from: targets(Array(repeating: "up", count: 9) + ["down"])).state == .warn, "exactly 10% is warn")
        #expect(TargetHealth.check(error: "x").state == .unknown, "targets failure is unknown")
        var mimirTargets = lab; mimirTargets.watchTargets = true
        #expect(await Fetcher.targetCheck(for: mimirTargets, credentials: Credentials()) == nil, "target toggle ignored for Mimir")
        #expect(await Fetcher.targetCheck(for: prod, credentials: Credentials()) == nil, "no target check unless watched")

        let open = listener()
        defer { close(open.fd) }
        let openCheck = await ProbeRunner.run(Probe(type: .tcp, target: "127.0.0.1:\(open.port)"), skipTLSVerify: false)
        #expect(openCheck.state == .ok && openCheck.display.hasPrefix("open · "), "TCP open")
        let closed = listener()
        close(closed.fd)
        let closedCheck = await ProbeRunner.run(Probe(type: .tcp, target: "127.0.0.1:\(closed.port)"), skipTLSVerify: false)
        #expect(closedCheck.state == .crit && closedCheck.display == "closed", "TCP closed")
        #expect(await ProbeRunner.run(Probe(type: .tcp, target: "nope"), skipTLSVerify: false).state == .unknown, "TCP target without port")
        #expect(await ProbeRunner.run(Probe(type: .http, target: "example.com"), skipTLSVerify: false).state == .unknown, "HTTP needs a full URL")
        #expect(await ProbeRunner.run(Probe(type: .dns, target: "localhost"), skipTLSVerify: false).state == .ok, "DNS resolves localhost")
        let result = try await Fetcher.fetch(for: Source(kind: .probes, probes: [Probe(type: .tcp, target: "127.0.0.1:\(closed.port)")]), credentials: Credentials())
        #expect(result.alerts.isEmpty && result.checks.count == 1 && result.checks[0].state == .crit, "probes source fetch never throws")
    }

    @Test("Ping and SSH probes") func pingAndSSH() async {
        #expect(Probe.pingState(sent: 3, received: 3) == .ok && Probe.pingState(sent: 3, received: 2) == .warn
              && Probe.pingState(sent: 3, received: 1) == .warn && Probe.pingState(sent: 3, received: 0) == .crit, "ping states")
        #expect(Probe.sshVersion(banner: "SSH-2.0-OpenSSH_9.6p1 Ubuntu-3\r\n") == "OpenSSH_9.6p1", "OpenSSH banner")
        #expect(Probe.sshVersion(banner: "SSH-2.0-dropbear_2022.83\r\n") == "dropbear_2022.83", "Dropbear banner")
        #expect(Probe.sshVersion(banner: "HTTP/1.1 400 Bad Request\r\n") == nil && Probe.sshVersion(banner: "") == nil, "not SSH")

        let pinged = await ProbeRunner.run(Probe(type: .ping, target: "127.0.0.1"), skipTLSVerify: false)
        #expect(pinged.state == .ok && pinged.display.hasSuffix(" ms · 0% loss"), "ping localhost: \(pinged.display) \(pinged.message ?? "")")
        #expect(await ProbeRunner.run(Probe(type: .ping, target: " "), skipTLSVerify: false).state == .unknown, "ping without a target")

        let ssh = bannerListener("SSH-2.0-VeltoTest\r\n")
        defer { close(ssh.fd) }
        let good = await ProbeRunner.run(Probe(type: .ssh, target: "127.0.0.1:\(ssh.port)"), skipTLSVerify: false)
        #expect(good.state == .ok && good.display.hasPrefix("VeltoTest · "), "SSH banner: \(good.display)")
        let silent = listener()
        defer { close(silent.fd) }
        let quiet = await ProbeRunner.run(Probe(type: .ssh, target: "127.0.0.1:\(silent.port)"), skipTLSVerify: false)
        #expect(quiet.state == .crit && quiet.display == "no banner", "SSH without a banner: \(quiet.display)")
        let gone = listener()
        close(gone.fd)
        #expect(await ProbeRunner.run(Probe(type: .ssh, target: "127.0.0.1:\(gone.port)"), skipTLSVerify: false).display == "closed", "SSH port closed")
    }
}

extension ProbeTests {
    @Test("Probe host names preserve IPv6 addresses (#52)") func ipv6Hosts() {
        #expect(NetworkCondition.hostName("::1") == "::1")
        #expect(NetworkCondition.hostName("[::1]") == "::1")
        #expect(NetworkCondition.hostName("2001:db8::1") == "2001:db8::1")
        #expect(NetworkCondition.hostName("[2001:db8::1]:80") == "2001:db8::1")
        #expect(NetworkCondition.hostName("https://[::1]:443/health") == "::1")
        #expect(NetworkCondition.hostName("host:9090") == "host")
        #expect(NetworkCondition.hostName("host.example.com/path") == "host.example.com")
    }

    @Test("Ping stops waiting for stalled resolution (#87)") func pingResolveTimeout() async {
        let start = ContinuousClock.now
        let check = await ProbeRunner.ping(Probe(type: .ping, target: "test.invalid")) { _ in
            Thread.sleep(forTimeInterval: 10)
            return []
        }
        #expect(check.display == "no answer")
        #expect(check.state == .crit)
        #expect(check.message == "test.invalid did not resolve")
        #expect(ContinuousClock.now - start < .seconds(4))
    }

    @Test("Ping keeps the first address of each family in resolver order (#109)") func pingAddressOrder() {
        #expect(Pinger.candidateIndices(families: [AF_INET6, AF_INET6, AF_INET, AF_INET]) == [0, 2])
        #expect(Pinger.candidateIndices(families: [AF_INET, AF_INET6]) == [0, 1])
        #expect(Pinger.candidateIndices(families: [AF_INET, AF_INET]) == [0])
        #expect(Pinger.candidateIndices(families: []).isEmpty)
        #expect(Pinger.resolve("127.0.0.1").first?.name == "127.0.0.1")
    }

    @Test("An HTTP probe finishes at the headers of an incomplete response (#107)") func httpHeaders() async {
        let server = bannerListener("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: 1000000\r\n\r\npartial", hold: 15)
        defer { close(server.fd) }
        let start = ContinuousClock.now
        let probe = Probe(type: .http, target: "http://127.0.0.1:\(server.port)/events")
        let check = await ProbeRunner.run(probe, skipTLSVerify: false)
        #expect(check.state == .ok, "\(check.message ?? check.display)")
        #expect(check.value == 200)
        #expect(check.display.hasPrefix("200 · "))
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test("HTTP redirect checking is optional and defaults to on (#34)") func httpRedirect() async throws {
        let target = bannerListener("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
        defer { close(target.fd) }
        let redirect = bannerListener("HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(target.port)/final\r\nContent-Length: 0\r\n\r\n")
        defer { close(redirect.fd) }
        let url = "http://127.0.0.1:\(redirect.port)/app"
        let direct = Probe(type: .http, target: url, expectStatus: 302...302, followRedirects: false)
        let directResult = await ProbeRunner.run(direct, skipTLSVerify: false)
        #expect(directResult.state == .ok)
        #expect(directResult.value == 302)

        var reject = direct
        reject.expectStatus = 200...299
        let rejected = await ProbeRunner.run(reject, skipTLSVerify: false)
        #expect(rejected.state == .crit)
        #expect(rejected.value == 302)

        var legacy = try Store.decoder.decode(Probe.self, from: Data(#"{"type":"http"}"#.utf8))
        #expect(legacy.followRedirects)
        legacy.target = url
        let followedResult = await ProbeRunner.run(legacy, skipTLSVerify: false)
        #expect(followedResult.state == .ok)
        #expect(followedResult.value == 200)

        let saved = try Store.decoder.decode(Probe.self, from: Store.encoder.encode(direct))
        #expect(!saved.followRedirects)
        #expect(saved.expectStatus == 302...302)
    }

    @Test("SSH reads an identification line after a greeting (#89)") func sshGreeting() async {
        #expect(Probe.sshVersion(banner: "Welcome\nSSH-2.0-OpenSSH_9\n") == "OpenSSH_9")
        #expect(Probe.sshVersion(banner: "hello\n") == nil)
        let server = oneShotServer { client in
            let greeting = String(repeating: "Authorized use only. ", count: 20)
            writeProbeFixture(greeting + "\r\nSSH-2.0-Open", to: client)
            Thread.sleep(forTimeInterval: 0.1)
            writeProbeFixture("SSH_9\r\n", to: client)
        }
        defer { close(server.fd) }
        let probe = Probe(type: .ssh, target: "127.0.0.1:\(server.port)")
        let check = await ProbeRunner.run(probe, skipTLSVerify: false)
        #expect(check.state == .ok)
        #expect(check.display.hasPrefix("OpenSSH_9 · "))

        let other = bannerListener("HTTP/1.1 400 Bad Request\r\n\r\n")
        defer { close(other.fd) }
        let wrongProtocol = Probe(type: .ssh, target: "127.0.0.1:\(other.port)")
        let rejected = await ProbeRunner.run(wrongProtocol, skipTLSVerify: false)
        #expect(rejected.state == .crit)
        #expect(rejected.message?.hasSuffix("is not an SSH server") == true)
    }

    @Test("An expired leaf takes precedence over a TLS trust failure (#37)") func expiredTLS() {
        let probe = Probe(type: .tls, target: "test.invalid")
        let expired = probe.tlsCheck(expiry: now.addingTimeInterval(-3 * 86400), trustError: "Trust failure", now: now)
        #expect(expired.state == .crit)
        #expect(expired.display == "expired")
        #expect(expired.value == -3)
        let untrusted = probe.tlsCheck(expiry: now.addingTimeInterval(60), trustError: "Trust failure", now: now)
        #expect(untrusted.display == "untrusted")
        #expect(untrusted.message == "Trust failure")
        #expect(probe.tlsCheck(expiry: now.addingTimeInterval(40 * 86400), trustError: nil, now: now).display == "40 days")
        #expect(probe.tlsCheck(expiry: now.addingTimeInterval(1.5 * 86400), trustError: nil, now: now).display == "1 day")
        #expect(probe.tlsCheck(expiry: nil, trustError: nil, now: now).state == .unknown)
    }

    @Test("hostAndPort rejects ports above 65535 (#46)") func invalidPorts() {
        #expect(Probe.hostAndPort("https://h:70000", defaultPort: nil) == nil)
        #expect(Probe.hostAndPort("tcp://db:99999", defaultPort: nil) == nil)
        #expect(Probe.hostAndPort("https://h:70000", defaultPort: 443) == nil, "an invalid port is not replaced by the default")
        #expect(Probe.hostAndPort("https://h:8443", defaultPort: nil)?.port == 8443)
        #expect(Probe.hostAndPort("https://h", defaultPort: nil)?.port == 443)
    }
}

private func oneShotServer(_ respond: @escaping @Sendable (Int32) -> Void) -> (fd: Int32, port: UInt16) {
    let server = listener()
    DispatchQueue.global(qos: .utility).async {
        let client = accept(server.fd, nil, nil)
        guard client >= 0 else { return }
        defer { close(client) }
        var enabled: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        respond(client)
    }
    return server
}

private func writeProbeFixture(_ message: String, to client: Int32) {
    _ = message.withCString { write(client, $0, message.utf8.count) }
}
