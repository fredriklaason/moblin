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
        "ffmpeg", "-v", "quiet", "-copyts", "-i", path, "-vf",
        f"{timing},tpad=stop_mode=clone:stop={index+1},select=eq(n\\,{index})",
        "-frames:v", "1", "-f", "image2pipe", "-vcodec", "png", "-",
    ])
    if not frame:
        raise ValueError(f"No picture at frame {index} in {path}")
    return "data:image/png;base64," + base64.b64encode(frame).decode()


def review(folder):
    with (folder / "comparison.csv").open() as file:
        rows = list(csv.DictReader(file))
    report = json.loads((folder / "fixed/report.json").read_text())
    scenario = report["results"][0]["scenario"]
    quality = [json.loads((folder / row["policy"] / "report.json").read_text())["results"][0]["quality"]
               for row in rows]
    selected = min(range(len(rows)), key=lambda i: quality[i]["wire"]["min_ssim_y"])
    index = quality[selected]["sample_frame"]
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
    (folder / "index.html").write_text(template.replace("__REPORT__", json.dumps(data)))


if __name__ == "__main__":
    import sys
    review(Path(sys.argv[1]))
