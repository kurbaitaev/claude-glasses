#!/usr/bin/env python3
"""Draws the animated README pictures (plain SVG + SMIL, so they animate on GitHub).
Run: python3 ClaudeVision/docs/make_images.py   -> writes ClaudeVision/docs/images/*.svg
"""
import pathlib, sys

OUT = pathlib.Path(__file__).parent / "images"
FONT = "-apple-system, 'SF Pro Display', 'Segoe UI', 'Helvetica Neue', Arial, sans-serif"

THEMES = {
    "dark":   dict(bg="#141413", fg="#F0EEE6", mute="#8E8C84", card="#1F1E1C", line="#3A3936", acc="#D97757", ok="#8FBF8A"),
    "cream":  dict(bg="#F0EEE6", fg="#141413", mute="#6B6A64", card="#FAF9F5", line="#D8D5CA", acc="#C6613F", ok="#4F8A4B"),
    "orange": dict(bg="#D97757", fg="#141413", mute="#5A2A18", card="#E89474", line="#B9603F", acc="#141413", ok="#141413"),
}
T = 8  # seconds per loop


def anim(attr, values, times, dur=T, extra=""):
    return (f'<animate attributeName="{attr}" values="{values}" keyTimes="{times}" '
            f'dur="{dur}s" repeatCount="indefinite" {extra}/>')


def glasses(x, y, s, c):
    return f'''<g transform="translate({x} {y}) scale({s})" fill="none" stroke="{c['fg']}" stroke-width="9"
      stroke-linejoin="round" stroke-linecap="round">
    <path d="M0 18 Q0 0 22 0 H128 Q150 0 150 22 V64 Q150 120 92 120 H60 Q0 120 0 64 Z"/>
    <path d="M202 18 Q202 0 224 0 H330 Q352 0 352 22 V64 Q352 120 294 120 H262 Q202 120 202 64 Z"/>
    <path d="M150 30 Q176 12 202 30"/><path d="M0 22 L-34 10"/><path d="M352 22 L386 10"/>
  </g>'''


def phone(x, y, c):
    return f'''<g transform="translate({x} {y})">
    <rect width="96" height="176" rx="18" fill="{c['card']}" stroke="{c['fg']}" stroke-width="6"/>
    <rect x="34" y="10" width="28" height="7" rx="3.5" fill="{c['fg']}"/>
    <circle cx="48" cy="92" r="20" fill="none" stroke="{c['acc']}" stroke-width="5"/>
    <circle cx="48" cy="92" r="7" fill="{c['acc']}"/>
  </g>'''


def laptop(x, y, c):
    return f'''<g transform="translate({x} {y})">
    <rect x="18" width="200" height="132" rx="12" fill="{c['card']}" stroke="{c['fg']}" stroke-width="6"/>
    <path d="M0 146 H236 L224 160 H12 Z" fill="{c['fg']}"/>
    <g transform="translate(118 66)">
      <g fill="{c['acc']}">{''.join(f'<rect x="-4" y="-34" width="8" height="34" rx="4" transform="rotate({a})"/>' for a in range(0, 360, 45))}</g>
      <animateTransform attributeName="transform" type="rotate" additive="sum" values="0;0;180;180;360"
        keyTimes="0;0.3;0.5;0.8;1" dur="{T}s" repeatCount="indefinite"/>
    </g>
  </g>'''


def bubble(x, y, w, text, c, show, sub=None, align="left"):
    """A speech bubble that is visible during the `show` window (fractions of the loop)."""
    a, b = show
    h = 64 if not sub else 92
    tail = f"M24 {h} L10 {h+24} L48 {h}" if align == "left" else f"M{w-48} {h} L{w-10} {h+24} L{w-24} {h}"
    sub_t = f'<text x="22" y="74" font-size="19" fill="{c["mute"]}">{sub}</text>' if sub else ""
    return f'''<g transform="translate({x} {y})" opacity="0">
    {anim("opacity", "0;0;1;1;0;0", f"0;{a};{a+0.03};{b-0.03};{b};1")}
    <rect width="{w}" height="{h}" rx="18" fill="{c['card']}" stroke="{c['line']}" stroke-width="2"/>
    <path d="{tail}" fill="{c['card']}"/>
    <text x="22" y="41" font-size="24" font-weight="600" fill="{c['fg']}">{text}</text>{sub_t}
  </g>'''


def packets(path_id, d, c, window, n=3, color=None):
    a, b = window
    out = [f'<path id="{path_id}" d="{d}" fill="none" stroke="{c["line"]}" stroke-width="3" stroke-dasharray="2 12" stroke-linecap="round"/>']
    for i in range(n):
        s = a + i * 0.04
        e = min(b + i * 0.04, 0.99)
        out.append(f'''<circle r="8" fill="{color or c['acc']}" opacity="0">
      <animateMotion dur="{T}s" repeatCount="indefinite" keyPoints="0;0;1;1" keyTimes="0;{s:.3f};{e:.3f};1" calcMode="linear">
        <mpath href="#{path_id}"/></animateMotion>
      {anim("opacity", "0;0;1;1;0;0", f"0;{s:.3f};{s+0.005:.3f};{e-0.005:.3f};{e:.3f};1")}
    </circle>''')
    return "\n".join(out)


