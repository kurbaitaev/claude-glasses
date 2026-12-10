#!/usr/bin/env bun
/**
 * VisionClaude Channel for Claude Code.
 *
 * Bridges an iOS app (camera + voice + Meta Ray-Ban glasses) into a running
 * Claude Code session via the MCP channel contract. Messages from the phone
 * arrive over WebSocket/HTTP and are pushed as channel notifications. Claude
 * replies via the reply tool, which forwards back to the iOS app.
 *
 * Supports:
 *  - Text messages (voice transcriptions)
 *  - Image uploads (camera frames, glasses frames)
 *  - Voice + image combo (describe what I see)
 *  - File attachments
 *  - TTS for voice responses (OpenAI, Gemini or ElevenLabs)
 */

import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { ListToolsRequestSchema, CallToolRequestSchema } from "@modelcontextprotocol/sdk/types.js";
import { readFileSync, writeFileSync, mkdirSync, statSync, copyFileSync, existsSync } from "fs";
import { homedir, networkInterfaces } from "os";
import { join, extname, basename } from "path";
import type { ServerWebSocket } from "bun";

// ── Config ──────────────────────────────────────────────────────────────────
const PORT = Number(process.env.VISIONCLAUDE_PORT ?? 18790);
const STATE_DIR = join(homedir(), ".claude", "channels", "visionclaude");
const INBOX_DIR = join(STATE_DIR, "inbox"); // images from phone
const OUTBOX_DIR = join(STATE_DIR, "outbox"); // files from Claude
const ENV_FILE = join(STATE_DIR, ".env");

// Load .env for ElevenLabs key
try {
  for (const line of readFileSync(ENV_FILE, "utf8").split("\n")) {
    const m = line.match(/^(\w+)=(.*)$/);
    if (m && process.env[m[1]] === undefined) process.env[m[1]] = m[2];
  }
} catch {}

let ELEVENLABS_KEY = process.env.ELEVENLABS_API_KEY ?? "";
const ELEVENLABS_VOICE = process.env.ELEVENLABS_VOICE_ID ?? "XB0fDUnXU5powFXDhCwa"; // Charlotte
const ELEVENLABS_MODEL = "eleven_flash_v2_5";

// OpenAI key: env var, else ~/.config/openai/key (whole file is the key)
function readKeyFile(path: string): string {
  try {
    return readFileSync(path, "utf8").trim();
  } catch {
    return "";
  }
}
const OPENAI_KEY =
  process.env.OPENAI_API_KEY || readKeyFile(join(homedir(), ".config", "openai", "key"));
const OPENAI_TTS_MODEL = process.env.OPENAI_TTS_MODEL ?? "gpt-4o-mini-tts";
const OPENAI_TTS_VOICE = process.env.OPENAI_TTS_VOICE ?? "ash";
const OPENAI_TTS_INSTRUCTIONS =
  process.env.OPENAI_TTS_INSTRUCTIONS ??
  "Speak naturally and warmly, like a friend talking through earbuds. Native pronunciation in whatever language the text is in.";
const GEMINI_KEY = process.env.GEMINI_API_KEY ?? "";
const GEMINI_TTS_MODEL = process.env.GEMINI_TTS_MODEL ?? "gemini-2.5-flash-preview-tts";
const GEMINI_TTS_VOICE = process.env.GEMINI_TTS_VOICE ?? "Charon";

type TTSProvider = "openai" | "gemini" | "elevenlabs";
// TTS_PROVIDER picks one explicitly; otherwise the first provider with a key, in this order.
function ttsOrder(): TTSProvider[] {
  const have: Record<TTSProvider, boolean> = {
    openai: !!OPENAI_KEY,
    gemini: !!GEMINI_KEY,
    elevenlabs: !!ELEVENLABS_KEY,
  };
  const pref = process.env.TTS_PROVIDER as TTSProvider | undefined;
  const order: TTSProvider[] = ["openai", "gemini", "elevenlabs"];
  const sorted = pref && order.includes(pref) ? [pref, ...order.filter((p) => p !== pref)] : order;
  return sorted.filter((p) => have[p]);
}

