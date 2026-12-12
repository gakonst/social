"""Exercise the actual CLI parser, HTTP transport, JSON output and journal offline."""
import json
import subprocess
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from urllib.parse import parse_qsl, urlsplit

BIN = Path(sys.argv.pop(1)).resolve()
ROOT = Path(__file__).parent
DAY = 20000
ID = "1234567890123456789"


# Synthetic accessibility snapshots; no browser or Instagram credentials required.
IG = "https://www.instagram.com/"
HANDLE = "music.lab"
CODE = "Ab_9-x"
AVATAR = """- link "music.lab's profile picture" [ref=e1]
"""
ACCOUNT = AVATAR + '- text: "music.lab"\n'
PROFILE = AVATAR + """- sectionheader
  - link "music.lab" [ref=e2]
  - link "Edit profile" [ref=e3]
  - button "Change profile photo" [ref=e4]
  - text: "1"
  - text: "post"
  - link "1,234 followers" [ref=e5]
  - link "0 following" [ref=e6]
- tablist
  - link "99 followers" [ref=e7]
"""
POST = AVATAR + """- main
  - link "music.lab" [ref=e2]
  - button "More options" [ref=e3]
  - separator
  - button "View insights" [ref=e4]
  - text: "never-print"
"""
MENU = POST + """- dialog "More options"
  - button "Edit" [ref=e5]
  - button "Remove from profile grid" [ref=e6]
  - button "Delete" [ref=e7]
"""
CAPTION = "Café\n\n🎸"
FILLED = """- textbox "Add a caption..." [ref=e8]: "Café 🎸"
- button "7/2,200" [ref=e9]
"""


# Independent route expectations. New or renamed aliases need a fixture.
# These are representative payloads, not a claim of live API eligibility.
ROUTES = {
    "ig": {
        "profile": ":id", "posts": ":id/media", "stories": ":id/stories",
        "tagged": ":id/tags", "media": ":id", "children": ":id/children",
        "comments": ":id/comments", "replies": ":id/replies", "insights": ":id/insights",
        "audience": ":id/insights", "inbox": ":id/conversations", "messages": ":id/messages",
        "quota": ":id/content_publishing_limit", "status": ":id", "me": "me",
        "feed": ":id/media", "performance": ":id/media", "conversation": ":id",
        "webhooks": ":id/subscribed_apps",
    },
    "meta": {
        "ad-accounts": "me/adaccounts", "pages": "me/accounts", "businesses": "me/businesses",
        "campaigns": ":id/campaigns", "adsets": ":id/adsets", "ads": ":id/ads",
        "creatives": ":id/adcreatives", "audiences": ":id/customaudiences",
        "pixels": ":id/adspixels", "report": ":id/insights", "permissions": "me/permissions",
        "account": ":id", "spend": ":id/insights", "owned-accounts": ":id/owned_ad_accounts",
        "videos": ":id/advideos", "images": ":id/adimages", "leads": ":id/leads",
    },
    "tt": {
        "profile": "business/get", "posts": "business/video/list", "comments": "business/comment/list",
        "replies": "business/comment/reply/list", "status": "business/publish/status",
        "campaigns": "campaign/get", "adgroups": "adgroup/get", "ads": "ad/get",
        "identities": "identity/get", "report": "report/integrated/get", "advertisers": "advertiser/info",
        "centers": "bc/get", "assets": "bc/asset/get", "videos": "file/video/ad/search",
    },
}