def svg(w, h, c, body):
    return (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {h}" width="{w}" height="{h}" '
            f'font-family="{FONT}">\n<rect width="{w}" height="{h}" rx="24" fill="{c["bg"]}"/>\n{body}\n</svg>\n')


def hero(c):
    body = f'''
  <text x="600" y="78" text-anchor="middle" font-size="54" font-weight="700" letter-spacing="-1.5" fill="{c['fg']}">Claude Glasses</text>
  <text x="600" y="120" text-anchor="middle" font-size="25" fill="{c['mute']}">Look. Ask out loud. Hear the answer in your ear.</text>
  {glasses(70, 300, 0.78, c)}
  <circle cx="122" cy="333" r="13" fill="{c['acc']}">{anim("r", "13;13;20;13;13", "0;0.16;0.2;0.24;1")}</circle>
  {phone(552, 262, c)}
  {laptop(880, 270, c)}
  <text x="200" y="460" text-anchor="middle" font-size="19" fill="{c['mute']}">Ray-Ban Meta</text>
  <text x="600" y="470" text-anchor="middle" font-size="19" fill="{c['mute']}">your iPhone</text>
  <text x="998" y="470" text-anchor="middle" font-size="19" fill="{c['mute']}">Claude on your Mac</text>
  {packets("go", "M370 330 C450 300 500 300 552 330", c, (0.18, 0.30))}
  {packets("go2", "M648 330 C740 300 820 300 898 330", c, (0.30, 0.42))}
  {packets("back", "M898 380 C760 430 400 430 300 395", c, (0.62, 0.78), color=c['ok'])}
  {bubble(40, 160, 300, "“What can I cook?”", c, (0.02, 0.6))}
  {bubble(40, 148, 440, "Shakshuka. You have eggs,", c, (0.78, 0.99), sub="tomatoes and peppers.")}
  <g opacity="0">{anim("opacity", "0;0;1;1;0;0", "0;0.42;0.45;0.6;0.62;1")}
    <text x="998" y="248" text-anchor="middle" font-size="20" fill="{c['acc']}" font-weight="600">looking at the fridge…</text></g>
'''
    return svg(1200, 500, c, body)


def tile(x, y, w, h, title, sub, icon, c, delay, dashed=False):
    stroke = f'stroke-dasharray="10 8"' if dashed else ""
    return f'''<g transform="translate({x} {y})" opacity="0">
    <animate attributeName="opacity" from="0" to="1" begin="{delay}s" dur="0.5s" fill="freeze"/>
    <rect width="{w}" height="{h}" rx="20" fill="{c['card']}" stroke="{c['line']}" stroke-width="2.5" {stroke}/>
    <g transform="translate({w/2} 78)">{icon}</g>
    <text x="{w/2}" y="{h-58}" text-anchor="middle" font-size="24" font-weight="700" fill="{c['fg']}">{title}</text>
    <text x="{w/2}" y="{h-28}" text-anchor="middle" font-size="18" fill="{c['mute']}">{sub}</text>
  </g>'''


def need(c):
    fg, acc = c["fg"], c["acc"]
    mac = f'<rect x="-46" y="-34" width="92" height="60" rx="7" fill="none" stroke="{fg}" stroke-width="5"/><path d="M-56 32 H56 L50 40 H-50 Z" fill="{fg}"/>'
    iph = f'<rect x="-24" y="-44" width="48" height="88" rx="10" fill="none" stroke="{fg}" stroke-width="5"/><path d="M0 44 V60 Q0 70 14 70 H40" fill="none" stroke="{acc}" stroke-width="4"/>'
    cla = f'<g fill="{acc}">' + "".join(f'<rect x="-4" y="-38" width="8" height="38" rx="4" transform="rotate({a})"/>' for a in range(0, 360, 45)) + "</g>"
    xc = f'<rect x="-40" y="-40" width="80" height="80" rx="18" fill="none" stroke="{fg}" stroke-width="5"/><path d="M-16 -18 L16 18 M16 -18 L-16 18" stroke="{acc}" stroke-width="6" stroke-linecap="round"/>'
    gl = f'<g transform="scale(0.28) translate(-176 -60)">' + glasses(0, 0, 1, c).split(">", 1)[1].rsplit("</g>", 1)[0].replace('stroke-width="9"', '') + "</g>"
    gl = f'<g fill="none" stroke="{fg}" stroke-width="30" stroke-linecap="round" transform="scale(0.28) translate(-176 -60)"><path d="M0 18 Q0 0 22 0 H128 Q150 0 150 22 V64 Q150 120 92 120 H60 Q0 120 0 64 Z"/><path d="M202 18 Q202 0 224 0 H330 Q352 0 352 22 V64 Q352 120 294 120 H262 Q202 120 202 64 Z"/><path d="M150 30 Q176 12 202 30"/></g>'
    w, h, gap, x0 = 212, 230, 20, 36
    items = [("Mac", "any recent one", mac, False), ("iPhone", "+ its cable", iph, False),
             ("Claude app", "Pro plan", cla, False), ("Xcode", "free, App Store", xc, False),
             ("Ray-Ban Meta", "optional", gl, True)]
    tiles = "".join(tile(x0 + i * (w + gap), 92, w, h, t, s, ic, c, 0.2 + i * 0.25, d) for i, (t, s, ic, d) in enumerate(items))
    body = f'''
  <text x="40" y="58" font-size="30" font-weight="700" fill="{fg}">What you need</text>
  {tiles}
  <g opacity="0"><animate attributeName="opacity" from="0" to="1" begin="1.6s" dur="0.6s" fill="freeze"/>
    <text x="600" y="380" text-anchor="middle" font-size="24" fill="{fg}">Everything else, <tspan fill="{acc}" font-weight="700">Claude installs for you.</tspan></text>
    <text x="600" y="414" text-anchor="middle" font-size="18" fill="{c['mute']}">No glasses? The phone camera works the same way.</text></g>
'''
    return svg(1200, 444, c, body)


