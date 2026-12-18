# Erzeugt docs/database-er-diagram.dot aus dem Mermaid-Block in docs/database-er-diagram.md.
# Aufruf: python3 docs/tools/er-mermaid2dot.py <eingabe.md> <ausgabe.dot> [de|en]
#   python3 docs/tools/er-mermaid2dot.py docs/database-er-diagram.md docs/database-er-diagram.dot
#   python3 docs/tools/er-mermaid2dot.py docs/database-er-diagram_en.md docs/database-er-diagram_en.dot en

import re, sys, html
md = open(sys.argv[1]).read()
lang = sys.argv[3] if len(sys.argv) > 3 else "de"
T = {
    "de": {"title": "extepg – Datenbank-ER-Diagramm", "gen": "generiert aus",
           "groups": ["EPG-Quellen", "Zusammengeführtes EPG", "VDRs, Timer und Such-Timer", "Sonstiges"]},
    "en": {"title": "extepg – database ER diagram", "gen": "generated from",
           "groups": ["EPG sources", "Merged EPG", "VDRs, timers and search timers", "Other"]},
}[lang]
block = re.search(r"```mermaid\n(.*?)```", md, re.S).group(1)
tables, order, rels = {}, [], []
cur = None
for line in block.splitlines():
    s = line.strip()
    if m := re.match(r"(\w+) \{$", s):
        cur = m.group(1); tables[cur] = []; order.append(cur); continue
    if s == "}": cur = None; continue
    if cur and s:
        parts = s.split()
        tables[cur].append((parts[0], parts[1], parts[2] if len(parts) > 2 else ""))
    elif m := re.match(r'(\w+) (\S+) (\w+) : "(.*)"', s):
        rels.append((m.group(1), m.group(3), m.group(4)))

groups = [
  (T["groups"][0], "#e8f1fb", ["xmltv_channel", "xmltv_epg", "xmltv_epg_errors", "vdr_epg", "vdr_channels", "channel_mapping"]),
  (T["groups"][1], "#eaf6ec", ["eplists", "eplist_files", "epg_merge", "epg_merge_overlaps", "epg_merge_gaps", "categories", "epg_merge_pending"]),
  (T["groups"][2], "#fdf1e3", ["vdrs", "timers", "timer_duplicate_done", "searchtimer"]),
  (T["groups"][3], "#f2f2f2", ["status", "debug_grabber_xml"]),
]
assert sorted(sum((g[2] for g in groups), [])) == sorted(order), set(order) ^ set(sum((g[2] for g in groups), []))
typemap = {"text_array": "text[]", "int_array": "integer[]", "actor_array": "actor_type[]",
           "rating_array": "rating_type[]", "review_array": "review_type[]"}
fkcols = {}
out = ['digraph er {',
       '  graph [rankdir=TB, bgcolor="white", fontname="Helvetica", fontsize=16, nodesep=0.4, ranksep=0.8, pad=0.3,',
       f'         label="{T["title"]}\\n({T["gen"]} {sys.argv[1]})", labelloc=t];',
       '  node [shape=plaintext, fontname="Helvetica", fontsize=11];',
       '  edge [fontname="Helvetica", fontsize=10, color="#555555", fontcolor="#333333"];']
for i, (title, color, names) in enumerate(groups):
    out.append(f'  subgraph cluster_{i} {{ label="{title}"; style="rounded,filled"; fillcolor="{color}"; color="#bbbbbb";')
    for t in names:
        rows = [f'<tr><td colspan="3" bgcolor="#3b5b7a" align="left"><font color="white"><b>{t}</b></font></td></tr>']
        for typ, col, key in tables[t]:
            k = {"PK": "PK", "FK": "FK", "UK": "UK"}.get(key, "")
            name = f"<b>{col}</b>" if k == "PK" else (f"<u>{col}</u>" if k else col)
            rows.append(f'<tr><td align="left" port="{col}">{name}</td><td align="left"><font color="#666666">{html.escape(typemap.get(typ, typ))}</font></td><td align="left">{('<font color="#a0522d">' + k + '</font>') if k else ' '}</td></tr>')
        out.append(f'    {t} [label=<<table border="1" cellborder="0" cellspacing="0" cellpadding="3" bgcolor="white" color="#3b5b7a">{"".join(rows)}</table>>];')
    children = {b for _, b, _ in rels}
    top = [n for n in names if n not in children]
    out.append('    { rank=same; ' + '; '.join(top) + '; }')
    out.append('  }')
children = {b for _, b, _ in rels}
for (_, _, cur), (_, _, nxt) in zip(groups, groups[1:]):
    bottom = next((n for n in cur if n in children), cur[0])
    top = next(n for n in nxt if n not in children)
    out.append(f'  {bottom} -> {top} [style=invis];')
fk_target = {("xmltv_channel", "xmltv_epg"): "xmltv_channel_id", ("eplists", "epg_merge"): "eplist_id"}
for a, b, lab in rels:
    col = fk_target.get((a, b), "vdr_id")
    out.append(f'  {a} -> {b} [label="{lab}\\n({b}.{col})", style=dashed, dir=both, arrowhead=crowodot, arrowtail=teeodot];')
out.append('}')
open(sys.argv[2], "w").write("\n".join(out) + "\n")
print(len(order), "tables,", len(rels), "relations")
