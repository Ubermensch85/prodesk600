#!/usr/bin/env python3
import sys
import os
import re
import json
import html
import uuid
import time
import sqlite3
import threading
import subprocess
import urllib.request
import urllib.parse
import urllib.error
import xml.etree.ElementTree as ET

PLEX_URL = "http://127.0.0.1:32400"
PLEX_TOKEN = "XdnTDZYKkk4Y32H4jaTp"
PLEX_DB = "/var/lib/plexmediaserver/Library/Application Support/Plex Media Server/Plug-in Support/Databases/com.plexapp.plugins.library.db"

BOT_TOKEN = "8418915846:AAHJwMZ9isa3iAmoN_nIUArhW5tUfr-bpOI"
CHAT_ID = "132696855"

FILM_DIR = "/home/ubermensch/Scaricati/Film"
SERIE_DIR = "/home/ubermensch/Scaricati/Serie TV"
SECTION_FILM = 1
SECTION_SERIE = 2

STATE_DIR = "/var/lib/plex-media-watcher"
STATE_FILE = os.path.join(STATE_DIR, "state.json")

# Raggruppa nello stesso messaggio Telegram episodi della stessa stagione arrivati entro 12 ore
GROUP_WINDOW_SECONDS = 12 * 3600

VIDEO_EXTS = {".mkv", ".mp4", ".avi", ".mov", ".m4v", ".ts", ".iso"}
IGNORE_EXTS = {".part", ".tmp", ".crdownload", ".download"}

# Debounce timers per section
timers = {
    SECTION_FILM: {"del": None, "add": None},
    SECTION_SERIE: {"del": None, "add": None},
}
lock = threading.Lock()
state_lock = threading.Lock()
pending_paths = {SECTION_FILM: set(), SECTION_SERIE: set()}


# =============================================================================
# Persistent State
# =============================================================================

def load_state():
    if os.path.exists(STATE_FILE):
        try:
            with open(STATE_FILE, "r", encoding="utf-8") as f:
                data = json.load(f)
            data.setdefault("notified_keys", {})
            data.setdefault("season_groups", {})
            return data
        except Exception as e:
            print(f"[State] Error loading state: {e}", file=sys.stderr)
    return {"notified_keys": {}, "season_groups": {}}


def save_state(state):
    try:
        os.makedirs(STATE_DIR, exist_ok=True)
        tmp_path = STATE_FILE + ".tmp"
        with open(tmp_path, "w", encoding="utf-8") as f:
            json.dump(state, f, ensure_ascii=False, indent=2)
        os.replace(tmp_path, STATE_FILE)
    except Exception as e:
        print(f"[State] Error saving state: {e}", file=sys.stderr)


# =============================================================================
# Plex API Helpers
# =============================================================================

def plex_call(endpoint, method="GET"):
    sep = "&" if "?" in endpoint else "?"
    url = f"{PLEX_URL}{endpoint}{sep}X-Plex-Token={PLEX_TOKEN}"
    req = urllib.request.Request(url, method=method)
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            return resp.status
    except Exception as e:
        print(f"[Plex API] Error {method} {endpoint}: {e}", file=sys.stderr)
        return None


def plex_get_xml(endpoint):
    sep = "&" if "?" in endpoint else "?"
    url = f"{PLEX_URL}{endpoint}{sep}X-Plex-Token={PLEX_TOKEN}"
    try:
        with urllib.request.urlopen(url, timeout=10) as resp:
            return ET.fromstring(resp.read())
    except Exception as e:
        print(f"[Plex API] XML error {endpoint}: {e}", file=sys.stderr)
        return None


def fetch_plex_poster(thumb_path):
    if not thumb_path:
        return None
    try:
        q = urllib.parse.urlencode({
            "width": 600,
            "height": 900,
            "minSize": 1,
            "upscale": 1,
            "url": thumb_path,
            "X-Plex-Token": PLEX_TOKEN,
        })
        url = f"{PLEX_URL}/photo/:/transcode?{q}"
        with urllib.request.urlopen(url, timeout=10) as resp:
            data = resp.read()
            if data and len(data) > 500:
                return data
    except Exception as e:
        print(f"[Plex Poster] Could not fetch {thumb_path}: {e}", file=sys.stderr)
    return None


