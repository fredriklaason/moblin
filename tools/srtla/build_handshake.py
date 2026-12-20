import argparse
import hashlib
import json
import shutil
import subprocess
import tempfile
from pathlib import Path


HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
SENDER = "Moblin/Media/HaishinKit/Srt/SrtSender.swift"


def git(*args):
    return subprocess.check_output(["git", *args], cwd=REPO)


def between(source, first, last):
    start = source.index(first)
    return source[start:source.index(last, start)]


def adapt(stream):
    stream = stream.replace(between(stream, "        sender = SrtSender(", "        sender.delegate = self"),
                            '''        precondition(mode == "classic" && ProcessInfo.processInfo.environment["HARNESS_ABR"] == "fixed")
        sender = SrtSender(streamId: nil, latency: latency, experimental: false)
''')
    stream = stream.replace(between(stream, "        if replay || secondChance {", "        client.start("), "")
    stream = stream.replace(between(stream, "    func replayStats()", "    func srtSenderOutput("),
                            "    func replayStats() -> [String: Int] { [:] }\n\n")
    stream = stream.replace(between(stream, "    func updatePacing(", "    func secondChanceCount()"),
                            '''    func updatePacing(deliveredBps: Int64?, sendMbps: Double, pendingMs: Int64, rttMs: Double,
                      enabled: Bool) -> [String: Int] { [:] }
    func pacingStats() -> [String: Int] { [:] }

''')
    stream = stream.replace("sender.oldestPendingPacketTime()?.duration(to: now).milliseconds ?? 0", "Int64(0)")
    stream = stream.replace("sender.oldestPendingPacketTime()?.duration(to: .now).milliseconds ?? 0", "Int64(0)")
    stream = stream.replace("sender.handshakeRetries", "0").replace("sender.inductionRtt.map { $0 * 1000 }", "nil")
    stream = stream.replace("                    packet.containsKeyframe = content.keyframe\n", "")
    for name in ("repairRequests", "repairSuppressed", "keyframeRetryCount", "secondChanceCount"):
        stream = stream.replace("srtlaClientQueue.sync { sender." + name + " }", "0")
    return stream


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("control")
    parser.add_argument("candidate")
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    args.out.mkdir(parents=True)
    harness = git("rev-parse", "HEAD").decode().strip()
    manifest = dict(harness=harness)
    with tempfile.TemporaryDirectory(dir=args.out.resolve()) as temp:
        base = Path(temp)
        archive = git("archive", harness, "Moblin/Media", "Moblin/Various/SimpleTimer.swift", "tools/srtla")
        subprocess.run(["tar", "-xf", "-"], cwd=base, input=archive, check=True)
        project = base / "tools/srtla"
        sources = project / "Sources/Harness"
        stream = sources / "Stream.swift"
        stream.write_text(adapt(stream.read_text()))
        sender = base / SENDER
        research = sender.read_text()
        rates = between(research, "struct SrtAckRate {", "struct SrtReplayCandidate:")
        rates += between(research, "struct SrtRttFloor {", "enum SrtReplayCapacity {")
        (sources / "Rate.swift").write_text("import Foundation\n" + rates)
        for role, ref in (("control", args.control), ("candidate", args.candidate)):
            revision = git("rev-parse", "--verify", "--end-of-options", ref + "^{commit}").decode().strip()
            sender.write_bytes(git("show", revision + ":" + SENDER))
            subprocess.run(["./build.sh"], cwd=project, check=True)
            binary = args.out / role
            shutil.copy2(project / ".build/release/Harness", binary)
            manifest[role] = dict(revision=revision, sender=hashlib.sha256(sender.read_bytes()).hexdigest(),
                                  binary=hashlib.sha256(binary.read_bytes()).hexdigest())
    (args.out / "sources.json").write_text(json.dumps(manifest, indent=2) + "\n")


if __name__ == "__main__":
    main()
