#!/usr/bin/env bash
# ------------------------------------------------------------
# OWASP ZAP interactive scan
#   - asks for the running app URL
#   - runs ZAP (Docker) against it
#   - generates: full HTML report + HTML findings summary
#
# Usage:  chmod +x zap-scan.sh && ./zap-scan.sh
# Needs:  docker, python3
# Only scan apps you own or have written permission to test.
# ------------------------------------------------------------
set -uo pipefail

ZAP_IMAGE="${ZAP_IMAGE:-ghcr.io/zaproxy/zaproxy:stable}"

command -v docker  >/dev/null 2>&1 || { echo "ERROR: docker is not installed."; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "ERROR: python3 is not installed."; exit 1; }

# ---------- 1. Ask for URL ----------
read -rp "Enter the running app URL (e.g. https://myapp.example.com): " TARGET
[[ -z "$TARGET" ]] && { echo "ERROR: URL cannot be empty."; exit 1; }
[[ "$TARGET" =~ ^https?:// ]] || TARGET="http://$TARGET"

echo
echo "Scan type:"
echo "  1) Baseline  - passive scan, fast (~2-5 min), safe for most envs"
echo "  2) Full      - active attack scan, slow, can modify data (use on test/staging only)"
read -rp "Choose [1/2] (default 1): " CHOICE
CHOICE="${CHOICE:-1}"

if [[ "$CHOICE" == "2" ]]; then
  SCAN_CMD="zap-full-scan.py"
  read -rp "WARNING: active scan sends attack payloads. Continue? [y/N]: " OK
  [[ "$OK" =~ ^[Yy]$ ]] || { echo "Aborted."; exit 0; }
else
  SCAN_CMD="zap-baseline.py"
fi

# ---------- 2. Output dir ----------
STAMP="$(date +%Y%m%d-%H%M%S)"
HOST_SAFE="$(echo "$TARGET" | sed -E 's#https?://##; s#[^A-Za-z0-9._-]#_#g')"
OUT_DIR="$(pwd)/zap-reports/${HOST_SAFE}-${STAMP}"
mkdir -p "$OUT_DIR"
chmod 777 "$OUT_DIR"   # container's zap user must be able to write here

# ---------- 3. Handle localhost targets from inside Docker ----------
DOCKER_NET=()
SCAN_TARGET="$TARGET"
if [[ "$TARGET" =~ ^https?://(localhost|127\.0\.0\.1)(:|/|$) ]]; then
  if [[ "$(uname -s)" == "Linux" ]]; then
    DOCKER_NET=(--network host)
  else
    SCAN_TARGET="$(echo "$TARGET" | sed -E 's#(localhost|127\.0\.0\.1)#host.docker.internal#')"
  fi
fi

echo
echo ">> Target : $TARGET"
echo ">> Scan   : $SCAN_CMD"
echo ">> Output : $OUT_DIR"
echo ">> Running ZAP... (this can take a while)"
echo

# ---------- 4. Run ZAP ----------
# exit codes: 0 = clean, 1 = FAIL alerts, 2 = WARN alerts, 3 = error -> don't abort on 1/2
docker run --rm "${DOCKER_NET[@]}" \
  -v "$OUT_DIR:/zap/wrk:rw" \
  "$ZAP_IMAGE" "$SCAN_CMD" \
  -t "$SCAN_TARGET" \
  -r report.html \
  -J report.json \
  -w report.md \
  -I
ZAP_RC=$?

if [[ ! -f "$OUT_DIR/report.json" ]]; then
  echo "ERROR: ZAP did not produce a report (exit code $ZAP_RC). Check that the URL is reachable."
  exit 1
fi

# ---------- 5. Build HTML findings summary ----------
python3 - "$OUT_DIR" "$TARGET" "$SCAN_CMD" <<'PY'
import json, sys, html, datetime, collections

out_dir, target, scan = sys.argv[1], sys.argv[2], sys.argv[3]
data = json.load(open(f"{out_dir}/report.json"))

order = ["High", "Medium", "Low", "Informational"]
colors = {"High": "#d32f2f", "Medium": "#f57c00", "Low": "#fbc02d", "Informational": "#1976d2"}
alerts = []
for site in data.get("site", []):
    for a in site.get("alerts", []):
        risk = a.get("riskdesc", "").split(" ")[0] or "Informational"
        alerts.append({
            "risk": risk,
            "name": a.get("name", ""),
            "count": a.get("count", "0"),
            "cwe": a.get("cweid", ""),
            "desc": a.get("desc", ""),
            "solution": a.get("solution", ""),
            "uris": [i.get("uri", "") for i in a.get("instances", [])][:5],
        })

counts = collections.Counter(a["risk"] for a in alerts)
alerts.sort(key=lambda a: order.index(a["risk"]) if a["risk"] in order else 9)
zap_ver = data.get("@version", "")
now = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")

cards = "".join(
    f'<div class="card" style="border-top:5px solid {colors[r]}"><div class="num">{counts.get(r,0)}</div><div>{r}</div></div>'
    for r in order
)

rows = ""
for a in alerts:
    uris = "<br>".join(html.escape(u) for u in a["uris"]) or "-"
    rows += f"""
    <tr>
      <td><span class="badge" style="background:{colors.get(a['risk'],'#777')}">{html.escape(a['risk'])}</span></td>
      <td><b>{html.escape(a['name'])}</b><br><small>CWE-{html.escape(str(a['cwe']))}</small></td>
      <td>{html.escape(str(a['count']))}</td>
      <td class="small">{uris}</td>
      <td class="small">{a['solution']}</td>
    </tr>"""

page = f"""<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8">
<title>ZAP Findings Summary</title>
<style>
 body{{font-family:Segoe UI,Arial,sans-serif;margin:30px;background:#f5f6f8;color:#222}}
 h1{{margin-bottom:4px}} .meta{{color:#555;margin-bottom:24px}}
 .cards{{display:flex;gap:16px;margin-bottom:28px;flex-wrap:wrap}}
 .card{{background:#fff;padding:18px 28px;border-radius:8px;box-shadow:0 1px 4px #0002;text-align:center;min-width:130px}}
 .num{{font-size:34px;font-weight:700}}
 table{{border-collapse:collapse;width:100%;background:#fff;box-shadow:0 1px 4px #0002}}
 th,td{{padding:10px 12px;border-bottom:1px solid #e3e3e3;text-align:left;vertical-align:top}}
 th{{background:#263238;color:#fff}}
 .badge{{color:#fff;padding:3px 10px;border-radius:12px;font-size:12px;font-weight:600}}
 .small{{font-size:13px}} a{{color:#1565c0}}
</style></head><body>
<h1>OWASP ZAP - Findings Summary</h1>
<div class="meta">
  <b>Target:</b> {html.escape(target)} &nbsp;|&nbsp;
  <b>Scan:</b> {html.escape(scan)} &nbsp;|&nbsp;
  <b>ZAP:</b> {html.escape(zap_ver)} &nbsp;|&nbsp;
  <b>Date:</b> {now}<br>
  <b>Total alert types:</b> {len(alerts)} &nbsp;|&nbsp;
  <a href="report.html">Open full ZAP report</a>
</div>
<div class="cards">{cards}</div>
<table>
  <tr><th>Risk</th><th>Finding</th><th>Instances</th><th>Sample URLs</th><th>Recommended fix</th></tr>
  {rows or '<tr><td colspan="5">No alerts found.</td></tr>'}
</table>
</body></html>"""

open(f"{out_dir}/summary.html", "w").write(page)

print("\n========== FINDINGS SUMMARY ==========")
for r in order:
    print(f"  {r:<14}: {counts.get(r,0)}")
print("======================================")
PY

# ---------- 6. Done ----------
echo
echo "Done."
echo "  Full report : $OUT_DIR/report.html"
echo "  Summary     : $OUT_DIR/summary.html"

# Auto-open summary if possible
if   command -v xdg-open >/dev/null 2>&1; then xdg-open "$OUT_DIR/summary.html" >/dev/null 2>&1 &
elif command -v open     >/dev/null 2>&1; then open "$OUT_DIR/summary.html"
fi
