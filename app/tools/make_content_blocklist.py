#!/usr/bin/env python3
"""Builds the content blocklists both apps ship: ids of anime known to be hentai or NSFW.

    make_content_blocklist.py --out app/Reel/Resources/content-blocklist.json \
        --out android/core/src/main/resources/content-blocklist.json

Hentai is what a catalogue *labels* hentai: AniList's Hentai genre. NSFW is AniList's adult flag on
titles without that genre, and its Ecchi genre. Each title is listed under its AniList id, its MAL
id and its Kitsu id, joined through Fribb's anime-lists mapping. An IMDb id is listed only when
every anime sharing it is in the same list: IMDb ids cover whole series, and one hentai OVA must
never hide the series it spun off from.

AniList allows 30 requests a minute at present; the script follows its rate-limit headers and
takes a few minutes. It needs no key.
"""
import argparse
import datetime
import json
import os
import sys
import time
import urllib.error
import urllib.request

ANILIST = "https://graphql.anilist.co"
MAPPING = "https://raw.githubusercontent.com/Fribb/anime-lists/master/anime-list-full.json"
USER_AGENT = "Reel-blocklist/1.0"

QUERY = """query ($page: Int, $genreIn: [String], $genreNotIn: [String], $isAdult: Boolean) {
  Page(page: $page, perPage: 50) {
    pageInfo { hasNextPage }
    media(type: ANIME, genre_in: $genreIn, genre_not_in: $genreNotIn, isAdult: $isAdult, sort: ID) { id idMal }
  }
}"""


def request(url, body=None):
    data = json.dumps(body).encode() if body is not None else None
    headers = {"User-Agent": USER_AGENT, "Accept": "application/json"}
    if data:
        headers["Content-Type"] = "application/json"
    return urllib.request.Request(url, data=data, headers=headers)


def anilist_pages(variables, label):
    """Every page of a query, keeping inside AniList's rate limit."""
    found, page = [], 1
    while True:
        try:
            with urllib.request.urlopen(request(ANILIST, {"query": QUERY, "variables": {**variables, "page": page}}), timeout=60) as response:
                answer = json.load(response)
                remaining = int(response.headers.get("X-RateLimit-Remaining") or 1)
        except urllib.error.HTTPError as error:
            if error.code == 429:
                wait = int(error.headers.get("Retry-After") or 60)
                print(f"  rate limited, waiting {wait}s", file=sys.stderr)
                time.sleep(wait + 1)
                continue
            raise
        if answer.get("errors"):
            raise SystemExit(f"AniList: {answer['errors']}")
        data = answer["data"]["Page"]
        found += data["media"]
        print(f"  {label}: page {page}, {len(found)} titles", file=sys.stderr)
        if not data["pageInfo"]["hasNextPage"]:
            return found
        page += 1
        # Spread requests so the minute's allowance lasts; wait out the minute when it's spent.
        time.sleep(61 if remaining <= 1 else 2.1)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--out", action="append", required=True, help="where to write the lists (repeatable)")
    parser.add_argument("--mapping", help="a local copy of anime-list-full.json instead of downloading it")
    args = parser.parse_args()

    hentai = anilist_pages({"genreIn": ["Hentai"]}, "hentai")
    adult = anilist_pages({"genreNotIn": ["Hentai"], "isAdult": True}, "adult, not hentai")
    ecchi = anilist_pages({"genreIn": ["Ecchi"], "genreNotIn": ["Hentai"]}, "ecchi")

    if args.mapping:
        with open(args.mapping, encoding="utf-8") as file:
            entries = json.load(file)
    else:
        with urllib.request.urlopen(request(MAPPING), timeout=120) as response:
            entries = json.load(response)
    by_anilist = {e["anilist_id"]: e for e in entries if isinstance(e, dict) and isinstance(e.get("anilist_id"), int)}

    def imdb_ids(entry):
        value = entry.get("imdb_id")
        ids = value if isinstance(value, list) else [value]
        return [i for i in ids if isinstance(i, str) and i.startswith("tt")]

    hentai_ids = {m["id"] for m in hentai}
    nsfw_ids = {m["id"] for m in adult + ecchi} - hentai_ids

    def keys(titles, ids_in_list):
        out = set()
        for title in titles:
            if title["id"] not in ids_in_list:
                continue
            out.add(f"anilist:{title['id']}")
            if title.get("idMal"):
                out.add(f"mal:{title['idMal']}")
            entry = by_anilist.get(title["id"])
            if entry:
                if isinstance(entry.get("mal_id"), int):
                    out.add(f"mal:{entry['mal_id']}")
                if isinstance(entry.get("kitsu_id"), int):
                    out.add(f"kitsu:{entry['kitsu_id']}")
        return out

    # An IMDb id joins a list only when every anime sharing it is in that list.
    sharing = {}
    for entry in entries:
        if isinstance(entry, dict):
            for imdb in imdb_ids(entry):
                sharing.setdefault(imdb, []).append(entry.get("anilist_id"))

    def imdb_keys(ids_in_list):
        return {imdb for imdb, anilist in sharing.items() if anilist and all(a in ids_in_list for a in anilist)}

    hentai_keys = keys(hentai, hentai_ids) | imdb_keys(hentai_ids)
    nsfw_keys = (keys(adult + ecchi, nsfw_ids) | imdb_keys(nsfw_ids | hentai_ids)) - hentai_keys

    lists = {
        "version": 1,
        "built": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "hentai": sorted(hentai_keys),
        "nsfw": sorted(nsfw_keys),
    }
    for path in args.out:
        os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
        with open(path, "w", encoding="utf-8") as file:
            json.dump(lists, file, separators=(",", ":"))
            file.write("\n")
    print(f"hentai: {len(hentai_ids)} titles, {len(hentai_keys)} ids; nsfw: {len(nsfw_ids)} titles, {len(nsfw_keys)} ids", file=sys.stderr)


if __name__ == "__main__":
    main()