def fetch_all_rating_keys():
    """Return set of all ratingKeys currently in Film and Serie TV sections."""
    keys = set()
    root_movies = plex_get_xml(f"/library/sections/{SECTION_FILM}/all")
    if root_movies is not None:
        for el in root_movies.findall("Video"):
            rk = el.get("ratingKey")
            if rk:
                keys.add(rk)

    root_eps = plex_get_xml(f"/library/sections/{SECTION_SERIE}/all?type=4")
    if root_eps is not None:
        for el in root_eps.findall("Video"):
            rk = el.get("ratingKey")
            if rk:
                keys.add(rk)
    return keys


def bootstrap_state():
    """On first run (no state file yet), record existing Plex items so we don't spam old media."""
    with state_lock:
        if os.path.exists(STATE_FILE):
            return
        state = {"notified_keys": {}, "season_groups": {}}
        now = int(time.time())
        existing = fetch_all_rating_keys()
        for rk in existing:
            state["notified_keys"][rk] = now
        save_state(state)
        print(f"[State] Bootstrapped with {len(existing)} existing Plex items.")


def prune_deleted_keys():
    """Remove ratingKeys from state that no longer exist in Plex (so re-downloads get notified)."""
    existing = fetch_all_rating_keys()
    if not existing:
        return
    with state_lock:
        state = load_state()
        old_keys = list(state["notified_keys"].keys())
        removed = 0
        for rk in old_keys:
            if rk not in existing:
                del state["notified_keys"][rk]
                removed += 1
        if removed:
            save_state(state)
            print(f"[State] Pruned {removed} removed item(s) from notified_keys.")


# =============================================================================
# Telegram Helpers (HTML + Photo + Edit)
# =============================================================================

def telegram_api_post(method, params):
    url = f"https://api.telegram.org/bot{BOT_TOKEN}/{method}"
    data = urllib.parse.urlencode(params).encode("utf-8")
    req = urllib.request.Request(url, data=data)
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        body = e.read().decode("utf-8", errors="replace")
        print(f"[Telegram] HTTP {e.code} on {method}: {body}", file=sys.stderr)
        return None
    except Exception as e:
        print(f"[Telegram] Error on {method}: {e}", file=sys.stderr)
        return None


def telegram_send_message(text_html):
    res = telegram_api_post("sendMessage", {
        "chat_id": CHAT_ID,
        "text": text_html,
        "parse_mode": "HTML",
        "disable_web_page_preview": "true",
    })
    if res and res.get("ok"):
        return res["result"]["message_id"]
    return None


def telegram_send_photo(photo_bytes, caption_html):
    boundary = f"----PlexBotBoundary{uuid.uuid4().hex}"
    fields = {
        "chat_id": CHAT_ID,
        "caption": caption_html,
        "parse_mode": "HTML",
    }
    body = bytearray()
    for name, val in fields.items():
        body.extend(f"--{boundary}\r\n".encode("utf-8"))
        body.extend(f'Content-Disposition: form-data; name="{name}"\r\n\r\n'.encode("utf-8"))
        body.extend(str(val).encode("utf-8"))
        body.extend(b"\r\n")

    body.extend(f"--{boundary}\r\n".encode("utf-8"))
    body.extend(b'Content-Disposition: form-data; name="photo"; filename="poster.jpg"\r\n')
    body.extend(b"Content-Type: image/jpeg\r\n\r\n")
    body.extend(photo_bytes)
    body.extend(b"\r\n")
    body.extend(f"--{boundary}--\r\n".encode("utf-8"))

    url = f"https://api.telegram.org/bot{BOT_TOKEN}/sendPhoto"
    req = urllib.request.Request(
        url,
        data=bytes(body),
        headers={"Content-Type": f"multipart/form-data; boundary={boundary}"},
    )
    try:
        with urllib.request.urlopen(req, timeout=20) as resp:
            res = json.loads(resp.read().decode("utf-8"))
            if res and res.get("ok"):
                return res["result"]["message_id"]
    except urllib.error.HTTPError as e:
        err_body = e.read().decode("utf-8", errors="replace")
        print(f"[Telegram] HTTP {e.code} on sendPhoto: {err_body}", file=sys.stderr)
    except Exception as e:
        print(f"[Telegram] Error on sendPhoto: {e}", file=sys.stderr)
    return None


