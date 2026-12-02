#!/usr/bin/env python3
"""Adds the translated ASI/DLL mods to a Liberty Pro Max kit's recipe.json.

The Builder compiles and links what the kit's recipe.json lists. recomp_lift
writes a mod's code to generated/gen_<mod>_NNN.cpp, files the recipe does not
know; this adds them (compiled like the game's own translated code) and
src/asi_runtime.cpp (compiled like src/main.cpp), and links their objects
into the game. Units it adds are tagged, so running it again first takes out
what an earlier run added.

  asi_recipe.py --kit KIT                 adds src/asi_runtime.cpp, if present
  asi_recipe.py --kit KIT --generated DIR also adds DIR's new .cpp files
  asi_recipe.py --kit KIT --remove        only takes earlier additions out
"""

import argparse
import json
import os
import sys

TAG = "macIV-asi"


def clone(template, src, out):
    args = []
    for a in template["args"]:
        if a == template["out"]:
            a = out
        elif a == template["src"]:
            a = src
        args.append(a)
    return {"src": src, "out": out, "args": args, TAG: True}


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--kit", required=True)
    ap.add_argument("--generated", help="recomp_lift's --out folder (the Builder's @WORK@/generated)")
    ap.add_argument("--remove", action="store_true")
    args = ap.parse_args()

    path = os.path.join(args.kit, "recipe.json")
    with open(path) as f:
        recipe = json.load(f)
    added = {u["out"] for u in recipe["compile"] if u.get(TAG)}
    recipe["compile"] = [u for u in recipe["compile"] if not u.get(TAG)]
    recipe["link"] = [x for x in recipe["link"] if x not in added]

    new = []
    if not args.remove:
        units = recipe["compile"]
        known = {u["src"] for u in units}
        gen_tmpl = next((u for u in units if u["src"].startswith("@WORK@/generated/gen_")), None)
        main_tmpl = next((u for u in units if u["src"] == "@KIT@/src/main.cpp"), None)
        if gen_tmpl is None or main_tmpl is None or "-o" not in recipe["link"]:
            print("asi_recipe: %s is not a recipe this tool knows" % path, file=sys.stderr)
            return 1
        if args.generated:
            for name in sorted(os.listdir(args.generated)):
                src = "@WORK@/generated/" + name
                if (name.endswith(".cpp") and src not in known
                        and os.path.isfile(os.path.join(args.generated, name))):
                    new.append(clone(gen_tmpl, src, "@WORK@/obj/gtaiv_lifted.dir/generated/%s.o" % name))
        if os.path.isfile(os.path.join(args.kit, "src", "asi_runtime.cpp")):
            new.append(clone(main_tmpl, "@KIT@/src/asi_runtime.cpp", "@WORK@/obj/gtaiv.dir/src/asi_runtime.cpp.o"))
        recipe["compile"] += new
        at = recipe["link"].index("-o")
        recipe["link"][at:at] = [u["out"] for u in new]

    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(recipe, f, indent=1)
    os.replace(tmp, path)
    if added or new:
        print("asi_recipe: %d unit(s) for ASI mods in the recipe" % len(new))
    return 0


if __name__ == "__main__":
    sys.exit(main())
