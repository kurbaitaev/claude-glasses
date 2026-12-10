<p align="center">
  <img src="ClaudeVision/docs/images/banner.svg" alt="Claude Glasses" width="100%" />
</p>

<p align="center">
  Put on Ray-Ban Meta glasses, look at something, ask out loud.<br>
  Claude sees what you see and answers in your ear. It can use every tool in your Claude Code session.
</p>

<p align="center">
  <a href="#quick-start">Quick start</a> ·
  <a href="#по-русски">По-русски</a> ·
  <a href="#whats-different-from-visionclaude">What's new</a> ·
  <a href="#credits">Credits</a>
</p>

---

> **Based on [VisionClaude](https://github.com/mrdulasolutions/visionclaude) by [@mrdulasolutions](https://github.com/mrdulasolutions)** (MIT).
> The original project did the hard part. This fork updates it for December 2026, makes the glasses work out of the box and adds live voice.

## How it works

```
Ray-Ban Meta ──Bluetooth──▶ iPhone app ──Wi-Fi or Tailscale──▶ Your Mac
 camera + mic                 (SwiftUI)                       Claude Code + this channel
 speakers  ◀──────── voice reply ◀─────── text / live voice ◀── all your MCP tools and skills
```

- **Glasses or phone camera.** 720p from the glasses through Meta's Wearables SDK, or 1080p from the iPhone.
- **Your Claude Code session does the thinking.** The phone talks to a small channel server on your Mac, so Claude can use every MCP tool and skill you already have.
- **Voice.** Gemini Live or OpenAI Realtime for natural back-and-forth, or Apple speech plus Claude for the plain route.

## Quick start

You need a Mac with Xcode 27, an iPhone on iOS 17.2+, [Bun](https://bun.sh), [Claude Code](https://claude.com/claude-code) and (optionally) Ray-Ban Meta glasses.

**1. Clone and install**

```bash
git clone https://github.com/kurbaitaev/claude-glasses.git
cd claude-glasses/ClaudeVision
./setup.sh
```

**2. Start Claude Code with the channel** (from the repo root)

```bash
./start-visionclaude.sh
```

Open <http://localhost:18790>. The dashboard shows your **channel token** and your **Mac's address**.

**3. Install the app on your iPhone**

```bash
cd ClaudeVision/ios && xcodegen generate && open ClaudeVision.xcodeproj
```

In Xcode, pick your team under *Signing & Capabilities*, change the bundle ID to your own, plug in the iPhone and press Run.

**4. Connect.** In the app's Settings, enter the host, port `18790` and the token, then tap Connect.

**5. Glasses.** In the Meta AI app, turn on Developer Mode for your glasses. In Claude Glasses, go to Settings → *Connect Glasses via Meta AI* → approve. Then switch the camera source to *Meta Ray-Ban*.

Now look at something and ask: *"What am I looking at?"*

### Live voice (optional)

Live voice needs the small gate in `ClaudeVision/channel/extras/funnel-gate.ts`. It hands the phone short-lived voice sessions, so your API keys never leave the Mac.

```bash
export GEMINI_API_KEY=...       # for Gemini Live (default)
export OPENAI_API_KEY=...       # for OpenAI Realtime
bun ClaudeVision/channel/extras/funnel-gate.ts
```

To use it away from home Wi-Fi, expose the gate with Tailscale Funnel: `tailscale funnel --bg --https=8443 18791`. Then set the app's host to `your-mac.your-tailnet.ts.net` and the port to `8443`. The gate forwards only the phone's endpoints. The dashboard stays local.

## По-русски

Очки Ray-Ban Meta + iPhone + Claude Code на маке: смотришь на что-нибудь, спрашиваешь вслух, Claude отвечает в очки.

1. Нужны мак с Xcode, айфон, [Bun](https://bun.sh) и [Claude Code](https://claude.com/claude-code).
2. Скачай репозиторий и запусти установку:
   ```bash
   git clone https://github.com/kurbaitaev/claude-glasses.git
   cd claude-glasses/ClaudeVision && ./setup.sh
   ```
3. Из корня папки запусти `./start-visionclaude.sh` и открой <http://localhost:18790>. Там будут токен и адрес мака.
4. Открой `ClaudeVision/ios` в Xcode. Выбери свою команду, поменяй bundle ID на свой, подключи айфон и нажми Run.
5. В приложении: Settings → адрес мака, порт `18790`, токен → Connect.
6. Очки: в Meta AI включи Developer Mode. В приложении нажми *Connect Glasses via Meta AI* и выбери камеру *Meta Ray-Ban*.

Проще всего так: открой эту папку в Claude Code и скажи «помоги поставить». Он сам прочитает инструкцию и починит, если что-то не заведётся. Я так и делал.

## What's different from VisionClaude

| | VisionClaude | Claude Glasses |
|---|---|---|
| Glasses SDK | DAT 0.5 | **DAT 1.1.1**, Developer Mode works without registering a Meta app |
| Voice | Apple speech → Claude → ElevenLabs | Same, plus **Gemini Live** and **OpenAI Realtime** live voice |
| Outside home Wi-Fi | Same network only | **Tailscale Funnel gate** that exposes only the phone's endpoints |
| Language | English | English and **Russian** speech recognition |
| Gateway server | Anthropic SDK 0.39, Express 4 | **Anthropic SDK 1.19, Express 5, TypeScript 7, MCP SDK 1.32** |
| Toolchain | Xcode 26 | **Xcode 27.2**, swift-format and prettier configs |

The full change history is in the commits. The original history is kept, so every upstream author keeps their credit.

## Project layout

```
ClaudeVision/
├── channel/            Claude Code channel: WebSocket + dashboard (recommended)
│   └── extras/         funnel-gate.ts: live voice + Tailscale Funnel gate
├── server/             Standalone gateway: Claude API + MCP, no Claude Code needed
├── ios/                SwiftUI app (project.yml → xcodegen)
└── setup.sh            Interactive installer
```

The standalone gateway (`ClaudeVision/server`) still works if you'd rather use an Anthropic API key than Claude Code: `cp .env.example .env`, add the key, then `npm install && npm run build && npm start`.

## Credits

- **[VisionClaude](https://github.com/mrdulasolutions/visionclaude)** by [MR Dula Solutions](https://github.com/mrdulasolutions): the original app, channel, gateway and dashboard. MIT.
- **[Meta Wearables Device Access Toolkit](https://github.com/meta/meta-wearables-dat-ios).** Using it means agreeing to the [Meta Wearables Developer Terms](https://wearables.developer.meta.com/terms).
- Fork maintained by [@kurbaitaev](https://github.com/kurbaitaev).

## License

MIT. See [LICENSE](LICENSE). The original copyright notice is kept.

Not affiliated with Anthropic, Meta, Google, OpenAI or ElevenLabs.
