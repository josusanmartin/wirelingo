"""Render the small Markdown subset used by the downloadable protocol guide."""

from html import escape
import re


def inline(s):
    s = escape(s)
    s = re.sub(r"\x60([^\x60]+)\x60", r"<code>\1</code>", s)
    return re.sub(
        r"https://[^\s.,]+(?:\.[^\s.,]+)*(?<!\.)", lambda m: anchor(m.group()), s
    )


def anchor(url):
    if url.endswith("build.html#uart_tx"):
        return '<a href="build.html#uart_tx">the UART workbench</a>'
    return f'<a href="{url}">{url}</a>'


def guide_html(text):
    contents = []
    article = []
    for i, part in enumerate(text.split("```")):
        if i % 2:
            language, body = part.rstrip().split("\n", 1)
            article.append(
                '<figure><figcaption class="row"><span class="cap">'
                + escape(language)
                + '</span><button class="quiet">Copy</button></figcaption><pre>'
                + escape(body)
                + "</pre></figure>"
            )
            continue
        for block in part.strip().split("\n\n"):
            if not block:
                continue
            if block.startswith("#"):
                prefix, heading = block.split(" ", 1)
                level = len(prefix)
                slug = re.sub("[^a-z0-9]+", "-", heading.lower()).strip("-")
                if level > 1:
                    label = "sub" if level == 3 else "section"
                    contents.append(
                        f'<a class="{label}" href="#{slug}">' + inline(heading) + "</a>"
                    )
                article.append(
                    f'<h{level} id="{slug}">' + inline(heading) + f"</h{level}>"
                )
            elif block.startswith("|"):
                table = ['<div class="scroll"><table>']
                for j, line in enumerate(block.splitlines()):
                    if j == 1:
                        continue
                    cells = [s.strip() for s in line.strip("|").split("|")]
                    if j == 0:
                        table.append(
                            "<tr>"
                            + "".join("<th>" + escape(s) + "</th>" for s in cells)
                            + "</tr>"
                        )
                    else:
                        title, name, test = cells
                        table.append(
                            f'<tr><td>{escape(title)}</td><td><a href="build.html#{name}">{name} ↗</a></td><td><a href="https://github.com/josusanmartin/wirelingo/blob/main/test/model/{test}">{test}</a></td></tr>'
                        )
                article.append("".join(table) + "</table></div>")
            elif block.startswith(">"):
                article.append(
                    "<blockquote>"
                    + inline(block.replace("\n> ", " ")[2:])
                    + "</blockquote>"
                )
            elif block.startswith("- "):
                article.append(
                    "<ul>"
                    + "".join(
                        "<li>" + inline(t) + "</li>" for t in block[2:].split("\n- ")
                    )
                    + "</ul>"
                )
            else:
                article.append("<p>" + inline(block) + "</p>")
    return "".join(contents), "".join(article)
