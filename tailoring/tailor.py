#!/usr/bin/env python3
"""Build, check and report OpenSCAP tailoring files from the YAML sources in tailoring/.

The YAML files in roles/ and hosts/ are the only source of truth. The tailoring XML and the
deviation reports are generated from them and are never edited by hand.

Commands (run from anywhere; paths are relative to this file's directory):
  tailor.py list                              targets (roles and hosts) and their data streams
  tailor.py datastreams                       data stream files needed for the ID check (for CI)
  tailor.py check [--ds-dir DIR]              schema, duplicates, review dates; with --ds-dir also
                                              that every rule/variable/profile exists in the content
  tailor.py report [--check]                  write reports/<target>.md; --check only compares
  tailor.py build TARGET... --out DIR [--ds-dir DIR] [--version V]
                                              write <target>-tailoring.xml and .sha256 into DIR
  tailor.py verify TARGET... --out DIR --ds-dir DIR
                                              load the built files with oscap (needs openscap-scanner)
                                              and confirm every rule selection takes effect
  tailor.py check-commits BASE HEAD           every commit in BASE..HEAD that changes roles/ or
                                              hosts/ must carry the required trailers

Options for check/build: --today YYYY-MM-DD (default: today, UTC), --warn-days N (default 30).
Needs: Python 3.9+, PyYAML (Rocky: python3-pyyaml, Ubuntu/Debian: python3-yaml), git for build
metadata and check-commits.
"""

import argparse
import datetime as dt
import hashlib
import os
import re
import subprocess
import sys
import xml.etree.ElementTree as ET
from pathlib import Path
from xml.sax.saxutils import escape, quoteattr

try:
    import yaml
except ImportError:
    sys.exit("tailor.py: PyYAML missing (dnf install python3-pyyaml / apt install python3-yaml)")

HERE = Path(__file__).resolve().parent
ROLES = HERE / "roles"
HOSTS = HERE / "hosts"
REPORTS = HERE / "reports"

NS = "org.ssgproject.content"           # SSG ID namespace
RULE_PREFIX = f"xccdf_{NS}_rule_"
VALUE_PREFIX = f"xccdf_{NS}_value_"
PROFILE_PREFIX = f"xccdf_{NS}_profile_"
XCCDF = "http://checklists.nist.gov/xccdf/1.2"
X = "{%s}" % XCCDF

ROLE_KEYS = {"role", "description", "os", "datastream", "check_datastream", "base_profile",
             "tailored_profile", "owners", "deviations"}
ROLE_REQUIRED = {"role", "description", "datastream", "base_profile", "tailored_profile",
                 "owners", "deviations"}
HOST_KEYS = {"host", "fqdn", "extends", "description", "deviations"}
HOST_REQUIRED = {"host", "fqdn", "extends", "deviations"}
DEV_KEYS = {"rule", "variable", "action", "value", "reason", "compensation", "ticket",
            "approved_by", "since", "review_by"}
DEV_REQUIRED = {"action", "reason", "compensation", "ticket", "approved_by", "since", "review_by"}
ACTIONS = {"unselect", "select", "set-value"}
ID_RE = re.compile(r"^[a-z0-9][a-z0-9_.-]*$")
NAME_RE = re.compile(r"^[a-z0-9][a-z0-9-]*$")
MAX_REVIEW_DAYS = 366                   # every deviation is re-approved at least once a year
COMMIT_PATHS = [":(top)tailoring/roles", ":(top)tailoring/hosts"]


class Problems:
    def __init__(self):
        self.errors, self.warnings = [], []

    def error(self, where, msg):
        if f"{where}: {msg}" not in self.errors:      # role entries are seen once per host too
            self.errors.append(f"{where}: {msg}")

    def warn(self, where, msg):
        if f"{where}: {msg}" not in self.warnings:
            self.warnings.append(f"{where}: {msg}")

    def emit(self):
        for w in self.warnings:
            print(f"WARNING {w}", file=sys.stderr)
        for e in self.errors:
            print(f"ERROR   {e}", file=sys.stderr)
        return 1 if self.errors else 0