def steps(c):
    fg, acc, mute = c["fg"], c["acc"], c["mute"]
    w, h, gap, x0, y0 = 360, 300, 24, 36, 86
    def card(i, title, sub, art):
        a = i / 3
        b = (i + 1) / 3
        x = x0 + i * (w + gap)
        return f'''<g transform="translate({x} {y0})">
    <rect width="{w}" height="{h}" rx="22" fill="{c['card']}" stroke="{c['line']}" stroke-width="2.5"/>
    <rect width="{w}" height="{h}" rx="22" fill="none" stroke="{acc}" stroke-width="5" opacity="0">
      {anim("opacity", "0;0;1;1;0;0", f"0;{a:.3f};{a+0.02:.3f};{b-0.02:.3f};{b:.3f};1" if i < 2 else f"0;{a:.3f};{a+0.02:.3f};0.97;0.99;1", dur=9)}</rect>
    <circle cx="44" cy="44" r="24" fill="{acc}"/>
    <text x="44" y="53" text-anchor="middle" font-size="26" font-weight="800" fill="{c['bg']}">{i+1}</text>
    <g transform="translate({w/2} 128)">{art}</g>
    <text x="{w/2}" y="{h-62}" text-anchor="middle" font-size="27" font-weight="700" fill="{fg}">{title}</text>
    <text x="{w/2}" y="{h-30}" text-anchor="middle" font-size="18" fill="{mute}">{sub}</text>
  </g>'''
    zip_art = f'''<rect x="-44" y="-56" width="88" height="104" rx="10" fill="none" stroke="{fg}" stroke-width="5"/>
    <path d="M0 -40 V12 M-18 -6 L0 12 L18 -6" fill="none" stroke="{acc}" stroke-width="6" stroke-linecap="round" stroke-linejoin="round">
      <animateTransform attributeName="transform" type="translate" values="0 -6;0 6;0 -6" dur="1.4s" repeatCount="indefinite"/></path>
    <path d="M-22 30 H22" stroke="{fg}" stroke-width="5" stroke-linecap="round"/>'''
    typed = "set it up for me"
    chat_art = f'''<rect x="-140" y="-46" width="280" height="70" rx="16" fill="{c['bg']}" stroke="{c['line']}" stroke-width="2"/>
    <clipPath id="tc"><rect x="-122" y="-30" width="0" height="40">
      <animate attributeName="width" values="0;0;250;250" keyTimes="0;0.36;0.55;1" dur="9s" repeatCount="indefinite"/></rect></clipPath>
    <text x="-122" y="-2" font-size="24" fill="{fg}" clip-path="url(#tc)">{typed}</text>
        <text x="0" y="60" text-anchor="middle" font-size="17" fill="{mute}">Claude installs the rest</text>'''
    run_art = f'''<circle r="50" fill="{acc}"><animate attributeName="r" values="50;50;56;50;50" keyTimes="0;0.7;0.75;0.8;1" dur="9s" repeatCount="indefinite"/></circle>
    <path d="M-14 -22 L24 0 L-14 22 Z" fill="{c['bg']}"/>'''
    body = f'''
  <text x="40" y="58" font-size="30" font-weight="700" fill="{fg}">Three steps</text>
  {card(0, "Download", "Code → Download ZIP", zip_art)}
  {card(1, "Ask Claude", "open the folder in the Claude app", chat_art)}
  {card(2, "Press Run", "iPhone plugged in, Xcode ▶", run_art)}
'''
    return svg(1200, 412, c, body)


if __name__ == "__main__":
    OUT.mkdir(exist_ok=True)
    theme = sys.argv[1] if len(sys.argv) > 1 else "dark"
    if theme == "options":
        for name, c in THEMES.items():
            (OUT.parent / f"hero-option-{name}.svg").write_text(hero(c))
    else:
        c = THEMES[theme]
        (OUT / "hero.svg").write_text(hero(c))
        (OUT / "need.svg").write_text(need(c))
        (OUT / "steps.svg").write_text(steps(c))
    print("ok")
