#!/usr/bin/env bash
# =============================================================================
# image-vuln-scan.sh
#
# Scans a container image with Syft (SBOM), Grype, Trivy, OSV-Scanner and
# govulncheck (Go reachability), then generates for every tool:
#   * an HTML report   * a JSON report   * a plain-text table report
# plus a consolidated, de-duplicated findings report (HTML / JSON / table)
# with an automatic priority (P1..P4) and remediation plan.
#
# Usage:
#   ./image-vuln-scan.sh                      # prompts for the image name
#   ./image-vuln-scan.sh <image> [out-dir]    # non-interactive
#
# Requirements : bash, python3 (>=3.8), syft, and grype and/or trivy
# Optional     : docker (pull, image metadata, OSV-Scanner, govulncheck),
#                osv-scanner, govulncheck (auto-installed if Go is present)
# Works on Linux, macOS and Windows Git Bash.
# =============================================================================
set -uo pipefail

# ---------------------------------------------------------------- helpers ---
if [[ -t 1 ]]; then B=$'\e[1m'; G=$'\e[32m'; Y=$'\e[33m'; RD=$'\e[31m'; C=$'\e[36m'; N=$'\e[0m'; else B= G= Y= RD= C= N=; fi
info() { echo "${C}==>${N} $*"; }
ok()   { echo "  ${G}✔${N} $*"; }
warn() { echo "  ${Y}!${N} $*"; }
fail() { echo "  ${RD}✘${N} $*"; }
die()  { echo "${RD}ERROR:${N} $*" >&2; exit 1; }

usage() { sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }
[[ "${1:-}" == "-h" || "${1:-}" == "--help" ]] && usage

find_tool() {   # prints the resolved path of a tool, searching PATH and Go bin dirs
  local t=$1 c
  for c in "$t" "$t.exe" "${GOBIN:-}/$t" "${GOPATH:-$HOME/go}/bin/$t" "${GOPATH:-$HOME/go}/bin/$t.exe" "$HOME/go/bin/$t" "$HOME/go/bin/$t.exe"; do
    [[ "$c" == /* || "$c" != */* ]] || continue
    if command -v "$c" >/dev/null 2>&1; then command -v "$c"; return 0; fi
  done
  return 1
}
ver() { "$@" 2>/dev/null | tr -d '\r' ; }

# ------------------------------------------------------------- input -------
IMAGE="${1:-}"
if [[ -z "$IMAGE" ]]; then
  read -rp "${B}Enter the container image to scan${N} (e.g. nginx:1.27 or public.ecr.aws/org/app:v1): " IMAGE
fi
IMAGE="$(printf '%s' "$IMAGE" | tr -d '[:space:]')"
[[ -n "$IMAGE" ]] || die "No image name given."
[[ "$IMAGE" == *:* || "$IMAGE" == *@* ]] || { IMAGE="$IMAGE:latest"; warn "No tag given, using $IMAGE"; }

SAFE_NAME="$(printf '%s' "$IMAGE" | sed -E 's#^[^/]+\.[^/]+/##; s#[/:@]+#_#g')"
TS="$(date +%Y%m%d-%H%M%S)"
OUT="${2:-$(pwd)/scan-reports/${SAFE_NAME}-${TS}}"
mkdir -p "$OUT"/{syft,grype,trivy,osv-scanner,govulncheck,metadata,.work} || die "Cannot create $OUT"
OUT="$(cd "$OUT" && pwd)"
cd "$OUT" || die "Cannot cd into $OUT"
LOG="metadata/scan.log"; : > "$LOG"
META="metadata/scan-info.txt"
{ echo "image=$IMAGE"; echo "scan_date=$(date '+%Y-%m-%d %H:%M')"; } > "$META"
skip() { echo "skipped_$1=$2" >> "$META"; warn "$1 skipped: $2"; }

echo
echo "${B}Container image vulnerability scan${N}"
echo "  Image  : $IMAGE"
echo "  Output : $OUT"
echo

# ---------------------------------------------------------- tool check -----
info "Checking tools"
PY=""
for c in python3 python py; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import sys; sys.exit(0 if sys.version_info >= (3,8) else 1)' >/dev/null 2>&1; then PY="$(command -v "$c")"; break; fi
done
[[ -n "$PY" ]] || die "Python 3.8+ is required (python3/python not found)."
ok "python      $("$PY" -c 'import platform; print(platform.python_version())')"

SYFT="$(find_tool syft)"        || SYFT=""
GRYPE="$(find_tool grype)"      || GRYPE=""
TRIVY="$(find_tool trivy)"      || TRIVY=""
OSV="$(find_tool osv-scanner)"  || OSV=""
GVC="$(find_tool govulncheck)"  || GVC=""
GO="$(find_tool go)"            || GO=""
DOCKER="$(find_tool docker)"    || DOCKER=""
[[ -n "$SYFT" ]] || die "syft is required (https://github.com/anchore/syft)."
[[ -n "$GRYPE" || -n "$TRIVY" ]] || die "At least one of grype or trivy is required."

HAVE_DOCKER=0
if [[ -n "$DOCKER" ]] && "$DOCKER" info >/dev/null 2>&1; then HAVE_DOCKER=1; fi

V=$(ver "$SYFT" version | awk '/^Version:/{print $2; exit}');            ok "syft        $V"; echo "tool_syft=$V" >> "$META"
if [[ -n "$GRYPE" ]]; then V=$(ver "$GRYPE" version | awk '/^Version:/{print $2; exit}'); ok "grype       $V"; echo "tool_grype=$V" >> "$META"; else warn "grype       not installed"; fi
if [[ -n "$TRIVY" ]]; then V=$(ver "$TRIVY" --version | awk '/^Version:/{print $2; exit}'); ok "trivy       $V"; echo "tool_trivy=$V" >> "$META"; else warn "trivy       not installed"; fi
if [[ -n "$OSV" ]]; then V=$(ver "$OSV" --version | awk '{print $NF; exit}'); ok "osv-scanner $V"; echo "tool_osv-scanner=$V" >> "$META"; else warn "osv-scanner not installed"; fi
if [[ $HAVE_DOCKER == 1 ]]; then ok "docker      $(ver "$DOCKER" version --format '{{.Server.Version}}')"; else warn "docker      not available (image will be pulled from the registry by each tool; OSV-Scanner and govulncheck need docker)"; fi