def telegram_edit_message(message_id, is_photo, new_html):
    if is_photo:
        res = telegram_api_post("editMessageCaption", {
            "chat_id": CHAT_ID,
            "message_id": message_id,
            "caption": new_html,
            "parse_mode": "HTML",
        })
    else:
        res = telegram_api_post("editMessageText", {
            "chat_id": CHAT_ID,
            "message_id": message_id,
            "text": new_html,
            "parse_mode": "HTML",
            "disable_web_page_preview": "true",
        })
    return bool(res and res.get("ok"))


# =============================================================================
# Formatting Helpers
# =============================================================================

def format_duration(duration_ms):
    if not duration_ms:
        return ""
    try:
        total_min = int(duration_ms) // 60000
    except (ValueError, TypeError):
        return ""
    if total_min <= 0:
        return ""
    hours, mins = divmod(total_min, 60)
    if hours > 0:
        return f"{hours}h {mins:02d}m" if mins else f"{hours}h"
    return f"{mins}m"


def format_quality(video_el):
    media = video_el.find("Media")
    if media is None:
        return ""
    parts = []
    res = media.get("videoResolution", "")
    if res:
        if res.isdigit():
            parts.append(f"{res}p")
        else:
            parts.append(res.upper())

    acodec = (media.get("audioCodec") or "").upper()
    ach = media.get("audioChannels")
    audio_str = ""
    if acodec:
        audio_str = acodec
        if ach == "6":
            audio_str += " 5.1"
        elif ach == "8":
            audio_str += " 7.1"
        elif ach == "2":
            audio_str += " 2.0"
    if audio_str:
        parts.append(audio_str)

    return "  •  ".join(parts)


def build_movie_caption(video_el):
    title = html.escape(video_el.get("title") or "Film")
    year = video_el.get("year") or ""
    year_str = f" ({html.escape(year)})" if year else ""

    lines = [f"🎬 <b>{title}</b>{year_str}", ""]

    info_parts = []
    dur = format_duration(video_el.get("duration"))
    if dur:
        info_parts.append(f"⏱ {dur}")
    rating = video_el.get("audienceRating") or video_el.get("rating")
    if rating:
        try:
            info_parts.append(f"⭐ {float(rating):.1f}")
        except ValueError:
            pass
    if info_parts:
        lines.append("  •  ".join(info_parts))

    qual = format_quality(video_el)
    if qual:
        lines.append(f"🎞 {html.escape(qual)}")

    lines.append("")
    lines.append("✅ <i>Disponibile su Plex</i>")
    return "\n".join(lines)