# ---------------------------------------------------------------- loading and schema checks

def rel(path):
    return str(path.relative_to(HERE))


def as_date(value):
    if isinstance(value, dt.datetime):
        return value.date()
    if isinstance(value, dt.date):
        return value
    if isinstance(value, str):
        try:
            return dt.date.fromisoformat(value)
        except ValueError:
            return None
    return None


def load_yaml(path, probs):
    try:
        with open(path, encoding="utf-8") as fh:
            data = yaml.safe_load(fh)
    except (OSError, yaml.YAMLError) as exc:
        probs.error(rel(path), f"cannot read: {exc}")
        return None
    if not isinstance(data, dict):
        probs.error(rel(path), "top level must be a mapping")
        return None
    return data


def check_keys(where, data, allowed, required, probs):
    for k in sorted(set(data) - allowed):
        probs.error(where, f"unknown key '{k}'")
    for k in sorted(required - set(data)):
        probs.error(where, f"missing key '{k}'")


def check_deviation(where, dev, probs, today, warn_days):
    if not isinstance(dev, dict):
        probs.error(where, "deviation must be a mapping")
        return None
    check_keys(where, dev, DEV_KEYS, DEV_REQUIRED, probs)
    action = dev.get("action")
    if action not in ACTIONS:
        probs.error(where, f"action must be one of {sorted(ACTIONS)}, not {action!r}")
    if action == "set-value":
        ident, kind = dev.get("variable"), "variable"
        if "rule" in dev:
            probs.error(where, "set-value takes 'variable', not 'rule'")
        if "value" not in dev or dev.get("value") is None or isinstance(dev.get("value"), (dict, list)):
            probs.error(where, "set-value needs a scalar 'value' (quote it, e.g. \"600\")")
    else:
        ident, kind = dev.get("rule"), "rule"
        if "variable" in dev or "value" in dev:
            probs.error(where, f"{action} takes 'rule' only, not 'variable'/'value'")
    if not isinstance(ident, str) or not ID_RE.match(ident):
        probs.error(where, f"'{kind}' must be a short SSG ID without prefix, e.g. package_bind_removed")
        ident = None
    elif ident.startswith("xccdf_"):
        probs.error(where, f"use the short ID, not '{ident}'")
    for k in ("reason", "compensation", "ticket", "approved_by"):
        v = dev.get(k)
        if k in dev and (not isinstance(v, str) or not v.strip()):
            probs.error(where, f"'{k}' must be a non-empty text")
    since, review = as_date(dev.get("since")), as_date(dev.get("review_by"))
    if "since" in dev and since is None:
        probs.error(where, "'since' must be a date YYYY-MM-DD")
    if "review_by" in dev and review is None:
        probs.error(where, "'review_by' must be a date YYYY-MM-DD")
    if since and review:
        if review <= since:
            probs.error(where, "'review_by' must be after 'since'")
        elif (review - since).days > MAX_REVIEW_DAYS:
            probs.error(where, f"'review_by' is more than {MAX_REVIEW_DAYS} days after 'since'")
    if since and since > today:
        probs.error(where, f"'since' {since} lies in the future")
    if review:
        if review < today:
            probs.error(where, f"review overdue since {review}: re-approve (new review_by) or revoke")
        elif (review - today).days <= warn_days:
            probs.warn(where, f"review due on {review}")
    if ident is None:
        return None
    return {"kind": kind, "id": ident, "action": action, "value": dev.get("value"),
            "reason": dev.get("reason", ""), "compensation": dev.get("compensation", ""),
            "ticket": dev.get("ticket", ""), "approved_by": dev.get("approved_by", ""),
            "since": since, "review_by": review}


