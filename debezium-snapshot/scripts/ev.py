#!/usr/bin/env python3
"""Summarise a Debezium topic read by kafka-console-consumer (print.key=true, key.separator='|').
First line: R=<op=r events> DISTINCT=<distinct IDs among them> DUP=<IDs sent more than once> FIRST=<'first' snapshot markers>
Then one line per event for the IDs given as arguments, in topic order:  id=<ID> op=<r|c|u|d> status=<after.STATUS>"""
import collections, json, sys

want = {int(a) for a in sys.argv[1:]}
ids, firsts, rows = collections.Counter(), 0, []
for line in sys.stdin:
    if "|" not in line:
        continue
    k, v = line.rstrip("\n").split("|", 1)
    if not k.startswith("{") or v == "null":
        continue
    try:
        key, e = json.loads(k)["ID"], json.loads(v)
    except (ValueError, KeyError):
        continue
    if e["op"] == "r":
        ids[key] += 1
        firsts += (e.get("source") or {}).get("snapshot") in ("first", "first_in_data_collection")
    if key in want:
        rows.append("id=%s op=%s status=%s" % (key, e["op"], (e.get("after") or {}).get("STATUS")))
print("R=%d DISTINCT=%d DUP=%d FIRST=%d" % (sum(ids.values()), len(ids), sum(1 for n in ids.values() if n > 1), firsts))
print("\n".join(rows))