def build_series_caption(show_title, season_num, episodes_dict, max_len=1000):
    """Build clean HTML caption for 1 or more grouped episodes of the same season."""
    safe_show = html.escape(show_title or "Serie TV")
    sorted_eps = sorted(episodes_dict.values(), key=lambda e: int(e.get("index", 0)))
    count = len(sorted_eps)

    header = [f"📺 <b>{safe_show}</b>"]
    if count > 1:
        header.append(f"📂 Stagione {season_num}  •  <b>{count} nuovi episodi</b>")
    else:
        header.append(f"📂 Stagione {season_num}")

    ep_lines = []
    for ep in sorted_eps:
        ep_num = int(ep.get("index", 0))
        code = f"S{int(season_num):02d}E{ep_num:02d}"
        ep_title = (ep.get("title") or "").strip()
        dur = format_duration(ep.get("duration_ms"))
        dur_str = f" <i>({dur})</i>" if dur else ""
        if ep_title and not re.match(r"^(?:episode|episodio)\s+\d+$", ep_title, re.IGNORECASE):
            ep_lines.append(f"▸ <b>{code}</b> — {html.escape(ep_title)}{dur_str}")
        else:
            ep_lines.append(f"▸ <b>{code}</b>{dur_str}")

    # Pick quality from the latest episode that has it
    quality = ""
    for ep in reversed(sorted_eps):
        if ep.get("quality"):
            quality = ep["quality"]
            break

    footer = []
    if quality:
        footer.append(f"🎞 {html.escape(quality)}")
    footer.append("✅ <i>Disponibile su Plex</i>")

    def assemble(shown_lines, omitted=0):
        body = list(header) + [""] + list(shown_lines)
        if omitted > 0:
            body.append(f"<i>… e altri {omitted} episodi</i>")
        body.append("")
        body.extend(footer)
        return "\n".join(body)

    text = assemble(ep_lines)
    if len(text) <= max_len:
        return text

    # Truncate gracefully if caption exceeds Telegram photo caption limit (1024 chars)
    shown = []
    for i, line in enumerate(ep_lines):
        candidate = assemble(shown + [line], omitted=len(ep_lines) - i - 1)
        if len(candidate) > max_len:
            break
        shown.append(line)
    return assemble(shown, omitted=len(ep_lines) - len(shown))


# =============================================================================
# Auto-Matcher (Silent - feeds unified notification)
# =============================================================================

def clean_show_or_movie_title(raw_title):
    s = re.sub(r"[\._]+", " ", raw_title).strip()
    m = re.search(
        r"\b(?:s\d{1,2}(?:e\d{1,2})?|\d{1,2}x\d{1,2}|season\s*\d{1,2}|stagione\s*\d{1,2})\b",
        s,
        re.IGNORECASE,
    )
    if m:
        s = s[:m.start()].strip()

    tags = [
        r"\b(?:1080p|720p|2160p|4k|bluray|bdrip|webrip|web-dl|webdl|nfrip|amzn|sky|h264|h265|x264|x265|hevc|aac|ac3|ddp5\.1|dts|ita|italian|italiano|eng|sub)\b.*",
        r"-\s*(?:pir8|dd-crew|dragon|fhc|wrm|mem|gp).*$",
        r"\s+\d{1,2}\s*[\(\[]?\d{4}[\)\]]?",
        r"[\(\[]?\b(19\d\d|20\d\d)\b[\)\]]?",
        r"\s+\d{1,2}$",
    ]
    for tag in tags:
        s = re.sub(tag, "", s, flags=re.IGNORECASE).strip()

    return re.sub(r"\s+", " ", s).strip()


