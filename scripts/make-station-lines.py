#!/usr/bin/env python3
"""Writes Polaris/Providers/StationLines.swift: which Underground and Overground lines call at
each station, by TfL's station id (940G... and 910G...).

Place search asks TfL's StopPoint/Search once per settled query. Its answer names each
station's modes but not its lines, and asking for the lines too would be a second request of
about 8 KB a station. The Underground and the six Overground lines change rarely, so their
stations' lines are kept in the app instead. The DLR, the Elizabeth line and trams are one line
each and come from the modes. Run again when a line gains or loses a station or is renamed:
    python3 scripts/make-station-lines.py

It sends 18 requests to TfL's open API, with no key.
"""
import json
import pathlib
import urllib.request

API = "https://api.tfl.gov.uk"
USER_AGENT = "Polaris station-lines script (https://github.com/VDEData/polaris)"
OUT = pathlib.Path(__file__).resolve().parent.parent / "Polaris" / "Providers" / "StationLines.swift"


def get(path):
    request = urllib.request.Request(API + path, headers={"User-Agent": USER_AGENT})
    with urllib.request.urlopen(request, timeout=60) as response:
        return json.load(response)


def main():
    lines = sorted(get("/Line/Mode/tube,overground/Route"), key=lambda line: line["name"])
    stations = {}
    for line in lines:
        for stop in get(f"/Line/{line['id']}/StopPoints"):
            names = stations.setdefault(stop["naptanId"], [])
            if line["name"] not in names:
                names.append(line["name"])
    rows = "\n".join(f'        "{station}": [{", ".join(json.dumps(name) for name in names)}],'
                     for station, names in sorted(stations.items()))
    OUT.write_text(f"""// Written by scripts/make-station-lines.py from TfL's open data; run it again rather than editing.

/// The Underground and Overground lines calling at each station, by TfL's station id.
/// TfL's place search names a station's modes but not its lines (see the script).
enum StationLines {{
    static let byStation: [String: [String]] = [
{rows}
    ]
}}
""")
    print(f"{len(stations)} stations, {len(lines)} lines -> {OUT.relative_to(OUT.parent.parent.parent)}")


if __name__ == "__main__":
    main()
