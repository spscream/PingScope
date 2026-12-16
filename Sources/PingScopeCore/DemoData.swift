import Foundation

public enum DemoData {
    /// Пятнадцать минут вымышленных проб: только корп, всплеск по РФ, общий обрыв и одиночная потеря.
    public static func make(now: Date) -> (config: AppConfig, samples: [Sample]) {
        let ids = DemoIDs()
        let corp = [
            host(ids, 1, "gitlab.corp", "gitlab.corp", "#4C8DFF", .tcp(port: 443)),
            host(ids, 2, "sentry.corp", "sentry.corp", "#3DDCFF", .tcp(port: 443)),
            host(ids, 3, "vpn-gw 10.0.0.1", "10.0.0.1", "#7AA2FF", .tcp(port: 443)),
        ]
        let russia = [
            host(ids, 4, "ya.ru", "ya.ru", "#F5A623", .icmp),
            host(ids, 5, "vk.com", "vk.com", "#E6C200", .icmp),
            host(ids, 6, "sberbank.ru", "sberbank.ru", "#E07A3D", .icmp),
        ]
        let outside = [
            host(ids, 7, "1.1.1.1", "1.1.1.1", "#3ECF8E", .icmp),
            host(ids, 8, "8.8.8.8", "8.8.8.8", "#6FCF97", .icmp),
            host(ids, 9, "github.com", "github.com", "#A8E063", .icmp),
        ]
        let config = AppConfig(
            intervalSeconds: 1,
            timeoutSeconds: 2,
            thresholdMs: 300,
            window: .m15,
            groups: [
                HostGroup(id: ids.group(1), name: "Корп (через VPN)", shortName: "Корп", segment: .corp, hosts: corp),
                HostGroup(id: ids.group(2), name: "РФ", shortName: "РФ", segment: .russia, hosts: russia),
                HostGroup(id: ids.group(3), name: "Вне РФ", shortName: "Вне РФ", segment: .outside, hosts: outside),
            ]
        )

        let usual: [UUID: Double] = [
            ids.host(1): 44, ids.host(2): 42, ids.host(3): 39,
            ids.host(4): 152, ids.host(5): 168, ids.host(6): 166,
            ids.host(7): 11, ids.host(8): 13, ids.host(9): 29,
        ]
        let russiaBaseline: [UUID: Double] = [
            ids.host(4): 200, ids.host(5): 210, ids.host(6): 205,
        ]
        let start = now.addingTimeInterval(-15 * 60)
        var samples: [Sample] = []
        for index in 0...900 {
            let tickMs = tickMilliseconds(start.addingTimeInterval(Double(index)))
            for slot in 1...9 {
                let id = ids.host(slot)
                let noise = sin(Double(index) / 5 + Double(slot)) * 1.2
                var status = SampleStatus.success
                var rtt = (usual[id] ?? 40) + noise
                if slot >= 4 && slot <= 6 && index <= 420 {
                    let base = russiaBaseline[id] ?? 200
                    rtt = index >= 300 ? base * 1.6 : base
                }
                let corpDown = (360...405).contains(index) && slot <= 3
                let general = (750...768).contains(index) && (slot <= 3 || slot == 4 || slot == 9)
                let single = index == 870 && slot == 9
                if corpDown || general || single {
                    status = .timeout
                    rtt = 0
                }
                samples.append(
                    Sample(
                        id: demoSampleID(slot: slot, tick: index),
                        hostID: id,
                        tickMs: tickMs,
                        rttMs: status == .success ? rtt : nil,
                        status: status
                    )
                )
            }
        }
        return (config, samples)
    }
}

private struct DemoIDs {
    func group(_ number: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", number))!
    }

    func host(_ number: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", 100 + number))!
    }
}

private func host(
    _ ids: DemoIDs,
    _ number: Int,
    _ name: String,
    _ address: String,
    _ color: String,
    _ probe: ProbeMethod
) -> ProbeHost {
    ProbeHost(id: ids.host(number), name: name, address: address, colorHex: color, probe: probe, enabled: true)
}

private func demoSampleID(slot: Int, tick: Int) -> UUID {
    UUID(uuidString: String(format: "10000000-0000-4000-8000-%012d", slot * 10_000 + tick))!
}