def auto_fix_unmatched_items():
    """Silently match any unmatched Film/Serie TV items in Plex. Returns count of fixed items."""
    if not os.path.exists(PLEX_DB):
        return 0
    fixed = 0
    try:
        conn = sqlite3.connect(f"file:{PLEX_DB}?mode=ro", uri=True)
        c = conn.cursor()
        c.execute("""
            SELECT id, title, library_section_id, metadata_type
            FROM metadata_items
            WHERE (guid LIKE 'local://%' OR guid LIKE 'tv.plex.agents.none://%')
              AND library_section_id IN (1, 2)
              AND metadata_type IN (1, 2)
        """)
        unmatched = c.fetchall()
        conn.close()

        for item_id, raw_title, section_id, meta_type in unmatched:
            cleaned = clean_show_or_movie_title(raw_title)
            print(f"[Auto-Fix] Found unmatched item ID {item_id} ('{raw_title}'). Cleaned query: '{cleaned}'")
            if not cleaned or len(cleaned) < 2:
                continue

            query = urllib.parse.urlencode({
                "manual": "1",
                "title": cleaned,
                "X-Plex-Token": PLEX_TOKEN,
            })
            url = f"{PLEX_URL}/library/metadata/{item_id}/matches?{query}"
            try:
                with urllib.request.urlopen(url, timeout=10) as resp:
                    xml_data = resp.read()
                root = ET.fromstring(xml_data)
                results = root.findall(".//SearchResult")
                if results:
                    best = results[0]
                    guid = best.get("guid")
                    name = best.get("name")
                    year = best.get("year", "")
                    if guid and name:
                        match_params = urllib.parse.urlencode({
                            "guid": guid,
                            "name": name,
                            "X-Plex-Token": PLEX_TOKEN,
                        })
                        match_url = f"{PLEX_URL}/library/metadata/{item_id}/match?{match_params}"
                        req = urllib.request.Request(match_url, method="PUT")
                        with urllib.request.urlopen(req, timeout=10):
                            pass
                        print(f"[Auto-Fix] Matched ID {item_id} to '{name}' ({year}) [{guid}]")
                        fixed += 1
            except Exception as e:
                print(f"[Auto-Fix] Error querying match for {item_id}: {e}", file=sys.stderr)

    except Exception as e:
        print(f"[Auto-Fix] DB Error: {e}", file=sys.stderr)
    return fixed


# =============================================================================
# Unified Notification Dispatcher
# =============================================================================

def has_incomplete_metadata(items):
    for el in items:
        if el.get("type") == "episode":
            title = el.get("title") or ""
            thumb = el.get("parentThumb") or el.get("grandparentThumb") or el.get("thumb")
            if not thumb or re.match(r"^(?:episode|episodio)\s+\d+$", title, re.IGNORECASE):
                return True
        elif el.get("type") == "movie":
            if not el.get("thumb"):
                return True
    return False


