import csv
import struct


def nak_ranges(packet, sequence):
    fields = iter(struct.iter_unpack(">I", packet[16:len(packet) // 4 * 4]))
    for (number,) in fields:
        first = number & 0x7fffffff
        if number == first:
            last = first
        else:
            last, = next(fields, (-1,))
            if not 0 <= last - first < 8192:
                continue
        yield first - sequence, last - sequence


class PacketTrace:
    def __init__(self, file):
        self.recent = [None] * 8192
        self.writer = csv.writer(file) if file else None
        if self.writer:
            self.writer.writerow(["second", "link", "event", "first", "last", "drop"])

    def attempt(self, t, name, index, retry, reason, row):
        slot = index % len(self.recent)
        if retry:
            row["retransmits"] += 1
            previous = self.recent[slot]
            if previous is not None and previous[0] == index:
                row["same_link" if previous[1] == name else "other_link"] += 1
            row["retry_drops"] += int(bool(reason))
        self.recent[slot] = (index, name)
        if self.writer:
            self.writer.writerow([round(t, 6), name, "retry" if retry else "send", index, index, reason])

    def nak(self, t, name, packet, sequence):
        if self.writer:
            for first, last in nak_ranges(packet, sequence):
                self.writer.writerow([round(t, 6), name, "nak", first, last, ""])


def missing_evidence(ranges, events):
    missing = {}
    for row in csv.DictReader(ranges):
        for index in range(int(row["first"]), int(row["last"]) + 1):
            missing[index] = dict(links=set(), attempts=0, accepted=False, nak=False)
    if not missing:
        return {}
    for row in csv.DictReader(events):
        if row["event"] == "nak":
            for index in range(int(row["first"]), int(row["last"]) + 1):
                if index in missing:
                    missing[index]["nak"] = True
        else:
            item = missing.get(int(row["first"]))
            if item is not None:
                item["links"].add(row["link"])
                item["attempts"] += 1
                item["accepted"] |= not row["drop"]
    counts = {}
    for item in missing.values():
        if not item["attempts"]:
            key = "no_attempt"
        elif item["accepted"]:
            key = "accepted_by_relay"
        elif not item["nak"]:
            key = "no_nak"
        elif item["attempts"] == 1:
            key = "no_retry"
        elif len(item["links"]) == 1:
            key = "same_path_only"
        else:
            key = "multiple_paths"
        counts[key] = counts.get(key, 0) + 1
    return counts
