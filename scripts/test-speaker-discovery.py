#!/usr/bin/env python3
"""Exercise the Mac's Bonjour callback with a pending or timed-out direct probe."""
from pathlib import Path
import subprocess

source = (Path(__file__).resolve().parents[1] / "Mac/RemoteSpeaker.swift").read_text()
callback = source[source.index("    private func updateAdvertisements"):source.index("    private func probeSpeakers")]
subprocess.run(["swift", "-"], check=True, input="""
import Network

enum Platform { case ipad, android }
struct Peer { let platform: Platform }
final class Probe {
    var cancelled = false
    func cancel() { cancelled = true }
}
final class Speaker {
    let paired = ["pad": Peer(platform: .ipad), "phone": Peer(platform: .android)]
    var advertised = [String: NWEndpoint]()
    var probes = [String: Probe]()
    var nextProbe = [String: Double]()
    var lanOnline = Set<String>()
    var probeDirectNext = Set<String>()
    var polls = 0
    func poll() { polls += 1 }
""" + callback + """
    func check() {
        let lan: NWEndpoint = .service(name: "pad", type: "_speaker._tcp", domain: "local.", interface: nil)
        let direct = Probe()
        probes["pad"] = direct
        updateAdvertisements(["pad": lan])
        precondition(direct.cancelled && probes["pad"] == nil && advertised["pad"] == lan && polls == 1)

        let pending = Probe()
        probes["pad"] = pending
        nextProbe["phone"] = 10
        updateAdvertisements(["pad": lan, "phone": lan])
        precondition(!pending.cancelled && nextProbe["phone"] == nil)

        updateAdvertisements([:])
        probes.removeAll()
        nextProbe["pad"] = 10
        updateAdvertisements(["pad": lan])
        precondition(nextProbe["pad"] == nil)

        updateAdvertisements([:])
        lanOnline.insert("pad")
        probeDirectNext.insert("pad")
        nextProbe["pad"] = 20
        updateAdvertisements(["pad": lan])
        precondition(nextProbe["pad"] == nil && lanOnline.isEmpty && probeDirectNext.isEmpty)
    }
}
Speaker().check()
""", text=True)
