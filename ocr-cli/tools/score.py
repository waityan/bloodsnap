#!/usr/bin/env python3
"""Score batch TSV outputs against truth.tsv; compare two engines."""
import sys, os, difflib

def unescape(s):
    return s.replace("\\n", "\n").replace("\\t", "\t").replace("\\r", "\r").replace("\\\\", "\\")

def load_truth(path):
    truth = {}
    meta = {}
    for line in open(path, encoding="utf-8"):
        parts = line.rstrip("\n").split("\t")
        if len(parts) >= 2:
            truth[os.path.basename(parts[0])] = unescape(parts[1])
            meta[os.path.basename(parts[0])] = "\t".join(parts[2:])
    return truth, meta

def load_batch(path):
    rows = {}
    for line in open(path, encoding="utf-8"):
        parts = line.rstrip("\n").split("\t")
        if len(parts) >= 6:
            rows[os.path.basename(parts[0])] = {
                "status": int(parts[1]), "conf": int(parts[2]),
                "obs": int(parts[3]), "ms": int(parts[4]),
                "text": unescape("\t".join(parts[5:])),
            }
    return rows

def char_acc(got, want):
    if not want:
        return 1.0 if not got else 0.0
    return difflib.SequenceMatcher(None, got, want).ratio()

def report(name, rows, truth, prefix):
    keys = sorted(k for k in truth if k.startswith(prefix))
    hits = sum(1 for k in keys if rows.get(k, {}).get("text") == truth[k])
    nospace = sum(1 for k in keys
                  if "".join(rows.get(k, {}).get("text", "").split()) == "".join(truth[k].split()))
    acc = sum(char_acc(rows.get(k, {}).get("text", ""), truth[k]) for k in keys) / max(len(keys), 1)
    ms = sorted(rows[k]["ms"] for k in keys if k in rows)
    med = ms[len(ms) // 2] if ms else -1
    print(f"{name} {prefix}: exact {hits}/{len(keys)} = {hits/max(len(keys),1)*100:.1f}%  "
          f"nospace_exact {nospace}/{len(keys)} = {nospace/max(len(keys),1)*100:.1f}%  "
          f"char_acc {acc*100:.2f}%  median_ms {med}")
    for k in keys:
        got = rows.get(k, {}).get("text", "<missing>")
        if got != truth[k]:
            print(f"  MISS {k}: want={truth[k]!r} got={got!r}")
    return hits, len(keys)

if __name__ == "__main__":
    truth, meta = load_truth(sys.argv[1])
    engines = []
    for spec in sys.argv[2:]:
        name, path = spec.split("=", 1)
        engines.append((name, load_batch(path)))
    for name, rows in engines:
        report(name, rows, truth, "r")
        report(name, rows, truth, "l")
    if len(engines) == 2:
        (n1, a), (n2, b) = engines
        keys = sorted(truth)
        same = sum(1 for k in keys if a.get(k, {}).get("text") == b.get(k, {}).get("text"))
        print(f"engine agreement {n1} vs {n2}: {same}/{len(keys)} identical outputs")
        for k in keys:
            if a.get(k, {}).get("text") != b.get(k, {}).get("text"):
                print(f"  DIFF {k} ({meta.get(k,'')}): {n1}={a.get(k,{}).get('text')!r} {n2}={b.get(k,{}).get('text')!r}")
