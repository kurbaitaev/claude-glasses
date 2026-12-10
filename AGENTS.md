# Setup runbook for AI agents (Claude Code, Codex, Cursor…)

The user asked you to set up Claude Glasses. Assume they are **not technical** and have nothing installed except what is listed under "User must have". Do every step you can yourself. Stop only for steps that need their hands (password, Apple ID, tapping on the iPhone or glasses), and give them one short instruction at a time, in their language.

Goal (done when): the Claude Glasses app runs on their iPhone, shows a green "connected" dot, and answers "What am I looking at?" out loud.

## User must have
- A Mac, an iPhone with its cable, a Claude plan that includes Claude Code.
- Ray-Ban Meta glasses are optional: the iPhone camera works the same way.

## Steps

1. **Xcode.** Check with `ls /Applications | grep -i '^Xcode'`.
   - If it's missing, run `open "macappstore://apps.apple.com/app/id497799835"` and tell the user: "Install Xcode, it's free and big, about 30 minutes. Tell me when it's done."
   - Then run `sudo xcodebuild -license accept && xcodebuild -runFirstLaunch && xcodebuild -downloadPlatform iOS`. This needs their Mac password, so open it in Terminal for them if your shell can't prompt.
2. **Homebrew.** Check with `command -v brew`.
   - If it's missing, open Terminal with `/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"`. It asks for the Mac password.
   - Afterwards, add brew to PATH as its installer prints.
3. **Tools.** Run `brew install oven-sh/bun/bun xcodegen`.
4. **Claude Code CLI.** The channel needs the CLI flag. Check with `command -v claude`; if it's missing, run `curl -fsSL https://claude.ai/install.sh | bash`. The user signs in on first run.
5. **Channel dependencies.** Run `cd ClaudeVision/channel && bun install`.
6. **Signing.** Ask the user to open Xcode → Settings → Accounts → **+** → Apple ID. A free Apple ID works.
   - Then find the team ID with `defaults read com.apple.dt.Xcode IDEProvisioningTeamByIdentifier`, or with `security find-identity -v -p codesigning`.
   - In `ClaudeVision/ios/project.yml`, set:
     - `DEVELOPMENT_TEAM` to that team ID;
     - `PRODUCT_BUNDLE_IDENTIFIER` to something unique: `com.<mac-username>.claudeglasses`;
     - `bundleIdPrefix` to `com.<mac-username>`.
   - Run `cd ClaudeVision/ios && xcodegen generate`.
7. **iPhone.** Ask the user to:
   - plug in the iPhone, tap **Trust**;
   - turn on Settings → Privacy & Security → **Developer Mode** (the iPhone restarts).
   
   Then build and install:
   ```bash
   xcrun devicectl list devices
   xcodebuild -project ClaudeVision/ios/ClaudeVision.xcodeproj -scheme ClaudeVision \
     -destination 'platform=iOS,id=<device id>' -allowProvisioningUpdates -derivedDataPath /tmp/cg build
   xcrun devicectl device install app --device <device id> /tmp/cg/Build/Products/Debug-iphoneos/ClaudeVision.app
   ```
   If the CLI build fails on signing, run `open ClaudeVision/ios/ClaudeVision.xcodeproj` and have the user press ▶.

   With a free Apple ID, the user must then trust the app once: iPhone Settings → General → VPN & Device Management → their Apple ID → Trust.
8. **Start the bridge.** From the repo root, run `open -a Terminal ./start-visionclaude.sh`. It starts Claude Code with the channel and must stay open.
   - Dashboard: http://localhost:18790
   - Token: `cat ~/.claude/channels/visionclaude/.channel-token`
   - Mac address: `echo "$(scutil --get LocalHostName).local"`
9. **Connect.** Tell the user to open the app → Settings and enter:
   - Host: the Mac address
   - Port: `18790`
   - Token: the token

   Then tap Connect. The iPhone and the Mac must be on the same Wi-Fi.
10. **Glasses (optional).** Ask the user to:
    - pair the glasses in the Meta AI app;
    - open Meta AI → glasses settings → **Developer Mode** on;
    - in Claude Glasses, tap Settings → **Connect Glasses via Meta AI** → approve;
    - set Camera source to **Meta Ray-Ban**.
11. **Test.** The user points the camera at something and asks "What am I looking at?"

## Optional: live voice
Faster, natural voice through Gemini Live or OpenAI Realtime. It needs the user's own API key; never print it back. Steps:
- Store the key in their shell profile (`GEMINI_API_KEY` or `OPENAI_API_KEY`).
- Run `bun ClaudeVision/channel/extras/funnel-gate.ts`.
- For use outside home Wi-Fi, run `tailscale funnel --bg --https=8443 18791`. Then the app's Host is `<mac>.<tailnet>.ts.net` and Port is `8443`.

## When something breaks
| Symptom | Fix |
|---|---|
| App shows "server unreachable" | Same Wi-Fi? Is the `start-visionclaude.sh` window still open? Check host with `scutil --get LocalHostName` |
| "Untrusted developer" on iPhone | Settings → General → VPN & Device Management → Trust |
| Signing error in Xcode | Team not set or bundle ID taken: pick a more unique `PRODUCT_BUNDLE_IDENTIFIER` |
| Microphone or camera red | iPhone Settings → Claude Glasses → allow Microphone, Camera, Speech Recognition, Bluetooth |
| Glasses not found | Developer Mode on in Meta AI; restart the glasses (hold the button 15 s) |
| App expired after 7 days | Free Apple ID limit: reinstall (step 7) |

The code layout and the developer details are in [README.md](README.md).
