"""Render the approved four-section mobile ledger from a verified report JSON."""

import argparse
import json
import math
from pathlib import Path
from tempfile import NamedTemporaryFile
from urllib.parse import urlparse

from reportlab.lib.colors import HexColor
from reportlab.pdfbase import pdfmetrics
from reportlab.pdfbase.ttfonts import TTFont
from reportlab.pdfgen.canvas import Canvas

WIDTH, LEFT, RIGHT = 360, 18, 342
DEEP, TEAL, INK = "#124B43", "#116352", "#172F2D"
MUTED, RULE, PALE = "#435F58", "#D5DFDB", "#E3F0EA"
TABS = ["월 예산", "월 납입", "현금·예적금", "투자·보험·전세"]
EDGES = [LEFT, 83, 151, 240, RIGHT]


def width(text, size, bold=False):
    return pdfmetrics.stringWidth(text, "Bold" if bold else "Regular", size)


def wrap(text, available, size, bold=False):
    if available < size:
        raise ValueError(f"표시할 공간이 부족합니다: {text}")
    line = ""
    for word in text.split():
        candidate = (line + " " + word).strip()
        if width(candidate, size, bold) <= available:
            line = candidate
            continue
        if line:
            yield line
        line = ""
        for char in word:
            if width(line + char, size, bold) > available:
                yield line
                line = ""
            line += char
    if line:
        yield line


class Page:
    def __init__(self, number, title, subtitle):
        self.number = number
        self.title = title
        self.items = []
        self.rect(0, 0, WIDTH, 69, DEEP)
        self.text(LEFT, 43, title, 27, True, "#FFFFFF")
        if width(title, 27, True) > RIGHT - LEFT - 42:
            raise ValueError("탭 제목을 한 줄에 맞게 줄여 주세요.")
        self.text(RIGHT, 42, f"{number} / 4", 12, True, "#BCE6D8", True)
        for index, label in enumerate(TABS, 1):
            left, right = EDGES[index - 1 : index + 1]
            active = index == number
            center = (left + right - width(label, 13, active)) / 2
            self.text(center, 95, label, 13, active, TEAL if active else MUTED)
            if active:
                self.rect(left, 110, right - left, 2.4, TEAL)
            else:
                self.items.append(("link", left, 69, right, 113, f"p{index}"))
        self.y = 121
        self.para(subtitle)
        self.y += 2

    def text(self, x, y, value, size, bold=False, color=INK, right=False):
        self.items.append(("text", x, y, value, size, bold, color, right))

    def rect(self, x, y, w, h, color):
        self.items.append(("rect", x, y, w, h, color))

    def rule(self):
        self.rect(LEFT, self.y, RIGHT - LEFT, 0.53, RULE)

    def para(self, text):
        self.y += 3
        for line in wrap(text, RIGHT - LEFT, 13.5):
            self.y += 18
            self.text(LEFT, self.y, line, 13.5, color=MUTED)
        self.y += 5

    def section(self, label, amount=""):
        self.y += 18
        self.rect(LEFT, self.y, RIGHT - LEFT, 1.5, DEEP)
        self.y += 23
        self.text(RIGHT, self.y, amount, 16, True, TEAL, True)
        self.label_lines(label, amount, 16, 16, True)
        self.y += 8

    def label_lines(self, label, amount, size, amount_size, bold=False):
        available = RIGHT - LEFT - width(amount, amount_size, True) - 12
        for index, line in enumerate(wrap(label, available, size, bold)):
            if index:
                self.y += size + 4
            self.text(LEFT, self.y, line, size, bold, DEEP if bold else INK)

    def row(self, label, amount, note=None):
        self.y += 19
        self.text(
            RIGHT,
            self.y,
            amount,
            15,
            True,
            "#81501B" if amount == "확인 필요" else INK,
            True,
        )
        self.label_lines(label, amount, 14.5, 15)
        for line in wrap(note or "", RIGHT - LEFT, 13):
            self.y += 18
            self.text(LEFT, self.y, line, 13, color=MUTED)
        self.y += 8
        self.rule()

    def hero(self, label, amount):
        self.y += 9
        stacked = width(label, 14, True) + width(amount, 23, True) > RIGHT - LEFT - 30
        height = 74 if stacked else 50
        self.rect(LEFT, self.y, RIGHT - LEFT, height, PALE)
        self.text(LEFT + 10, self.y + 30, label, 14, True, DEEP)
        self.text(RIGHT - 10, self.y + height - 17, amount, 23, True, TEAL, True)
        self.y += height + 3

    def distribution(self, label, ratio, amount):
        percent = float(ratio.removesuffix("%"))
        if (
            not ratio.endswith("%")
            or not math.isfinite(percent)
            or not 0 <= percent <= 100
        ):
            raise ValueError(f"자산 비중을 확인하세요: {ratio}")
        self.y += 20
        self.text(RIGHT, self.y, amount, 15, True, INK, True)
        self.label_lines(label, amount, 14.5, 15)
        self.y += 9
        scale = RIGHT - LEFT - 65
        self.rect(LEFT, self.y, scale, 4, RULE)
        self.rect(LEFT, self.y, scale * percent / 100, 4, TEAL)
        self.text(RIGHT, self.y + 6, ratio, 12.5, True, TEAL, True)
        self.y += 12

    def footer(self, source_url, snapshot):
        self.y += 15
        self.rule()
        if source_url:
            self.text(LEFT, self.y + 26, "원본 장부 열기", 13, True, TEAL)
            self.items.append(
                ("url", LEFT, self.y, LEFT + 120, self.y + 44, source_url)
            )
        if self.number == 1 and snapshot:
            label = snapshot["label"]
            w = max(125, width(label, 13, True) + 10)
            if w > RIGHT - LEFT - 120:
                raise ValueError("스냅숏 링크 이름을 줄여 주세요.")
            self.text(RIGHT, self.y + 26, label, 13, True, TEAL, True)
            self.items.append(
                ("url", RIGHT - w, self.y, RIGHT, self.y + 44, snapshot["url"])
            )
        elif self.number > 1:
            self.text(RIGHT, self.y + 26, "월 예산으로", 13, True, TEAL, True)
            self.items.append(("link", RIGHT - 95, self.y, RIGHT, self.y + 44, "p1"))
        self.y += 44

    def draw(self, pdf):
        height = self.y
        pdf.setPageSize((WIDTH, height))
        key = f"p{self.number}"
        pdf.bookmarkPage(key, fit="FitH", top=height)
        pdf.addOutlineEntry(self.title, key)
        for kind, *args in self.items:
            if kind == "text":
                x, y, text, size, bold, color, right = args
                w = width(text, size, bold)
                left = x - w if right else x
                if left < 0 or left + w > WIDTH:
                    raise ValueError(f"쪽 너비를 넘는 문구: {text}")
                pdf.setFillColor(HexColor(color))
                pdf.setFont("Bold" if bold else "Regular", size)
                write = pdf.drawRightString if right else pdf.drawString
                write(x, height - y, text)
            elif kind == "rect":
                x, y, w, h, color = args
                pdf.setFillColor(HexColor(color))
                pdf.rect(x, height - y - h, w, h, stroke=0, fill=1)
            else:
                x, y, right, bottom, target = args
                box = (x, height - bottom, right, height - y)
                if kind == "url":
                    parsed = urlparse(target)
                    if parsed.scheme != "https" or not parsed.netloc:
                        raise ValueError("원본 링크에는 HTTPS 주소를 사용하세요.")
                    pdf.linkURL(target, box, thickness=0)
                else:
                    pdf.linkRect("", target, box, thickness=0)
        pdf.showPage()


