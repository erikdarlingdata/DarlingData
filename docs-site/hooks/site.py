"""MkDocs hook: adds the repo's Markdown files as pages, builds the nav and rewrites repo links."""

import logging
import posixpath
import re
import subprocess
from pathlib import Path, PurePosixPath
from urllib.parse import quote, unquote

from markdown.extensions import toc
from mkdocs.structure.files import File

log = logging.getLogger("mkdocs.hooks.site")

ROOT = Path(__file__).resolve().parents[2]
GITHUB = "https://github.com/erikdarlingdata/DarlingData"
RAW = "https://raw.githubusercontent.com/erikdarlingdata/DarlingData/main"
IMAGES = (".png", ".jpg", ".jpeg", ".gif", ".svg", ".webp")
HOME = "README.md"
CONTRIBUTING = "CONTRIBUTING.md"
TITLES = {"CLAUDE.md": "T-SQL style guide"}

# The home page links each procedure to its own section: "- [sp_LogHunter](#log-hunter)".
PROCEDURE = re.compile(r"^ *- \[(?P<name>[^\]]+)\]\(#", re.M)

LINK = re.compile(
    r"""
      ^[ ]*(?P<fence>`{3,}|~{3,}).*?^[ ]*(?P=fence)[`~]*[ ]*$
    | (?<!`)(?P<ticks>`+)(?!`)(?:(?!\n[ ]*\n).)+?(?<!`)(?P=ticks)(?!`)
    | (?P<inline>\]\()(?P<inline_url>[^)\s]+)(?=[)\s])
    | (?P<ref>^[ ]{0,3}\[[^\]\n]+\]:[ ]*)(?P<ref_url>\S+)
    | (?P<attr>\b(?:src|href)=")(?P<attr_url>[^"]+)
    """,
    re.M | re.S | re.X,
)

FENCE = re.compile(r"(`{3,}|~{3,})")
ITEM = re.compile(r"( {0,3})([-*+]|\d{1,9}[.)])( {1,4})(?=\S)")

tracked = set()
folders = set()
pages = {}  # repo path of each page: its MkDocs file


def github_unique(slug, used, *_):
    """Number a repeated heading id as GitHub does: overview, overview-1."""
    candidate, count = slug, 0
    while candidate in used:
        count += 1
        candidate = f"{slug}-{count}"
    used.add(candidate)
    return candidate


toc.unique = github_unique


def on_config(config):
    # git's list is case-exact on every OS, unlike a file system check.
    listing = subprocess.run(
        ["git", "ls-files", "-z"], cwd=ROOT, check=True, capture_output=True
    ).stdout.decode("utf-8")
    tracked.update(filter(None, listing.split("\0")))
    for path in tracked:
        folders.update(str(parent) for parent in PurePosixPath(path).parents)

    config.nav = build_nav()
    return config


def page_paths():
    # Dot folders hold tool settings, not documentation.
    return sorted(p for p in tracked if p.endswith(".md") and not p.startswith("."))


def build_nav():
    home = (ROOT / HOME).read_text(encoding="utf-8")
    paths = page_paths()
    procedures = [f"{match['name']}/README.md" for match in PROCEDURE.finditer(home)]
    procedures = [path for path in procedures if path in paths]
    rest = [p for p in paths if p not in {HOME, CONTRIBUTING, *procedures}]
    tests = [p for p in rest if p.endswith("/tests/README.md")]
    more = [entry(p) for p in rest if p not in tests]
    return [
        {"Home": HOME},
        {"Procedures": [entry(p) for p in procedures]},
        {"Contributing": CONTRIBUTING},
        {"More": more + [{"Tests": [entry(p) for p in tests]}]},
    ]


def entry(path):
    folder, _, name = path.rpartition("/")
    if path in TITLES:
        title = TITLES[path]
    elif name == "README.md":
        title = folder.replace("/", " ")
    else:
        title = f"{folder} {PurePosixPath(name).stem.lower()}".strip()
        title = title[0].upper() + title[1:]
    return {title: path}


