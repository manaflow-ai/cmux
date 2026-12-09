# Simulates the base autofix's Swift settings export for this PR's text-only source changes:
# rewrites exactly the strings the PR changed in schemas/settings/source/*.json.
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
pairs = [
    ('"Harness Default"', '"Agent Default"', 2),
    ('"text" : "Bypass"', '"text" : "Full Access"', 1),
    ("Bypass runs every command without asking", "Full Access runs every command without asking", 1),
    ('"Model Picker Harness Placement"', '"Model Picker Agent Placement"', 1),
    ('"Model Picker Harness Order"', '"Model Picker Agent Order"', 1),
    ("The order of the harnesses in the model picker. Drag a harness in the picker to move it.",
     "The order of the agents in the model picker. Drag an agent in the picker to move it.", 1),
    ("List shows every harness and its models.", "List shows every agent and its models.", 1),
    ("Find harness chat folders automatically", "Find agent chat folders automatically", 1),
    ('"Reaction Classifier Harness"', '"Reaction Classifier Agent"', 1),
    ('"Harness Events Read by Origin"', '"Agent Events Read by Origin"', 1),
]
for old, new, n in pairs:
    c = s.count(old)
    if c != n:
        sys.exit("expected %d of %r, found %d" % (n, old, c))
    s = s.replace(old, new)
open(p, "w", encoding="utf-8").write(s)
print("settings-schema.json text updated")