def load_all(probs, today, warn_days):
    """Returns {target name: target dict}. Hosts are merged with their role."""
    roles, hosts = {}, {}
    for path in sorted(ROLES.glob("*.y*ml")):
        data = load_yaml(path, probs)
        if data is None:
            continue
        where = rel(path)
        check_keys(where, data, ROLE_KEYS, ROLE_REQUIRED, probs)
        name = data.get("role")
        if not isinstance(name, str) or not NAME_RE.match(name) or path.stem != name:
            probs.error(where, f"'role' must be lower-case [a-z0-9-] and equal the file name '{path.stem}'")
            continue
        for k in ("base_profile", "tailored_profile"):
            v = data.get(k)
            if not isinstance(v, str) or not v.startswith(PROFILE_PREFIX):
                probs.error(where, f"'{k}' must be a full profile ID starting with {PROFILE_PREFIX}")
        for k in ("datastream", "check_datastream"):
            v = data.get(k)
            if k in data and (not isinstance(v, str) or not re.match(r"^ssg-[a-z0-9]+-ds\.xml$", v)):
                probs.error(where, f"'{k}' must be a file name like ssg-rhel9-ds.xml")
        owners = data.get("owners")
        if not isinstance(owners, list) or not owners or not all(isinstance(o, str) for o in owners):
            probs.error(where, "'owners' must be a non-empty list")
        roles[name] = {"data": data, "path": path, "devs": []}
        roles[name]["devs"] = load_devs(where, data, path, probs, today, warn_days)
    for path in sorted(HOSTS.glob("*.y*ml")):
        data = load_yaml(path, probs)
        if data is None:
            continue
        where = rel(path)
        check_keys(where, data, HOST_KEYS, HOST_REQUIRED, probs)
        name = data.get("host")
        if not isinstance(name, str) or not NAME_RE.match(name) or path.stem != name:
            probs.error(where, f"'host' must be the short host name and equal the file name '{path.stem}'")
            continue
        if name in roles:
            probs.error(where, f"host name '{name}' collides with a role of the same name")
            continue
        if data.get("extends") not in roles:
            probs.error(where, f"'extends' must name a role in roles/, not {data.get('extends')!r}")
            continue
        hosts[name] = {"data": data, "path": path,
                       "devs": load_devs(where, data, path, probs, today, warn_days)}

    targets = {}
    for name, r in roles.items():
        targets[name] = make_target(name, r, None, probs)
    for name, h in hosts.items():
        targets[name] = make_target(name, roles[h["data"]["extends"]], h, probs)
    return targets


def load_devs(where, data, path, probs, today, warn_days):
    devs = data.get("deviations")
    if devs is None:
        devs = []
    if not isinstance(devs, list):
        probs.error(where, "'deviations' must be a list (use [] for none)")
        return []
    out = []
    for i, dev in enumerate(devs, 1):
        label = dev.get("rule") or dev.get("variable") if isinstance(dev, dict) else None
        d = check_deviation(f"{where} deviation {i} ({label or '?'})", dev, probs, today, warn_days)
        if d:
            d["source"] = rel(path)
            out.append(d)
    return out


def make_target(name, role, host, probs):
    r = role["data"]
    devs = list(role["devs"]) + (list(host["devs"]) if host else [])
    seen = {}
    for d in devs:
        key = (d["kind"], d["id"])
        if key in seen:
            probs.error(d["source"], f"{d['kind']} '{d['id']}' already set in {seen[key]}")
        seen[key] = d["source"]
    sources = [rel(role["path"])] + ([rel(host["path"])] if host else [])
    return {
        "name": name, "role": r["role"], "fqdn": host["data"]["fqdn"] if host else None,
        "description": (host["data"].get("description") if host else None) or r.get("description", ""),
        "datastream": r.get("datastream"), "check_datastream": r.get("check_datastream") or r.get("datastream"),
        "base_profile": r.get("base_profile"), "tailored_profile": r.get("tailored_profile"),
        "owners": r.get("owners") or [], "devs": devs, "sources": sources,
    }


# ---------------------------------------------------------------- data stream checks