// ── Auth ──────────────────────────────────────────────────────────────────
// Generate a random token on first run, save it, reuse on restarts
function loadOrCreateToken(): string {
  const tokenFile = join(STATE_DIR, ".channel-token");
  try {
    const existing = readFileSync(tokenFile, "utf8").trim();
    if (existing.length >= 16) return existing;
  } catch {}
  // Generate a 32-char hex token
  const token = Array.from(crypto.getRandomValues(new Uint8Array(16)))
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
  mkdirSync(STATE_DIR, { recursive: true });
  writeFileSync(tokenFile, token, { mode: 0o600 });
  return token;
}
const CHANNEL_TOKEN = process.env.VISIONCLAUDE_TOKEN ?? loadOrCreateToken();

function checkAuth(req: Request): boolean {
  // Check Authorization header: "Bearer <token>"
  const authHeader = req.headers.get("authorization");
  if (authHeader === `Bearer ${CHANNEL_TOKEN}`) return true;
  // Check query param: ?token=<token>
  const url = new URL(req.url);
  if (url.searchParams.get("token") === CHANNEL_TOKEN) return true;
  return false;
}

function isLoopback(
  req: Request,
  server: { requestIP(r: Request): { address: string } | null },
): boolean {
  // Decide by the real peer address, never by the Host header (which any LAN client can fake).
  const addr = server.requestIP(req)?.address ?? "";
  return addr === "127.0.0.1" || addr === "::1" || addr === "::ffff:127.0.0.1";
}

const MAX_BODY_BYTES = 25 * 1024 * 1024; // 25 MB: camera frames are ~100-500 KB

function unauthorized(): Response {
  return Response.json(
    {
      error: "unauthorized",
      hint: "Set the channel token in iOS app Settings → Channel Token",
    },
    { status: 401 },
  );
}

// ── Types ───────────────────────────────────────────────────────────────────
type WireOut =
  | { type: "reply"; id: string; text: string; audio_url?: string }
  | { type: "status"; status: string }
  | { type: "thinking"; text: string };

const clients = new Set<ServerWebSocket<unknown>>();
let seq = 0;

// Activity log (last 50 messages)
type ActivityEntry = {
  ts: string;
  direction: "in" | "out";
  source: string;
  text: string;
  hasImage?: boolean;
};
const activityLog: ActivityEntry[] = [];
function logActivity(entry: ActivityEntry) {
  activityLog.unshift(entry);
  if (activityLog.length > 50) activityLog.length = 50;
}

function nextId() {
  return `vc${Date.now()}-${++seq}`;
}

function broadcast(m: WireOut) {
  const data = JSON.stringify(m);
  for (const ws of clients) if (ws.readyState === 1) ws.send(data);
}

function log(msg: string) {
  process.stderr.write(`[visionclaude] ${msg}\n`);
}

// ── TTS (OpenAI → Gemini → ElevenLabs, first that works) ─────────────────────
function saveAudio(buf: Buffer, ext: string): string {
  mkdirSync(OUTBOX_DIR, { recursive: true });
  const name = `tts-${Date.now()}.${ext}`;
  writeFileSync(join(OUTBOX_DIR, name), buf);
  return `/files/${name}`;
}

async function ttsOpenAI(text: string): Promise<string> {
  const resp = await fetch("https://api.openai.com/v1/audio/speech", {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      Authorization: `Bearer ${OPENAI_KEY}`,
    },
    body: JSON.stringify({
      model: OPENAI_TTS_MODEL,
      voice: OPENAI_TTS_VOICE,
      input: text.slice(0, 4000),
      instructions: OPENAI_TTS_INSTRUCTIONS,
      response_format: "mp3",
    }),
  });
  if (!resp.ok) throw new Error(`openai ${resp.status}: ${(await resp.text()).slice(0, 200)}`);
  return saveAudio(Buffer.from(await resp.arrayBuffer()), "mp3");
}

