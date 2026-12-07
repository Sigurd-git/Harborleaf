import base64
import io
import textwrap
from pathlib import Path
from sys import argv

from PIL import Image, ImageOps

for variant in sorted(Path(argv[1]).glob("*/*")):
    for size in ("default", "narrow", "wide"):
        path = variant / f"{size}.png"
        if not path.exists():
            path = variant / f"{size}-view.png"
        if not path.exists():
            continue
        name = f"{variant.parent.name}-{variant.name}-{size}"
        image = Image.open(path).convert("RGB")
        scale = image.width / 1040
        print(f"Titlebar {name}, {path.name}: {image.size}")
        for y in (8, 12, 16, 24, 28, 34, 39, 41, 45, 60, 80, 105, 175):
            yy = round(y * scale)
            a, b = round(185 * scale), round(315 * scale)
            pixels = [image.getpixel((x, yy)) for x in range(a, b)]
            jumps = [(a+x, sum(abs(c-d) for c, d in zip(pixels[x-1], pixels[x]))) for x in range(1, len(pixels))]
            print(y, sorted(jumps, key=lambda point: -point[1])[:5])
        if size == "default":
            top = image.crop((round(170*scale), 0, round(360*scale), round(145*scale)))
            small = ImageOps.contain(top, (380, 290))
            result = io.BytesIO()
            small.save(result, "JPEG", quality=89)
            data = base64.b64encode(result.getvalue()).decode()
            for chunk in textwrap.wrap(data, 1024):
                print(f"TITLEBAR_JPEG {name} {chunk}")
