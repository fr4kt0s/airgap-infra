#!/usr/bin/env python3
"""Check network device configurations backed up by Oxidized against a rule file.

Usage:
  check-configs.py --rules RULES.yaml --router-db ROUTER.db --configs DIR
                   [--checkmk FILE] [--today YYYY-MM-DD] [--quiet]

  --rules      YAML rule file (see rules/baseline.yaml.example for the schema)
  --router-db  Oxidized CSV source (name:ip:model[:group]); gives each node's model
  --configs    directory with one file per node, as exported from Oxidized's git output
               (files may sit in group subdirectories; the file name is the node name)
  --checkmk    also write Checkmk local check lines to FILE (written atomically)
  --today      date used for exception expiry (default: today, UTC)

Findings name the node, rule and line number but never print configuration text,
so secrets in the configuration do not end up in logs or monitoring.

Exit codes: 0 no unaccepted findings, 1 warnings only, 2 critical findings,
3 usage or input error.
Needs: Python 3.9+, PyYAML (Ubuntu/Debian: python3-yaml, Rocky: python3-pyyaml).
"""

import argparse
import datetime as dt
import os
import re
import sys
import tempfile
from pathlib import Path

try:
    import yaml
except ImportError:
    print("check-configs.py: PyYAML missing (apt install python3-yaml)", file=sys.stderr)
    sys.exit(3)

SEVERITIES = {"warn": 1, "crit": 2}
FLAGS = {"ignorecase": re.IGNORECASE, "dotall": re.DOTALL}
RULE_KEYS = {"id", "title", "models", "severity", "reason", "must_match", "must_not_match",
             "flags", "except"}
EXCEPT_KEYS = {"node", "reason", "ticket", "review_by"}


def fail(msg):
    print(f"check-configs.py: {msg}", file=sys.stderr)
    sys.exit(3)


def load_rules(path):
    try:
        data = yaml.safe_load(Path(path).read_text(encoding="utf-8"))
    except (OSError, yaml.YAMLError) as e:
        fail(f"cannot read rules {path}: {e}")
    rules = (data or {}).get("rules")
    if not isinstance(rules, list) or not rules:
        fail(f"{path}: no 'rules' list")
    seen = set()
    for r in rules:
        rid = r.get("id")
        if not rid or rid in seen:
            fail(f"{path}: missing or duplicate rule id {rid!r}")
        seen.add(rid)
        unknown = set(r) - RULE_KEYS
        if unknown:
            fail(f"{path}: rule {rid}: unknown keys {sorted(unknown)}")
        for key in ("title", "models", "severity", "reason"):
            if not r.get(key):
                fail(f"{path}: rule {rid}: '{key}' is required")
        if r["severity"] not in SEVERITIES:
            fail(f"{path}: rule {rid}: severity must be warn or crit")
        if not (r.get("must_match") or r.get("must_not_match")):
            fail(f"{path}: rule {rid}: needs must_match and/or must_not_match")
        flags = re.MULTILINE
        for f in r.get("flags", []):
            if f not in FLAGS:
                fail(f"{path}: rule {rid}: unknown flag {f!r}")
            flags |= FLAGS[f]
        try:
            r["_match"] = re.compile(r["must_match"], flags) if r.get("must_match") else None
            r["_not"] = re.compile(r["must_not_match"], flags) if r.get("must_not_match") else None
        except re.error as e:
            fail(f"{path}: rule {rid}: bad regex: {e}")
        for ex in r.get("except", []):
            if set(ex) - EXCEPT_KEYS or not all(ex.get(k) for k in EXCEPT_KEYS):
                fail(f"{path}: rule {rid}: each exception needs exactly {sorted(EXCEPT_KEYS)}")
            try:
                ex["_review_by"] = dt.date.fromisoformat(str(ex["review_by"]))
            except ValueError:
                fail(f"{path}: rule {rid}: review_by must be YYYY-MM-DD")
    return rules