class Content:
    """Rules, values and profiles of one SSG data stream (parsed once)."""

    def __init__(self, path):
        self.rules, self.values, self.profiles = {}, {}, {}
        for _, el in ET.iterparse(path, events=("end",)):
            tag = el.tag
            if tag == X + "Rule":
                self.rules[el.get("id")] = el.get("selected", "true") == "true"
                el.clear()
            elif tag == X + "Value":
                self.values[el.get("id")] = [v.text or "" for v in el.findall(X + "value")]
                el.clear()
            elif tag == X + "Profile":
                sel = {s.get("idref"): s.get("selected") == "true" for s in el.findall(X + "select")}
                self.profiles[el.get("id")] = (el.get("extends"), sel)
                el.clear()

    def selected(self, profile, rule):
        seen = set()
        while profile and profile not in seen:
            seen.add(profile)
            ext, sel = self.profiles.get(profile, (None, {}))
            if rule in sel:
                return sel[rule]
            profile = ext
        return self.rules.get(rule, False)


def check_content(targets, ds_dir, probs):
    cache = {}
    for t in targets.values():
        ds = t["check_datastream"]
        path = Path(ds_dir) / ds
        where = f"{t['name']} ({ds})"
        if ds not in cache:
            if not path.is_file():
                probs.error(where, f"data stream not found in {ds_dir}")
                cache[ds] = None
            else:
                cache[ds] = Content(path)
        c = cache[ds]
        if c is None:
            continue
        if t["base_profile"] not in c.profiles:
            probs.error(where, f"base profile {t['base_profile']} not in the data stream")
            continue
        if t["tailored_profile"] in c.profiles:
            probs.error(where, f"tailored profile ID {t['tailored_profile']} clashes with a profile in the data stream")
        for d in t["devs"]:
            w = f"{d['source']} {d['kind']} {d['id']} ({ds})"
            if d["kind"] == "rule":
                full = RULE_PREFIX + d["id"]
                if full not in c.rules:
                    probs.error(w, "rule does not exist (renamed or removed in this SSG release?)")
                    continue
                on = c.selected(t["base_profile"], full)
                if d["action"] == "unselect" and not on:
                    probs.warn(w, "rule is not selected in the base profile; unselect has no effect")
                if d["action"] == "select" and on:
                    probs.warn(w, "rule is already selected in the base profile; select has no effect")
            else:
                full = VALUE_PREFIX + d["id"]
                if full not in c.values:
                    probs.error(w, "variable does not exist (renamed or removed in this SSG release?)")
                    continue
                opts = c.values[full]
                if opts and str(d["value"]) not in opts:
                    probs.warn(w, f"value {d['value']!r} is not one of the predefined values {opts}; check it is valid")


# ---------------------------------------------------------------- outputs

def git(*args):
    try:
        return subprocess.run(["git", "-C", str(HERE), *args], check=True, capture_output=True,
                              text=True).stdout.strip()
    except (OSError, subprocess.CalledProcessError):
        return ""