def render(report, output):
    if len(report["pages"]) != len(TABS):
        raise ValueError(
            "월 예산, 월 납입, 현금·예적금, 투자·보험·전세 순으로 네 쪽을 입력하세요."
        )
    fonts = Path(__file__).resolve().parents[1] / "assets" / "fonts"
    for face in ("Regular", "Bold"):
        pdfmetrics.registerFont(TTFont(face, str(fonts / f"NanumGothic-{face}.ttf")))
    with NamedTemporaryFile(dir=output.parent, suffix=".pdf", delete=False) as pending:
        candidate = Path(pending.name)
    try:
        pdf = Canvas(str(candidate), pageCompression=1)
        pdf.setTitle(report["title"])
        pdf.setAuthor("")
        for index, content in enumerate(report["pages"], 1):
            page = Page(index, content["title"], content["subtitle"])
            blocks = {
                "hero": page.hero,
                "section": page.section,
                "row": page.row,
                "para": page.para,
                "distribution": page.distribution,
            }
            for number, (kind, *args) in enumerate(content["blocks"], 1):
                try:
                    blocks[kind](*args)
                except (KeyError, TypeError, ValueError) as err:
                    raise ValueError(
                        f"{index}쪽 {number}번째 블록({kind}): {err}"
                    ) from err
            page.footer(report.get("source_url"), report.get("snapshot"))
            page.draw(pdf)
        pdf.save()
        candidate.replace(output)
    finally:
        candidate.unlink(missing_ok=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "report", type=Path, help="검증한 장부 데이터를 담은 UTF-8 JSON"
    )
    parser.add_argument("output", type=Path, help="출력 PDF 경로")
    args = parser.parse_args()
    render(json.loads(args.report.read_text(encoding="utf-8")), args.output)