// Gemini returns raw 16-bit PCM (mono, 24 kHz); wrap it in a WAV header so AVAudioPlayer can play it.
function pcmToWav(pcm: Buffer, rate = 24000): Buffer {
  const h = Buffer.alloc(44);
  h.write("RIFF", 0);
  h.writeUInt32LE(36 + pcm.length, 4);
  h.write("WAVE", 8);
  h.write("fmt ", 12);
  h.writeUInt32LE(16, 16);
  h.writeUInt16LE(1, 20);
  h.writeUInt16LE(1, 22);
  h.writeUInt32LE(rate, 24);
  h.writeUInt32LE(rate * 2, 28);
  h.writeUInt16LE(2, 32);
  h.writeUInt16LE(16, 34);
  h.write("data", 36);
  h.writeUInt32LE(pcm.length, 40);
  return Buffer.concat([h, pcm]);
}

async function ttsGemini(text: string): Promise<string> {
  const resp = await fetch(
    `https://generativelanguage.googleapis.com/v1beta/models/${GEMINI_TTS_MODEL}:generateContent`,
    {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "x-goog-api-key": GEMINI_KEY,
      },
      body: JSON.stringify({
        contents: [{ parts: [{ text: text.slice(0, 4000) }] }],
        generationConfig: {
          responseModalities: ["AUDIO"],
          speechConfig: {
            voiceConfig: {
              prebuiltVoiceConfig: { voiceName: GEMINI_TTS_VOICE },
            },
          },
        },
      }),
    },
  );
  if (!resp.ok) throw new Error(`gemini ${resp.status}: ${(await resp.text()).slice(0, 200)}`);
  const json = (await resp.json()) as any;
  const part = json?.candidates?.[0]?.content?.parts?.find((p: any) => p.inlineData?.data);
  if (!part) throw new Error("gemini: no audio in response");
  const rate = Number(/rate=(\d+)/.exec(part.inlineData.mimeType ?? "")?.[1] ?? 24000);
  return saveAudio(pcmToWav(Buffer.from(part.inlineData.data, "base64"), rate), "wav");
}

async function ttsElevenLabs(text: string): Promise<string> {
  const resp = await fetch(`https://api.elevenlabs.io/v1/text-to-speech/${ELEVENLABS_VOICE}`, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      "xi-api-key": ELEVENLABS_KEY,
    },
    body: JSON.stringify({
      text: text.slice(0, 2000),
      model_id: ELEVENLABS_MODEL,
      voice_settings: { stability: 0.5, similarity_boost: 0.75 },
    }),
  });
  if (!resp.ok) throw new Error(`elevenlabs ${resp.status}`);
  return saveAudio(Buffer.from(await resp.arrayBuffer()), "mp3");
}

const TTS_IMPL: Record<TTSProvider, (t: string) => Promise<string>> = {
  openai: ttsOpenAI,
  gemini: ttsGemini,
  elevenlabs: ttsElevenLabs,
};

async function generateTTS(text: string): Promise<string | undefined> {
  for (const p of ttsOrder()) {
    try {
      return await TTS_IMPL[p](text);
    } catch (e) {
      log(`TTS error (${p}): ${e}`);
    }
  }
  return undefined; // phone falls back to Apple TTS
}

