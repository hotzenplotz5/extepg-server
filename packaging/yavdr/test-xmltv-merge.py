"""Real REST ingress, SQL merge, real server callback, and VDR coexistence.
Synthetic DVB payload (not a tuner), isolated DB only."""
import concurrent.futures
import datetime
import json
import os
import re
import socket
import statistics
import subprocess
import time
import urllib.request
import xml.etree.ElementTree as ET

CH = "C-1-1051-10301"
BASE = "http://127.0.0.1:8080/extepg"
COMPAT = os.environ.get("EXTEPG_COMPAT") == "1"
def svdrp(command):
    with socket.create_connection(("127.0.0.1",6419),timeout=10) as sock:
        with sock.makefile("rb") as stream:
            assert stream.readline().startswith(b"220")
            sock.sendall((command+"\r\n").encode())
            lines=[]
            while True:
                line=stream.readline()
                assert line
                lines.append(line)
                if line[3:4]==b" ": break
            return b"".join(lines).decode(errors="replace")
def epg():
    return re.sub(r"(?m)^\d{3}[- ]","",svdrp("LSTE "+CH))
def http(path, data=None, headers=None, base=BASE):
    req=urllib.request.Request(base+path,data=data,headers=headers or {})
    with urllib.request.urlopen(req,timeout=15) as result:
        assert result.status==200, result.status
        return result.read()
def sql(statement):
    return subprocess.check_output(["runuser","-u","postgres","--","psql","-X","-qAt","-v","ON_ERROR_STOP=1","-d","extepg","-c","SET ROLE extepg; SET search_path TO extepg,public; "+statement],text=True).strip()
def eventually(check, timeout=40):
    until=time.monotonic()+timeout
    while time.monotonic()<until:
        if check(): return
        time.sleep(1)
    raise AssertionError("Timed out waiting for VDR callback: "+epg())
if COMPAT:
    plugins=svdrp("PLUG").lower()
    assert "tvscraper" in plugins and "epgsearch" in plugins, plugins
before=epg()
event=re.search(r"(?m)^E\s+100\s+(\d+)\s+(\d+)",before)
assert event, before
start,duration=map(int,event.groups())
vps=re.search(r"(?m)^V\s+(\d+)",before)
assert vps, before
vps=int(vps.group(1))
assert vps>0
payload=[dict(event_id=100,start_time=start,duration=duration,table_id=78,version=1,
              title="EXTEPG CI baseline",short_text="Fixture",description="Synthetic baseline event",
              parental_rating=0,vps=vps,aux="")]
http("/insertvdrepg",json.dumps(payload).encode(),{"X-ChannelId":CH,"Content-Type":"application/json"})
assert sql("SELECT count(*) FROM vdr_epg WHERE channel_id='"+CH+"' AND event_id=100 AND vps="+str(vps))=="1"
sql("INSERT INTO channel_mapping(ext_id,channel_id,channel_number,source,merge) VALUES ('fixture','"+CH+"',1,'ci-xmltv',1) ON CONFLICT DO NOTHING")
def xmltime(epoch):
    return datetime.datetime.fromtimestamp(epoch,datetime.timezone.utc).strftime("%Y%m%d%H%M%S +0000")
def feed(extra):
    tv=ET.Element("tv")
    ch=ET.SubElement(tv,"channel",id="fixture")
    ET.SubElement(ch,"display-name").text="EXTEPG CI"
    def programme(t,d,title,desc):
        p=ET.SubElement(tv,"programme",channel="fixture",start=xmltime(t),stop=xmltime(t+d))
        ET.SubElement(p,"title",lang="de").text=title
        ET.SubElement(p,"sub-title",lang="de").text="Fixture"
        ET.SubElement(p,"desc",lang="de").text=desc
        ET.SubElement(p,"episode-num",system="xmltv_ns").text="1.2."
    programme(start,duration,"EXTEPG CI baseline","XMLTV enriched fixture")
    if extra: programme(start+7200,1200,"EXTEPG CI XMLTV only","XMLTV additional fixture")
    http("/insertxmltvepg?src=ci-xmltv",ET.tostring(tv,encoding="utf-8"),{"Content-Type":"application/xml"})
def merge():
    # Deterministic invocation of upstream merge procedure; not a scheduler timing test.
    sql("CALL merge('"+CH+"')")
def collect(ids):
    http("/collectedepg?vdr=extepg-ci",json.dumps({CH:ids}).encode(),{"Content-Type":"application/json","Accept-Encoding":"gzip"})
feed(True)
merge()
assert sql("SELECT count(*) FROM epg_merge WHERE channel_id='"+CH+"' AND vdr_event_id=100 AND xmltv_event_id IS NOT NULL AND start_time="+str(start)+" AND season=2 AND episode=3")=="1"
assert sql("SELECT count(*) FROM epg_merge WHERE channel_id='"+CH+"' AND vdr_event_id=100 AND strpos(description, 'Staffel: 2' || chr(10) || 'Folge: 3' || chr(10)) > 0")=="1"
# A second unchanged merge must not rewrite the enriched row.
row = " FROM epg_merge WHERE channel_id='"+CH+"' AND vdr_event_id=100"
before_xmin = sql("SELECT xmin::text"+row)
merge()
assert sql("SELECT xmin::text"+row)==before_xmin, "Unchanged VDR event was rewritten"
xid=int(sql("SELECT xmltv_event_id FROM epg_merge WHERE channel_id='"+CH+"' AND vdr_event_id IS NULL AND title='EXTEPG CI XMLTV only'"))
assert xid>65535
# Server VPS time computation, not broadcast running-status behavior.
assert sql("SELECT start_time FROM timer_event_times((SELECT id FROM vdrs WHERE name='extepg-ci'),4,0,"+str(start)+","+str(start+duration)+","+str(vps)+")")==str(vps)
collect([100])
eventually(lambda:"EXTEPG CI XMLTV only" in epg())
after=epg()
assert after.count("EXTEPG CI XMLTV only")==1
assert re.search(r"(?m)^E\s+"+str(xid)+r"\s",after),after
assert re.search(r"(?m)^V\s+"+str(vps)+r"\s*$",after),after
collect([100,xid])
assert epg().count("EXTEPG CI XMLTV only")==1
feed(False)
merge()
assert sql("SELECT count(*) FROM epg_merge WHERE xmltv_event_id="+str(xid))=="0"
collect([100,xid])
eventually(lambda:"EXTEPG CI XMLTV only" not in epg())
assert "EXTEPG CI baseline" in epg()
assert re.search(r"(?m)^V\s+"+str(vps)+r"\s*$",epg())
assert sql("SELECT count(*) FROM timers")=="0"
# Concurrent end-to-end SVDRP and cache reload timings; no inference about
# scraper service/SQLite lock duration from these transport measurements.
def sample(i):
    t=time.monotonic()
    if i%2==0:
        assert "EXTEPG CI baseline" in epg()
        kind="svdrp"
    else:
        http("/trigger?name=epgcache",base="http://127.0.0.1:8090")
        kind="cache"
    return kind,round((time.monotonic()-t)*1000,3)
with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
    values=list(pool.map(sample,range(40)))
for kind in ("svdrp","cache"):
    ms=sorted(v for k,v in values if k==kind)
    print("EXTEPG_LATENCY", "coexist" if COMPAT else "baseline",kind,
          json.dumps(dict(n=len(ms),median_ms=statistics.median(ms),p95_ms=ms[18],max_ms=max(ms))))
print("EXTEPG.2b XMLTV ingress, event ID priority, season/episode, callback removal, existing VPS and timer computation passed; coexist="+str(COMPAT))
