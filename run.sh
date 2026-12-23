export GITHUB_WORKSPACE=$PWD GITHUB_SHA=$(git rev-parse HEAD) GITHUB_BASE_REF=develop
B=$HOME/pilot/benches/frappe-bench; D=hrms/payroll/doctype
rc=0; M=(3); SHARD=${M[$SHARD]}
if [ $SHARD = 2 ]; then
  pip install -q pre-commit semgrep; git fetch -q --depth 200 https://github.com/frappe/hrms.git develop
  F=$(git diff --name-only $(git merge-base HEAD FETCH_HEAD) HEAD); echo "$F"
  SKIP=no-commit-to-branch pre-commit run --files $F 2>&1 | tail -40 || rc=1
  git diff | gzip -9 | base64 -w 200 | sed 's/^/PATCH /'
  npm i --silent --no-save @commitlint/cli @commitlint/config-conventional >/dev/null 2>&1; npx commitlint --verbose --from HEAD~1 --to HEAD 2>&1 | tail -8 || rc=1
  git clone -q --depth 1 https://github.com/frappe/semgrep-rules.git /tmp/sr
  semgrep scan --error --config /tmp/sr/rules --config r/python.lang.correctness $F 2>&1 | tail -30 || echo "semgrep non-zero"
  exit $rc
fi
docker run -d --name db -e MARIADB_ROOT_PASSWORD=root -p 3306:3306 mariadb:11.8 >/dev/null
until docker exec db mariadb-admin ping -uroot -proot --silent >/dev/null 2>&1; do sleep 2; done
command -v mariadb >/dev/null || { sudo apt-get update -qq; sudo apt-get install -y -qq mariadb-client >/dev/null; }
echo "127.0.0.1 test_site" | sudo tee -a /etc/hosts >/dev/null
if [ $SHARD = 1 ]; then
  git fetch -q --depth 5 origin "$GITHUB_SHA"
  git checkout -q HEAD~1 -- $D/payroll_entry/payroll_entry.py
  git -c user.name=x -c user.email=x@x commit -qam old; export GITHUB_SHA=$(git rev-parse HEAD)
fi
git branch -f shard-run "$GITHUB_SHA"; export GITHUB_SHA=shard-run
export NODE_ENV=production RUNNER_TEMP=${RUNNER_TEMP:-/tmp}
bash .github/helper/install.sh > /tmp/i.log 2>&1 || { tail -60 /tmp/i.log | cut -c1-300; tail -30 $RUNNER_TEMP/pilot.log; exit 1; }
export PATH="$HOME/pilot/bin:$HOME/.local/bin:$PATH"
git -C $B/apps/hrms log --oneline -2
t() { pilot -b frappe-bench frappe --site test_site run-tests --lightmode --module $1 2>&1 | tail -${2:-40} | cut -c1-280; }
case $SHARD in
0) t hrms.payroll.doctype.payroll_entry.test_payroll_entry 50 || rc=1; t hrms.payroll.doctype.salary_withholding.test_salary_withholding 25 || rc=1;;
1) t hrms.payroll.doctype.payroll_entry.test_payroll_entry 4000 | grep -E '✖|^(FAIL|ERROR|Ran|OK|FAILED)|Error:|has_pending' | head -30 || true;;
3)
  t hrms.payroll.doctype.salary_withholding.test_salary_withholding 5
  cat > /tmp/seed.py <<'PY'
import frappe
frappe.init("test_site", sites_path="."); frappe.connect(); frappe.set_user("Administrator")
frappe.flags.mute_emails = True
frappe.in_test = True; frappe.flags.in_test = True
from hrms.payroll.doctype.payroll_entry.test_payroll_entry import TestPayrollEntry, make_payroll_entry_for_manual_submission
TestPayrollEntry("test_payroll_entry").setUp()
pe = make_payroll_entry_for_manual_submission(); frappe.db.commit()
slips = frappe.get_all("Salary Slip", {"payroll_entry": pe.name}, ["name", "employee"])
frappe.db.set_value("Employee", slips[0].employee, "status", "Inactive"); frappe.db.commit(); frappe.clear_cache()
pe = frappe.get_doc("Payroll Entry", pe.name); pe.submit_salary_slips()
frappe.db.set_value("Employee", slips[0].employee, "status", "Active")
frappe.db.set_single_value("System Settings", "setup_complete", 1)
frappe.db.sql("update `tabInstalled Application` set is_setup_complete=1")
frappe.db.commit(); frappe.clear_cache()
open("/tmp/pe", "w").write(pe.name)
PY
  cat > /tmp/state.py <<'PY'
import frappe
frappe.init("test_site", sites_path="."); frappe.connect()
n = open("/tmp/pe").read()
print("STATE", frappe.db.get_value("Payroll Entry", n, ["status", "salary_slips_submitted"]), frappe.get_all("Salary Slip", {"payroll_entry": n}, ["name", "docstatus", "journal_entry"], order_by="name"))
PY
  cat > /tmp/shot.py <<'PY'
import sys, base64
from playwright.sync_api import sync_playwright
name = open("/tmp/pe").read(); U = "http://test_site:8000"
def shot(p, tag):
    p.wait_for_timeout(4000)
    print(tag, "BUTTONS", [b.inner_text() for b in p.locator(".page-head button:visible").all() if b.inner_text().strip()], p.url)
    p.screenshot(path=f"/tmp/{tag}.jpg", type="jpeg", quality=70, clip=dict(x=0, y=0, width=1200, height=420))
    b = base64.b64encode(open(f"/tmp/{tag}.jpg", "rb").read()).decode()
    for i in range(0, len(b), 200): print(f"IMG {tag} {b[i:i+200]}")
with sync_playwright() as pw:
    p = pw.chromium.launch().new_page(viewport=dict(width=1200, height=800))
    r = p.request.post(U + "/api/method/login", form=dict(usr="Administrator", pwd="admin")); print("login", r.status)
    p.goto(f"{U}/desk/payroll-entry/{name}"); shot(p, sys.argv[1])
    if sys.argv[1] == "after":
        p.get_by_role("button", name="Submit Salary Slip").first.click(); p.wait_for_timeout(1000)
        shot(p, "dialog"); print("ALL", [b.inner_text() for b in p.locator("button:visible").all() if b.inner_text().strip()])
        p.get_by_role("button", name="Yes", exact=True).or_(p.get_by_role("button", name="Confirm", exact=True)).first.click(); p.wait_for_timeout(8000)
        p.reload(); shot(p, "done")
PY
  cd $B/sites; ../env/bin/python /tmp/seed.py 2>&1 | tail -80; ../env/bin/python /tmp/state.py
  pip install -q playwright; playwright install --with-deps chromium >/tmp/p.log 2>&1 || tail /tmp/p.log
  O=$(git -C $GITHUB_WORKSPACE show HEAD~1:$D/payroll_entry/payroll_entry.js 2>/dev/null || true)
  J=$B/apps/hrms/$D/payroll_entry/payroll_entry.js; cp $J /tmp/new.js
  [ -n "$O" ] && { printf '%s\n' "$O" > $J; pilot -b frappe-bench frappe --site test_site clear-cache; python /tmp/shot.py before || rc=1; cp /tmp/new.js $J; }
  pilot -b frappe-bench frappe --site test_site clear-cache; python /tmp/shot.py after || rc=1; ../env/bin/python /tmp/state.py
  tail -5 $RUNNER_TEMP/pilot.log | cut -c1-250;;
esac; exit $rc