def on_files(files, config):
    for path in page_paths():
        pages[path] = File.generated(config, path, abs_src_path=str(ROOT / path))
        files.append(pages[path])
    log.info("%d pages from the repository", len(pages))
    return files


def on_page_markdown(markdown, page, config, files):
    source = page.file.src_uri
    # Pull requests go to dev, so the edit button opens the dev copy.
    page.edit_url = f"{GITHUB}/edit/dev/{quote(source)}"

    # The README's link to this site has no use on the site.
    markdown = re.sub(rf"^.*\]\({re.escape(config.site_url)}\)\n+", "", markdown, flags=re.M)

    def replace(match):
        for kind in ("inline", "ref", "attr"):
            if match[kind]:
                return match[kind] + resolve(match[f"{kind}_url"], page.file, kind == "attr")
        return match[0]

    return indent_lists(LINK.sub(replace, markdown))


def resolve(url, file, is_html):
    if url.startswith(("#", "/")) or re.match(r"[a-zA-Z][a-zA-Z0-9+.-]*:", url):
        return url
    path, hash_mark, anchor = url.partition("#")
    suffix = hash_mark + anchor
    folder = posixpath.dirname(file.src_uri)
    name = posixpath.normpath(posixpath.join(folder, unquote(path)))
    # GitHub shows a folder's README when a link names the folder.
    target = name if name in pages else posixpath.normpath(posixpath.join(name, "README.md"))
    if target in pages:
        if is_html:  # MkDocs does not convert paths inside raw HTML.
            return pages[target].url_relative_to(file) + suffix
        return quote(posixpath.relpath(target, folder or ".")) + suffix
    if name in tracked:
        if name.lower().endswith(IMAGES):
            return f"{RAW}/{quote(name)}"
        return f"{GITHUB}/blob/main/{quote(name)}{suffix}"
    if name in folders:
        return f"{GITHUB}/tree/main/{quote(name)}{suffix}"
    log.warning("%s links to '%s', which is not in the repository", file.src_uri, url)
    return url


def indent_lists(markdown):
    """Re-indent list content to the 4 spaces a level that Python-Markdown needs.

    GitHub accepts content aligned with the item text, and a list right after a paragraph.
    """
    out = []
    items = []  # content column of each open list item
    fence = None
    after_marker = False
    block_is_list = False  # the lines since the last blank one start with a list item
    for line in markdown.splitlines():
        text = line.lstrip(" ")
        column = len(line) - len(text)
        base = items[-1] if items else 0
        if fence:
            out.append((" " * 4 * len(items) + line[min(column, base):]) if text else "")
            if text.startswith(fence) and not text.strip(fence[0] + " "):
                fence = None
            continue
        if not text:
            out.append("")
            after_marker = False
            continue

        follows_text = bool(out and out[-1])
        if not follows_text:
            block_is_list = False
        depth = len(items)
        open_items = [content for content in items if content <= column]
        inner = open_items[-1] if open_items else 0
        item = ITEM.match(line[inner:])
        opens_fence = FENCE.match(text)
        starts_block = item or opens_fence or text.startswith(("#", "|", ">", "<"))
        if len(open_items) < depth and follows_text and not starts_block:
            open_items = items  # a wrapped line of the item's paragraph
            inner = column
        items = open_items
        level = len(items)

        if item:
            new_list = level == depth
            interrupts = follows_text and new_list and not after_marker
            if interrupts and item[2][0].isdigit() and item[2][:-1] != "1":
                item = None
            elif interrupts or (follows_text and not block_is_list):
                out.append("")
        if item:
            marker = item[2].replace(")", ".")
            out.append(" " * 4 * level + marker + " " + line[inner + item.end():])
            items = items + [inner + item.end()]
            after_marker = block_is_list = True
            continue

        content = line[inner:]
        if re.match(r"#+[^#\s]", content):
            content = "\\" + content  # Python-Markdown reads "#123" at a line start as a heading
        out.append(" " * 4 * level + content)
        after_marker = False
        if opens_fence and column - inner < 4:
            fence = opens_fence[1]
    return "\n".join(out) + "\n"