// ── MCP Channel Server ──────────────────────────────────────────────────────
const mcp = new Server(
  { name: "visionclaude", version: "1.0.0" },
  {
    capabilities: {
      tools: {},
      experimental: { "claude/channel": {} },
    },
    instructions: [
      "VisionClaude bridges an iOS app with camera, voice, and Meta Ray-Ban glasses.",
      "",
      'Messages arrive as <channel source="visionclaude" ...>.',
      "If the tag has a file_path attribute, Read that file — it is an image from the phone camera or glasses.",
      "",
      "IMPORTANT VISION INSTRUCTIONS:",
      "- When an image is attached, ALWAYS describe what you see with high specificity.",
      "- Read all visible text exactly (signs, screens, labels, brands, prices).",
      '- Use proper nouns: "silver MacBook Pro" not "a laptop", "iPhone 15 Pro" not "a phone".',
      '- Note spatial relationships: "to the left of", "behind the", "on top of".',
      "- Be conversational — the user is wearing glasses or holding a phone, speak naturally.",
      "",
      "Reply ONLY through the reply tool — your transcript output never reaches the iOS app.",
      "Keep replies concise (1-3 sentences) for voice responses unless asked for detail.",
      "Always reply in the language the user spoke (Russian in -> Russian out). The phone reads replies aloud.",
      `The iOS app connects via WebSocket at ws://localhost:${PORT}/ws.`,
    ].join("\n"),
  },
);

// ── Tools: reply + reply_with_voice ─────────────────────────────────────────
mcp.setRequestHandler(ListToolsRequestSchema, async () => ({
  tools: [
    {
      name: "reply",
      description:
        "Send a text reply to the VisionClaude iOS app. TTS audio is generated automatically (OpenAI, Gemini or ElevenLabs, whichever key is set).",
      inputSchema: {
        type: "object",
        properties: {
          text: { type: "string", description: "The reply text" },
          reply_to: {
            type: "string",
            description: "Message ID to reply to (optional)",
          },
          files: {
            type: "array",
            items: { type: "string" },
            description: "File paths to attach",
          },
        },
        required: ["text"],
      },
    },
    {
      name: "edit_message",
      description: "Edit a previously sent reply.",
      inputSchema: {
        type: "object",
        properties: {
          message_id: { type: "string" },
          text: { type: "string" },
        },
        required: ["message_id", "text"],
      },
    },
  ],
}));

mcp.setRequestHandler(CallToolRequestSchema, async (req) => {
  const args = (req.params.arguments ?? {}) as Record<string, unknown>;
  try {
    switch (req.params.name) {
      case "reply": {
        const text = args.text as string;
        const id = nextId();

        // Generate TTS audio in parallel
        const audioPromise = generateTTS(text);

        // Handle file attachments
        const files = (args.files as string[] | undefined) ?? [];
        if (files[0]) {
          mkdirSync(OUTBOX_DIR, { recursive: true });
          const ext = extname(files[0]).toLowerCase();
          const out = `${Date.now()}-${Math.random().toString(36).slice(2, 8)}${ext}`;
          copyFileSync(files[0], join(OUTBOX_DIR, out));
        }

        const audioUrl = await audioPromise;
        broadcast({ type: "reply", id, text, audio_url: audioUrl });
        logActivity({
          ts: new Date().toISOString(),
          direction: "out",
          source: "claude",
          text: text.slice(0, 100),
        });
        log(`→ reply: ${text.slice(0, 80)}${text.length > 80 ? "..." : ""}`);

        return {
          content: [
            {
              type: "text",
              text: `sent ${id}${audioUrl ? " (with audio)" : ""}`,
            },
          ],
        };
      }

      case "edit_message": {
        broadcast({
          type: "reply",
          id: args.message_id as string,
          text: args.text as string,
        });
        return { content: [{ type: "text", text: "ok" }] };
      }

      default:
        return {
          content: [{ type: "text", text: `unknown: ${req.params.name}` }],
          isError: true,
        };
    }
  } catch (err) {
    return {
      content: [
        {
          type: "text",
          text: `${req.params.name}: ${err instanceof Error ? err.message : err}`,
        },
      ],
      isError: true,
    };
  }
});

// Connect MCP over stdio
await mcp.connect(new StdioServerTransport());