# ------------------------------------------------------- pull + metadata ---
if [[ $HAVE_DOCKER == 1 ]]; then
  info "Pulling image"
  REGISTRY="${IMAGE%%/*}"; [[ "$IMAGE" == */* && "$REGISTRY" == *.* ]] || REGISTRY="docker.io"
  if "$DOCKER" pull "$IMAGE" >>"$LOG" 2>&1; then ok "pulled $IMAGE"
  else
    ERRLINE="$(grep -iE 'error|denied|expired|not found|unauthorized' "$LOG" | tail -1)"
    warn "pull failed: ${ERRLINE:-unknown error}"
    # Stale/expired saved credentials (common with public.ecr.aws) block even public images.
    # Retry anonymously with an empty, temporary docker config - the user's real config is untouched.
    if true; then
      warn "retrying anonymously (ignoring saved credentials for $REGISTRY)"
      ANON_CFG="$(mktemp -d)"
      if DOCKER_CONFIG="$ANON_CFG" "$DOCKER" pull "$IMAGE" >>"$LOG" 2>&1; then
        PULLED_ANON=1; ok "pulled $IMAGE anonymously"
        warn "your saved login for $REGISTRY is stale - fix it with: docker logout $REGISTRY  (or docker login again)"
      fi
      rm -rf "$ANON_CFG"
    fi
    if ! "$DOCKER" image inspect "$IMAGE" >/dev/null 2>&1; then
      die "Could not pull $IMAGE: ${ERRLINE:-see $OUT/$LOG}
       - check the image name/tag exists
       - for a private registry run: docker login $REGISTRY   (ECR: aws ecr get-login-password | docker login --username AWS --password-stdin $REGISTRY)
       - if your saved login expired run: docker logout $REGISTRY"
    fi
    [[ "${PULLED_ANON:-0}" == 1 ]] || warn "using the local copy of $IMAGE (may be outdated)"
  fi
  "$DOCKER" image inspect "$IMAGE" > metadata/image-inspect.json 2>>"$LOG"
  "$DOCKER" history --no-trunc --format '{{.CreatedBy}}' "$IMAGE" > metadata/image-history.txt 2>>"$LOG"
  SRC="docker:$IMAGE"
else
  SRC="registry:$IMAGE"
fi

# ---------------------------------------------------------------- scans ----
info "Syft - generating SBOM"
if "$SYFT" "$SRC" -q -o json=syft/syft-sbom.json -o table=syft/syft-sbom-table.txt \
     -o cyclonedx-json=syft/syft-sbom-cyclonedx.json -o spdx-json=syft/syft-sbom-spdx.json >>"$LOG" 2>&1; then
  ok "$(grep -o '"type":"[^"]*","foundBy"' syft/syft-sbom.json 2>/dev/null | wc -l | tr -d ' ') packages catalogued"
else fail "syft failed (see $LOG)"; rm -f syft/syft-sbom.json; fi

if [[ -n "$GRYPE" ]]; then
  info "Grype - vulnerability scan"
  "$GRYPE" db update >>"$LOG" 2>&1 || warn "grype DB update failed, using cached DB"
  GIN="$SRC"; [[ -s syft/syft-sbom.json ]] && GIN="sbom:syft/syft-sbom.json"
  if "$GRYPE" "$GIN" -q -o json --file grype/grype-report.json >>"$LOG" 2>&1; then
    "$GRYPE" "$GIN" -q -o table --file grype/grype-report-table.txt >>"$LOG" 2>&1
    ok "done"
  else fail "grype failed (see $LOG)"; skip grype "scan failed"; fi
else skip grype "not installed"; fi

if [[ -n "$TRIVY" ]]; then
  info "Trivy - vulnerability, secret and misconfiguration scan"
  if "$TRIVY" image -q --timeout 20m --scanners vuln,secret,misconfig --image-config-scanners misconfig,secret \
       -f json -o trivy/trivy-report.json "$IMAGE" >>"$LOG" 2>&1; then
    "$TRIVY" image -q --timeout 20m --skip-db-update --scanners vuln,secret,misconfig --image-config-scanners misconfig,secret \
       -f table -o trivy/trivy-report-table.txt "$IMAGE" >>"$LOG" 2>&1
    ok "done"
  else fail "trivy failed (see $LOG)"; skip trivy "scan failed"; fi
else skip trivy "not installed"; fi

if [[ -n "$OSV" && $HAVE_DOCKER == 1 ]]; then
  info "OSV-Scanner - vulnerability scan"
  "$OSV" scan image --format json --output osv-scanner/osv-report.json "$IMAGE" >>"$LOG" 2>&1; rc=$?
  if [[ $rc -le 1 && -s osv-scanner/osv-report.json ]]; then   # exit 1 = vulnerabilities found
    "$OSV" scan image --format table --output osv-scanner/osv-report-table.txt "$IMAGE" >>"$LOG" 2>&1
    "$OSV" scan image --format html  --output osv-scanner/osv-report-native.html "$IMAGE" >>"$LOG" 2>&1
    ok "done"
  else fail "osv-scanner failed (exit $rc, see $LOG)"; rm -f osv-scanner/osv-report.json; skip osv-scanner "scan failed"; fi
elif [[ -z "$OSV" ]]; then skip osv-scanner "not installed"
else skip osv-scanner "docker not available"; fi

# ------------------------------------------------ generator (embedded) -----
GEN=".work/gen_reports.py"
cat > "$GEN" <<'PYEOF'
import json, sys, os, html, glob, re, datetime
from collections import Counter, defaultdict

SEV_ORDER = {"CRITICAL": 0, "HIGH": 1, "MEDIUM": 2, "LOW": 3, "UNKNOWN": 4}
def sevnorm(s):
    s = (s or "UNKNOWN").strip().upper()
    s = {"MODERATE": "MEDIUM", "NEGLIGIBLE": "LOW", "IMPORTANT": "HIGH", "MINOR": "LOW"}.get(s, s)
    return s if s in SEV_ORDER else "UNKNOWN"
def sev_from_score(x):
    try: x = float(x)
    except (TypeError, ValueError): return "UNKNOWN"
    return "CRITICAL" if x >= 9 else "HIGH" if x >= 7 else "MEDIUM" if x >= 4 else "LOW" if x > 0 else "UNKNOWN"
def sr(s): return SEV_ORDER.get(s, 9)
def e(s): return html.escape("" if s is None else str(s))
def vkey(v):
    return [(0, int(t)) if t.isdigit() else (1, t) for t in re.findall(r"\d+|[A-Za-z]+", (v or "").strip().lstrip("vV"))]
def nv(v):  # normalise version strings so v1.2.3 / go1.2.3 / 1.2.3 de-duplicate
    return re.sub(r"^(v|go)(?=\d)", "", (v or "").strip())
def split_fix(s):
    if isinstance(s, list): return [nv(x) for x in s if x]
    return [nv(x) for x in re.split(r"[,\s]+", s or "") if x.strip()]
GO_ECO = {"go-module", "gobinary", "gomod", "go"}

# --------------------------------------------- helper mode: list Go binaries
if len(sys.argv) == 3 and sys.argv[1] == "gobins":
    try:
        d = json.load(open(sys.argv[2], encoding="utf-8"))
    except Exception:
        sys.exit(0)
    paths = {l.get("path") for a in d.get("artifacts", []) if a.get("type") == "go-module" for l in a.get("locations", [])}
    print("\n".join(sorted(p for p in paths if p)))
    sys.exit(0)

R = sys.argv[1]
def P(x): return os.path.join(R, x)
def has(x): return os.path.isfile(P(x)) and os.path.getsize(P(x)) > 0
def load(x):
    if not has(x): return None
    try:
        with open(P(x), encoding="utf-8") as f: return json.load(f)
    except Exception as ex:
        print("warn: cannot parse %s: %s" % (x, ex), file=sys.stderr); return None
def write(x, s):
    with open(P(x), "w", encoding="utf-8", newline="\n") as f: f.write(s)

INFO = {}
if has("metadata/scan-info.txt"):
    for ln in open(P("metadata/scan-info.txt"), encoding="utf-8"):
        if "=" in ln:
            k, v = ln.rstrip("\r\n").split("=", 1); INFO[k] = v
IMAGE = INFO.get("image", "unknown")
NOW = INFO.get("scan_date") or datetime.datetime.now().strftime("%Y-%m-%d %H:%M")
SKIPPED = {k[8:]: v for k, v in INFO.items() if k.startswith("skipped_")}
insp = load("metadata/image-inspect.json") or [{}]
insp = insp[0] if isinstance(insp, list) and insp else {}
cfg = insp.get("Config") or {}
DIGEST = ((insp.get("RepoDigests") or [""])[0].split("@")[-1]) or insp.get("Id", "") or "n/a"
PLATFORM = ("%s/%s" % (insp.get("Os"), insp.get("Architecture"))) if insp else "n/a"
USER = cfg.get("User") or ""
RUNS_ROOT = (USER.split(":")[0] in ("", "0", "root")) if insp else None
ENTRY = " ".join((cfg.get("Entrypoint") or []) + (cfg.get("Cmd") or []))
SIZE_MB = round((insp.get("Size") or 0) / 1e6, 1)

CSS = """
:root{--bg:#f7f8fa;--card:#fff;--fg:#1d2330;--muted:#5d6676;--line:#e2e5eb;--accent:#2f5bd3;--head:#eef1f6;
--crit:#b3261e;--crit-bg:#fde7e5;--high:#b45309;--high-bg:#fdf0dd;--med:#8a6d00;--med-bg:#fbf5d6;--low:#2b6a3d;--low-bg:#e3f3e7;--unk:#4b5563;--unk-bg:#eceef1}
@media (prefers-color-scheme:dark){:root:not([data-theme="light"]){--bg:#12151b;--card:#1a1e26;--fg:#e6e9ef;--muted:#9aa3b2;--line:#2b313c;--accent:#7ea2ff;--head:#222833;
--crit:#ff8a80;--crit-bg:#3d1714;--high:#ffb366;--high-bg:#3a2611;--med:#f2d264;--med-bg:#353010;--low:#7fd49a;--low-bg:#15301e;--unk:#c3c9d3;--unk-bg:#2a2f38}}
:root[data-theme="dark"]{--bg:#12151b;--card:#1a1e26;--fg:#e6e9ef;--muted:#9aa3b2;--line:#2b313c;--accent:#7ea2ff;--head:#222833;
--crit:#ff8a80;--crit-bg:#3d1714;--high:#ffb366;--high-bg:#3a2611;--med:#f2d264;--med-bg:#353010;--low:#7fd49a;--low-bg:#15301e;--unk:#c3c9d3;--unk-bg:#2a2f38}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--fg);font:14px/1.5 system-ui,-apple-system,"Segoe UI",Roboto,sans-serif}
.wrap{max-width:1280px;margin:0 auto;padding:24px 16px 48px}
h1{font-size:22px;margin:0 0 4px}h2{font-size:17px;margin:28px 0 10px}
.meta{color:var(--muted);font-size:13px}.meta code{font-size:12px}
a{color:var(--accent)}code{font-family:ui-monospace,Consolas,monospace;font-size:12.5px;overflow-wrap:anywhere}
.cards{display:grid;grid-template-columns:repeat(auto-fit,minmax(130px,1fr));gap:10px;margin:16px 0}
.card{background:var(--card);border:1px solid var(--line);border-radius:8px;padding:12px 14px}
.card .n{font-size:24px;font-weight:650;font-variant-numeric:tabular-nums}.card .l{color:var(--muted);font-size:12px;text-transform:uppercase;letter-spacing:.04em}
.card.crit .n{color:var(--crit)}.card.high .n{color:var(--high)}.card.med .n{color:var(--med)}.card.low .n{color:var(--low)}
.panel{background:var(--card);border:1px solid var(--line);border-radius:8px;padding:14px 16px;margin:12px 0}
.tbl{overflow-x:auto;background:var(--card);border:1px solid var(--line);border-radius:8px}
table{border-collapse:collapse;width:100%;font-size:13px}th,td{text-align:left;padding:8px 10px;border-bottom:1px solid var(--line);vertical-align:top}
th{background:var(--head);font-weight:600;cursor:pointer;white-space:nowrap}tr:last-child td{border-bottom:0}
td.num{font-variant-numeric:tabular-nums;white-space:nowrap}
.sev{display:inline-block;padding:1px 8px;border-radius:10px;font-size:12px;font-weight:600;white-space:nowrap}
.sev-critical{color:var(--crit);background:var(--crit-bg)}.sev-high{color:var(--high);background:var(--high-bg)}.sev-medium{color:var(--med);background:var(--med-bg)}
.sev-low{color:var(--low);background:var(--low-bg)}.sev-unknown{color:var(--unk);background:var(--unk-bg)}
.yes{color:var(--crit);font-weight:600}.no{color:var(--muted)}
input.f{width:100%;max-width:360px;padding:7px 10px;border:1px solid var(--line);border-radius:6px;background:var(--card);color:var(--fg);margin:6px 0 10px}
nav{margin:10px 0 0;font-size:13px}nav a{margin-right:14px}
ul,ol{margin:6px 0;padding-left:20px}li{margin:3px 0}.small{font-size:12px;color:var(--muted)}
"""
JS = """
document.querySelectorAll('input.f').forEach(i=>i.addEventListener('input',()=>{const q=i.value.toLowerCase();
document.querySelectorAll('#'+i.dataset.t+' tbody tr').forEach(r=>r.style.display=r.textContent.toLowerCase().includes(q)?'':'none')}));
document.querySelectorAll('th').forEach(th=>th.addEventListener('click',()=>{const t=th.closest('table'),b=t.tBodies[0],c=[...th.parentNode.children].indexOf(th);
const asc=th.dataset.asc!=='1';th.dataset.asc=asc?'1':'0';const v=r=>{const x=r.children[c];return x?(x.dataset.s??x.textContent.trim()):''};
[...b.rows].sort((a,z)=>{const A=v(a),Z=v(z),nA=parseFloat(A),nZ=parseFloat(Z);const r=(!isNaN(nA)&&!isNaN(nZ))?nA-nZ:A.localeCompare(Z);return asc?r:-r}).forEach(r=>b.appendChild(r))}));
"""

GV_FILES = sorted(glob.glob(P("govulncheck/*.json")))
REPORTS = [("Syft", "syft/syft-sbom-report.html", has("syft/syft-sbom.json")),
           ("Grype", "grype/grype-report.html", has("grype/grype-report.json")),
           ("Trivy", "trivy/trivy-report.html", has("trivy/trivy-report.json")),
           ("OSV-Scanner", "osv-scanner/osv-report.html", has("osv-scanner/osv-report.json")),
           ("govulncheck", "govulncheck/govulncheck-report.html", bool(GV_FILES))]

def nav(root):
    pre = "" if root else "../"
    items = ['<a href="%sFINDINGS-SUMMARY.html">Consolidated findings</a>' % pre]
    items += ['<a href="%s%s">%s</a>' % (pre, path, name) for name, path, ok in REPORTS if ok]
    return "<nav>" + "".join(items) + "</nav>"

def page(title, sub, body, root=False):
    return ('<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">'
            '<title>%s</title><style>%s</style></head><body><div class="wrap"><h1>%s</h1>'
            '<div class="meta">Image <code>%s</code> &middot; digest <code>%s</code> &middot; %s &middot; scanned %s<br>%s</div>%s%s</div><script>%s</script></body></html>'
            % (e(title), CSS, e(title), e(IMAGE), e(DIGEST[:23] + ("…" if len(DIGEST) > 23 else "")), e(PLATFORM), e(NOW), sub, nav(root), body, JS))

def badge(s):
    s = sevnorm(s) if s else "UNKNOWN"
    return '<span class="sev sev-%s">%s</span>' % (s.lower(), s.title())

def sevcards(counter, extra=()):
    out = ['<div class="cards">']
    for k, cls in (("CRITICAL", "crit"), ("HIGH", "high"), ("MEDIUM", "med"), ("LOW", "low"), ("UNKNOWN", "")):
        out.append('<div class="card %s"><div class="n">%d</div><div class="l">%s</div></div>' % (cls, counter.get(k, 0), k.title()))
    for n, l in extra:
        out.append('<div class="card"><div class="n">%s</div><div class="l">%s</div></div>' % (e(n), e(l)))
    return "".join(out) + "</div>"

def table(tid, headers, rows, empty="No findings."):
    if not rows:
        return '<div class="panel">%s</div>' % e(empty)
    h = "".join("<th>%s</th>" % e(x) for x in headers)
    return ('<input class="f" data-t="%s" placeholder="Filter rows…"><div class="tbl"><table id="%s"><thead><tr>%s</tr></thead><tbody>%s</tbody></table></div>'
            % (tid, tid, h, "".join(rows)))

def txt_table(headers, rows):
    rows = [[str(c) for c in r] for r in rows]
    w = [max([len(h)] + [len(r[i]) for r in rows]) for i, h in enumerate(headers)]
    line = "+" + "+".join("-" * (x + 2) for x in w) + "+"
    fmt = lambda r: "| " + " | ".join(c.ljust(w[i]) for i, c in enumerate(r)) + " |"
    return "\n".join([line, fmt(headers), line] + [fmt(r) for r in rows] + [line])

def sevsort(items):
    return sorted(items, key=lambda x: (sr(x["sev"]), -(x.get("cvss") or 0), x["id"]))

# ===================================================================== SYFT
syft = load("syft/syft-sbom.json") or {}
arts = syft.get("artifacts", [])
types = Counter(a.get("type") for a in arts)
distro = syft.get("distro") or {}
OS_NAME = " ".join(x for x in [distro.get("prettyName"), distro.get("versionID") and "(%s)" % distro.get("versionID")] if x) or "none detected (scratch / static)"
if syft:
    rows = []
    for a in sorted(arts, key=lambda a: (a.get("type", ""), a.get("name", ""))):
        lic = ", ".join(l.get("value", "") for l in a.get("licenses", []) if not str(l.get("value", "")).startswith("sha256:")) or "—"
        locs = sorted({l.get("path", "") for l in a.get("locations", [])})
        rows.append("<tr><td><code>%s</code></td><td><code>%s</code></td><td>%s</td><td>%s</td><td><code>%s</code>%s</td><td class=\"small\">%s</td></tr>"
                    % (e(a.get("name")), e(a.get("version")), e(a.get("type")), e(lic), e(locs[0] if locs else ""),
                       (' <span class="small">+%d</span>' % (len(locs) - 1)) if len(locs) > 1 else "", e(a.get("purl", ""))))
    tc_cards = "".join('<div class="card"><div class="n">%d</div><div class="l">%s</div></div>' % (n, e(t)) for t, n in types.most_common(6))
    user_txt = ("<b>root</b> (no USER set)" if RUNS_ROOT else "UID/user <code>%s</code> (non-root)" % e(USER)) if RUNS_ROOT is not None else "unknown"
    body = ('<div class="cards"><div class="card"><div class="n">%d</div><div class="l">Packages</div></div>%s</div>'
            '<div class="panel"><b>Base OS:</b> %s<br><b>Runs as:</b> %s<br><b>Entrypoint/Cmd:</b> <code>%s</code><br><b>Image size:</b> %s MB</div>'
            '<h2>Software Bill of Materials</h2>%s'
            '<p class="small">Other formats: <code>syft-sbom.json</code> (Syft native), <code>syft-sbom-cyclonedx.json</code>, <code>syft-sbom-spdx.json</code>, <code>syft-sbom-table.txt</code>.</p>'
            % (len(arts), tc_cards, e(OS_NAME), user_txt, e(ENTRY or "n/a"), SIZE_MB or "n/a", table("t", ["Package", "Version", "Type", "License", "Location", "PURL"], rows)))
    write("syft/syft-sbom-report.html", page("Syft SBOM Report", "Syft %s &middot; software inventory (Syft does not report vulnerabilities itself)" % e(INFO.get("tool_syft", "")), body))

# ==================================================================== GRYPE
GR = []
grype = load("grype/grype-report.json")
if grype:
    for m in grype.get("matches", []):
        v, a = m.get("vulnerability", {}), m.get("artifact", {})
        rel = m.get("relatedVulnerabilities") or []
        cves = [r["id"] for r in rel if str(r.get("id", "")).startswith("CVE")]
        scores = {}
        for c in (v.get("cvss") or []) + [c for r in rel for c in (r.get("cvss") or [])]:
            s = (c.get("metrics") or {}).get("baseScore")
            if s: scores[c.get("source") or "grype"] = max(s, scores.get(c.get("source") or "grype", 0))
        ep = (v.get("epss") or [{}])[0]
        GR.append(dict(id=v.get("id"), cves=cves, pkg=a.get("name"), ver=a.get("version"), type=a.get("type"), sev=sevnorm(v.get("severity")),
                       cvss=max(scores.values()) if scores else None, scores=scores, epss=ep.get("epss"), pct=ep.get("percentile"),
                       kev=bool(v.get("knownExploited")), fix=split_fix((v.get("fix") or {}).get("versions")), fixstate=(v.get("fix") or {}).get("state", ""),
                       desc=v.get("description") or "", url=v.get("dataSource") or "",
                       loc=", ".join(sorted({l.get("path", "") for l in a.get("locations", [])}))))
    GR = sevsort(GR)
    gc = Counter(x["sev"] for x in GR)
    rows = []
    for x in GR:
        desc = x["desc"][:260] + ("…" if len(x["desc"]) > 260 else "")
        epss = "%.2f%% <span class=\"small\">(p%d)</span>" % ((x["epss"] or 0) * 100, int((x["pct"] or 0) * 100)) if x["epss"] is not None else "—"
        rows.append('<tr><td data-s="%d">%s</td><td><a href="%s">%s</a><br><span class="small">%s</span></td><td><code>%s</code></td><td>%s</td><td><code>%s</code></td>'
                    '<td><code>%s</code></td><td class="num">%s</td><td class="num" data-s="%s">%s</td><td>%s</td><td>%s</td></tr>'
                    % (sr(x["sev"]), badge(x["sev"]), e(x["url"]), e(x["id"]), e(", ".join(c for c in x["cves"] if c != x["id"])), e(x["pkg"]), e(x["type"]),
                       e(x["ver"]), e(", ".join(x["fix"]) or x["fixstate"] or "—"), e(x["cvss"] or "—"), x["epss"] or 0, epss,
                       '<span class="yes">Yes</span>' if x["kev"] else "No", e(desc)))
    fixable = sum(1 for x in GR if x["fix"]); kev = sum(x["kev"] for x in GR)
    maxep = max([x["epss"] or 0 for x in GR] or [0])
    body = sevcards(gc, [(len(GR), "Total"), (fixable, "Fixable"), (kev, "CISA KEV")]) + (
        '<div class="panel">Grype matched the image SBOM against its vulnerability database. It found <b>%d</b> matches in <b>%d</b> packages; '
        '<b>%d</b> have a fixed version, <b>%d</b> are on the CISA Known Exploited Vulnerabilities list, and the highest EPSS (probability of exploitation in 30 days) is <b>%.2f%%</b>.</div>'
        '<h2>Vulnerabilities</h2>%s' % (len(GR), len({x["pkg"] for x in GR}), fixable, kev, maxep * 100,
                                         table("t", ["Severity", "ID / CVE", "Package", "Type", "Installed", "Fixed in", "CVSS", "EPSS", "KEV", "Description"], rows)))
    db = ((grype.get("descriptor") or {}).get("db") or {}).get("status") or {}
    write("grype/grype-report.html", page("Grype Vulnerability Report", "Grype %s &middot; DB built %s" % (e(INFO.get("tool_grype", "")), e(db.get("built", ""))), body))

# ==================================================================== TRIVY
TV, SECRETS, MISCONF = [], [], []
trivy = load("trivy/trivy-report.json")
if trivy:
    for res in trivy.get("Results") or []:
        for v in res.get("Vulnerabilities") or []:
            scores = {k: (x.get("V3Score") or x.get("V40Score") or x.get("V2Score")) for k, x in (v.get("CVSS") or {}).items()}
            scores = {k: s for k, s in scores.items() if s}
            TV.append(dict(id=v.get("VulnerabilityID"), pkg=v.get("PkgName"), ver=v.get("InstalledVersion"), fix=split_fix(v.get("FixedVersion")),
                           sev=sevnorm(v.get("Severity")), src=v.get("SeveritySource") or "", scores=scores, cvss=max(scores.values()) if scores else None,
                           title=v.get("Title") or (v.get("Description") or "")[:200], url=v.get("PrimaryURL") or "", target=res.get("Target", ""),
                           type=res.get("Type", ""), status=v.get("Status", "")))
        for s in res.get("Secrets") or []:
            SECRETS.append(dict(target=res.get("Target", ""), rule=s.get("RuleID"), sev=sevnorm(s.get("Severity")), title=s.get("Title"), line=s.get("StartLine"), match=(s.get("Match") or "")[:120]))
        for m in res.get("Misconfigurations") or []:
            if m.get("Status") == "PASS": continue
            MISCONF.append(dict(target=res.get("Target", ""), id=m.get("AVDID") or m.get("ID"), sev=sevnorm(m.get("Severity")), title=m.get("Title"),
                                msg=m.get("Message"), fix=m.get("Resolution"), url=m.get("PrimaryURL") or ""))
    TV = sevsort(TV)
    tc = Counter(x["sev"] for x in TV)
    rows = ['<tr><td data-s="%d">%s</td><td><a href="%s">%s</a></td><td><code>%s</code></td><td><code>%s</code></td><td><code>%s</code></td><td>%s</td>'
            '<td class="small">%s</td><td class="small">%s</td><td><code>%s</code> <span class="small">%s</span></td><td>%s</td></tr>'
            % (sr(x["sev"]), badge(x["sev"]), e(x["url"]), e(x["id"]), e(x["pkg"]), e(x["ver"]), e(", ".join(x["fix"]) or "—"), e(x["status"]),
               e(", ".join("%s=%s" % kv for kv in x["scores"].items()) or "—"), e(x["src"] or "—"), e(x["target"].replace(IMAGE + " ", "")), e(x["type"]), e(x["title"]))
            for x in TV]
    srows = ['<tr><td data-s="%d">%s</td><td><code>%s</code></td><td>%s</td><td>%s</td><td class="num">%s</td><td><code>%s</code></td></tr>'
             % (sr(s["sev"]), badge(s["sev"]), e(s["target"]), e(s["rule"]), e(s["title"]), e(s["line"]), e(s["match"])) for s in SECRETS]
    mrows = ['<tr><td data-s="%d">%s</td><td><a href="%s">%s</a></td><td><code>%s</code></td><td>%s</td><td>%s</td><td>%s</td></tr>'
             % (sr(m["sev"]), badge(m["sev"]), e(m["url"]), e(m["id"]), e(m["target"]), e(m["title"]), e(m["msg"]), e(m["fix"])) for m in sorted(MISCONF, key=lambda m: sr(m["sev"]))]
    body = sevcards(tc, [(len(TV), "Total"), (len(SECRETS), "Secrets"), (len(MISCONF), "Misconfigs")]) + (
        '<div class="panel">Trivy ran the <b>vulnerability</b>, <b>secret</b> and <b>misconfiguration</b> scanners on the image filesystem and image config. '
        'It found <b>%d</b> vulnerabilities across <b>%d</b> targets, <b>%d</b> secrets and <b>%d</b> failed misconfiguration checks. '
        'Trivy takes severity from a preferred vendor (for example Red Hat or GHSA) shown in the <i>Severity source</i> column, so it can differ from Grype.</div>'
        '<h2>Vulnerabilities</h2>%s<h2>Secrets</h2>%s<h2>Misconfigurations</h2>%s'
        % (len(TV), len({x["target"] for x in TV}), len(SECRETS), len(MISCONF),
           table("t", ["Severity", "ID", "Package", "Installed", "Fixed in", "Status", "CVSS by source", "Severity source", "Target", "Title"], rows),
           table("s", ["Severity", "Target", "Rule", "Title", "Line", "Match (redacted by Trivy)"], srows, "No secrets found."),
           table("m", ["Severity", "ID", "Target", "Title", "Message", "Resolution"], mrows, "No misconfigurations found.")))
    write("trivy/trivy-report.html", page("Trivy Vulnerability Report", "Trivy %s &middot; scanners: vuln, secret, misconfig" % e(INFO.get("tool_trivy", "")), body))

# ============================================================== OSV-SCANNER
OS_ = []
osv = load("osv-scanner/osv-report.json")
if osv:
    for res in osv.get("results") or []:
        for pk in res.get("packages") or []:
            pkg = pk.get("package") or {}
            gmax = {}
            for g in pk.get("groups") or []:
                for i in g.get("ids") or []: gmax[i] = g.get("max_severity")
            for v in pk.get("vulnerabilities") or []:
                affs = v.get("affected") or []
                mine = [af for af in affs if (af.get("package") or {}).get("name") == pkg.get("name")] or affs
                fixed = sorted({ev["fixed"] for af in mine for rg in af.get("ranges") or [] for ev in rg.get("events") or [] if "fixed" in ev}, key=vkey)
                dbs = (v.get("database_specific") or {}).get("severity")
                try: score = float(gmax.get(v.get("id")))
                except (TypeError, ValueError): score = None
                sev = sevnorm(dbs) if isinstance(dbs, str) and sevnorm(dbs) != "UNKNOWN" else sev_from_score(score)
                OS_.append(dict(id=v.get("id"), aliases=(v.get("aliases") or []) + (v.get("upstream") or []), pkg=pkg.get("name"), ver=pkg.get("version"),
                                eco=pkg.get("ecosystem", ""), sev=sev, cvss=score, vec=", ".join(s.get("score", "") for s in v.get("severity") or []),
                                fix=fixed, summary=v.get("summary") or (v.get("details") or "")[:200]))
    OS_ = sevsort(OS_)
    oc = Counter(x["sev"] for x in OS_)
    rows = ['<tr><td data-s="%d">%s</td><td><a href="https://osv.dev/vulnerability/%s">%s</a></td><td class="small">%s</td><td><code>%s</code></td><td>%s</td>'
            '<td><code>%s</code></td><td><code>%s</code></td><td>%s</td><td class="small">%s</td></tr>'
            % (sr(x["sev"]), badge(x["sev"]), e(x["id"]), e(x["id"]), e(", ".join(a for a in x["aliases"] if not a.startswith("BIT-")) or "—"), e(x["pkg"]), e(x["eco"]),
               e(x["ver"]), e(", ".join(x["fix"][-3:]) or "—"), e(x["summary"]), e(x["vec"] or "—")) for x in OS_]
    body = sevcards(oc, [(len(OS_), "Total"), (len({x["pkg"] for x in OS_}), "Packages affected")]) + (
        '<div class="panel">OSV-Scanner (Google) matched the image packages against <a href="https://osv.dev">OSV.dev</a> and found <b>%d</b> advisories in <b>%d</b> packages. '
        'Severity comes from the advisory or its CVSS score; advisories without a score are shown as <i>Unknown</i>, so use Grype or Trivy for severity. '
        'OSV&#39;s own interactive report is saved as <a href="osv-report-native.html">osv-report-native.html</a>.</div><h2>Vulnerabilities</h2>%s'
        % (len(OS_), len({x["pkg"] for x in OS_}), table("t", ["Severity", "OSV ID", "Aliases", "Package", "Ecosystem", "Installed", "Fixed in", "Summary", "CVSS vector"], rows)))
    write("osv-scanner/osv-report.html", page("OSV-Scanner Vulnerability Report", "OSV-Scanner %s &middot; source: OSV.dev" % e(INFO.get("tool_osv-scanner", "")), body))

# ============================================================== GOVULNCHECK
GV, GV_CFG, GV_BINS = {}, {}, []
LEVEL = {"symbol": 0, "package": 1, "module": 2}
for fpath in GV_FILES:
    binname = os.path.basename(fpath)[len("govulncheck-"):-5] if os.path.basename(fpath).startswith("govulncheck-") else os.path.basename(fpath)[:-5]
    GV_BINS.append(binname)
    osvs = {}
    buf = open(fpath, encoding="utf-8").read(); dec = json.JSONDecoder(); i = 0
    while i < len(buf):
        while i < len(buf) and buf[i].isspace(): i += 1
        if i >= len(buf): break
        try: obj, i = dec.raw_decode(buf, i)
        except ValueError: break
        if "config" in obj: GV_CFG = obj["config"]
        elif "osv" in obj: osvs[obj["osv"]["id"]] = obj["osv"]
        elif "finding" in obj:
            fd = obj["finding"]; t0 = (fd.get("trace") or [{}])[0]; oid = fd.get("osv")
            o = osvs.get(oid, {})
            r = GV.setdefault(oid, dict(id=oid, aliases=[a for a in o.get("aliases", []) if a.startswith(("CVE", "GHSA"))], summary=o.get("summary", ""),
                                        module=t0.get("module"), ver=t0.get("version"), fix=fd.get("fixed_version", ""), level="module", symbols=set(), bins=set()))
            r["bins"].add(binname)
            lvl = "symbol" if t0.get("function") else ("package" if t0.get("package") else "module")
            if LEVEL[lvl] < LEVEL[r["level"]]: r["level"] = lvl
            if t0.get("function"):
                recv = (t0.get("receiver") or "").lstrip("*")
                r["symbols"].add((t0.get("package") or "").split("/")[-1] + "." + (recv + "." if recv else "") + t0["function"])
GVL = sorted(GV.values(), key=lambda x: (LEVEL[x["level"]], x["id"]))
REACH = {x["id"] for x in GVL if x["level"] == "symbol"}
if GV_FILES:
    rows = []
    for x in GVL:
        lab = '<span class="sev sev-high">Reachable</span>' if x["level"] == "symbol" else '<span class="sev sev-unknown">%s only</span>' % e(x["level"])
        syms = sorted(x["symbols"])
        rows.append('<tr><td data-s="%d">%s</td><td><a href="https://pkg.go.dev/vuln/%s">%s</a><br><span class="small">%s</span></td><td><code>%s</code></td><td><code>%s</code></td>'
                    '<td><code>%s</code></td><td>%s</td><td class="small">%s</td><td class="small">%d: %s%s</td></tr>'
                    % (LEVEL[x["level"]], lab, e(x["id"]), e(x["id"]), e(", ".join(x["aliases"])), e(x["module"]), e(x["ver"]), e(x["fix"] or "—"), e(x["summary"]),
                       e(", ".join(sorted(x["bins"]))), len(syms), e(", ".join(syms[:6])), " …" if len(syms) > 6 else ""))
    body = ('<div class="cards"><div class="card high"><div class="n">%d</div><div class="l">Reachable (symbol)</div></div>'
            '<div class="card"><div class="n">%d</div><div class="l">Module / package only</div></div><div class="card"><div class="n">%d</div><div class="l">Go binaries scanned</div></div></div>'
            '<div class="panel"><b>govulncheck</b> is the Go team&#39;s official scanner, run here in <b>binary mode</b> on the Go binaries extracted from the image: <code>%s</code>. '
            'It does not just match versions: it checks whether the <b>vulnerable functions are compiled into the binary</b> (reachable from <code>main</code>). '
            'That makes it the best signal for prioritising Go findings. A Go advisory that other scanners report but govulncheck does not is very likely unreachable. '
            'govulncheck does not report severity, and it does not cover OS packages.</div><h2>Findings</h2>%s'
            '<p class="small">DB %s (last modified %s) &middot; scan level %s &middot; mode %s</p>'
            % (len(REACH), len(GVL) - len(REACH), len(GV_BINS), e(", ".join(GV_BINS)),
               table("t", ["Reachability", "Go vuln ID", "Module", "Found", "Fixed in", "Summary", "Binary", "Vulnerable symbols in binary"], rows, "No known vulnerabilities in the Go binaries."),
               e(GV_CFG.get("db", "")), e(GV_CFG.get("db_last_modified", "")), e(GV_CFG.get("scan_level", "")), e(GV_CFG.get("scan_mode", ""))))
    write("govulncheck/govulncheck-report.html", page("govulncheck Reachability Report", "govulncheck %s &middot; Go vulnerability DB" % e(GV_CFG.get("scanner_version", "")), body))

# ============================================================= CONSOLIDATE
def key_of(ids):
    ids = [i for i in ids if i]
    for pre in ("CVE-", "GHSA-"):
        for i in ids:
            if i.startswith(pre): return i
    return ids[0] if ids else "UNKNOWN"
C = {}
def rec(k):
    return C.setdefault(k, dict(key=k, ids=set(), pkgs=set(), installed=set(), fixed=set(), eco=set(), summary="", sev={}, cvss={}, epss=None, kev=False, gv=None))
def setsev(r, tool, s):
    if tool not in r["sev"] or sr(s) < sr(r["sev"][tool]): r["sev"][tool] = s

for x in GR:
    r = rec(key_of(x["cves"] + [x["id"]])); r["ids"] |= set(x["cves"]) | {x["id"]}
    r["pkgs"].add(x["pkg"]); r["installed"].add(nv(x["ver"])); r["fixed"] |= set(x["fix"]); r["eco"].add(x["type"])
    setsev(r, "grype", x["sev"]); r["cvss"].update(x["scores"]); r["kev"] |= x["kev"]
    if x["epss"] is not None: r["epss"] = max(r["epss"] or 0, x["epss"])
    if not r["summary"]: r["summary"] = x["desc"].split(". ")[0][:200]
for x in TV:
    r = rec(x["id"]); r["ids"].add(x["id"]); r["pkgs"].add(x["pkg"]); r["installed"].add(nv(x["ver"])); r["fixed"] |= set(x["fix"]); r["eco"].add(x["type"])
    setsev(r, "trivy", x["sev"]); r["cvss"].update(x["scores"])
    if x["title"]: r["summary"] = x["title"][:200]
for x in OS_:
    r = rec(key_of(x["aliases"] + [x["id"]])); r["ids"] |= {x["id"]} | {a for a in x["aliases"] if not a.startswith("BIT-")}
    r["pkgs"].add(x["pkg"]); r["installed"].add(nv(x["ver"])); r["fixed"] |= set(x["fix"][-1:]); r["eco"].add(x["eco"])
    setsev(r, "osv", x["sev"])
    if x["cvss"]: r["cvss"]["osv"] = x["cvss"]
    if x["summary"]: r["summary"] = x["summary"][:200]
for x in GVL:
    r = rec(key_of(x["aliases"] + [x["id"]])); r["ids"].add(x["id"]); r["pkgs"].add(x["module"]); r["installed"].add(nv(x["ver"]))
    if x["fix"]: r["fixed"].add(nv(x["fix"]))
    r["eco"].add("go-module"); r["gv"] = x["level"]
    if not r["summary"]: r["summary"] = x["summary"]

TOOLS_RUN = [t for t, ok in (("grype", grype), ("trivy", trivy), ("osv", osv), ("govulncheck", GV_FILES)) if ok]
FIN = []
for k, r in C.items():
    known = [s for s in r["sev"].values() if s != "UNKNOWN"]
    maxcv = max([v for v in r["cvss"].values() if v] or [0]) or None
    # Grype/Trivy ratings are distro/vendor-aware -> they win; OSV rating / raw CVSS only as fallback
    primary = [r["sev"][t] for t in ("grype", "trivy") if r["sev"].get(t, "UNKNOWN") != "UNKNOWN"]
    cands = primary or known or ([sev_from_score(maxcv)] if maxcv else [])
    our = min(cands, key=sr) if cands else "UNKNOWN"
    is_go = any(str(x).lower() in GO_ECO for x in r["eco"])
    if is_go and GV_FILES:
        reach = {"symbol": "reachable", "package": "imported-only", "module": "module-only"}.get(r["gv"], "not-reported")
    else:
        reach = "n/a"
    prio = {"CRITICAL": 1, "HIGH": 2, "MEDIUM": 3, "LOW": 4, "UNKNOWN": 4}[our]
    why = []
    if our == "HIGH" and reach == "reachable": prio = 1; why.append("High severity and the vulnerable code is reachable, so it is raised to P1")
    if (r["epss"] or 0) >= 0.1 and prio > 1: prio -= 1; why.append("EPSS %.1f%% shows a real chance of exploitation, so priority is raised" % (r["epss"] * 100))
    if reach in ("not-reported", "module-only", "imported-only") and prio < 4: prio += 1; why.append("govulncheck did not find the vulnerable function in the binary, so priority is lowered")
    if r["kev"]: prio = 1; why.insert(0, "Listed in CISA KEV (actively exploited)")
    tool_s = ", ".join("%s=%s" % (t, s.title()) for t, s in sorted(r["sev"].items()))
    detail = ["Severity by tool: %s" % (tool_s or "none")]
    if len(set(known)) > 1: detail.append("tools disagree, so the highest rating is used")
    if maxcv: detail.append("highest CVSS %.1f" % maxcv)
    if r["epss"] is not None: detail.append("EPSS %.2f%%" % (r["epss"] * 100))
    if reach == "reachable": detail.append("govulncheck: vulnerable code is linked into the binary")
    fixed = sorted(r["fixed"], key=vkey)
    detail.append(("fix: upgrade to %s" % fixed[-1]) if fixed else "no fixed version published yet")
    FIN.append(dict(key=k, ids=sorted(i for i in r["ids"] if i != k), packages=sorted(p for p in r["pkgs"] if p), installed=sorted(v for v in r["installed"] if v),
                    fixed_in=fixed, summary=r["summary"], severity_by_tool={t: r["sev"].get(t, "not reported") for t in TOOLS_RUN if t != "govulncheck"},
                    govulncheck=reach if GV_FILES else "not run", cvss_by_source=r["cvss"], max_cvss=maxcv, epss=r["epss"], kev=r["kev"],
                    our_severity=our, priority="P%d" % prio, rationale="; ".join(why + detail) + "."))
FIN.sort(key=lambda f: (f["priority"], sr(f["our_severity"]), -(f["max_cvss"] or 0), f["key"]))
ourc = Counter(f["our_severity"] for f in FIN); prc = Counter(f["priority"] for f in FIN)

# remediation: group by package
OS_TYPES = {"deb", "rpm", "apk", "debian", "ubuntu", "alpine", "redhat", "centos", "rocky", "alma", "amazon", "wolfi", "chainguard", "photon", "suse", "oracle", "azurelinux", "mariner"}
grp = defaultdict(list)
for f in FIN:
    for p in f["packages"]: grp[p].append(f)
REMED = []
for p, fs in grp.items():
    fixes = sorted({v for f in fs for v in f["fixed_in"]}, key=vkey)
    best = min(f["priority"] for f in fs); worst = min((f["our_severity"] for f in fs), key=sr)
    inst = sorted({v for f in fs for v in f["installed"]})
    is_os = any(str(x).split(":")[0].lower() in OS_TYPES for f in fs for x in C[f["key"]]["eco"])
    if not fixes: action = "No fix published yet for <code>%s</code>: track upstream, or remove or replace the package" % e(p)
    elif p == "stdlib": action = "Rebuild the Go binaries with Go toolchain <b>&ge; %s</b>" % e(fixes[-1].lstrip("go"))
    elif is_os: action = "Update OS package <code>%s</code> to <b>&ge; %s</b> (rebuild on a patched base image or upgrade the package in the Dockerfile)" % (e(p), e(fixes[-1]))
    else: action = "Upgrade <code>%s</code> from %s to <b>&ge; %s</b>" % (e(p), e(", ".join(inst[:2])), e(fixes[-1]))
    REMED.append(dict(package=p, action=action, findings=len(fs), priority=best, worst=worst, target=fixes[-1] if fixes else None))
REMED.sort(key=lambda x: (x["priority"], sr(x["worst"]), -x["findings"]))

# ------------------------------------------------------------- outputs ----
summary = dict(image=IMAGE, digest=DIGEST, platform=PLATFORM, base_os=OS_NAME, user=USER or "root (not set)", runs_as_root=RUNS_ROOT,
               entrypoint=ENTRY, size_mb=SIZE_MB, scanned=NOW,
               tools=dict([(k[5:], v) for k, v in INFO.items() if k.startswith("tool_")] + ([("govulncheck", GV_CFG.get("scanner_version"))] if GV_CFG else [])),
               skipped_tools=SKIPPED, packages_in_sbom=len(arts),
               totals={"grype": dict(Counter(x["sev"] for x in GR)), "trivy": dict(Counter(x["sev"] for x in TV)), "osv-scanner": dict(Counter(x["sev"] for x in OS_)),
                       "govulncheck_reachable": len(REACH), "unique_findings": len(FIN), "by_our_severity": dict(ourc), "by_priority": dict(prc)},
               secrets_found=len(SECRETS), misconfigurations_found=len(MISCONF),
               remediation=[dict(r, action=re.sub("<[^>]+>", "", r["action"]).replace("&ge;", ">=")) for r in REMED], findings=FIN)
write("consolidated-findings.json", json.dumps(summary, indent=2, default=list))

tcols = [t for t in TOOLS_RUN if t != "govulncheck"]
hdr = ["Prio", "Our sev", "ID", "Package", "Installed", "Fixed in"] + [t.title() for t in tcols] + (["govulncheck"] if GV_FILES else [])
trows = [[f["priority"], f["our_severity"], f["key"], ",".join(f["packages"])[:40], ",".join(f["installed"])[:24], (f["fixed_in"][-1] if f["fixed_in"] else "-")]
         + [f["severity_by_tool"][t] for t in tcols] + ([f["govulncheck"]] if GV_FILES else []) for f in FIN]
write("consolidated-findings-table.txt", "Consolidated findings - %s\nScanned %s | unique findings: %d | %s\n\n%s\n\nRemediation\n%s\n"
      % (IMAGE, NOW, len(FIN), ", ".join("%s=%d" % (k, prc[k]) for k in sorted(prc)), txt_table(hdr, trows) if trows else "No vulnerabilities found.",
         "\n".join("  [P%s] %s (%d finding(s))" % (r["priority"][1:], re.sub("<[^>]+>", "", r["action"]).replace("&ge;", ">="), r["findings"]) for r in REMED) or "  nothing to do"))

def tcell(v):
    if v in (None, "not reported"): return '<td data-s="9"><span class="no">—</span></td>'
    return '<td data-s="%d">%s</td>' % (sr(v), badge(v))
def gcell(v):
    if v == "reachable": return '<td data-s="0"><span class="yes">✔ reachable</span></td>'
    if v == "n/a": return '<td data-s="8"><span class="no">n/a</span></td>'
    return '<td data-s="5"><span class="no">%s</span></td>' % e(v)
crow = []
for f in FIN:
    cv = ", ".join("%s=%s" % kv for kv in f["cvss_by_source"].items() if kv[1])
    crow.append('<tr><td data-s="%s"><b>%s</b></td><td data-s="%d">%s</td><td><b>%s</b><br><span class="small">%s</span><br>%s</td><td><code>%s</code><br><span class="small">%s &rarr; %s</span></td>%s%s<td class="small">%s</td><td class="small">%s</td></tr>'
                % (f["priority"], f["priority"], sr(f["our_severity"]), badge(f["our_severity"]), e(f["key"]), e(", ".join(f["ids"][:4])), e(f["summary"]), e(", ".join(f["packages"])),
                   e(", ".join(f["installed"][:2])), e(f["fixed_in"][-1] if f["fixed_in"] else "no fix"), "".join(tcell(f["severity_by_tool"][t]) for t in tcols),
                   gcell(f["govulncheck"]) if GV_FILES else "", e(cv or "—"), e(f["rationale"])))

# verdict
top = ourc and min(ourc, key=sr) or None
risk = top if top and top != "UNKNOWN" else ("LOW" if FIN else "NONE")
maxep = max([f["epss"] or 0 for f in FIN] or [0]); kevs = [f["key"] for f in FIN if f["kev"]]
fixable = sum(1 for f in FIN if f["fixed_in"])
pk_count = Counter(p for f in FIN for p in f["packages"]).most_common(1)
v = ["<li><b>Overall risk: %s.</b> %d unique vulnerabilities after de-duplication across tools (%s). %d of %d have a fix available.</li>"
     % (risk, len(FIN), ", ".join("%d %s" % (ourc[s], s.title()) for s in SEV_ORDER if ourc.get(s)) or "none", fixable, len(FIN))]
v.append("<li><b>Image hygiene:</b> base OS %s; runs as %s; %d secret(s) and %d misconfiguration(s) found by Trivy.</li>"
         % (e(OS_NAME), "<b>root</b> (consider adding a non-root USER)" if RUNS_ROOT else ("non-root user <code>%s</code>" % e(USER) if RUNS_ROOT is False else "unknown user"),
            len(SECRETS), len(MISCONF)))
p1 = [f for f in FIN if f["priority"] == "P1"][:6] or FIN[:3]
if p1:
    v.append("<li><b>Most critical:</b><ul>%s</ul></li>" % "".join(
        "<li><b>%s</b> (%s, %s) in <code>%s</code>: %s</li>" % (e(f["key"]), e(f["priority"]), e(f["our_severity"].title()), e(", ".join(f["packages"])), e(f["summary"])) for f in p1))
if pk_count:
    v.append("<li><b>Risk concentration:</b> <code>%s</code> accounts for %d of %d findings.</li>" % (e(pk_count[0][0]), pk_count[0][1], len(FIN)))
v.append("<li><b>Exploitation likelihood:</b> highest EPSS %.2f%%; %s</li>" % (maxep * 100, ("<span class=\"yes\">%d in CISA KEV: %s</span>" % (len(kevs), e(", ".join(kevs)))) if kevs else "none are in CISA KEV."))
if GV_FILES:
    nr = sum(1 for f in FIN if f["govulncheck"] in ("not-reported", "module-only", "imported-only"))
    v.append("<li><b>Go reachability:</b> govulncheck confirmed %d Go finding(s) as reachable; %d Go finding(s) were not confirmed and were lowered by one priority level.</li>" % (len(REACH), nr))

remed_html = "".join("<li>%s: fixes %d finding(s), highest %s. <b>[%s]</b></li>" % (r["action"], r["findings"], r["worst"].title(), r["priority"]) for r in REMED) or "<li>Nothing to remediate.</li>"

def cmp_row(name, role, result, note):
    return "<tr><td><b>%s</b></td><td>%s</td><td>%s</td><td>%s</td></tr>" % (name, role, result, note)
def cov(tool):
    return sum(1 for f in FIN if f["severity_by_tool"].get(tool, "not reported") != "not reported")
crows = []
if syft: crows.append(cmp_row("Syft " + e(INFO.get("tool_syft", "")), "SBOM", "%d packages (%s)" % (len(arts), e(", ".join("%d %s" % (n, t) for t, n in types.most_common(4)))),
                              "Package inventory (CycloneDX/SPDX). Grype uses it as input. Does not detect vulnerabilities by itself."))
dis = sum(1 for f in FIN if f["severity_by_tool"].get("grype") not in (None, "not reported") and f["severity_by_tool"].get("trivy") not in (None, "not reported")
          and f["severity_by_tool"]["grype"] != f["severity_by_tool"]["trivy"])
if grype: crows.append(cmp_row("Grype " + e(INFO.get("tool_grype", "")), "Vuln scanner", "%d matches; covers %d/%d unique findings" % (len(GR), cov("grype"), len(FIN)),
                               "Adds EPSS and CISA KEV context. Usually takes the highest (NVD-style) severity."))
if trivy: crows.append(cmp_row("Trivy " + e(INFO.get("tool_trivy", "")), "Vuln + secret + misconfig", "%d vulns; covers %d/%d; %d secrets; %d misconfigs" % (len(TV), cov("trivy"), len(FIN), len(SECRETS), len(MISCONF)),
                               "Broadest single tool. Severity comes from a preferred vendor (Red Hat, GHSA or the distro). Grype and Trivy disagree on severity for <b>%d</b> finding(s)." % dis))
if osv: crows.append(cmp_row("OSV-Scanner " + e(INFO.get("tool_osv-scanner", "")), "Vuln scanner", "%d advisories; covers %d/%d" % (len(OS_), cov("osv"), len(FIN)),
                             "Good alias mapping (GO, GHSA, CVE, DSA) and layer attribution. Severity is often missing, so it is weak for prioritisation."))
if GV_FILES: crows.append(cmp_row("govulncheck " + e(GV_CFG.get("scanner_version", "")), "Go reachability", "%d reachable of %d Go advisories in %d binaries" % (len(REACH), len(GVL), len(GV_BINS)),
                                  "Best signal for prioritising Go findings: it checks whether the vulnerable functions are in the binary. Go only, no severity."))
skipped_html = ("<p class=\"small\">Skipped: %s</p>" % e("; ".join("%s (%s)" % kv for kv in SKIPPED.items()))) if SKIPPED else ""

idx = []
for name, path, ok in REPORTS:
    if ok: idx.append('<li>%s: <a href="%s">HTML</a> &middot; JSON, table and other formats in <code>%s/</code></li>' % (name, path, path.split("/")[0]))
idx.append("<li>Consolidated: this page &middot; <code>consolidated-findings.json</code> &middot; <code>consolidated-findings-table.txt</code></li>")

head_cols = ["Priority", "Our severity", "Finding", "Package (installed → fixed)"] + [{"grype": "Grype", "trivy": "Trivy", "osv": "OSV-Scanner"}[t] for t in tcols] + (["govulncheck"] if GV_FILES else []) + ["CVSS by source", "Rationale"]
body = (sevcards(ourc, [(len(FIN), "Unique findings"), (prc.get("P1", 0), "P1 – fix now"), ("%d/%d" % (fixable, len(FIN)), "Fix available")])
        + "<h2>Verdict</h2><div class=\"panel\"><ul>%s</ul></div>" % "".join(v)
        + "<h2>Remediation plan</h2><div class=\"panel\"><ol>%s</ol></div>" % remed_html
        + "<h2>Cross-tool comparison</h2><p class=\"small\">One row per vulnerability, de-duplicated across CVE, GHSA, GO and distro advisory IDs. "
          "<b>Our severity</b> is the highest Grype/Trivy rating (these are distro- and vendor-aware). The OSV or raw CVSS rating is used only when neither has one. <b>Priority</b>: P1 = Critical, KEV-listed, or High and reachable; "
          "P2 = High; P3 = Medium; P4 = Low or Unknown. Priority goes up one level for EPSS &ge; 10%%, and down one level when govulncheck does not confirm a Go finding. Click a column header to sort.</p>"
        + table("c", head_cols, crow, "No vulnerabilities found by any tool.")
        + "<h2>How the tools compare</h2><div class=\"tbl\"><table><thead><tr><th>Tool</th><th>Role</th><th>Result</th><th>Notes</th></tr></thead><tbody>%s</tbody></table></div>%s" % ("".join(crows), skipped_html)
        + "<h2>Report index</h2><div class=\"panel\"><ul>%s</ul></div>" % "".join(idx))
write("FINDINGS-SUMMARY.html", page("Security Findings: " + IMAGE.split("/")[-1], "Consolidated from " + ", ".join(n for n, _, ok in REPORTS if ok), body, root=True))

print("RESULT unique=%d %s | priority %s | secrets=%d misconfigs=%d" % (len(FIN), " ".join("%s=%d" % (s, ourc[s]) for s in SEV_ORDER if ourc.get(s)),
      " ".join("%s=%d" % (k, prc[k]) for k in sorted(prc)), len(SECRETS), len(MISCONF)))
for f in FIN[:5]:
    print("TOP %s %-8s %-20s %s" % (f["priority"], f["our_severity"], f["key"], ", ".join(f["packages"])))
PYEOF

# ------------------------------------------------------------ govulncheck --
if [[ $HAVE_DOCKER == 1 && -s syft/syft-sbom.json ]]; then
  GOBINS=()
  while IFS= read -r line; do [[ -n "$line" ]] && GOBINS+=("$line"); done < <("$PY" -I "$GEN" gobins syft/syft-sbom.json | tr -d '\r')
  if [[ ${#GOBINS[@]} -eq 0 ]]; then
    skip govulncheck "no Go binaries in image"
  else
    if [[ -z "$GVC" && -n "$GO" ]]; then
      info "Installing govulncheck (go install golang.org/x/vuln/cmd/govulncheck@latest)"
      "$GO" install golang.org/x/vuln/cmd/govulncheck@latest >>"$LOG" 2>&1 && GVC="$(find_tool govulncheck)" || GVC=""
    fi
    if [[ -n "$GVC" ]]; then
      info "govulncheck - Go reachability scan of ${#GOBINS[@]} binary(ies)"
      CID="$(MSYS_NO_PATHCONV=1 "$DOCKER" create "$IMAGE" x 2>>"$LOG")"
      mkdir -p .work/bins
      : > govulncheck/govulncheck-report-table.txt
      for b in "${GOBINS[@]}"; do
        name="$(printf '%s' "$b" | sed 's#^/##; s#[/ ]#_#g')"
        if MSYS_NO_PATHCONV=1 "$DOCKER" cp "$CID:$b" ".work/bins/$name" >>"$LOG" 2>&1; then
          "$GVC" -mode binary -format json ".work/bins/$name" > "govulncheck/govulncheck-$name.json" 2>>"$LOG"
          { echo "################ $b ################"; "$GVC" -mode binary -show verbose ".work/bins/$name" 2>&1; echo; } >> govulncheck/govulncheck-report-table.txt
          ok "$b"
        else fail "could not extract $b"; fi
      done
      [[ -n "$CID" ]] && "$DOCKER" rm "$CID" >/dev/null 2>&1
    else skip govulncheck "not installed (and Go toolchain not found to install it)"; fi
  fi
elif [[ $HAVE_DOCKER == 0 ]]; then skip govulncheck "docker not available to extract binaries"
else skip govulncheck "no SBOM"; fi

# --------------------------------------------------------------- reports ---
info "Generating HTML / JSON / table reports"
GENOUT="$("$PY" -I "$GEN" . 2>>"$LOG")" || die "Report generation failed (see $OUT/$LOG)"
rm -rf .work
for d in syft grype trivy osv-scanner govulncheck; do rmdir "$d" 2>/dev/null; done   # drop empty tool folders

echo
echo "${B}Summary${N}"
echo "$GENOUT" | sed -E 's/^RESULT /  /; s/^TOP /  - /'
echo
echo "${B}Reports:${N} $OUT"
echo "  Start here: $OUT/FINDINGS-SUMMARY.html"
find . -type f ! -path './metadata/*' | sort | sed 's#^\./#    #'