def fixture(alias):
    row = {"id": ID, "name": "Café 🚀", "count": 0, "extra": None}
    if alias in ("comments", "replies"):
        row.update(text="Does it work?", like_count=13, replies={"data": []})
    if alias in ("posts", "feed", "performance", "media"):
        row.update(caption="Tutorial", media_type="VIDEO", like_count=42, comments_count=9)
    if alias in ("insights", "audience"):
        row.update(name="reach", period="day", values=[{"value": 100}])
    if alias in ("spend", "report"):
        row.update(spend="12.30", actions=[{"action_type": "link_click", "value": "3"}])
    if alias in ("ads", "adsets", "campaigns", "adgroups"):
        row.update(status="PAUSED", effective_status="PAUSED")
    if alias == "messages":
        row.update(message="hello", to={"data": [{"id": "23"}]})
    return row


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        url = urlsplit(self.path)
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        self.server.calls.append((self.command, url.path, sorted(parse_qsl(url.query)),
                                  self.headers, body))
        if not self.server.script:
            self.send_error(500)
            return
        result = self.server.script.pop(0)
        if result is None:  # accepted request, then lost the connection
            return
        status, data = result if isinstance(result, tuple) else (200, result)
        data = data if isinstance(data, bytes) else json.dumps(data).encode()
        self.send_response(status)
        if status == 302:
            self.send_header("Location", "/redirect-must-not-be-followed")
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        try:
            self.wfile.write(data)
        except (ConnectionResetError, BrokenPipeError):
            pass

    do_POST = do_DELETE = do_GET