def load_router_db(path):
    nodes = {}
    try:
        lines = Path(path).read_text(encoding="utf-8").splitlines()
    except OSError as e:
        fail(f"cannot read router.db {path}: {e}")
    for n, line in enumerate(lines, 1):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split(":")
        if len(parts) < 3:
            fail(f"{path}:{n}: expected name:ip:model[:group]")
        nodes[parts[0]] = parts[2]
    if not nodes:
        fail(f"{path}: no nodes")
    return nodes


def find_configs(directory):
    found = {}
    for p in Path(directory).rglob("*"):
        if p.is_file() and ".git" not in p.parts:
            found[p.name] = p
    return found


def line_of(text, pos):
    return text.count("\n", 0, pos) + 1


def check(rules, nodes, configs, today):
    findings, accepted, expired = [], [], []
    missing = sorted(n for n in nodes if n not in configs)
    for node, model in sorted(nodes.items()):
        path = configs.get(node)
        if path is None:
            continue
        text = path.read_text(encoding="utf-8", errors="replace")
        for r in rules:
            if model not in r["models"]:
                continue
            problems = []
            if r["_match"] and not r["_match"].search(text):
                problems.append("required setting not found")
            if r["_not"]:
                lines = sorted({line_of(text, m.start()) for m in r["_not"].finditer(text)})
                if lines:
                    problems.append("forbidden setting at line " + ", ".join(map(str, lines)))
            if not problems:
                continue
            item = (node, r, "; ".join(problems))
            ex = next((e for e in r.get("except", []) if e["node"] == node), None)
            if ex and ex["_review_by"] >= today:
                accepted.append(item + (ex,))
            else:
                if ex:
                    expired.append(item + (ex,))
                findings.append(item)
    return findings, accepted, expired, missing


def write_atomic(path, content):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.")
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(content)
    os.chmod(tmp, 0o644)
    os.replace(tmp, path)


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--rules", required=True)
    ap.add_argument("--router-db", required=True)
    ap.add_argument("--configs", required=True)
    ap.add_argument("--checkmk")
    ap.add_argument("--today")
    ap.add_argument("--quiet", action="store_true")
    a = ap.parse_args()

    today = dt.date.fromisoformat(a.today) if a.today else dt.datetime.now(dt.timezone.utc).date()
    rules = load_rules(a.rules)
    nodes = load_router_db(a.router_db)
    if not Path(a.configs).is_dir():
        fail(f"configs directory not found: {a.configs}")
    configs = find_configs(a.configs)
    findings, accepted, expired, missing = check(rules, nodes, configs, today)

    n_crit = sum(1 for _, r, _ in findings if r["severity"] == "crit")
    n_warn = len(findings) - n_crit
    if not a.quiet:
        for node, r, what in findings:
            print(f"{r['severity'].upper():4} {node} {r['id']}: {r['title']} ({what})")
        for node, r, what, ex in accepted:
            print(f"OK   {node} {r['id']}: accepted until {ex['review_by']} ({ex['ticket']})")
        for node, r, _, ex in expired:
            print(f"NOTE {node} {r['id']}: exception {ex['ticket']} expired on {ex['review_by']}")
        for node in missing:
            print(f"WARN {node}: no backed-up configuration found")
        print(f"nodes={len(nodes)} rules={len(rules)} crit={n_crit} warn={n_warn} "
              f"accepted={len(accepted)} missing={len(missing)}")

    if a.checkmk:
        state = 2 if n_crit else (1 if (n_warn or missing) else 0)
        failed = sorted({f"{node}:{r['id']}" for node, r, _ in findings})
        detail = ", ".join(failed[:10]) + (" …" if len(failed) > 10 else "")
        text = (f"{n_crit} critical, {n_warn} warning findings, {len(accepted)} accepted, "
                f"{len(missing)} nodes without backup")
        if detail:
            text += f" ({detail})"
        if missing:
            text += f"; missing: {', '.join(missing[:10])}"
        metrics = f"crit={n_crit}|warn={n_warn}|accepted={len(accepted)}|missing={len(missing)}"
        write_atomic(a.checkmk, f'{state} "Network config compliance" {metrics} {text}\n')

    sys.exit(2 if n_crit else (1 if (n_warn or missing) else 0))


if __name__ == "__main__":
    main()