def build_time(target):
    if os.environ.get("SOURCE_DATE_EPOCH"):
        t = dt.datetime.fromtimestamp(int(os.environ["SOURCE_DATE_EPOCH"]), dt.timezone.utc)
        return t.strftime("%Y-%m-%dT%H:%M:%S")
    stamp = git("log", "-1", "--format=%ct", "--", *target["sources"])
    if stamp:
        return dt.datetime.fromtimestamp(int(stamp), dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S")
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S")


def comment(text):
    text = re.sub(r"\s+", " ", str(text)).replace("--", "- -").strip()
    return f"<!-- {text} -->"


def render_xml(t, version):
    commit = git("rev-parse", "--short=12", "HEAD") or "unknown"
    dirty = " (uncommitted changes)" if git("status", "--porcelain", "--", *t["sources"]) else ""
    title = f"{t['name']}: {t['description']}".strip()
    desc = (f"Tailoring {t['name']} version {version}, generated by tailoring/tailor.py from "
            f"{', '.join(t['sources'])} at commit {commit}{dirty}. Do not edit; change the YAML source.")
    lines = [
        '<?xml version="1.0" encoding="UTF-8"?>',
        comment(f"GENERATED by tailoring/tailor.py from {', '.join(t['sources'])}. Do not edit."),
        f'<xccdf-1.2:Tailoring xmlns:xccdf-1.2="{XCCDF}" id="xccdf_org.example_tailoring_{t["name"]}">',
        f'  <xccdf-1.2:benchmark href={quoteattr(t["datastream"])}/>',
        f'  <xccdf-1.2:version time="{build_time(t)}">{escape(version)}</xccdf-1.2:version>',
        f'  <xccdf-1.2:Profile id={quoteattr(t["tailored_profile"])} extends={quoteattr(t["base_profile"])}>',
        f'    <xccdf-1.2:title override="true">{escape(title)}</xccdf-1.2:title>',
        f'    <xccdf-1.2:description override="true">{escape(desc)}</xccdf-1.2:description>',
    ]
    for d in t["devs"]:
        lines.append("    " + comment(f"{d['ticket']} ({d['source']}, review by {d['review_by']}): {d['reason']}"))
        if d["kind"] == "rule":
            sel = "true" if d["action"] == "select" else "false"
            lines.append(f'    <xccdf-1.2:select idref="{RULE_PREFIX}{d["id"]}" selected="{sel}"/>')
        else:
            lines.append(f'    <xccdf-1.2:set-value idref="{VALUE_PREFIX}{d["id"]}">{escape(str(d["value"]))}</xccdf-1.2:set-value>')
    lines += ["  </xccdf-1.2:Profile>", "</xccdf-1.2:Tailoring>", ""]
    return "\n".join(lines)


def cell(text):
    return re.sub(r"\s+", " ", str(text)).replace("|", "\\|").strip()


def render_report(t):
    what = {"unselect": "not checked", "select": "checked in addition", "set-value": "value changed"}
    head = f"host `{t['fqdn']}`, role `{t['role']}`" if t["fqdn"] else f"role `{t['role']}`"
    out = [
        "<!-- GENERATED by tailoring/tailor.py report. Do not edit: change the YAML source and run"
        " `python3 tailoring/tailor.py report`. -->",
        f"# Tailoring deviations: {t['name']}",
        "",
        f"{t['description']} ({head}).",
        "",
        "| | |",
        "| --- | --- |",
        f"| Base profile | `{t['base_profile']}` |",
        f"| Tailored profile ID (for `TAILORED_PROFILE=`) | `{t['tailored_profile']}` |",
        f"| Data stream on the host | `{t['datastream']}` |",
        f"| Rule IDs checked against (CI) | `{t['check_datastream']}` |",
        f"| Owners | {cell(', '.join(t['owners']))} |",
        f"| Sources | {', '.join(f'[`{s}`](../{s})' for s in t['sources'])} |",
        "",
    ]
    if not t["devs"]:
        out += ["No deviations: the base profile applies unchanged.", ""]
        return "\n".join(out)
    out += [
        f"{len(t['devs'])} deviation(s). History of one entry: "
        "`git log -p --grep '<rule or variable ID>' -- tailoring/`.",
        "",
        "| Rule / variable | Effect | Reason | Compensating control | Ticket | Approved by | Since | Review by | Source |",
        "| --- | --- | --- | --- | --- | --- | --- | --- | --- |",
    ]
    for d in t["devs"]:
        effect = what[d["action"]] + (f": `{cell(d['value'])}`" if d["action"] == "set-value" else "")
        out.append(f"| `{d['id']}` | {effect} | {cell(d['reason'])} | {cell(d['compensation'])} | "
                   f"{cell(d['ticket'])} | {cell(d['approved_by'])} | {d['since']} | {d['review_by']} | "
                   f"`{d['source']}` |")
    out.append("")
    return "\n".join(out)


# ---------------------------------------------------------------- commands

def cmd_check(args, targets, probs):
    if args.ds_dir:
        check_content(targets, args.ds_dir, probs)
    rc = probs.emit()
    if rc == 0:
        n = sum(len(t["devs"]) for t in targets.values())
        scope = "schema, dates and content IDs" if args.ds_dir else "schema and dates (no --ds-dir: rule IDs not checked)"
        print(f"ok: {len(targets)} target(s), {n} deviation entries; checked {scope}")
    return rc


def cmd_report(args, targets, probs):
    if probs.emit():
        return 1
    want = {f"{name}.md": render_report(t) for name, t in sorted(targets.items())}
    have = {p.name for p in REPORTS.glob("*.md")} if REPORTS.is_dir() else set()
    if args.check:
        stale = sorted(n for n, text in want.items()
                       if not (REPORTS / n).is_file() or (REPORTS / n).read_text(encoding="utf-8") != text)
        extra = sorted(have - set(want) - {"README.md"})
        for n in stale:
            print(f"ERROR   reports/{n} is missing or out of date", file=sys.stderr)
        for n in extra:
            print(f"ERROR   reports/{n} has no source (delete it)", file=sys.stderr)
        if stale or extra:
            print("Run: python3 tailoring/tailor.py report   and commit the result.", file=sys.stderr)
            return 1
        print(f"ok: {len(want)} report(s) up to date")
        return 0
    REPORTS.mkdir(exist_ok=True)
    for n, text in want.items():
        (REPORTS / n).write_text(text, encoding="utf-8")
        print(f"wrote reports/{n}")
    for n in sorted(have - set(want) - {"README.md"}):
        (REPORTS / n).unlink()
        print(f"removed reports/{n} (no source)")
    return 0


def cmd_build(args, targets, probs):
    for name in args.targets:
        if name not in targets:
            probs.error(name, f"unknown target; known: {', '.join(sorted(targets))}")
    if args.ds_dir:
        check_content({n: targets[n] for n in args.targets if n in targets}, args.ds_dir, probs)
    if probs.emit():
        return 1
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    for name in args.targets:
        xml = render_xml(targets[name], args.version).encode("utf-8")
        f = out / f"{name}-tailoring.xml"
        f.write_bytes(xml)
        (out / f"{f.name}.sha256").write_text(f"{hashlib.sha256(xml).hexdigest()}  {f.name}\n")
        print(f"wrote {f} ({len(targets[name]['devs'])} deviations, version {args.version})")
    if not args.ds_dir:
        print("WARNING built without --ds-dir: rule IDs were not checked against the content", file=sys.stderr)
    return 0


def cmd_verify(args, targets, probs):
    """Let oscap load each built file against the content and confirm the selections took effect."""
    for name in args.targets:
        if name not in targets:
            probs.error(name, "unknown target")
    if probs.emit():
        return 1
    bad = 0
    for name in args.targets:
        t = targets[name]
        xml = Path(args.out) / f"{name}-tailoring.xml"
        ds = Path(args.ds_dir) / t["check_datastream"]
        res = Path(args.out) / f"{name}-verify-results.xml"
        for cmd in (["oscap", "xccdf", "validate", "--skip-schematron", str(xml)],
                    ["oscap", "xccdf", "eval", "--tailoring-file", str(xml), "--profile",
                     t["tailored_profile"], "--results", str(res), str(ds)]):
            # eval exits 2 when rules fail or are not applicable on this machine; only >2 is an error
            p = subprocess.run(cmd, capture_output=True, text=True)
            if p.returncode not in (0, 2) or (cmd[2] == "validate" and p.returncode):
                print(f"ERROR   {name}: {' '.join(cmd[:3])} failed:\n{p.stdout}{p.stderr}", file=sys.stderr)
                bad += 1
                break
        else:
            tr = next(ET.parse(res).getroot().iter(X + "TestResult"))
            got = {r.get("idref"): r.findtext(X + "result") for r in tr.findall(X + "rule-result")}
            res.unlink()
            before = bad
            for d in t["devs"]:
                if d["kind"] != "rule":
                    continue
                r = got.get(RULE_PREFIX + d["id"])
                ok = (r == "notselected") if d["action"] == "unselect" else (r not in (None, "notselected"))
                if not ok:
                    print(f"ERROR   {name}: {d['action']} {d['id']} has no effect in oscap (result {r})", file=sys.stderr)
                    bad += 1
            if bad == before:
                print(f"ok: {xml.name} loads in oscap and all {sum(d['kind'] == 'rule' for d in t['devs'])} rule selections take effect")
    return 1 if bad else 0


def cmd_list(_args, targets, probs):
    if probs.emit():
        return 1
    for name, t in sorted(targets.items()):
        kind = f"host {t['fqdn']}" if t["fqdn"] else "role"
        print(f"{name}\t{kind}\t{t['role']}\t{t['check_datastream']}\t{len(t['devs'])} deviations")
    return 0


def cmd_datastreams(_args, targets, probs):
    if probs.emit():
        return 1
    print("\n".join(sorted({t["check_datastream"] for t in targets.values()})))
    return 0


def cmd_check_commits(args):
    """Each non-merge commit touching roles/ or hosts/ needs Ticket: and Rule:/Variable: trailers."""
    top = git("rev-parse", "--show-toplevel")
    if not top:
        sys.exit("check-commits: not inside a git repository")
    commits = git("rev-list", "--no-merges", f"{args.base}..{args.head}", "--", *COMMIT_PATHS).split()
    bad = 0
    for c in commits:
        msg = git("log", "-1", "--format=%B", c)
        trailers = git("log", "-1", "--format=%(trailers:only,unfold)", c)
        keys = {line.split(":", 1)[0].strip().lower() for line in trailers.splitlines() if ":" in line}
        subject = msg.splitlines()[0] if msg else ""
        missing = []
        if "ticket" not in keys:
            missing.append("Ticket:")
        if not keys & {"rule", "variable"}:
            missing.append("Rule: or Variable:")
        if not re.match(r"^tailoring\([a-z0-9-]+\): ", subject):
            missing.append("subject 'tailoring(<role|host>): ...'")
        if missing:
            bad += 1
            print(f"ERROR   {c[:12]} {subject!r}: missing {', '.join(missing)}", file=sys.stderr)
    if bad:
        print("See tailoring/README.md, section 'Commit messages'.", file=sys.stderr)
        return 1
    print(f"ok: {len(commits)} tailoring commit(s) in {args.base}..{args.head} carry the required trailers")
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--today", help="reference date for review checks (YYYY-MM-DD)")
    ap.add_argument("--warn-days", type=int, default=30, help="warn this many days before review_by")
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("list")
    sub.add_parser("datastreams")
    p = sub.add_parser("check")
    p.add_argument("--ds-dir", help="directory with the unpacked ssg-*-ds.xml files")
    p = sub.add_parser("report")
    p.add_argument("--check", action="store_true", help="only compare, exit 1 if out of date")
    p = sub.add_parser("build")
    p.add_argument("targets", nargs="+", metavar="TARGET")
    p.add_argument("--out", required=True)
    p.add_argument("--ds-dir")
    p.add_argument("--version", default="dev", help="release version written into the file (e.g. 1.2.0)")
    p = sub.add_parser("verify")
    p.add_argument("targets", nargs="+", metavar="TARGET")
    p.add_argument("--out", required=True, help="directory the files were built into")
    p.add_argument("--ds-dir", required=True)
    p = sub.add_parser("check-commits")
    p.add_argument("base")
    p.add_argument("head")
    args = ap.parse_args()

    if args.cmd == "check-commits":
        return cmd_check_commits(args)
    today = dt.date.fromisoformat(args.today) if args.today else dt.datetime.now(dt.timezone.utc).date()
    probs = Problems()
    targets = load_all(probs, today, args.warn_days)
    if args.cmd == "report":
        # Reports must not depend on the date: overdue reviews are reported by 'check'.
        probs.errors = [e for e in probs.errors if "review overdue" not in e]
        probs.warnings = []
    return {"check": cmd_check, "report": cmd_report, "build": cmd_build, "list": cmd_list,
            "datastreams": cmd_datastreams, "verify": cmd_verify}[args.cmd](args, targets, probs)


if __name__ == "__main__":
    sys.exit(main())
