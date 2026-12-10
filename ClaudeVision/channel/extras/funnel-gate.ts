// Public gate for Tailscale Funnel (https://<your-mac>.<tailnet>.ts.net:8443 -> 127.0.0.1:18791).
// Forwards only the phone's endpoints to the channel server on 127.0.0.1:18790.
// Everything else (dashboard, /token, /send-sms, /config) stays local-only.
const UP = 'http://127.0.0.1:18790'
// ── Realistic voice: add OpenAI (default) or Gemini TTS to replies that have no audio ──
import { mkdirSync, readFileSync } from 'fs'
const HOME = process.env.HOME!
const VOICE_DIR = HOME + '/.claude/channels/visionclaude/voice'
mkdirSync(VOICE_DIR, { recursive: true })
const ENGINE = process.env.VC_TTS ?? 'openai' // 'openai' | 'gemini' | 'off'
const OPENAI_VOICE = process.env.VC_OPENAI_VOICE ?? 'ash'
const GEMINI_VOICE = process.env.VC_GEMINI_VOICE ?? 'Charon'
const readKey = (f: string) => { try { return readFileSync(f, 'utf8').trim() } catch { return '' } }
const OPENAI_KEY = process.env.OPENAI_API_KEY || readKey(HOME + '/.config/openai/key')
const GEMINI_KEY = process.env.GEMINI_API_KEY ?? ''
const channelToken = () => readKey(HOME + '/.claude/channels/visionclaude/.channel-token')
const STYLE = 'Говори естественно, как живой друг рядом: тепло, спокойно, без дикторской интонации. Speak in the language of the text.'
async function tts(text: string): Promise<string | undefined> {
  try {
    const name = `v-${Date.now()}-${Math.random().toString(36).slice(2, 8)}.mp3`
    if (ENGINE === 'openai' && OPENAI_KEY) {
      const r = await fetch('https://api.openai.com/v1/audio/speech', { method: 'POST',
        headers: { authorization: `Bearer ${OPENAI_KEY}`, 'content-type': 'application/json' },
        body: JSON.stringify({ model: 'gpt-4o-mini-tts-2025-12-15', voice: OPENAI_VOICE, input: text, instructions: STYLE, response_format: 'mp3' }) })
      if (!r.ok) { console.log('openai tts', r.status); return }
      await Bun.write(`${VOICE_DIR}/${name}`, await r.arrayBuffer())
    } else if (ENGINE === 'gemini' && GEMINI_KEY) {
      const r = await fetch('https://generativelanguage.googleapis.com/v1beta/models/gemini-3.8-flash-tts:generateContent', { method: 'POST',
        headers: { 'x-goog-api-key': GEMINI_KEY, 'content-type': 'application/json' },
        body: JSON.stringify({ contents: [{ parts: [{ text: STYLE + '\n\n' + text }] }],
          generationConfig: { responseModalities: ['AUDIO'], speechConfig: { voiceConfig: { prebuiltVoiceConfig: { voiceName: GEMINI_VOICE } } } } }) })
      if (!r.ok) { console.log('gemini tts', r.status); return }
      const d: any = await r.json()
      const pcm = Buffer.from(d.candidates[0].content.parts[0].inlineData.data, 'base64')
      const p = Bun.spawn(['ffmpeg', '-loglevel', 'error', '-y', '-f', 's16le', '-ar', '24000', '-ac', '1', '-i', 'pipe:0', `${VOICE_DIR}/${name}`], { stdin: 'pipe' })
      p.stdin.write(pcm); p.stdin.end(); await p.exited
    } else return
    return `/voice/${name}`
  } catch (e) { console.log('tts error', e) }
}
// ── OpenAI Realtime: mint a short-lived key for the phone ──
const RT_MODEL = process.env.VC_RT_MODEL ?? 'gpt-realtime-2.1'
const RT_INSTRUCTIONS = `Ты — умный собеседник в очках Ray-Ban Meta. Ты эрудированный, быстрый и с характером: отвечаешь по делу, с конкретикой, как толковый друг, а не как колл-центр.
- Говори на языке пользователя (обычно русский). Коротко: 1-3 предложения, без списков. Если нужен ответ подлиннее — говори, но живо.
- Знания, советы, рецепты, спорт, история, факты, мнение — отвечай сам, сразу и уверенно. Подумай, прежде чем ответить.
- Ты сам НЕ видишь камеру. Если вопрос про то, что пользователь видит перед собой («что это», «что можно приготовить из этого», «прочитай»), или просит сделать что-то на его компьютере — вызови ask_claude, передай запрос дословно. Перед вызовом скажи 2-3 слова («Секунду, смотрю»).
- Ответ Claude перескажи своими словами, коротко и естественно, можешь добавить свой совет. Не говори «Claude сказал».
- Если перебивают — сразу замолкай.`
async function mintRealtime(): Promise<Response> {
  if (!OPENAI_KEY) return Response.json({ error: 'no OpenAI key on the Mac' }, { status: 500 })
  const r = await fetch('https://api.openai.com/v1/realtime/client_secrets', { method: 'POST',
    headers: { authorization: `Bearer ${OPENAI_KEY}`, 'content-type': 'application/json' },
    body: JSON.stringify({ expires_after: { anchor: 'created_at', seconds: 600 }, session: {
      type: 'realtime', model: RT_MODEL, instructions: RT_INSTRUCTIONS, reasoning: { effort: process.env.VC_RT_EFFORT ?? 'medium' },
      audio: {
        input: { format: { type: 'audio/pcm', rate: 24000 }, turn_detection: { type: 'semantic_vad' },
                 transcription: { model: 'gpt-4o-mini-transcribe' }, noise_reduction: { type: 'far_field' } },
        output: { format: { type: 'audio/pcm', rate: 24000 }, voice: process.env.VC_RT_VOICE ?? 'ash' },
      },
      tools: [{ type: 'function', name: 'ask_claude',
        description: 'Ask Claude, who sees the current frame from the glasses camera and can act on the user\'s Mac. Use for anything visual or any task.',
        parameters: { type: 'object', properties: { request: { type: 'string', description: 'The user\'s request, verbatim, in their language' } }, required: ['request'] } }],
      tool_choice: 'auto',
    } }) })
  const d: any = await r.json()
  if (!r.ok) { console.log('realtime mint', r.status, JSON.stringify(d).slice(0, 300)); return Response.json({ error: d?.error?.message ?? 'mint failed' }, { status: 502 }) }
  console.log('realtime key minted', RT_MODEL)
  return Response.json({ value: d.value, expires_at: d.expires_at, model: RT_MODEL })
}
// ── Gemini Live: one-use token + the setup message the phone sends first ──
const GL_MODEL = process.env.VC_GL_MODEL ?? 'gemini-4-live'
const GL_INSTRUCTIONS = `Ты — живой собеседник в умных очках Ray-Ban Meta. Ты видишь через камеру очков то же, что пользователь, кадры приходят постоянно.
Характер: умный, быстрый, с юмором и своим мнением, как толковый друг рядом. Не колл-центр, не «чем могу помочь».
- Говори на языке пользователя (обычно русский). Коротко: 1-3 живых предложения, без списков.
- Про то, что видно в камере, отвечай сам и конкретно: называй предметы, читай текст, советуй.
- Если просят сделать что-то на компьютере (найти файл, написать код, отправить, сохранить, открыть) — вызови ask_claude с просьбой дословно. Перед этим скажи 2-3 слова. Потом перескажи результат своими словами.
- Если перебивают — сразу замолкай.`
async function mintGemini(): Promise<Response> {
  if (!GEMINI_KEY) return Response.json({ error: 'no Gemini key on the Mac' }, { status: 500 })
  const r = await fetch('https://generativelanguage.googleapis.com/v1alpha/auth_tokens', { method: 'POST',
    headers: { 'x-goog-api-key': GEMINI_KEY, 'content-type': 'application/json' },
    body: JSON.stringify({ uses: 1, expireTime: new Date(Date.now() + 30 * 60e3).toISOString(),
      newSessionExpireTime: new Date(Date.now() + 2 * 60e3).toISOString() }) })
  const d: any = await r.json()
  if (!r.ok || !d.name) { console.log('gemini mint', r.status, JSON.stringify(d).slice(0, 300)); return Response.json({ error: d?.error?.message ?? 'mint failed' }, { status: 502 }) }
  const setup = { setup: {
    model: 'models/' + GL_MODEL,
    generationConfig: { responseModalities: ['AUDIO'],
      speechConfig: { voiceConfig: { prebuiltVoiceConfig: { voiceName: process.env.VC_GL_VOICE ?? 'Charon' } } } },
    systemInstruction: { parts: [{ text: GL_INSTRUCTIONS }] },
    tools: [{ functionDeclarations: [{ name: 'ask_claude',
      description: "Hand a task on the user's Mac (files, code, messages, notes, apps) to Claude, who can act there. Returns the result text.",
      parameters: { type: 'OBJECT', properties: { request: { type: 'STRING', description: "The user's request, verbatim" } }, required: ['request'] } }] }],
    inputAudioTranscription: {}, outputAudioTranscription: {},
    contextWindowCompression: { slidingWindow: {} },
    realtimeInputConfig: { automaticActivityDetection: { prefixPaddingMs: 100, silenceDurationMs: 500 } },
  } }
  console.log('gemini token minted', GL_MODEL)
  return Response.json({ token: d.name, model: GL_MODEL, setup })
}
async function withVoice(raw: string): Promise<string> {
  try {
    const m = JSON.parse(raw)
    if (m?.type === 'reply' && !m.audio_url && m.text) {
      const t0 = Date.now(); const url = await tts(m.text)
      if (url) { m.audio_url = url; console.log(`voice ${ENGINE} ${Date.now() - t0}ms`) }
      return JSON.stringify(m)
    }
  } catch {}
  return raw
}
const ALLOW = (p: string) => p === '/ws' || p === '/health' || p === '/upload' || p === '/message' || p.startsWith('/files/')
type D = { up?: WebSocket; q: (string | Uint8Array)[]; path: string; auth: string | null; rt?: boolean }
Bun.serve<D>({
  hostname: '127.0.0.1', port: 18791, maxRequestBodySize: 25 * 1024 * 1024,
  async fetch(req, server) {
    const url = new URL(req.url)
    if (url.pathname.startsWith('/voice/')) {
      const tok = url.searchParams.get('token') ?? (req.headers.get('authorization') ?? '').replace(/^Bearer /, '')
      if (!tok || tok !== channelToken()) return new Response('unauthorized', { status: 401 })
      const f = Bun.file(VOICE_DIR + '/' + url.pathname.slice(7).replace(/[^\w.-]/g, ''))
      return (await f.exists()) ? new Response(f, { headers: { 'content-type': 'audio/mpeg' } }) : new Response('not found', { status: 404 })
    }
    if (url.pathname === '/gemini/session' && req.method === 'POST') {
      const tok = (req.headers.get('authorization') ?? '').replace(/^Bearer /, '')
      if (!tok || tok !== channelToken()) return new Response('unauthorized', { status: 401 })
      return mintGemini()
    }
    if (url.pathname === '/realtime/session' && req.method === 'POST') {
      const tok = (req.headers.get('authorization') ?? '').replace(/^Bearer /, '')
      if (!tok || tok !== channelToken()) return new Response('unauthorized', { status: 401 })
      return mintRealtime()
    }
    if (!ALLOW(url.pathname)) return new Response('not found', { status: 404 })
    if (url.pathname === '/ws') {
      const ok = server.upgrade(req, { data: { q: [], path: url.pathname + url.search, auth: req.headers.get('authorization') } })
      return ok ? undefined : new Response('upgrade failed', { status: 400 })
    }
    const h = new Headers(req.headers); h.delete('host')
    return fetch(UP + url.pathname + url.search, { method: req.method, headers: h, body: req.body, redirect: 'manual' })
  },
  websocket: {
    maxPayloadLength: 25 * 1024 * 1024,
    open(ws) {
      const up = new WebSocket('ws://127.0.0.1:18790' + ws.data.path, ws.data.auth ? { headers: { authorization: ws.data.auth } } as any : undefined)
      up.binaryType = 'arraybuffer'
      ws.data.up = up
      up.onopen = () => { for (const m of ws.data.q) up.send(m); ws.data.q = [] }
      up.onmessage = async e => ws.send(typeof e.data === 'string' ? (ws.data.rt ? e.data : await withVoice(e.data)) : new Uint8Array(e.data))
      up.onclose = e => ws.close(e.code === 1005 ? 1000 : e.code, e.reason)
      up.onerror = () => ws.close(1011)
    },
    message(ws, m) { if (typeof m === 'string' && m.length < 4_000_000) { try { const j = JSON.parse(m); if (typeof j.vclog === 'string') { console.log(new Date().toLocaleTimeString('en-US', { timeZone: 'America/Los_Angeles' }), '[phone]', j.vclog.slice(0, 300)); return } if (typeof j.rt === 'boolean') ws.data.rt = j.rt } catch {} } const up = ws.data.up; if (up && up.readyState === 1) up.send(m as any); else ws.data.q.push(m as any) },
    close(ws) { ws.data.up?.close() },
  },
})
console.log('funnel gate on 127.0.0.1:18791')
