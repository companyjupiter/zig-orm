"""Build the public, self-contained guide and Zig API site in zig-out/site."""
import html
from pathlib import Path
import posixpath
import re
import subprocess
import tarfile
import shutil
from markdown.extensions.toc import TocExtension

import markdown

dest = Path("zig-out/site")
dest.mkdir(parents=True, exist_ok=True)
version = re.search(r'\.version = "([\d.]+)"', Path("build.zig.zon").read_text())[1]
repo = "https://github.com/companyjupiter/zig-orm"
subprocess.run(["zig", "build", "docs"], check=True)
shutil.copytree("zig-out/docs", dest / "api", dirs_exist_ok=True)
with tarfile.open(dest / "api/sources.tar") as sources:
    assert "orm/root.zig" in sources.getnames()
for file in ["index.html", "main.js", "main.wasm"]:
    assert (dest / "api" / file).stat().st_size > 0

pages = {"README.md": "index.html", "README.ko.md": "ko.html",
         "examples/board/README.md": "board.html"}
pages.update({p.as_posix(): p.stem + ".html" for p in sorted(Path("docs").glob("*.md"))})
titles = {src: Path(src).read_text().splitlines()[0].strip("# ") for src in pages}
titles.update({"README.md": "Get started", "README.ko.md": "시작하기",
               "examples/board/README.md": "REST example"})


def link(match):
    url = html.unescape(match[1])
    if url.startswith(("#", "https://", "http://", "mailto:")):
        return match[0]
    path, _, anchor = url.partition("#")
    key = posixpath.normpath(posixpath.join(posixpath.dirname(src), path))
    if key in pages:
        target = pages[key]
    else:
        if not Path(key).exists():
            raise ValueError((src, key))
        target = f"{repo}/tree/v{version}/{key}"
    return 'href="' + html.escape(target + ("#" + anchor if anchor else "")) + '"'


for src, filename in pages.items():
    text = Path(src).read_text()
    text = re.sub(r'<details>\s*<summary>.*?</summary>|</?details>', '', text, flags=re.S)
    body = markdown.markdown(text, extensions=["tables", "fenced_code", TocExtension(slugify=lambda value, sep: re.sub(r"[^\w -]", "", value.lower()).replace(" ", sep)), "sane_lists"])
    body = re.sub('href="([^"]+)"', link, body)
    nav = "".join(f'<a href="{file}" class="{"here" if key == src else ""}">{html.escape(titles[key])}</a>'
                  for key, file in pages.items())
    lang = "ko" if ".ko." in src else "en"
    (dest / filename).write_text(f"""<!doctype html>
<html lang="{lang}"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>{html.escape(titles[src])} · zig-orm</title><link rel="stylesheet" href="style.css">
<header><a href="index.html"><b>zig-orm</b> / v{version}</a><a href="api/">API reference ↗</a><a href="{repo}">GitHub ↗</a></header>
<div><nav aria-label="Guides">{nav}</nav><main>{body}</main></div></html>""")
(dest / "style.css").write_bytes(Path("tools/style.css").read_bytes())
print("Built", len(pages), "guides and Zig API reference")

for filename in pages.values():
    page = dest / filename
    for name, anchor in re.findall(r'href="([\w.-]*)#([^"]+)"', page.read_text()):
        target = dest / name if name else page
        if f'id="{anchor}"' not in target.read_text():
            raise ValueError((page, target, anchor))
