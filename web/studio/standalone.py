"""Publish Studio as one document so the browser cannot mix revisions."""

from pathlib import Path
import re
import sys


def bundle(folder):
    html = (folder / "index.html").read_text(encoding="utf-8")
    scripts = []

    def inline(match):
        name = match.group(1) or match.group(2)
        body = (folder / name).read_text(encoding="utf-8")
        tag = "style" if match.group(1) else "script"
        if f"</{tag}" in body.lower():
            raise ValueError(f"Unexpected closing {tag} tag in {name}")
        element = f"<{tag}>\n{body}\n</{tag}>"
        if tag == "style":
            return element
        # Inline scripts do not honor defer. Run in source order after markup.
        scripts.append(element)
        return ""

    html = re.sub(
        r'<link rel="stylesheet" href="([\w.\-]+\.css)">'
        r'|<script defer src="([\w.\-]+\.js)"></script>',
        inline,
        html,
    )
    if not scripts or html.count("</body>") != 1 or re.search(
        r'<script\b[^>]*\bsrc=|<link\b[^>]*rel="stylesheet"', html
    ):
        raise ValueError("Expected all Studio scripts and styles to be inline")
    return html.replace("</body>", "\n".join(scripts) + "\n</body>")


if __name__ == "__main__":
    document = bundle(Path(__file__).resolve().parent)
    Path(sys.argv[1]).write_text(document, encoding="utf-8")
