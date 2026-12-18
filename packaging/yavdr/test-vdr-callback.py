"""Exercise the actual VDR callback and check schedules via SVDRP."""
import gzip
import json
import socket
import time
import urllib.request
import urllib.error

CHANNEL = "C-1-1051-10301"
URL = "http://127.0.0.1:8090"
def svdrp(command):
    with socket.create_connection(("127.0.0.1", 6419), timeout=10) as sock:
        with sock.makefile("rb") as stream:
            assert stream.readline().startswith(b"220")
            sock.sendall((command+"\r\n").encode())
            lines = []
            while True:
                line = stream.readline()
                assert line, "SVDRP disconnected"
                lines.append(line)
                if line[3:4] == b" ":
                    break
            return b"".join(lines).decode(errors="replace")
def request(path, data=None, compressed=False):
    headers = {"Content-Type": "application/json"}
    if compressed:
        headers["Content-Encoding"] = "gzip"
    req = urllib.request.Request(URL+path, data=data, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=10) as res:
            return res.status
    except urllib.error.HTTPError as error:
        return error.code
assert "EXTEPG CI baseline" in svdrp("LSTE "+CHANNEL)
assert request("/trigger?name=invalid") == 404
assert request("/triggerpost?name=epgupdate", b"{bad") == 400
assert request("/triggerpost?name=epgupdate", b"broken gzip", True) == 400
assert request("/trigger?name=epgcache") == 200
event = dict(title="EXTEPG CI callback", short_text="Synthetic", description="Fixture only",
             start_time=int(time.time())+3600, duration=1200, aux="", parental_rating=0,
             event_id=0, xmltv_event_id=200)
data = dict(epg_new_xmltv={CHANNEL: [event]}, epg_unknown_xmltv={}, epg_xmltv_vdr={}, epg_new_vdr={})
def send(compressed=False):
    for _ in range(10):
        body = json.dumps(data).encode()
        status = request("/triggerpost?name=epgupdate", gzip.compress(body) if compressed else body, compressed)
        if status == 200:
            return
        assert status == 503, status
        time.sleep(1)
    raise AssertionError("VDR EPG callback remained busy")
send()
send(True)
out = svdrp("LSTE "+CHANNEL)
assert out.count("EXTEPG CI callback") == 1, out
assert "EXTEPG CI baseline" in out
data["epg_new_xmltv"] = {}
data["epg_unknown_xmltv"] = {CHANNEL: [200]}
send()
out = svdrp("LSTE "+CHANNEL)
assert "EXTEPG CI callback" not in out
assert "EXTEPG CI baseline" in out
print("Callback malformed/unknown, cache reload, add, duplicate and delete and gzip passed")
