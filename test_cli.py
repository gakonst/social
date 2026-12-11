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