def notify_new_items(section_id):
    """Detect newly indexed items in Plex for section_id and send/update clean Telegram notifications."""
    def fetch_new():
        root = plex_get_xml(f"/library/sections/{section_id}/recentlyAdded?X-Plex-Container-Start=0&X-Plex-Container-Size=30")
        if root is None:
            return []
        with state_lock:
            state = load_state()
            known = state["notified_keys"]
        return [
            el for el in root.findall("Video")
            if el.get("ratingKey") and el.get("ratingKey") not in known
        ]

    new_items = fetch_new()
    if not new_items:
        return

    # If Plex is still downloading posters/episode titles, wait briefly and re-fetch once
    if has_incomplete_metadata(new_items):
        time.sleep(5)
        refreshed = fetch_new()
        if refreshed:
            new_items = refreshed

    now = int(time.time())

    if section_id == SECTION_FILM:
        for el in reversed(new_items):
            rk = el.get("ratingKey")
            caption = build_movie_caption(el)
            poster = fetch_plex_poster(el.get("thumb"))
            msg_id = None
            if poster:
                msg_id = telegram_send_photo(poster, caption)
            if not msg_id:
                msg_id = telegram_send_message(caption)

            if msg_id:
                print(f"[Notify] Sent movie notification: {el.get('title')} (msg_id={msg_id})")
                with state_lock:
                    state = load_state()
                    state["notified_keys"][rk] = now
                    save_state(state)

    elif section_id == SECTION_SERIE:
        # Group new episodes by (show_key, season_num)
        batches = {}
        for el in new_items:
            show_key = el.get("grandparentRatingKey") or el.get("grandparentTitle") or "unknown"
            try:
                season_num = int(el.get("parentIndex") or 1)
            except ValueError:
                season_num = 1
            group_key = f"{show_key}:{season_num}"
            batches.setdefault(group_key, []).append(el)

        for group_key, eps in batches.items():
            # Sort episodes ascending
            eps.sort(key=lambda x: int(x.get("index") or 0))
            sample = eps[-1]
            show_title = sample.get("grandparentTitle") or "Serie TV"
            try:
                season_num = int(sample.get("parentIndex") or 1)
            except ValueError:
                season_num = 1
            thumb_path = sample.get("parentThumb") or sample.get("grandparentThumb") or sample.get("thumb")

            new_ep_map = {}
            new_rks = []
            for el in eps:
                rk = el.get("ratingKey")
                new_rks.append(rk)
                try:
                    ep_idx = int(el.get("index") or 0)
                except ValueError:
                    ep_idx = 0
                new_ep_map[str(ep_idx)] = {
                    "rating_key": rk,
                    "index": ep_idx,
                    "title": el.get("title") or "",
                    "duration_ms": el.get("duration") or "",
                    "quality": format_quality(el),
                }

            with state_lock:
                state = load_state()
                existing_group = state["season_groups"].get(group_key)

            can_edit = (
                existing_group is not None
                and existing_group.get("message_id")
                and (now - int(existing_group.get("updated_at", 0))) <= GROUP_WINDOW_SECONDS
            )

            sent_ok = False
            if can_edit:
                merged_eps = dict(existing_group.get("episodes", {}))
                merged_eps.update(new_ep_map)
                caption = build_series_caption(show_title, season_num, merged_eps)
                if telegram_edit_message(existing_group["message_id"], existing_group.get("is_photo", False), caption):
                    print(f"[Notify] Updated grouped season message: {show_title} S{season_num:02d} ({len(merged_eps)} eps)")
                    with state_lock:
                        state = load_state()
                        for rk in new_rks:
                            state["notified_keys"][rk] = now
                        state["season_groups"][group_key] = {
                            "message_id": existing_group["message_id"],
                            "is_photo": existing_group.get("is_photo", False),
                            "updated_at": now,
                            "show_title": show_title,
                            "season": season_num,
                            "episodes": merged_eps,
                        }
                        save_state(state)
                    sent_ok = True

            if not sent_ok:
                caption = build_series_caption(show_title, season_num, new_ep_map)
                poster = fetch_plex_poster(thumb_path)
                msg_id = None
                is_photo = False
                if poster:
                    msg_id = telegram_send_photo(poster, caption)
                    if msg_id:
                        is_photo = True
                if not msg_id:
                    msg_id = telegram_send_message(caption)

                if msg_id:
                    print(f"[Notify] Sent new season message: {show_title} S{season_num:02d} ({len(new_ep_map)} eps, msg_id={msg_id})")
                    with state_lock:
                        state = load_state()
                        for rk in new_rks:
                            state["notified_keys"][rk] = now
                        state["season_groups"][group_key] = {
                            "message_id": msg_id,
                            "is_photo": is_photo,
                            "updated_at": now,
                            "show_title": show_title,
                            "season": season_num,
                            "episodes": new_ep_map,
                        }
                        save_state(state)


# =============================================================================
# Watcher Actions
# =============================================================================

def trigger_delete_actions(section_id):
    section_name = "Film" if section_id == SECTION_FILM else "Serie TV"
    ts = time.strftime("%Y-%m-%d %H:%M:%S")
    print(f"[{ts}] [Watcher] Executing deletion cleanup for section {section_id} ({section_name})...")
    plex_call(f"/library/sections/{section_id}/refresh")
    time.sleep(2)
    plex_call(f"/library/sections/{section_id}/emptyTrash", method="PUT")
    time.sleep(2)
    prune_deleted_keys()
    ts2 = time.strftime("%Y-%m-%d %H:%M:%S")
    print(f"[{ts2}] [Watcher] Trash emptied for section {section_id} ({section_name}).")


