import json, os, threading, time, urllib.request, urllib.error
R = os.environ["GITHUB_REPOSITORY"]; T = os.environ["GH_TOKEN"]; FIRST = int(os.environ["FIRST"]); TRIALS = int(os.environ["TRIALS"])
def call(method, path, body=None, raw=None, host="https://api.github.com"):
    data = raw if raw is not None else (json.dumps(body).encode() if body is not None else None)
    q = urllib.request.Request(host + "/repos/" + R + path, data=data, method=method,
        headers={"Authorization": "Bearer " + T, "Accept": "application/vnd.github+json", "Content-Type": "application/octet-stream" if raw is not None else "application/json"})
    try:
        with urllib.request.urlopen(q) as a:
            t = a.read(); return a.status, json.loads(t) if t else None
    except urllib.error.HTTPError as e: return e.code, None
worst = dict(create=0, asset_list=0, asset_id=0, publish_list=0, publish_tag=0, delete=0); inverted = 0; polls = 0; id404 = 0; back = 0
def until(test, limit=30):
    t = time.time()
    while time.time() - t < limit:
        if test(): return time.time() - t
    return limit
def listed(tag): return {r["id"]: r for r in call("GET", "/releases?per_page=30")[1] if r["tag_name"] == tag}
for n in range(FIRST, FIRST + TRIALS):
    tag = "three-hosts-proof-%d" % n; made = {}
    def create(k):
        s, r = call("POST", "/releases", dict(tag_name=tag, name=tag, draft=True)); made[r["id"]] = time.time()
        global id404
        if call("GET", "/releases/%d" % r["id"])[0] != 200: id404 += 1
    ts = [threading.Thread(target=create, args=(k,)) for k in range(3)]
    [t.start() for t in ts]; first = {}; start = time.time(); seen_before = set()
    while time.time() - start < 6:
        asked = time.time(); v = set(listed(tag)); polls += 1
        ids = sorted(made)
        for i in v: first.setdefault(i, asked)
        known = [i for i in ids]
        if v and any(i < max(v) and i not in v for i in known): inverted += 1; print(tag, "shown", sorted(v), "made", known, "at %.2f" % (asked - start))
        if seen_before - v: back += 1; print(tag, "went back", sorted(seen_before - v))
        seen_before |= v
    [t.join() for t in ts]
    for i in made: worst["create"] = max(worst["create"], first.get(i, 99) - made[i])
    keep, *rest = sorted(made)
    for i in rest: call("DELETE", "/releases/%d" % i)
    worst["delete"] = max(worst["delete"], until(lambda: not set(rest) & set(listed(tag))))
    call("POST", "/releases/%d/assets?name=a.txt&label=x" % keep, raw=b"hello", host="https://uploads.github.com")
    worst["asset_id"] = max(worst["asset_id"], until(lambda: call("GET", "/releases/%d" % keep)[1]["assets"]))
    worst["asset_list"] = max(worst["asset_list"], until(lambda: listed(tag).get(keep, {}).get("assets")))
    call("PATCH", "/releases/%d" % keep, dict(draft=False))
    worst["publish_tag"] = max(worst["publish_tag"], until(lambda: call("GET", "/releases/tags/" + tag)[0] == 200))
    worst["publish_list"] = max(worst["publish_list"], until(lambda: not listed(tag).get(keep, {"draft": True})["draft"]))
    call("DELETE", "/releases/%d" % keep); call("DELETE", "/git/refs/tags/" + tag)
print("polls", polls, "younger shown without older", inverted, "went back", back, "own id 404", id404)
print("worst seconds", json.dumps({k: round(v, 2) for k, v in worst.items()}))