class CLI(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.http = HTTPServer(("127.0.0.1", 0), Handler)
        cls.worker = threading.Thread(target=cls.http.serve_forever, daemon=True)
        cls.worker.start()

    @classmethod
    def tearDownClass(cls):
        cls.http.shutdown()
        cls.worker.join()
        cls.http.server_close()

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.work = Path(tmp.name)
        self.journal = self.work / "7.json"
        self.queue = json.loads((ROOT / "example.json").read_text())
        self.save_queue()

    def save_queue(self):
        (self.work / "q.json").write_text(json.dumps(self.queue))

    def cli(self, *args, replies=(), body=b"", error=None, day=DAY, env=None):
        self.http.calls = []
        self.http.script = list(replies)
        settings = {"FIXTURE_TIME": str(day * 86400 + 3600),
                    "FIXTURE_PORT": str(self.http.server_port),
                    **{f"SOCIAL_{p}_TOKEN": f"fixture-{p}" for p in ("IG", "TT", "META")}}
        settings.update(env or {})
        proc = subprocess.run([BIN, *args], cwd=self.work, env=settings, input=body,
                              capture_output=True, timeout=10)
        self.assertEqual(len(self.http.calls), len(replies), (args, proc.stderr))
        self.assertFalse(self.http.script)
        if error:
            self.assertEqual(proc.returncode, 1, proc)
            self.assertIn(error.encode(), proc.stderr)
        else:
            self.assertEqual(proc.returncode, 0, (args, proc.stderr))
            self.assertFalse(proc.stderr)
        for private in (b"fixture-", b"never-print"):
            self.assertNotIn(private, proc.stdout + proc.stderr)
        for _, path, _, headers, _ in self.http.calls:
            platform = path.split("/")[1]
            if platform == "tt":
                self.assertEqual(headers.get("Access-Token"), "fixture-TT")
                self.assertIsNone(headers.get("Authorization"))
            else:
                self.assertEqual(headers.get("Authorization"), "Bearer fixture-" + platform.upper())
                self.assertIsNone(headers.get("Access-Token"))
        if args[0] in ("list", "--help"):
            return proc.stdout.decode()
        return [json.loads(line) for line in proc.stdout.splitlines()]

    def wire(self, index, method, path, query=None, body=None):
        verb, route, pairs, headers, data = self.http.calls[index]
        self.assertEqual((verb, route, pairs), (method, path, sorted((query or {}).items())))
        if body is not None:
            self.assertEqual(headers["Content-Type"], "application/json")
            self.assertEqual(json.loads(data), body)
        else:
            self.assertEqual(data, b"")

    def web(self, args, snapshot, url=IG + HANDLE + "/", caption=None, error=None):
        view = {"url": url, "snapshot": snapshot}
        if caption is not None:
            view["caption"] = caption
        docs = self.cli("ig", "web", *args, body=json.dumps(view).encode(), error=error,
                        env={"SOCIAL_IG_TOKEN": ""})
        if error:
            self.assertEqual(docs, [])  # A rejected command must not emit an action.
        else:
            self.assertEqual(len(docs), 1)
            return docs[0]

    def web_click(self, args, snapshot, ref, label, external=False, **view):
        if external:
            self.web(args, snapshot, **view, error="CommitRequired")
            self.web((*args, "--commit-now"), snapshot, **view, error="CommitRequired")
            args = (*args, "--commit")
        self.assertEqual(self.web(args, snapshot, **view),
                         {"action": "click", "ref": ref, "label": label, "external": external})

    def test_web_profile(self):
        args = ("profile", HANDLE)
        self.assertEqual(self.web(args, PROFILE), {"username": HANDLE, "posts": 1,
                         "followers": 1234, "following": 0, "photo": True})
        self.web(args, PROFILE, url="https://www.instagram.com.invalid/music.lab/", error="WrongOrigin")
        self.web(args, PROFILE, url=IG + "elsewhere/", error="WrongAccount")
        self.web(args, PROFILE.replace("Edit profile", "Follow"), error="MissingControl")
        self.web(("profile", "music..lab"), PROFILE, error="BadUsername")
        self.web(args, "x" * (256 * 1024), error="SnapshotTooLarge")

    def test_web_insights(self):
        args = ("insights", ID)
        url = IG + f"insights/media/{ID}/"
        snapshot = '- heading "Views" [level=3]\n'
        for name, count in [("Views", "1,234"), ("Viewers", "701"), ("Interactions", "14"),
                            ("Likes", "11"), ("Comments", "3"), ("Saves", "0"), ("Shares", "1.2K"),
                            ("Follows", "1"), ("Profile visits", "7"), ("Accounts engaged", "12")]:
            snapshot += f'- text: "{name}"\n- text: "{count}"\n'
        metrics = {"views": 1234, "viewers": 701, "reach": None, "interactions": 14,
                   "likes": 11, "comments": 3, "saves": 0, "shares": None, "follows": 1,
                   "profile_visits": 7, "accounts_engaged": 12}
        self.assertEqual(self.web(args, snapshot, url), {"media": ID, "metrics": metrics})
        reached = snapshot + '- text: "Accounts reached"\n- text: "698"\n'
        self.assertEqual(self.web(args, reached, url)["metrics"], dict(metrics, reach=698))
        self.web(args, snapshot + snapshot, url, error="AmbiguousMetric")
        self.web(args, '- heading "Views"\n- text: "Views"\n- text: "1,23"', url,
                 error="InsightsUnavailable")
        self.web(("insights", "7"), snapshot, url, error="WrongMedia")

    def test_web_post_controls(self):
        url = IG + f"reel/{CODE}/"
        self.web_click(("insights-link", HANDLE, CODE), POST, "e4", "View insights", url=url)
        self.web_click(("options", HANDLE, CODE), POST, "e3", "More options", url=IG + f"p/{CODE}/")
        self.web_click(("edit", HANDLE, CODE), MENU, "e5", "Edit", url=url)
        args = ("remove-grid", HANDLE, CODE)
        self.web_click(args, MENU, "e6", "Remove from profile grid", external=True, url=url)
        commit = (*args, "--commit")
        self.web(commit, POST, url, error="NoMenu")
        self.web(commit, MENU, IG + "reel/other/", error="WrongMedia")
        self.web(commit, MENU.replace("music.lab's", "other's"), url, error="WrongAccount")
        self.web(commit, MENU.replace('"music.lab"', '"other"'), url, error="MissingControl")
        self.web(commit, MENU.replace("e6", "bad"), url, error="BadReference")
        self.web(commit, MENU + '- button "Remove from profile grid" [ref=e9]', url,
                 error="AmbiguousControl")

    def test_web_edit_profile(self):
        url = IG + "accounts/edit/"
        editor = ACCOUNT + """- heading "Edit profile"
- textbox "Bio" [ref=e2]: "Café 🎸"
- button "Submit" [ref=e3]
- button "Change photo" [ref=e4]
"""
        self.assertEqual(self.web(("bio", HANDLE), editor, url, CAPTION),
                         {"action": "type", "ref": "e2", "text": CAPTION, "label": "Bio", "external": False})
        self.web_click(("save-bio", HANDLE), editor, "e3", "Submit", external=True, url=url, caption=CAPTION)
        self.web(("save-bio", HANDLE, "--commit"), editor, url, "Different", error="VerifyBio")
        self.web(("bio", HANDLE), editor, url, "a" * 151, error="InvalidBio")
        self.web_click(("photo", HANDLE), editor, "e4", "Change photo", external=True, url=url, caption=CAPTION)
        dialog = ACCOUNT + '- dialog\n  - heading "Change profile photo"\n  - button "Upload photo" [ref=e5]'
        self.web_click(("upload-photo", HANDLE), dialog, "e5", "Upload photo", external=True, url=url)
        self.web(("upload-photo", HANDLE, "--commit"), editor, url, error="WrongView")

    def test_web_edit_caption(self):
        url = IG + f"reel/{CODE}/"
        editor = ACCOUNT + '- dialog "Edit info"\n- heading "Edit info"\n- button "Done" [ref=e5]\n'
        before = editor + '- textbox "Add a caption..." [ref=e8]: "Old"\n'
        self.assertEqual(self.web(("edit-caption", HANDLE, CODE), before, url, CAPTION),
                         {"action": "type", "ref": "e8", "text": CAPTION,
                          "label": "Edit caption", "external": False})
        args = ("save-caption", HANDLE, CODE)
        self.web_click(args, editor + FILLED, "e5", "Done", external=True, url=url, caption=CAPTION)
        self.web((*args, "--commit"), editor + FILLED, url, "Café\n\n🎵", error="VerifyCaption")
        self.web((*args, "--commit"), before, url, CAPTION, error="VerifyCaption")

    def test_web_compose_steps(self):
        args = ("compose", HANDLE)
        for step, label in [("new", "New post Create"), ("new", "New post"),
                            ("post", "Post Post"), ("post", "Post")]:
            self.web_click((*args, step), PROFILE + f'- link "{label}" [ref=e8]', "e8", label)
        for step, dialog, label in [
            ("media", "Create new post", "Select from computer"),
            ("crop", "Crop", "Select crop"),
            ("original", "Crop", "Original Photo outline icon"),
            ("original", "Crop", "Original"),
            ("portrait", "Crop", "9:16 Crop portrait icon"),
            ("next", "Crop", "Next"),
            ("cover", "Cover photo", "Select from computer"),
        ]:
            with self.subTest(step=step, label=label):
                snapshot = f'- dialog "{dialog}"\n- button "Close" [ref=e1]\n- button "{label}" [ref=e2]'
                self.web_click((*args, step), snapshot, "e2", label)
        wrong_stage = '- dialog "Crop"\n- button "Close" [ref=e1]\n- button "Select from computer" [ref=e2]'
        self.web((*args, "media"), wrong_stage, error="UnexpectedStage")
        self.web((*args, "next"), PROFILE, error="NoComposer")

    def test_web_compose_share(self):
        editor = ACCOUNT + """- dialog "Create new post"
- button "Close" [ref=e2]
- heading "New reel" [level=1]
- button "Share" [ref=e3]
"""
        empty = editor + '- textbox "Add a caption..." [ref=e8]\n- button "0/2,200" [ref=e9]'
        typing = ("compose", HANDLE, "caption")
        self.assertEqual(self.web(typing, empty, caption=CAPTION),
                         {"action": "type", "ref": "e8", "text": CAPTION, "label": "Caption", "external": False})
        self.web(typing, empty, error="MissingCaption")
        self.web(typing, empty, caption="🎸" * 2201, error="InvalidCaption")
        self.web(typing, editor + FILLED, caption=CAPTION, error="MissingControl")
        check = ("compose", HANDLE, "verify")
        self.assertEqual(self.web(check, editor + FILLED, caption=CAPTION), {"verified": True})
        self.web(check, editor + FILLED, caption="other", error="VerifyCaption")
        args = ("compose", HANDLE, "share")
        self.web_click(args, editor + FILLED, "e3", "Share", external=True, caption=CAPTION)
        commit = (*args, "--commit")
        self.web(commit, editor + FILLED, caption="Café 🎸", error="VerifyCaption")
        self.web(commit, editor.replace('"music.lab"', '"other"') + FILLED,
                 caption=CAPTION, error="WrongAccount")
        long = "a" * 1005
        shortened = FILLED.replace("Café 🎸", long[:200] + "…").replace("7/", "1,005/")
        self.web_click(args, editor + shortened, "e3", "Share", external=True, caption=long)
        self.web(commit, editor + shortened, caption=long + "a", error="VerifyCaption")
        self.web(commit, editor + shortened, caption="b" + long[1:], error="VerifyCaption")

    def test_catalog(self):
        catalog = (ROOT / "queries.txt").read_text()
        self.assertEqual(self.cli("list"), catalog)
        self.assertIn("social ig", self.cli("--help"))
        seen = set()
        for line in catalog.splitlines():
            platform, alias, path, *params = line.split()
            self.assertNotIn((platform, alias), seen)
            seen.add((platform, alias))
            self.assertEqual(path, ROUTES[platform][alias])
            for p in ([platform, "meta"] if platform == "ig" else [platform]):
                with self.subTest(platform=p, command=alias):
                    args = [p, alias] + ([ID] if ":id" in path else [])
                    query = dict(x.split("=", 1) for x in params)
                    route = path.replace(":id", ID)
                    record = fixture(alias)
                    if p == "tt":
                        key = "advertiser_id" if alias in ("ads", "campaigns", "report") else "business_id"
                        args.append(f"{key}={ID}")
                        query[key] = ID
                        response = {"code": 0, "data": {"list": [record]}, "request_id": ID}
                        expected = f"/tt/v1.3/{route}/"
                    else:
                        response = {"data": [record]} if "/" in route else record
                        expected = f"/{p}/v27.0/{route}"
                    self.assertEqual(self.cli(*args, replies=[response]), [response])
                    self.wire(0, "GET", expected, query)
        self.assertEqual(seen, {(p, name) for p in ROUTES for name in ROUTES[p]})
        print(f"Exercised {len(seen)} named queries plus Meta compatibility aliases", flush=True)

    def test_raw_and_mutations(self):
        for platform, path in (("ig", "/ig/v27.0/7/replies"),
                               ("meta", "/meta/v27.0/7/replies"),
                               ("tt", "/tt/v1.3/7/replies/")):
            response = {"code": 0, "data": {"id": ID}}
            fields = "x y+&={é}"
            self.assertEqual(self.cli(platform, "get", "7/replies", "q=" + fields,
                                      replies=[response]), [response])
            self.wire(0, "GET", path, {"q": fields})
            for op, verb in (("post-json", "POST"), ("delete-json", "DELETE")):
                obj = {"id": ID, "status": "PAUSED", "ids": ["x", "y"]}
                self.assertEqual(self.cli(platform, op, "7/replies", "--commit",
                                          body=json.dumps(obj).encode(), replies=[response]), [response])
                if verb == "POST":
                    self.wire(0, verb, path, body=obj)
                else:
                    self.wire(0, verb, path, {"id": ID, "status": "PAUSED", "ids": '["x","y"]'})
                    self.cli(platform, op, "7/replies", "--commit", body=b"{}", replies=[response])
                    self.wire(0, verb, path)
                self.cli(platform, op, "7/replies", error="CommitRequired")
        self.cli("ig", "post-json", "7", "--commit", body=b"[]", error="ExpectedObject")
        self.cli("ig", "get", "../bad", error="InvalidQuery")
        self.cli("ig", "get", "me", "access_token=no", error="InvalidParameter")
        self.cli("ig", "me", env={"SOCIAL_IG_TOKEN": ""}, error="InvalidToken")

    def test_graph_pages(self):
        page = {"data": [{"id": ID, "access_token": "never-print"}],
                "paging": {"next": "https://never-print", "previous": "never-print",
                           "cursors": {"after": "A+/="}}}
        end = {"data": []}
        args = ("ig", "posts", "7", "fields=id", "--all")
        docs = self.cli(*args, replies=[page, end])
        self.assertEqual(docs, [{"data": [{"id": ID}], "paging": {"cursors": {"after": "A+/="}}}, end])
        self.wire(1, "GET", "/ig/v27.0/7/media", {"fields": "id", "after": "A+/="})
        self.cli(*args, replies=[page, page], error="CursorCycle")
        self.cli(*args, replies=[{"paging": {"next": "x"}}], error="NonCursorPagination")
        self.assertEqual(len(self.cli(*args, replies=[page, (429, {})], error="PlatformRejected")), 1)

    def test_tiktok_pages(self):
        args = ("tt", "campaigns", "advertiser_id=9", "--all")
        pages = [{"code": 0, "data": {"page_info": {"page": i, "total_page": 2}}} for i in (1, 2)]
        self.assertEqual(self.cli(*args, replies=pages), pages)
        self.wire(1, "GET", "/tt/v1.3/campaign/get/", {"advertiser_id": "9", "page": "2"})
        for cursor in (123, "a+b"):
            pages = [{"code": 0, "data": {"cursor": cursor, "has_more": True}},
                     {"code": 0, "data": {"has_more": False}}]
            self.assertEqual(self.cli("tt", "posts", "--all", replies=pages), pages)
            self.wire(1, "GET", "/tt/v1.3/business/video/list/", {"cursor": str(cursor)})
        self.cli("tt", "posts", "--all", replies=[{"code": 0, "data": {"has_more": True}}],
                 error="BadCursor")

    def test_failures(self):
        for reply in [(401, {"error": {"code": 190, "message": "never-print"}}),
                      (302, {}), (503, {}), {"error": {"code": 10}}]:
            self.cli("ig", "me", replies=[reply], error="PlatformRejected")
        self.cli("tt", "posts", replies=[{"code": 40001, "message": "never-print"}],
                 error="PlatformRejected")
        self.cli("ig", "me", replies=[b"not JSON"], error="invalid or oversized")
        self.cli("ig", "me", replies=[b"x" * (4 * 1024 * 1024 + 1)], error="WriteFailed")

    def tick(self, *replies, **kwargs):
        return self.cli("ig", "tick", "7", "q.json", ".", "--commit", replies=replies, **kwargs)

    def test_daily_feedback(self):
        plan = self.cli("ig", "plan", "7", "q.json", ".")
        self.assertEqual(plan[0]["next"]["key"], "photo-1")
        self.assertEqual(self.cli("ig", "tick", "7", "q.json", "."), plan)
        self.assertFalse(self.journal.exists())
        self.tick({"id": "21"})
        first = self.queue["items"][0]
        self.wire(0, "POST", "/ig/v27.0/7/media",
                  body={"image_url": first["image"], "caption": first["caption"]})
        self.assertEqual(self.tick({"status_code": "IN_PROGRESS"})[0]["status"], "processing")
        self.assertEqual(self.tick({"status_code": "FINISHED"}, {"id": "31"})[0]["status"], "published")
        self.wire(0, "GET", "/ig/v27.0/21", {"fields": "status_code"})
        self.wire(1, "POST", "/ig/v27.0/7/media_publish", body={"creation_id": "21"})
        self.assertEqual(self.tick()[0]["status"], "already_published")
        before = self.journal.read_bytes()
        self.tick({"like_count": 1}, day=DAY+1, error="MissingReaction")
        self.assertEqual(before, self.journal.read_bytes())
        counts = {"like_count": 2, "comments_count": 9}
        planned = self.cli("ig", "plan", "7", "q.json", ".", replies=[counts], day=DAY+1)
        self.assertEqual(planned[0]["next"]["key"], "photo-2")
        self.assertEqual(before, self.journal.read_bytes())
        self.tick(counts, {"id": "22"}, day=DAY+1)
        self.wire(0, "GET", "/ig/v27.0/31", {"fields": "like_count,comments_count"})
        self.tick({"status_code": "FINISHED"}, {"id": "32"}, day=DAY+1)
        self.tick(counts, {"id": "23"}, day=DAY+2)
        reel = self.queue["items"][1]
        self.wire(1, "POST", "/ig/v27.0/7/media",
                  body={"video_url": reel["reel"], "media_type": "REELS", "caption": reel["caption"]})
        self.tick({"status_code": "FINISHED"}, {"id": "33"}, day=DAY+2)
        self.assertEqual(self.tick(counts, day=DAY+3)[0]["status"], "empty")
        self.assertEqual(self.tick(day=DAY+3)[0]["status"], "empty")
        posts = self.cli("ig", "history", "7", ".")[0]["posts"]
        self.assertEqual(len(posts), 3)
        self.assertEqual(posts[-1]["sample"], {"likes": 2, "comments": 9})

    def test_recovery(self):
        resolve = ("ig", "resolve", "7", ".", str(DAY))
        self.tick(None, error="error")
        self.tick(error="ReconciliationRequired")
        self.cli(*resolve, "not-published", "--commit")
        self.tick({"id": "42"})
        self.tick({"status_code": "EXPIRED"}, error="ContainerFailed")
        self.tick(error="ReconciliationRequired")
        self.cli(*resolve, "not-published", "--commit")
        self.tick({"id": "43"})
        self.tick({"status_code": "FINISHED"}, None, error="error")
        self.tick(error="ReconciliationRequired")
        self.cli(*resolve, ID, "--commit")
        self.assertEqual(self.tick()[0]["status"], "already_published")
        self.assertEqual(json.loads(self.journal.read_text())["posts"][0]["media"], ID)

    def test_reel_options(self):
        reel = self.queue["items"][1]
        cover = "https://example.org/cover%201.jpg?x=a+b&size=900"
        for account, options in enumerate([{}, {"cover_url": cover}, {"share_to_feed": True},
                                           {"cover_url": cover, "share_to_feed": False}], 1):
            with self.subTest(options=options):
                item = dict(reel, **options)
                self.queue["items"] = [item]
                self.save_queue()
                args = (str(account), "q.json", ".")
                plan = self.cli("ig", "plan", *args, env={"SOCIAL_IG_TOKEN": ""})[0]
                self.assertEqual(plan["next"], dict(item, image=None))
                self.cli("ig", "tick", *args, "--commit", replies=[{"id": "42"}])
                self.wire(0, "POST", f"/ig/v27.0/{account}/media", body={
                    "video_url": item["reel"], "media_type": "REELS", "caption": item["caption"],
                    **options})
                if "share_to_feed" in options:
                    self.assertIs(json.loads(self.http.calls[0][-1])["share_to_feed"], options["share_to_feed"])

    def test_invalid_reel_options(self):
        photo, reel = self.queue["items"][:2]
        cover = "https://example.org/cover.jpg"
        for url in ("", "http://example.org/cover.jpg", "https:///cover.jpg",
                    "https://user:password@example.org/cover.jpg", "https://bad host/cover.jpg"):
            self.queue["items"] = [dict(reel, cover_url=url)]
            self.save_queue()
            self.tick(error="ExpectedHttpsAsset")
        for options in ({"cover_url": cover}, {"share_to_feed": False}):
            self.queue["items"] = [dict(photo, **options)]
            self.save_queue()
            self.tick(error="InstagramReelRequired")
            self.queue["items"] = [dict(reel, **options)]
            self.save_queue()
            self.cli("tt", "tick", "7", "q.json", ".", "--commit", error="InstagramReelRequired")
        self.queue["items"] = [dict(reel, share_to_feed="false")]
        self.save_queue()
        self.tick(error="UnexpectedToken")
        self.assertFalse(self.journal.exists())
        self.assertFalse((self.work / "tt-7.json").exists())

    def test_reel_uncertain_status(self):
        self.queue["items"] = [dict(self.queue["items"][1], cover_url="https://example.org/cover.jpg",
                                    share_to_feed=False)]
        self.save_queue()
        self.tick({"id": "42"})
        pending = self.journal.read_bytes()
        for reply in ({}, {"status_code": "UNRECOGNIZED"}):
            self.tick(reply, error="UnknownContainerStatus")
            self.assertEqual(self.journal.read_bytes(), pending)
        self.tick({"status_code": "PUBLISHED", "id": "42"}, error="ReconciliationRequired")
        self.tick(error="ReconciliationRequired")
        post = self.cli("ig", "history", "7", ".")[0]["posts"][0]
        self.assertEqual((post["phase"], post["container"], post["media"]), ("publishing", "42", ""))
        self.cli("ig", "resolve", "7", ".", str(DAY), ID, "--commit")
        self.assertEqual(self.tick()[0]["status"], "already_published")

    def test_reel_missing_response_ids(self):
        self.queue["items"] = [dict(self.queue["items"][1], cover_url="https://example.org/cover.jpg")]
        self.save_queue()
        self.tick({}, error="BadContainer")
        self.tick(error="ReconciliationRequired")
        self.cli("ig", "resolve", "7", ".", str(DAY), "not-published", "--commit")
        self.tick({"id": "42"})
        self.tick({"status_code": "FINISHED"}, {}, error="BadMedia")
        self.tick(error="ReconciliationRequired")
        self.assertNotIn("cover.jpg", self.journal.read_text())

    def test_tiktok_publish_and_learn(self):
        account = "acct_7-a"
        args = ("tt", "tick", account, "q.json", ".", "--commit")
        self.cli(*args, error="TikTokRequiresVideo")
        video = self.queue["items"][1]
        self.queue["items"] = [video, dict(video, key="unrelated", topic="other"),
                               dict(video, key="followup")]
        self.save_queue()
        self.assertEqual(self.cli("tt", "plan", account, "q.json", ".")[0]["next"], dict(video, image=None))
        created = {"code": 0, "data": {"share_id": "v_pub/abc+123="}}
        self.cli(*args, replies=[created])
        self.wire(0, "POST", "/tt/v1.3/business/video/publish/", body={
            "business_id": account, "video_url": video["reel"], "post_info": {"caption": video["caption"]}})
        for status, expected in [("PROCESSING_DOWNLOAD", "processing"),
                                 ("SEND_TO_USER_INBOX", "awaiting_creator"),
                                 ("PUBLISH_COMPLETE", "processing")]:
            reply = {"code": 0, "data": {"status": status}}
            self.assertEqual(self.cli(*args, replies=[reply])[0]["status"], expected)
            self.wire(0, "GET", "/tt/v1.3/business/publish/status/",
                      {"business_id": account, "publish_id": "v_pub/abc+123="})
        done = {"code": 0, "data": {"status": "PUBLISH_COMPLETE", "post_ids": [ID]}}
        self.assertEqual(self.cli(*args, replies=[done])[0]["status"], "published")
        self.assertEqual(self.cli(*args)[0]["status"], "already_published")
        row = {"item_id": "99", "likes": 2, "comments": 3}
        sample = {"code": 0, "data": {"videos": [row]}}
        self.cli(*args, day=DAY+1, replies=[sample], error="WrongVideo")
        row["item_id"] = ID
        result = self.cli(*args, day=DAY+1, replies=[sample, created])
        self.wire(0, "GET", "/tt/v1.3/business/video/list/",
                  {"business_id": account, "fields": '["item_id","likes","comments"]',
                   "filters": '{"video_ids":["' + ID + '"]}'})
        self.assertEqual(result[0]["state"]["posts"][-1]["key"], "followup")

    def test_tiktok_lost_publish_and_account_isolation(self):
        self.queue["items"] = self.queue["items"][1:2]
        self.save_queue()
        args = ("tt", "tick", "7", "q.json", ".", "--commit")
        self.cli(*args, replies=[None], error="error")
        self.cli(*args, error="ReconciliationRequired")
        self.assertFalse(self.journal.exists())
        self.assertEqual(self.cli("ig", "history", "7", ".")[0]["posts"], [])
        self.cli("tt", "resolve", "7", ".", str(DAY), ID, "--commit")
        self.assertEqual(self.cli("tt", "history", "7", ".")[0]["posts"][0]["media"], ID)
        self.cli("tt", "history", "../x", ".", error="InvalidBusinessId")

    def test_no_writes_when_invalid(self):
        self.queue["hour_utc"] = 2
        self.save_queue()
        self.assertEqual(self.tick()[0]["status"], "not_due")
        self.queue["items"].append(self.queue["items"][0])
        self.save_queue()
        self.tick(error="DuplicateKey")
        self.assertFalse(self.journal.exists())
        self.journal.write_text('{"account":"8","posts":[]}')
        self.tick(error="InvalidState")


if __name__ == "__main__":
    unittest.main(verbosity=2)
