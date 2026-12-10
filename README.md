<p align="center">
  <img src="ClaudeVision/docs/images/hero.svg" alt="Claude Glasses: look, ask out loud, hear the answer in your ear" width="100%" />
</p>

<p align="center">
  Claude sees through your Ray-Ban Meta (or iPhone camera) and answers in your ear.<br>
  <sub>Based on <a href="https://github.com/mrdulasolutions/visionclaude">VisionClaude</a> by <a href="https://github.com/mrdulasolutions">@mrdulasolutions</a></sub>
</p>

<p align="center">
  <img src="ClaudeVision/docs/images/need.svg" alt="What you need: Mac, iPhone, Claude app, Xcode; glasses optional" width="100%" />
</p>

<p align="center">
  <img src="ClaudeVision/docs/images/steps.svg" alt="Three steps: download, ask Claude, press Run" width="100%" />
</p>

### What to type in step 2

```text
Set up Claude Glasses for me
```

Claude reads [AGENTS.md](AGENTS.md), installs everything and tells you when to tap something on your phone.

<details>
<summary><b>По-русски</b></summary>

1. Сверху нажми **Code → Download ZIP** и распакуй.
2. Открой папку в приложении Claude (вкладка Code) и напиши: **«Поставь мне Claude Glasses»**.
3. Claude сам всё установит и скажет, когда подключить айфон и нажать ▶.

Нужны Mac, iPhone с кабелем и подписка Claude. Очки необязательны, камера телефона работает так же.
</details>

<details>
<summary><b>For developers</b></summary>

```bash
brew install oven-sh/bun/bun xcodegen
cd ClaudeVision/channel && bun install && cd ../..
./start-visionclaude.sh                      # Claude Code + channel, dashboard on :18790
cd ClaudeVision/ios && xcodegen generate     # set your team + bundle ID in project.yml first
```

The app's Settings take the host, the port `18790` and the token from the dashboard. Live voice through Gemini Live or OpenAI Realtime, and use away from home over Tailscale Funnel, are both covered in [AGENTS.md](AGENTS.md#optional-live-voice).

```
ClaudeVision/
├── channel/   Claude Code channel: WebSocket + dashboard (extras/funnel-gate.ts = live voice gate)
├── server/    standalone gateway on an Anthropic API key, no Claude Code needed
└── ios/       SwiftUI app (project.yml → xcodegen)
```
</details>

<details>
<summary><b>What's new compared with VisionClaude</b></summary>

| | VisionClaude | Claude Glasses |
|---|---|---|
| Setup | manual | one sentence to any coding agent ([AGENTS.md](AGENTS.md)) |
| Glasses SDK | DAT 0.5 | DAT 1.1.1, Developer Mode without a Meta app |
| Voice | Apple speech → Claude → ElevenLabs | plus Gemini Live and OpenAI Realtime |
| Away from home | same Wi-Fi only | Tailscale Funnel gate |
| Language | English | English and Russian |
| Stack | Anthropic SDK 0.39, Express 4, Xcode 26 | Anthropic SDK 1.19, Express 5, TypeScript 7, Xcode 27.2 |

The original commit history is kept.
</details>

---

<sub>MIT. Original © MR Dula Solutions ([VisionClaude](https://github.com/mrdulasolutions/visionclaude)), changes © Magomed Kurbaitaev. Uses the [Meta Wearables Device Access Toolkit](https://github.com/meta/meta-wearables-dat-ios). Not affiliated with Anthropic, Meta, Google or OpenAI.</sub>
