# /// script
# requires-python = ">=3.11"
# dependencies = ["matplotlib==3.10.8"]
# ///

import argparse
import json
import sys
from datetime import UTC, datetime, timedelta
from io import StringIO
from pathlib import Path

import matplotlib

matplotlib.use("Agg")
from matplotlib import dates, pyplot, ticker


def main():
    parser = argparse.ArgumentParser(description="Render GitHub's star history JSON from stdin.")
    parser.add_argument("created_at", help="Repository creation time from the GitHub API")
    parser.add_argument("output", type=Path)
    args = parser.parse_args()

    created = datetime.fromisoformat(args.created_at).date()
    weeks = json.load(sys.stdin)
    day_points = [created]
    totals = [0]
    for week in sorted(weeks, key=lambda item: item["week"]):
        start = datetime.fromtimestamp(week["week"], UTC).date()
        for offset, count in enumerate(week["days"]):
            if count:
                day_points.append(max(created, start + timedelta(days=offset)))
                totals.append(totals[-1] + count)

    # Leave some room when the repository has little or no history.
    last_day = max(created + timedelta(days=7), day_points[-1])
    if day_points[-1] < last_day:
        day_points.append(last_day)
        totals.append(totals[-1])

    matplotlib.rcParams.update({"svg.hashsalt": "star-history", "font.family": "DejaVu Sans"})
    background = "#f8fafc"
    ink = "#334155"
    blue = "#175c9e"
    figure, axes = pyplot.subplots(figsize=(7.2, 3.0), facecolor=background)
    figure.subplots_adjust(left=0.11, right=0.94, top=0.92, bottom=0.23)
    axes.set_facecolor(background)
    axes.set_axisbelow(True)
    axes.grid(axis="y", color="#cbd5e1")
    for spine in axes.spines.values():
        spine.set_visible(False)

    axes.step(day_points, totals, where="post", color=blue, linewidth=3)
    axes.scatter(day_points[-1], totals[-1], color=blue, s=36)
    axes.margins(x=0.035)
    axes.set_ylim(-0.15, max(1, totals[-1]) * 1.18)
    axes.set_ylabel("Stars", color=ink, fontsize=15)
    axes.tick_params(colors=ink, labelsize=15, length=0, pad=8)
    axes.yaxis.set_major_locator(ticker.MaxNLocator(nbins=4, integer=True))
    locator = dates.AutoDateLocator(minticks=3, maxticks=4)
    axes.xaxis.set_major_locator(locator)
    axes.xaxis.set_major_formatter(dates.ConciseDateFormatter(locator))
    svg = StringIO()
    figure.savefig(svg, format="svg", metadata={"Title": "Cumulative GitHub stars by date", "Date": None})
    lines = (line.rstrip() for line in svg.getvalue().splitlines())
    args.output.write_text("\n".join(lines) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