def trigger_add_actions(section_id):
    section_name = "Film" if section_id == SECTION_FILM else "Serie TV"
    with lock:
        paths = list(pending_paths[section_id])
        pending_paths[section_id].clear()

    ts = time.strftime("%Y-%m-%d %H:%M:%S")
    print(f"[{ts}] [Watcher] Executing indexing for section {section_id} ({section_name})...")
    for p in paths:
        if p and os.path.exists(p):
            try:
                subprocess.run(["chmod", "-R", "u=rwX,g=rwX,o=rX", p], check=False)
            except Exception:
                pass

    plex_call(f"/library/sections/{section_id}/refresh")
    ts2 = time.strftime("%Y-%m-%d %H:%M:%S")
    print(f"[{ts2}] [Watcher] Refresh triggered for section {section_id} ({section_name}).")

    def delayed_match_and_notify():
        time.sleep(6)
        fixed = auto_fix_unmatched_items()
        if fixed > 0:
            # Give Plex time to fetch metadata & posters after matching
            time.sleep(6)
        notify_new_items(section_id)

    t_check = threading.Thread(target=delayed_match_and_notify, daemon=True)
    t_check.start()


def schedule_event(event_type, section_id, path_to_fix=None):
    with lock:
        if path_to_fix and event_type == "add":
            pending_paths[section_id].add(path_to_fix)

        old_timer = timers[section_id][event_type]
        if old_timer and old_timer.is_alive():
            old_timer.cancel()

        if event_type == "del":
            t = threading.Timer(2.5, trigger_delete_actions, args=[section_id])
        else:
            t = threading.Timer(5.0, trigger_add_actions, args=[section_id])

        timers[section_id][event_type] = t
        t.daemon = True
        t.start()


def main():
    print(f"Starting Plex Media Watcher & Unified Notifier on:\n  - {FILM_DIR}\n  - {SERIE_DIR}")
    os.makedirs(FILM_DIR, exist_ok=True)
    os.makedirs(SERIE_DIR, exist_ok=True)

    bootstrap_state()

    cmd = [
        "inotifywait",
        "-m",
        "-r",
        "-e", "create",
        "-e", "delete",
        "-e", "moved_from",
        "-e", "close_write",
        "-e", "moved_to",
        "--format", "%w|%e|%f",
        FILM_DIR,
        SERIE_DIR,
    ]

    while True:
        proc = None
        try:
            proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            for line in proc.stdout:
                line = line.strip()
                if not line or "|" not in line:
                    continue
                parts = line.split("|", 2)
                if len(parts) < 3:
                    continue
                dir_path, events, filename = parts[0], parts[1], parts[2]
                full_path = os.path.join(dir_path, filename)
                ext = os.path.splitext(filename)[1].lower()

                if dir_path.startswith(FILM_DIR):
                    section_id = SECTION_FILM
                elif dir_path.startswith(SERIE_DIR):
                    section_id = SECTION_SERIE
                else:
                    continue

                event_list = events.split(",")
                is_dir_event = "ISDIR" in event_list

                if any(ev in ("DELETE", "MOVED_FROM", "DELETE_SELF") for ev in event_list):
                    ts = time.strftime("%H:%M:%S")
                    print(f"[{ts}] Event DELETE: {full_path}")
                    schedule_event("del", section_id)

                elif any(ev in ("CREATE", "CLOSE_WRITE", "MOVED_TO") for ev in event_list):
                    if filename.startswith(".") or ext in IGNORE_EXTS:
                        continue
                    if is_dir_event:
                        # New subfolder created (e.g. Serie TV/<Show>/Stagione XX):
                        # schedule indexing and restart inotifywait so new subfolders are watched too
                        ts = time.strftime("%H:%M:%S")
                        print(f"[{ts}] Event NEW DIR: {full_path} (refreshing recursive watches)")
                        schedule_event("add", section_id, path_to_fix=full_path)
                        proc.terminate()
                        break
                    elif "CREATE" not in event_list and ext in VIDEO_EXTS:
                        ts = time.strftime("%H:%M:%S")
                        print(f"[{ts}] Event ADD/WRITE: {full_path}")
                        schedule_event("add", section_id, path_to_fix=full_path)

        except Exception as e:
            print(f"Watcher exception: {e}", file=sys.stderr)
            time.sleep(2)
        finally:
            if proc and proc.poll() is None:
                try:
                    proc.terminate()
                    proc.wait(timeout=2)
                except Exception:
                    pass


if __name__ == "__main__":
    main()