// ── Deliver messages from iOS to Claude ─────────────────────────────────────
function deliver(
  id: string,
  text: string,
  source: "iphone" | "rayban",
  image?: { path: string; name: string },
): void {
  void mcp.notification({
    method: "notifications/claude/channel",
    params: {
      content: text || (image ? `(image from ${source})` : "(empty)"),
      meta: {
        chat_id: source,
        message_id: id,
        user: "phone",
        source,
        ts: new Date().toISOString(),
        ...(image ? { file_path: image.path } : {}),
      },
    },
  });
  log(`← ${source}: ${text.slice(0, 60)}${image ? ` [+image: ${image.name}]` : ""}`);
}

// ── HTTP + WebSocket Server ─────────────────────────────────────────────────
function mime(ext: string) {
  const m: Record<string, string> = {
    ".jpg": "image/jpeg",
    ".jpeg": "image/jpeg",
    ".png": "image/png",
    ".gif": "image/gif",
    ".webp": "image/webp",
    ".mp3": "audio/mpeg",
    ".wav": "audio/wav",
    ".mp4": "video/mp4",
    ".pdf": "application/pdf",
    ".txt": "text/plain",
  };
  return m[ext] ?? "application/octet-stream";
}

Bun.serve({
  port: PORT,
  hostname: process.env.VISIONCLAUDE_HOST ?? "::", // IPv4 + IPv6: LAN and Tailscale (iOS prefers the IPv6 Tailscale address)
  maxRequestBodySize: MAX_BODY_BYTES,
  async fetch(req, server) {
    const url = new URL(req.url);

    // ── WebSocket upgrade ───────────────────────────────────────────────
    if (url.pathname === "/ws") {
      if (!checkAuth(req)) return unauthorized();
      if (server.upgrade(req)) return;
      return new Response("upgrade failed", { status: 400 });
    }

    // ── Health check (no auth — just a ping) ─────────────────────────
    if (url.pathname === "/health") {
      return Response.json({
        status: "ok",
        mode: "channel",
        clients: clients.size,
        tts: ttsOrder().length > 0,
        tts_provider: ttsOrder()[0] ?? "apple",
        auth: "required",
      });
    }

    // ── Local IP endpoint ─────────────────────────────────────────────
    if (url.pathname === "/local-ip") {
      const nets = networkInterfaces();
      const ips: string[] = [];
      for (const name of Object.keys(nets)) {
        for (const net of nets[name] ?? []) {
          if (net.family === "IPv4" && !net.internal) ips.push(net.address);
        }
      }
      return Response.json({ ips, preferred: ips[0] ?? "unknown" });
    }

    // ── Token endpoint (localhost only — so user can grab it) ────────
    if (url.pathname === "/token") {
      if (!isLoopback(req, server)) {
        return Response.json({ error: "token only available from localhost" }, { status: 403 });
      }
      return Response.json({ token: CHANNEL_TOKEN });
    }

    // ── Serve files (TTS audio, attachments) ────────────────────────────
    if (url.pathname.startsWith("/files/")) {
      if (!checkAuth(req)) return unauthorized();
      const f = url.pathname.slice(7);
      if (f.includes("..") || f.includes("/")) return new Response("bad", { status: 400 });
      try {
        return new Response(readFileSync(join(OUTBOX_DIR, f)), {
          headers: {
            "content-type": mime(extname(f).toLowerCase()),
          },
        });
      } catch {
        return new Response("404", { status: 404 });
      }
    }

    // ── Auth-protected endpoints ────────────────────────────────────────
    if (["/upload", "/message"].some((p) => url.pathname.startsWith(p)) && !checkAuth(req)) {
      return unauthorized();
    }

    // ── Image upload from iOS app ───────────────────────────────────────
    if (url.pathname === "/upload" && req.method === "POST") {
      return (async () => {
        const form = await req.formData();
        const id = String(form.get("id") ?? nextId());
        const text = String(form.get("text") ?? "");
        const source = String(form.get("source") ?? "iphone") as "iphone" | "rayban";
        const f = form.get("image") ?? form.get("file");

        let image: { path: string; name: string } | undefined;
        if (f instanceof File && f.size > 0) {
          mkdirSync(INBOX_DIR, { recursive: true });
          const ext = extname(f.name).toLowerCase() || ".jpg";
          const path = join(INBOX_DIR, `${Date.now()}-${source}${ext}`);
          writeFileSync(path, Buffer.from(await f.arrayBuffer()));
          image = { path, name: f.name };
          log(`📷 saved ${source} image: ${path} (${(f.size / 1024).toFixed(0)}KB)`);
        }

        deliver(id, text, source, image);
        return new Response(null, { status: 204 });
      })();
    }

    // ── Text-only message via POST ──────────────────────────────────────
    if (url.pathname === "/message" && req.method === "POST") {
      return (async () => {
        const body = (await req.json()) as {
          text?: string;
          source?: string;
          id?: string;
        };
        const id = body.id ?? nextId();
        const source = (body.source ?? "iphone") as "iphone" | "rayban";
        const text = body.text ?? "";
        deliver(id, text, source);
        logActivity({
          ts: new Date().toISOString(),
          direction: "in",
          source,
          text: text.slice(0, 100),
        });
        return Response.json({
          ok: true,
          id,
          delivered_to: clients.size,
          clients: clients.size,
        });
      })();
    }

    // ── Activity log ─────────────────────────────────────────────────────
    if (url.pathname === "/activity") {
      if (!checkAuth(req)) return unauthorized();
      return Response.json({ activity: activityLog });
    }

    // ── Send iMessage/SMS via AppleScript ──────────────────────────────
    if (url.pathname === "/send-sms" && req.method === "POST") {
      if (!checkAuth(req)) return unauthorized();
      try {
        const body = (await req.json()) as { phone?: string; message?: string };
        if (!body.phone || !body.message) {
          return Response.json({ error: "missing phone or message" }, { status: 400 });
        }
        // Support both phone numbers and email addresses (Apple ID)
        const recipient = body.phone.includes("@")
          ? body.phone.trim() // email — use as-is
          : body.phone.replace(/[^0-9+]/g, ""); // phone — strip non-numeric
        const esc = (v: string) => v.replace(/\\/g, "\\\\").replace(/"/g, '\\"');
        if (!/^[A-Za-z0-9._%+\-@]+$/.test(recipient)) {
          return Response.json({ error: "invalid recipient" }, { status: 400 });
        }
        const msg = esc(body.message); // escape for AppleScript
        const script = `
          tell application "Messages"
            set targetService to 1st service whose service type = iMessage
            set targetBuddy to buddy "${recipient}" of targetService
            send "${msg}" to targetBuddy
          end tell
        `;
        const proc = Bun.spawn(["osascript", "-e", script], {
          stderr: "pipe",
          stdout: "pipe",
        });
        const exitCode = await proc.exited;
        if (exitCode === 0) {
          logActivity({
            ts: new Date().toISOString(),
            direction: "out",
            source: "imessage",
            text: `→ ${recipient}: ${body.message.slice(0, 60)}`,
          });
          return Response.json({ ok: true, method: "imessage" });
        } else {
          const stderr = await new Response(proc.stderr).text();
          return Response.json(
            { ok: false, error: stderr.trim() || "AppleScript failed" },
            { status: 500 },
          );
        }
      } catch (e) {
        return Response.json({ error: String(e) }, { status: 500 });
      }
    }

    // ── CORS preflight ──────────────────────────────────────────────────
    if (req.method === "OPTIONS") {
      return new Response(null, {
        headers: {
          "access-control-allow-origin": "*",
          "access-control-allow-methods": "GET, POST, OPTIONS",
          "access-control-allow-headers": "content-type",
        },
      });
    }

    // ── Save ElevenLabs key ─────────────────────────────────────────────
    if (url.pathname === "/config/tts" && req.method === "POST") {
      if (!checkAuth(req)) return unauthorized();
      try {
        const body = (await req.json()) as { key?: string };
        if (!body.key) return Response.json({ error: "missing key" }, { status: 400 });
        mkdirSync(STATE_DIR, { recursive: true });
        // Read existing .env, update or add ELEVENLABS_API_KEY
        let envContent = "";
        try {
          envContent = readFileSync(ENV_FILE, "utf8");
        } catch {}
        if (envContent.includes("ELEVENLABS_API_KEY=")) {
          envContent = envContent.replace(
            /ELEVENLABS_API_KEY=.*/,
            `ELEVENLABS_API_KEY=${body.key}`,
          );
        } else {
          envContent += `\nELEVENLABS_API_KEY=${body.key}`;
        }
        writeFileSync(ENV_FILE, envContent.trim() + "\n", { mode: 0o600 });
        // Update in-memory key immediately — no restart needed
        ELEVENLABS_KEY = body.key;
        process.env.ELEVENLABS_API_KEY = body.key;
        log(`🎙 ElevenLabs key updated (live, no restart needed)`);
        return Response.json({ ok: true, applied: true });
      } catch (e) {
        return Response.json({ error: String(e) }, { status: 500 });
      }
    }

    // ── Root: show status page ──────────────────────────────────────────
    if (url.pathname === "/") {
      try {
        const html = readFileSync(join(import.meta.dir, "status.html"), "utf8");
        return new Response(html, {
          headers: { "content-type": "text/html; charset=utf-8" },
        });
      } catch {
        return new Response("Status page not found", { status: 500 });
      }
    }

    return new Response("404", { status: 404 });
  },

  websocket: {
    maxPayloadLength: MAX_BODY_BYTES,
    open: (ws) => {
      clients.add(ws);
      log(`📱 client connected (${clients.size} total)`);
      ws.send(JSON.stringify({ type: "status", status: "connected" }));
    },
    close: (ws) => {
      clients.delete(ws);
      log(`📱 client disconnected (${clients.size} total)`);
    },
    message: (_, raw) => {
      try {
        const msg = JSON.parse(String(raw)) as {
          id?: string;
          text?: string;
          source?: string;
          image?: string; // base64
        };
        const id = msg.id ?? nextId();
        const source = (msg.source ?? "iphone") as "iphone" | "rayban";

        // If image is included as base64, save to disk
        let image: { path: string; name: string } | undefined;
        if (msg.image) {
          mkdirSync(INBOX_DIR, { recursive: true });
          const buf = Buffer.from(msg.image, "base64");
          const path = join(INBOX_DIR, `${Date.now()}-${source}.jpg`);
          writeFileSync(path, buf);
          image = { path, name: `${source}-frame.jpg` };
          log(`📷 saved ${source} frame via WS (${(buf.length / 1024).toFixed(0)}KB)`);
        }

        if (msg.text?.trim() || image) {
          deliver(id, msg.text?.trim() ?? "", source, image);
        }
      } catch (e) {
        log(`WS parse error: ${e}`);
      }
    },
  },
});

log(`🚀 VisionClaude channel running on http://[::]:${PORT}`);
log(`   WebSocket: ws://localhost:${PORT}/ws`);
log(`   Health:    http://localhost:${PORT}/health`);
log(`   Upload:    POST http://localhost:${PORT}/upload`);
log(
  `   TTS:       ${ttsOrder().length ? `✅ ${ttsOrder().join(" → ")}` : "❌ none (phone uses Apple TTS)"}`,
);
log(``);
log(
  `   🔐 Channel Token: ${CHANNEL_TOKEN.slice(0, 4)}… (full token on the dashboard, localhost only)`,
);
log(`   Dashboard:  http://localhost:${PORT}`);
log(`   Enter token in iOS app → Settings → Channel Token`);

// Auto-open dashboard in default browser
if (!process.env.VISIONCLAUDE_NO_OPEN) {
  Bun.spawn(["open", `http://localhost:${PORT}`], {
    stdout: "ignore",
    stderr: "ignore",
  });
}
