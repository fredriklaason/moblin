import argparse
import base64
import csv
import html
import json
import subprocess
from pathlib import Path

from quality import origin


def snapshot(path, offset, index):
    timing = "setpts=PTS-STARTPTS,fps=30" if offset is None else f"setpts=PTS-{offset}/TB,fps=30:start_time=0"
    frame = subprocess.check_output([
        "ffmpeg", "-v", "quiet", "-copyts", "-reinit_filter", "0", "-i", path, "-vf",
        f"scale=-2:720,setsar=1,{timing},tpad=stop_mode=clone:stop={index+1},select=eq(n\\,{index})",
        "-frames:v", "1", "-f", "image2pipe", "-vcodec", "png", "-",
    ])
    if not frame:
        raise ValueError(f"No picture at frame {index} in {path}")
    return "data:image/png;base64," + base64.b64encode(frame).decode()


def frame_score(folder, index):
    with (folder / "quality.csv").open() as file:
        for row in csv.DictReader(file):
            if int(row["frame"]) == index:
                return float(row["transport_ssim_y"])
    raise ValueError(f"Missing frame {index} in {folder}")


def review(folder, at=None):
    with (folder / "comparison.csv").open() as file:
        rows = list(csv.DictReader(file))
    report = json.loads((folder / "fixed/report.json").read_text())
    scenario = report["results"][0]["scenario"]
    quality = [json.loads((folder / row["policy"] / "report.json").read_text())["results"][0]["quality"]
               for row in rows]
    selected = min(range(len(rows)), key=lambda i: quality[i]["wire"]["min_ssim_y"])
    if at is None:
        index = quality[selected]["sample_frame"]
        output = folder / "index.html"
    else:
        if not 0 <= at < report["seconds"]:
            raise ValueError("Choose a time within the recording")
        index = int(at * 30)
        output = folder / f"frame-{index}.html"
        selected = min(range(len(rows)), key=lambda i: frame_score(folder / rows[i]["policy"] / scenario, index))
    images = [snapshot(folder / "fixed/reference.mkv", None, index)]
    for row in rows:
        path = folder / row["policy"] / scenario
        offset = origin(path / "encoded.ts")
        for name in ("received.ts", "encoded.ts"):
            images.append(snapshot(path / name, offset, index))
    template = Path(__file__).with_name("review.html").read_text()
    data = {"selected": selected, "images": images, "frame": index, "rows": rows, "seconds": report["seconds"]}
    attribution = "".join(
        f'<br><a href="{html.escape(url)}">{html.escape(title)}</a> · <a href="{html.escape(license_url)}">License</a>'
        for title, url, license_url in report.get("sources", [])
    )
    template = template.replace("</small>", attribution + "</small>")
    data["custom"] = at is not None
    output.write_text(template.replace("__REPORT__", json.dumps(data)))
    return output


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Review a completed picture comparison")
    parser.add_argument("folder", type=Path)
    parser.add_argument("--at", type=float, help="Compare the frame at this many seconds from the start")
    args = parser.parse_args()
    print(review(args.folder, args.at))
