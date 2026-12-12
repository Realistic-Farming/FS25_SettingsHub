# SettingsHub registry mutation battery: an unresolved remote sender must not be read as the local host
# (src/AdminControlRegistry.lua, invoke and _applyInvoke). Rows live in
# registry_unresolved_requester_test.lua.
#
# Each mutant runs the whole suite through `node run-tests.mjs`; KILLED* means killed only by a Lua
# error (a weak kill, treated as a failure). Anchors must match exactly once.
#
# Usage: python3 tools/test/mutate_registry_unresolved_requester.py --check | --list | --all | <id>
import hashlib, os, re, subprocess, sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
def p(rel): return os.path.join(ROOT, rel)
F = "src/AdminControlRegistry.lua"

GUARD = "    if userId == nil and not fromHost then\n"
NET_SET = "        self._hostCall = true\n        local ok, err = pcall(networkSync.requestAction"
NET_RESTORE = "        self._hostCall = prev\n        if not ok then error(err, 0) end\n    elseif"
SOLO_SET = "        self._hostCall = true\n        local ok, err = pcall(self._applyInvoke"
SOLO_RESTORE = "        self._hostCall = prev\n        if not ok then error(err, 0) end\n    end\nend\n"
NET_PREV = "        local prev = self._hostCall\n        self._hostCall = true\n        local ok, err = pcall(networkSync.requestAction"
HOSTBRANCH = "        return { isHost = true, isAdmin = true, farmId = nil }\n"

MUTATIONS = [
 ("M01-no-guard", F, [(GUARD, "    if false then\n", 1)],
  "an unresolved sender is read as the host again"),
 ("M02-refuse-all-nil", F, [(GUARD, "    if userId == nil then\n", 1)],
  "the host's own call is refused too"),
 ("M03-or-instead-of-and", F, [(GUARD, "    if userId == nil or not fromHost then\n", 1)],
  "every remote user is refused"),
 ("M04-guard-on-zero", F, [(GUARD, "    if userId == 0 and not fromHost then\n", 1)],
  "the guard tests the wrong sentinel"),
 ("M05-guard-on-other-flag", F, [(GUARD, "    if userId == nil and not self.actionBound then\n", 1)],
  "the guard reads a flag that is set once the action is bound"),
 ("M06-net-no-mark", F, [(NET_SET, "        self._hostCall = false\n        local ok, err = pcall(networkSync.requestAction", 1)],
  "the host's call through NetworkSync is not marked"),
 ("M07-solo-no-mark", F, [(SOLO_SET, "        self._hostCall = false\n        local ok, err = pcall(self._applyInvoke", 1)],
  "the host's call without NetworkSync is not marked"),
 ("M08-net-mark-stays", F, [(NET_RESTORE, "        self._hostCall = true\n        if not ok then error(err, 0) end\n    elseif", 1)],
  "the mark is left set after the host's call through NetworkSync"),
 ("M09-solo-mark-stays", F, [(SOLO_RESTORE, "        self._hostCall = true\n        if not ok then error(err, 0) end\n    end\nend\n", 1)],
  "the mark is left set after the host's call without NetworkSync"),
 ("M10-net-swallow-error", F, [(NET_RESTORE, "        self._hostCall = prev\n    elseif", 1)],
  "a failing send is swallowed"),
 ("M11-net-no-pcall", F, [(NET_SET + ", networkSync, AdminControlRegistry.ACTION_ID, args)\n",
                           "        self._hostCall = true\n        networkSync:requestAction(AdminControlRegistry.ACTION_ID, args)\n        local ok, err = true, nil\n", 1)],
  "no pcall around the host's send, so a raise leaves the mark set"),
 ("M12-prev-true", F, [(NET_PREV, "        local prev = true\n        self._hostCall = true\n        local ok, err = pcall(networkSync.requestAction", 1)],
  "the previous mark is taken as set, so it never clears"),
 ("M14-mark-not-taken-once", F, [("    self._hostCall = false\n    if userId == nil and not fromHost then\n", "    if userId == nil and not fromHost then\n", 1)],
  "the mark stays set while the control runs, so a nested unresolved request passes"),
 ("M15-from-host-always", F, [("    local fromHost = self._hostCall == true\n", "    local fromHost = true\n", 1)],
  "every request counts as the host's"),
 ("M13-host-denied", F, [(HOSTBRANCH, "        return { isHost = true, isAdmin = false, farmId = nil }\n", 1)],
  "the host loses admin rights in evaluate"),
]

def sha(b): return hashlib.sha256(b).hexdigest()
def read(rel):
    with open(p(rel), "rb") as f: return f.read()

def anchors(rel, edits):
    data = read(rel)
    return data, [(o.encode(), n.encode(), want, data.count(o.encode())) for o, n, want in edits]

def run_bench():
    r = subprocess.run(["node", "run-tests.mjs"], cwd=os.path.join(ROOT, "tools", "test"),
                       capture_output=True, text=True, encoding="utf-8", errors="replace")
    out = r.stdout + r.stderr
    strip = lambda l: re.sub(r"\x1b\[[0-9;]*m", "", l).strip()
    fails = [strip(l) for l in out.splitlines() if strip(l).startswith("FAIL ") or "Lua error" in l]
    return r.returncode, fails

def one(m):
    mid, rel, edits, why = m
    data, found = anchors(rel, edits)
    for i, (_, _, want, got) in enumerate(found):
        if got != want:
            print(f"{mid}: ANCHOR edit {i + 1} want {want}, found {got}; nothing changed"); return None
    before = sha(data)
    mutated = data
    for o, n, _, _ in found: mutated = mutated.replace(o, n)
    if mutated == data:
        print(f"{mid}: the edit changed nothing; not run"); return None
    try:
        with open(p(rel), "wb") as f: f.write(mutated)
        rc, fails = run_bench()
    finally:
        with open(p(rel), "wb") as f: f.write(data)
    if sha(read(rel)) != before:
        print(f"{mid}: RESTORE FAILED"); sys.exit(3)
    hard = [f for f in fails if "Lua error" not in f and not f.startswith("FAIL -")]
    verdict = "SURVIVED" if rc == 0 else ("KILLED" if hard else "KILLED*")
    print(f"{mid}: {verdict}  ({why})")
    for f in fails[:2]: print("    " + f[:200])
    return verdict

def main(argv):
    if not argv or argv[0] == "--list":
        for mid, rel, _, why in MUTATIONS: print(f"{mid:26s} {why}")
        return 0
    if argv[0] == "--check":
        bad = 0
        for mid, rel, edits, _ in MUTATIONS:
            _, found = anchors(rel, edits)
            for i, (_, _, want, got) in enumerate(found):
                if got != want: bad += 1; print(f"ANCHOR {mid} edit {i + 1}: want {want}, found {got}")
        print(f"{len(MUTATIONS)} mutants, {bad} bad anchor(s)")
        return 1 if bad else 0
    if argv[0] == "--all":
        res = [one(m) for m in MUTATIONS]
        print(f"killed {res.count('KILLED')} of {len(MUTATIONS)}; weak {res.count('KILLED*')}; survived {res.count('SURVIVED')}")
        return 0 if res.count("KILLED") == len(MUTATIONS) else 1
    picked = [m for m in MUTATIONS if m[0].startswith(argv[0])]
    if len(picked) != 1:
        print(f"'{argv[0]}' matches {len(picked)} mutants"); return 2
    return 0 if one(picked[0]) == "KILLED" else 1

if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
